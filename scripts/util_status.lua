--[[
@module  util_status
@summary 设备 ID、状态快照和 MQTT 主题封装
@version 002.000.000
@date    2026.07.22
@usage
本模块不直接连接 MQTT，只生成设备状态和 {model}/{device_id} 主题。
主题前缀由 config.DEVICE_MODEL 动态决定，支持多型号设备接入同一集群。
其他模块通过 sys.publish("SEND_DATA_REQ", ...) 发送数据。
]]

local config = require "config"
local kv = require "util_kv"
local common = require "util_common"

local status = {}
local seq, seq_limit = nil, 0
local volatile_seq = 0
local sequence_readable = true
local boot_nonce = tostring(math.random(1, 2147483647))
local cached_cell_info = nil

-- 安全调用、网卡识别与时间工具统一由 util_common 提供
local safe_call = common.safe_call
local adapter_ip = common.adapter_ip
local adapter_name = common.adapter_network_name

local OFFLINE_NOTIFY_EVENTS = {
    boot = true,
    command_result = true,
}

local function mqtt_enabled()
    local cfg = config.MQTT or {}
    return cfg.enabled and cfg.host and cfg.host ~= ""
end

local function notify_without_mqtt(event, payload)
    if not OFFLINE_NOTIFY_EVENTS[event] then
        return
    end
    local ok, notify = pcall(require, "util_notify")
    if ok and notify and notify.send then
        notify.send(event, payload)
    end
end

function status.device_id()
    if config.DEVICE_ID and config.DEVICE_ID ~= "" then
        return tostring(config.DEVICE_ID)
    end
    local imei = mobile and safe_call(mobile.imei)
    if imei and imei ~= "" then
        return tostring(imei)
    end
    return "no-device-id"
end

function status.now()
    local ts = os.time and os.time() or 0
    if ts and ts > 0 then
        return ts
    end
    return rtos and rtos.tick and rtos.tick() or 0
end

function status.message_id(prefix)
    if seq == nil then
        -- 旧固件每 20 条保存一次，迁移时跳过可能尚未落盘的尾段。
        local reserved, readable = kv.read("msg_seq_limit")
        local legacy, legacy_readable = kv.read("msg_seq")
        sequence_readable = readable and legacy_readable
            and (reserved == nil or (type(reserved) == "number" and reserved >= 0 and reserved == math.floor(reserved)))
        seq_limit = tonumber(reserved) or ((tonumber(legacy) or 0) + 20)
        seq = seq_limit
    end
    if seq >= seq_limit then
        local next_limit = seq + 64
        if not sequence_readable or not kv.set("msg_seq_limit", next_limit) then
            volatile_seq = volatile_seq + 1
            log.error("status", "sequence reservation failed", volatile_seq)
            -- 收信不能因 Flash 故障丢弃；临时 ID 带启动随机量，明确记录降级。
            return string.format("%s-%s-volatile-%s-%d-%d", prefix or "msg", status.device_id(),
                boot_nonce, status.now(), volatile_seq)
        end
        seq_limit = next_limit
    end
    seq = seq + 1
    return string.format("%s-%s-%d-%d", prefix or "msg", status.device_id(), status.now(), seq)
end

function status.base_topic()
    local model = config.DEVICE_MODEL or "air8000"
    return model .. "/" .. status.device_id()
end

function status.up_topic(event)
    return status.base_topic() .. "/up/" .. tostring(event)
end

function status.down_topic()
    return status.base_topic() .. "/down/command"
end

function status.online_topic()
    return status.base_topic() .. "/status"
end

function status.snapshot()
    local adapter = socket and socket.dft and socket.dft() or nil
    local sim = require "util_sim" -- 延迟加载避免循环依赖
    local net = require "util_net" -- 延迟加载获取公网 IP
    local carrier_code, carrier_name = sim.get_carrier()
    local signal = sim.get_signal_info()
    local snap = {
        event = "status",
        device_id = status.device_id(),
        ts = status.now(),
        project = PROJECT,
        version = VERSION,
        schedule_sync_protocol = 1,
        schedule_result_protocol = 2,
        sms_receipt_protocol = 1,
        sim_identity_protocol = 1,
        sim_priority_protocol = 1,
        reboot_schedule_protocol = 1,
        reboot_schedule = require("util_scheduler").reboot_schedule(),
        sim_slots = sim.slot_snapshots(),
        sim_priority = require("util_sms").priority_status(),
        notification_mode = (config.NOTIFY or {}).mode or "direct",
        schedule_sync_version = require("util_scheduler").sync_version(),
        sim_ready = sim.is_ready(),
        imei = mobile and safe_call(mobile.imei) or nil,
        iccid = mobile and safe_call(mobile.iccid) or nil,
        imsi = mobile and safe_call(mobile.imsi) or nil,
        msisdn = sim.get_msisdn(),
        sim_id = mobile and safe_call(mobile.simid) or nil,
        mobile_status = mobile and safe_call(mobile.status) or nil,
        mobile_status_name = sim.mobile_status_name(mobile and safe_call(mobile.status) or nil),
        carrier_code = carrier_code,
        carrier_name = carrier_name,
        csq = signal.csq,
        rssi = signal.rssi,
        rsrq = signal.rsrq,
        rsrp = signal.rsrp,
        snr = signal.snr,
        adapter = adapter,
        network = adapter_name(adapter),
        ip = adapter_ip(adapter),
        public_ip = net.get_public_ip(),
        uptime = rtos and rtos.tick and safe_call(rtos.tick) or nil,
        uptime_formatted = (function()
            local ms = rtos and rtos.tick and safe_call(rtos.tick) or 0
            local total = math.floor(ms / 1000)
            local h = math.floor(total / 3600)
            local m = math.floor((total % 3600) / 60)
            local s = total % 60
            return string.format("%02d:%02d:%02d", h, m, s)
        end)(),
        mem_lua = rtos and rtos.meminfo and safe_call(rtos.meminfo) or nil,
        mem_sys = rtos and rtos.meminfo and safe_call(rtos.meminfo, "sys") or nil
    }
    -- 附带最近一次基站小区信息
    if cached_cell_info then
        snap.cell_info = cached_cell_info
    end
    snap.diagnostics = { sequence_readable = sequence_readable, volatile_message_ids = volatile_seq }
    -- 部分 LuatOS 固件不暴露 package.loaded；在快照阶段 require 复用模块，避免顶层循环依赖。
    for _, name in ipairs({ "util_mqtt_client", "util_sms", "util_notify", "util_scheduler" }) do
        local module = require(name)
        if module and module.diagnostics then snap.diagnostics[name] = module.diagnostics() end
    end
    return snap
end

function status.publish_event(event, payload, qos, cb)
    payload = payload or {}
    payload.event = payload.event or event
    payload.device_id = payload.device_id or status.device_id()
    payload.ts = payload.ts or status.now()
    if not mqtt_enabled() then
        notify_without_mqtt(event, payload)
        return false
    end
    local body = json and json.encode(payload) or tostring(payload)
    sys.publish("SEND_DATA_REQ", event, status.up_topic(event), body, qos or ((config.MQTT or {}).qos or 1), cb)
    return true
end

function status.publish()
    local payload = status.snapshot()
    status.publish_event("status", payload)
    if mqtt_enabled() and json then
        payload.online = true
        sys.publish("SEND_DATA_REQ", "status-retain", status.online_topic(), json.encode(payload), 1, nil, true)
    end
end

-- ========== 基站信息缓存 ==========

-- 订阅 CELL_INFO_UPDATE：固件自动周期性查询并推送基站信息
-- 此为订阅模式（被动接收），不需要手动调用 mobile.reqCellInfo()
-- 参考 ref/demo/mobile/mobile_test.lua 订阅式用法：
--   "模块本身会周期性查询基站信息,但通常不包含临近小区"
-- 注意：订阅模式与轮询模式互斥，不可同时使用
sys.subscribe("CELL_INFO_UPDATE", function()
    if mobile and mobile.getCellInfo then
        local ok, info = pcall(mobile.getCellInfo)
        if ok then
            cached_cell_info = info
        end
    end
end)

-- ========== 设备综合信息上报 ==========

--- 收集设备综合信息快照：IMEI、ICCID、基站信号和小区信息等
--- @return table 设备信息快照
function status.device_info_snapshot()
    local snap = status.snapshot()
    snap.event = "device_info"

    return snap
end

--- 上报设备综合信息（通过 MQTT 发布 + 日志打印）
function status.report_device_info()
    local payload = status.device_info_snapshot()

    -- 打印关键信息到日志
    log.info("status", "device_info",
        "imei=" .. tostring(payload.imei or "?"),
        "iccid=" .. tostring(payload.iccid or "?"),
        "carrier=" .. tostring(payload.carrier_name or "?"),
        "csq=" .. tostring(payload.csq or "?"),
        "rsrp=" .. tostring(payload.rsrp or "?"),
        "sim=" .. tostring(payload.sim_id or "?"),
        "net=" .. tostring(payload.network or "?")
    )

    status.publish_event("device_info", payload)
end

function status.start()
    -- 心跳/在线状态上报（默认 10s）
    -- 基站信息由 CELL_INFO_UPDATE 订阅自动获取，无需手动轮询
    local heartbeat_interval = ((config.INTERVALS or {}).status_report_ms) or 10000
    sys.taskInit(function()
        sys.wait(3000)
        while true do
            status.publish()
            sys.wait(heartbeat_interval)
        end
    end)

    -- 设备综合信息上报（IMEI/ICCID/基站，默认 10 分钟）
    local device_info_interval = ((config.INTERVALS or {}).device_info_report_ms) or 600000
    sys.taskInit(function()
        sys.wait(10000)
        while true do
            status.report_device_info()
            sys.wait(device_info_interval)
        end
    end)

    -- 开机通知：网络就绪后发送 SIM 相关信息到通知渠道
    sys.taskInit(function()
        -- 等待任一网卡就绪，不再使用 socket.dft() 避免 WiFi 优先时忽略已就绪的 4G
        sys.waitUntil("NET_READY")
        sys.wait(3000)

        -- 固件版本独立上报（首次连接时发送一次） --------
        local fw_payload = {
            event = "firmware_version",
            device_id = status.device_id(),
            ts = status.now(),
            project = PROJECT,
            version = VERSION,
            bsp = rtos and safe_call(rtos.bsp) or nil,
            luatos = rtos and safe_call(rtos.version) or nil,
            imei = mobile and safe_call(mobile.imei) or nil,
        }
        log.info("status", "固件版本上报",
            "project=" .. tostring(fw_payload.project),
            "version=" .. tostring(fw_payload.version),
            "bsp=" .. tostring(fw_payload.bsp or "?"),
            "luatos=" .. tostring(fw_payload.luatos or "?"))
        status.publish_event("firmware_version", fw_payload)
        -- 固件版本上报结束 --------

        local snap = status.snapshot()
        snap.event = "boot"
        log.info("status", "开机通知",
            "imei=" .. tostring(snap.imei or "?"),
            "iccid=" .. tostring(snap.iccid or "?"),
            "imsi=" .. tostring(snap.imsi or "?"),
            "msisdn=" .. tostring(snap.msisdn or "?"),
            "sim=" .. tostring(snap.sim_id or "?"),
            "carrier=" .. tostring(snap.carrier_name or "?"),
            "csq=" .. tostring(snap.csq or "?"),
            "rsrp=" .. tostring(snap.rsrp or "?"),
            "net=" .. tostring(snap.network or "?"),
            "ip=" .. tostring(snap.ip or "?"),
            "status=" .. tostring(snap.mobile_status or "?")
        )

        -- 通过 MQTT 发布 boot 事件，供管理后端按设备分发通知渠道
        status.publish_event("boot", snap)
    end)
end

return status
