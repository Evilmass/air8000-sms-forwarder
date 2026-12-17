--[[
@module  util_mqtt_client
@summary MQTT 连接、订阅、下行分发和发送队列
@version 002.000.000
@date    2026.11.23
@usage
本模块将 ref/demo/mqtt/mqtt_main.lua、mqtt_sender.lua、mqtt_receiver.lua 的事件
回调、发送队列和重连收敛到一个 util 模块内，不恢复旧 demo 胶水入口；网络看门狗
由 util_net 维护，本模块只发布 FEED_NETWORK_WATCHDOG 喂狗。
QoS1 在途消息超过 MQTT.inflight_timeout_ms（默认 60000ms）未收到 PUBACK 时主动
断开重连，避免 PUBACK 丢失而连接未断时发送队列永久卡住。
]]

local config = require "config"
local status = require "util_status"
local util_net = require "util_net"
local kv = require "util_kv"
local common = require "util_common"

local mqtt_client = {}
local started = false

local TASK_NAME_PREFIX = "mqtt_"
local TASK_MAIN = TASK_NAME_PREFIX .. "main"
local TASK_SENDER = TASK_NAME_PREFIX .. "sender"
local DEFAULT_INFLIGHT_TIMEOUT_MS = 60000

local send_queue = {}
local active_client = nil
local active_item = nil
local queue_loaded = false
local persist_seq = 0

local PERSIST_QUEUE_KEY = "mqtt_send_queue"

local STATE_TAGS = {
    status = true,
    ["status-retain"] = true,
    online = true
}

local function mqtt_config()
    return config.MQTT or {}
end

local function config_ready()
    local cfg = mqtt_config()
    return cfg.enabled and cfg.host and cfg.host ~= ""
end

local function wait_network_ready()
    if util_net and util_net.is_ready and util_net.is_ready() then
        return
    end
    sys.waitUntil("NET_READY")
end

local function is_state_tag(tag)
    return STATE_TAGS[tostring(tag or "")]
end

local function is_persistable_item(item)
    return item and item.topic and item.topic ~= "" and not is_state_tag(item.tag)
        and not (item.cb and item.cb.owner == "sms_inbox")
end

local function next_persist_id()
    persist_seq = persist_seq + 1
    return tostring(status.device_id()) .. "-" .. tostring(status.now()) .. "-" .. tostring(persist_seq)
end

local counters = { overflow = 0, persist_failures = 0, unpersisted = 0, ack_mismatch = 0,
    inflight_timeouts = 0, restore_dropped = 0 }
local persistence_valid = true

local function persistent_snapshot()
    local result, skipped = {}, 0
    local cfg = mqtt_config()
    local limit = cfg.persist_max_items or cfg.max_queue or 64
    local function append(item)
        if not is_persistable_item(item) or not item.persist_id then return end
        if #result >= limit or #(item.payload or "") > (cfg.persist_max_payload_bytes or 2048) then
            skipped = skipped + 1
            return
        end
        result[#result + 1] = {
            id = item.persist_id, tag = item.tag, topic = item.topic, payload = item.payload,
            qos = item.qos, retain = item.retain, ts = item.ts
        }
    end
    append(active_item)
    for _, item in ipairs(send_queue) do append(item) end
    if skipped ~= counters.unpersisted and skipped > 0 then
        log.error("mqtt", "critical items outside configured snapshot capacity", skipped)
    end
    counters.unpersisted = skipped
    return result
end

local function save_persistent_queue()
    local list = persistent_snapshot()
    local ok = persistence_valid and kv.save(PERSIST_QUEUE_KEY, list,
        mqtt_config().persist_max_bytes or 64000)
    if not ok then
        counters.persist_failures = counters.persist_failures + 1
        log.error("mqtt", "persistent queue save failed", #list, counters.persist_failures)
    end
    return ok
end

local function load_persistent_queue()
    if queue_loaded then
        return
    end
    queue_loaded = true

    local stored
    stored, persistence_valid = kv.load(PERSIST_QUEUE_KEY, {})
    if type(stored) ~= "table" then
        return
    end

    local restored, dropped, changed = 0, 0, false
    local cfg = mqtt_config()
    -- 快照本身按 persist_max_items 截断，恢复沿用同一容量，避免静默丢弃已持久化条目。
    local limit = cfg.persist_max_items or cfg.max_queue or 64
    for _, item in ipairs(stored) do
        if type(item) ~= "table" or not item.topic or item.topic == "" then
            changed = true
        elseif #send_queue >= limit then
            dropped = dropped + 1
        else
            if not item.id then changed = true end
            local persist_id = tostring(item.id or next_persist_id())
            send_queue[#send_queue + 1] = {
                tag = item.tag or "app",
                topic = item.topic,
                payload = item.payload or "",
                qos = item.qos or mqtt_config().qos or 1,
                retain = item.retain == true,
                persist_id = persist_id,
                ts = item.ts or status.now()
            }
            restored = restored + 1
        end
    end

    if dropped > 0 then
        counters.restore_dropped = counters.restore_dropped + dropped
        log.error("mqtt", "persistent queue exceeds restore capacity, items dropped", dropped, limit)
        changed = true
    end
    if restored > 0 then
        log.info("mqtt", "restored persistent queue", restored)
    end
    -- 仅在条目被修正或丢弃时重写，减少开机 Flash 写入。
    if changed then save_persistent_queue() end
end

local function remove_old_state_item(tag, topic)
    if not is_state_tag(tag) then
        return false
    end
    for i = #send_queue, 1, -1 do
        local item = send_queue[i]
        if item and item.tag == tag and item.topic == topic then
            table.remove(send_queue, i)
            return true
        end
    end
    return false
end

local function drop_low_priority_item()
    for i, item in ipairs(send_queue) do
        if item and is_state_tag(item.tag) then
            table.remove(send_queue, i)
            log.warn("mqtt", "send queue full, drop state item", item.tag)
            return true
        end
    end
    return false
end

local function drop_oldest_item()
    counters.overflow = counters.overflow + 1
    local dropped = table.remove(send_queue, 1)
    if dropped and dropped.cb and dropped.cb.func then
        dropped.cb.func(false, dropped.cb.para)
    end
    log.warn("mqtt", "send queue full, drop oldest", dropped and dropped.tag or "")
    if dropped and dropped.persist_id then
        save_persistent_queue()
    end
end

local function online_payload(online)
    local payload = {
        event = "status",
        device_id = status.device_id(),
        ts = status.now(),
        online = online and true or false,
        status = online and "online" or "offline"
    }
    if online then
        local snap = status.snapshot()
        for k, v in pairs(snap or {}) do
            payload[k] = v
        end
        payload.online = true
        payload.status = "online"
    end
    return json and json.encode(payload) or tostring(payload.status)
end

local function enqueue(tag, topic, payload, qos, cb, retain)
    load_persistent_queue()
    local cfg = mqtt_config()
    local max_queue = cfg.max_queue or 64
    local persist_changed = false
    -- 收件箱自己负责持久化和业务确认，同一消息离线重放只占一个传输位置。
    if cb and cb.owner == "sms_inbox" and cb.key then
        if active_item and active_item.cb and active_item.cb.owner == cb.owner
            and active_item.cb.key == cb.key then return end
        for _, queued in ipairs(send_queue) do
            if queued.cb and queued.cb.owner == cb.owner and queued.cb.key == cb.key then
                queued.payload, queued.cb = payload, cb
                return
            end
        end
    end
    remove_old_state_item(tag, topic)
    if #send_queue >= max_queue then
        if not drop_low_priority_item() then
            if is_state_tag(tag) then
                counters.overflow = counters.overflow + 1
                log.warn("mqtt", "send queue full, drop new state item", tag)
                if cb and cb.func then
                    cb.func(false, cb.para)
                end
                return
            end
            drop_oldest_item()
            persist_changed = true
        end
    end

    local item = {
        tag = tag or "app",
        topic = topic,
        payload = payload or "",
        qos = qos or cfg.qos or 1,
        retain = retain == true,
        cb = cb,
        ts = status.now()
    }
    if is_persistable_item(item) then
        item.persist_id = next_persist_id()
        persist_changed = true
    end

    table.insert(send_queue, item)
    if persist_changed then
        save_persistent_queue()
    end
    sys.sendMsg(TASK_SENDER, "MQTT_EVENT", "PUBLISH_REQ")
end

local function publish_item_cbfunc(item, result)
    if item and item.cb and item.cb.func then
        item.cb.func(result, item.cb.para)
    end
end

local function publish_next(client)
    load_persistent_queue()
    while client and #send_queue > 0 do
        local item = table.remove(send_queue, 1)
        local mid = client:publish(item.topic, item.payload, item.qos, item.retain and 1 or 0)
        if mid then
            log.info("mqtt", "publish", item.tag, item.topic, item.qos, mid)
            if item.qos == 0 or mid == 0 then
                publish_item_cbfunc(item, true)
                if item.persist_id then
                    item.persist_id = nil
                    save_persistent_queue()
                end
                sys.publish("FEED_NETWORK_WATCHDOG")
            else
                -- 在途条目仍位于快照首位，快照内容不变，不重复写 Flash。
                active_item = item
                item.mid = mid
                item.sent_tick = common.tick_ms()
                return
            end
        else
            log.warn("mqtt", "publish failed", item.tag, item.topic)
            publish_item_cbfunc(item, false)
            if item.persist_id then
                table.insert(send_queue, 1, item)
                save_persistent_queue()
                return
            end
        end
    end
    active_item = nil
end

-- 在途超时检查：PUBACK 丢失但连接未断时，pong 仍会喂狗，必须由本模块主动重连。
local function inflight_watch_task()
    while true do
        sys.wait(1000)
        local item = active_item
        local timeout = mqtt_config().inflight_timeout_ms or DEFAULT_INFLIGHT_TIMEOUT_MS
        if item and item.sent_tick and not item.timeout_requested and timeout > 0
            and common.elapsed_ms(item.sent_tick) >= timeout then
            item.timeout_requested = true
            counters.inflight_timeouts = counters.inflight_timeouts + 1
            log.error("mqtt", "inflight PUBACK timeout, reconnecting", item.tag, item.mid,
                timeout, counters.inflight_timeouts)
            sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "CLOSE")
        end
    end
end

local function send_data_req_proc_func(tag, topic, payload, qos, cb, retain)
    if not topic or topic == "" then
        log.warn("mqtt", "drop empty topic", tag)
        return
    end
    enqueue(tag, topic, payload, qos, cb, retain)
end

local function publish_app_event(event, payload, qos, cb)
    local body = type(payload) == "string" and payload or (json and json.encode(payload or {}) or tostring(payload))
    enqueue(event, status.up_topic(event), body, qos, cb)
end

local function mqtt_receiver_proc(topic, payload, metas)
    log.info("mqtt", "recv", topic, payload and #payload or 0)
    sys.publish("FEED_NETWORK_WATCHDOG")
    sys.publish("MQTT_DOWNLINK", topic, payload, metas)
end

local function network_recover_proc_func(failure_count)
    log.warn("mqtt", "network recover request", failure_count)
    sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "CLOSE")
end

local function debug_secrets_enabled()
    return ((config.LOG or {}).debug_secrets) == true
end

local function load_tls_cert(value, label)
    if value == nil or value == "" then
        return nil, nil
    end
    if type(value) ~= "string" then
        return nil, "invalid TLS " .. label .. " config"
    end
    if value:find("-----BEGIN", 1, true) then
        return value, nil
    end
    if not io or type(io.readFile) ~= "function" then
        return nil, "io.readFile unavailable for TLS " .. label
    end
    local content = io.readFile(value)
    if type(content) ~= "string" or content == "" then
        return nil, "failed to read TLS " .. label .. ": " .. value
    end
    return content, nil
end

-- 参考 ref/demo/mqtt/mqtts*：
-- 1. tls=false 且未配置证书 -> 明文 TCP（返回 nil）
-- 2. tls=true 且无证书 -> TLS 加密不校验证书（返回 true）
-- 3. 配置了 server_cert / client_cert / client_key -> 单向或双向证书校验（返回 ssl table）
local function resolve_tls_option(cfg)
    local has_cert = (cfg.server_cert ~= nil and cfg.server_cert ~= "")
        or (cfg.client_cert ~= nil and cfg.client_cert ~= "")
        or (cfg.client_key ~= nil and cfg.client_key ~= "")
    if cfg.tls ~= true and not has_cert then
        return nil, nil
    end
    if not has_cert then
        return true, nil
    end
    local ssl = {}
    local server_cert, err = load_tls_cert(cfg.server_cert, "server_cert")
    if err then return nil, err end
    if server_cert then ssl.server_cert = server_cert end

    local client_cert
    client_cert, err = load_tls_cert(cfg.client_cert, "client_cert")
    if err then return nil, err end
    if client_cert then ssl.client_cert = client_cert end

    local client_key
    client_key, err = load_tls_cert(cfg.client_key, "client_key")
    if err then return nil, err end
    if client_key then ssl.client_key = client_key end

    if (ssl.client_cert and not ssl.client_key) or (ssl.client_key and not ssl.client_cert) then
        return nil, "mutual TLS requires both client_cert and client_key"
    end
    return ssl, nil
end

local function mqtt_client_event_cbfunc(client, event, data, payload, metas)
    local logged_payload = event == "recv"
        and common.mask_json_secrets(payload, debug_secrets_enabled())
        or payload
    log.info("mqtt", "event", event, data, logged_payload)

    if event == "conack" then
        sys.publish("FEED_NETWORK_WATCHDOG")
        sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "CONNECT", true)
        local topics = {
            [status.down_topic()] = mqtt_config().qos or 1
        }
        if not client:subscribe(topics) then
            sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "SUBSCRIBE", false, -1)
        end
    elseif event == "suback" then
        sys.publish("FEED_NETWORK_WATCHDOG")
        sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "SUBSCRIBE", data, payload)
    elseif event == "recv" then
        mqtt_receiver_proc(data, payload, metas)
    elseif event == "sent" then
        sys.sendMsg(TASK_SENDER, "MQTT_EVENT", "PUBLISH_OK", data, client)
    elseif event == "disconnect" then
        sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "DISCONNECTED", false)
    elseif event == "pong" then
        sys.publish("FEED_NETWORK_WATCHDOG")
    elseif event == "error" then
        if data == "connect" or data == "conack" then
            sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "CONNECT", false)
        else
            sys.sendMsg(TASK_MAIN, "MQTT_EVENT", "ERROR", data)
        end
    end
end

local function mqtt_sender_task_func()
    load_persistent_queue()
    while true do
        local msg = sys.waitMsg(TASK_SENDER, "MQTT_EVENT")

        if msg[2] == "CONNECT_OK" then
            active_client = msg[3]
            publish_next(active_client)
        elseif msg[2] == "PUBLISH_REQ" then
            if active_client and not active_item then
                publish_next(active_client)
            end
        elseif msg[2] == "PUBLISH_OK" then
            if active_item and active_item.mid == msg[3] and active_client == msg[4] then
                publish_item_cbfunc(active_item, true)
                active_item = nil
                save_persistent_queue()
                sys.publish("FEED_NETWORK_WATCHDOG")
                publish_next(active_client)
            else
                counters.ack_mismatch = counters.ack_mismatch + 1
                log.warn("mqtt", "ignored unrelated publish acknowledgement", msg[3], counters.ack_mismatch)
            end
        elseif msg[2] == "DISCONNECTED" then
            local item = active_item
            active_item = nil
            if item then item.mid, item.sent_tick, item.timeout_requested = nil, nil, nil end
            publish_item_cbfunc(item, false)
            if item and item.persist_id then
                table.insert(send_queue, 1, item)
                save_persistent_queue()
            end
            active_client = nil
        end
    end
end

local function auth_client(client)
    local cfg = mqtt_config()
    -- 优先使用 config 中显式配置的 client_id，未设置时回退到前缀 + device_id
    local client_id = nil
    if cfg.client_id and cfg.client_id ~= "" then
        client_id = cfg.client_id
    else
        client_id = (cfg.client_id_prefix or ((config.DEVICE_MODEL or "air8000") .. "-")) .. status.device_id()
    end
    return client:auth(client_id, cfg.username or "", cfg.password or "", cfg.clean_session ~= false)
end

local function mqtt_main_task_func()
    local cfg = mqtt_config()
    if not config_ready() then
        log.warn("mqtt", "disabled or not configured")
        return
    end

    while true do
        -- 等待任一网卡就绪，不再使用 socket.dft() 避免 WiFi 优先时忽略已就绪的 4G
        wait_network_ready()

        sys.cleanMsg(TASK_MAIN)

        local client = nil
        local port = nil
        local tls_opt, tls_err = resolve_tls_option(cfg)
        if tls_err then
            log.error("mqtt", "TLS config error", tls_err)
            pcall(errDump.record, "[mqtt] " .. tostring(tls_err))
            goto EXCEPTION_PROC
        end

        port = cfg.port or (tls_opt and 8883 or 2883)
        client = tls_opt ~= nil
            and mqtt.create(nil, cfg.host, port, tls_opt)
            or mqtt.create(nil, cfg.host, port)
        if not client then
            log.error("mqtt", "mqtt.create failed")
            pcall(errDump.record, "[mqtt] client create failed")
            goto EXCEPTION_PROC
        end

        if not auth_client(client) then
            log.error("mqtt", "auth failed")
            goto EXCEPTION_PROC
        end

        client:on(mqtt_client_event_cbfunc)
        if cfg.keepalive then
            client:keepalive(cfg.keepalive)
        end
        client:will(status.online_topic(), online_payload(false), 1, 1)

        if not client:connect() then
            log.error("mqtt", "connect failed")
            pcall(errDump.record, "[mqtt] connect failed")
            goto EXCEPTION_PROC
        end

        while true do
            local msg = sys.waitMsg(TASK_MAIN, "MQTT_EVENT")
            log.info("mqtt", "main msg", msg[2], msg[3], msg[4])

            if msg[2] == "CONNECT" then
                if msg[3] then
                    log.info("mqtt", "connect success")
                    sys.sendMsg(TASK_SENDER, "MQTT_EVENT", "CONNECT_OK", client)
                    enqueue("online", status.online_topic(), online_payload(true), 1, nil, true)
                else
                    break
                end
            elseif msg[2] == "SUBSCRIBE" then
                if msg[3] then
                    log.info("mqtt", "subscribe success", msg[4])
                else
                    log.error("mqtt", "subscribe failed", msg[4])
                    client:disconnect()
                    sys.wait(1000)
                    break
                end
            elseif msg[2] == "DISCONNECTED" or msg[2] == "ERROR" then
                break
            elseif msg[2] == "CLOSE" then
                client:disconnect()
                sys.wait(1000)
                break
            end
        end

        ::EXCEPTION_PROC::
        sys.cleanMsg(TASK_MAIN)
        sys.sendMsg(TASK_SENDER, "MQTT_EVENT", "DISCONNECTED")
        active_client = nil
        if client then
            client:close()
        end
        sys.wait(cfg.reconnect_delay_ms or 5000)
    end
end

function mqtt_client.diagnostics()
    return { queued = #send_queue, inflight = active_item ~= nil,
        overflow = counters.overflow, persist_failures = counters.persist_failures,
        unpersisted = counters.unpersisted, ack_mismatch = counters.ack_mismatch,
        inflight_timeouts = counters.inflight_timeouts, restore_dropped = counters.restore_dropped }
end

function mqtt_client.start()
    if started then
        return
    end
    started = true
    if not config_ready() then
        log.warn("mqtt", "disabled or not configured")
        return
    end
    sys.subscribe("SEND_DATA_REQ", send_data_req_proc_func)
    sys.subscribe("MQTT_PUBLISH_EVENT", publish_app_event)
    sys.subscribe("NETWORK_RECOVER", network_recover_proc_func)
    sys.taskInitEx(mqtt_sender_task_func, TASK_SENDER)
    sys.taskInitEx(mqtt_main_task_func, TASK_MAIN)
    sys.taskInit(inflight_watch_task)
end

return mqtt_client
