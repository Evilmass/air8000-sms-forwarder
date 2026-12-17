--[[
@module  util_net
@summary Air8000 WiFi/4G 网络初始化和 IP 状态跟踪
@version 002.000.000
@date    2026.07.22
@usage
多网卡模式下参考 ref/project/sms_call_forward/netdrv/netdrv_multiple.lua：
使用 exnetif.set_priority_order 设置优先级，通过 exnetif.notify_status 回调
和 IP_READY 事件监听统一发布 NET_READY，各模块等待 NET_READY 而非轮询
socket.dft()，避免 WiFi 优先时因 WiFi 未连接而忽略已就绪的 4G 网卡。
]]

local config = require "config"
local exnetif = require "exnetif"
local kv = require "util_kv"
local common = require "util_common"

local net = {}
local started = false
local SAVED_WIFI_KEY = "wifi_saved_list"
local current = {
    ready = false,
    adapter = nil,
    net_type = nil,
    ip = nil,
    public_ip = nil
}

local function net_config()
    return config.NET or {}
end

local function effective_network_mode()
    local mode = net_config().network_mode or "WIFI_ONLY"
    if mode == "WIFI_ONLY" or mode == "MOBILE_ONLY" or mode == "WIFI_AND_4G" then
        return mode
    end
    return "WIFI_ONLY"
end

-- 网卡识别工具统一由 util_common 提供
local adapter_name = common.adapter_tag
local adapter_ip = common.adapter_ip

local function adapter_allowed(adapter)
    if not socket or not adapter then
        return false
    end

    local mode = effective_network_mode()
    if mode == "WIFI_ONLY" then
        return adapter == socket.LWIP_STA
    elseif mode == "MOBILE_ONLY" then
        return adapter == socket.LWIP_GP
    elseif mode == "WIFI_AND_4G" then
        return adapter == socket.LWIP_STA or adapter == socket.LWIP_GP
    end

    return false
end

local function log_disallowed_adapter(source, adapter, ip)
    log.warn("net", "ignore disallowed adapter", source,
        "mode=" .. effective_network_mode(),
        "adapter=" .. adapter_name(adapter),
        "ip=" .. tostring(ip))
end

local function dns_list()
    return net_config().dns or {}
end

local function set_dns(adapter)
    if not socket or not socket.setDNS or not adapter then
        return
    end
    local dns = dns_list()
    for index, ip in ipairs(dns) do
        if ip and ip ~= "" and index <= 2 then
            socket.setDNS(adapter, index, ip)
        end
    end
end

local function first_wifi()
    -- WiFi 凭据只从 fskv 的 wifi_saved_list 读取；旧配网键已废弃，不再迁移。
    local saved_list = kv.get(SAVED_WIFI_KEY, nil)
    if type(saved_list) == "table" then
        for _, item in ipairs(saved_list) do
            if item.ssid and item.ssid ~= "" then
                log.info("net", "use saved wifi", item.ssid)
                return item
            end
        end
    end

    -- 回退到 config.WIFI_LIST 静态配置
    local list = config.WIFI_LIST or {}
    for _, item in ipairs(list) do
        if item.ssid and item.ssid ~= "" then
            return item
        end
    end
    return nil
end

local function build_priority_order()
    local order = {}
    local wifi = first_wifi()
    local net_cfg = net_config()
    local mode = effective_network_mode()
    local wifi_enabled = mode == "WIFI_ONLY" or mode == "WIFI_AND_4G"
    local mobile_enabled = mode == "WIFI_AND_4G" or mode == "MOBILE_ONLY"

    if mode == "MOBILE_ONLY" then
        log.info("net", "MOBILE_ONLY mode, using 4G only")
    elseif mode == "WIFI_ONLY" then
        log.info("net", "WIFI_ONLY mode, using WiFi only")
    elseif mode == "WIFI_AND_4G" then
        log.info("net", "WIFI_AND_4G mode, WiFi + 4G")
    end

    if net_cfg.network_mode and net_cfg.network_mode ~= mode then
        log.warn("net", "unknown network_mode, fallback to WIFI_ONLY", net_cfg.network_mode)
    end

    if wifi_enabled and wifi and net_cfg.prefer_wifi ~= false then
        table.insert(order, {
            WIFI = {
                ssid = wifi.ssid,
                password = wifi.password or "",
                ping_ip = wifi.ping_ip or net_cfg.ping_ip
            }
        })
    end

    if mobile_enabled then
        table.insert(order, { LWIP_GP = true })
    end

    if wifi_enabled and wifi and net_cfg.prefer_wifi == false then
        table.insert(order, {
            WIFI = {
                ssid = wifi.ssid,
                password = wifi.password or "",
                ping_ip = wifi.ping_ip or net_cfg.ping_ip
            }
        })
    end

    if wifi_enabled and not wifi then
        log.warn("net", "WIFI enabled but WIFI_LIST is empty")
    end
    if #order == 0 then
        log.error("net", "no network adapter enabled", mode)
    end

    return order
end

local function ip_ready_func(ip, adapter)
    if not adapter_allowed(adapter) then
        log_disallowed_adapter("IP_READY", adapter, ip)
        return
    end

    current.ready = true
    current.adapter = adapter
    current.ip = ip or adapter_ip(adapter)
    set_dns(adapter)
    log.info("net", "IP_READY", adapter, current.ip)
    sys.publish("NET_READY", adapter, current.ip)
    sys.publish("FEED_NETWORK_WATCHDOG")
end

local function ip_lose_func(adapter)
    if not adapter_allowed(adapter) then
        log_disallowed_adapter("IP_LOSE", adapter)
        return
    end

    if current.adapter ~= adapter then
        log.warn("net", "IP_LOSE inactive adapter", adapter_name(adapter))
        return
    end

    current.ready = false
    current.net_type = nil
    current.ip = nil
    log.warn("net", "IP_LOSE", adapter)
    sys.publish("NET_LOSE", adapter)
end

local function wlan_sta_func(evt, data)
    log.info("net", "WLAN_STA_INC", evt, data)
end

local function netdrv_notify_cbfunc(net_type, adapter)
    if not adapter_allowed(adapter) then
        if type(net_type) == "string" or adapter ~= nil then
            log_disallowed_adapter("exnetif", adapter)
            return
        end
    end

    if type(net_type) ~= "string" then
        if adapter == nil or current.adapter == adapter then
            current.ready = false
            current.net_type = nil
            current.adapter = nil
            current.ip = nil
            log.warn("net", "no available adapter", adapter)
            sys.publish("NET_LOSE", adapter)
        else
            log.warn("net", "no available adapter ignored", adapter_name(adapter))
        end
        return
    end

    current.net_type = net_type
    current.adapter = adapter
    current.ready = true
    current.ip = adapter_ip(adapter)
    set_dns(adapter)

    log.info("net", "use adapter", net_type, adapter, current.ip)
    sys.publish("NET_READY", adapter, current.ip)
    sys.publish("FEED_NETWORK_WATCHDOG")
end

-- ========== 公网 IP 获取 ==========

local DEFAULT_PUBLIC_IP_URL = "https://ip.gs"
local fetch_public_ip

local function resolve_public_ip_url()
    local value = net_config().public_ip_url
    if value == false or value == "" then
        return nil
    end
    if type(value) == "string" then
        local trimmed = value:match("^%s*(.-)%s*$")
        return (trimmed and #trimmed > 0) and trimmed or nil
    end
    return DEFAULT_PUBLIC_IP_URL
end

--- 请求配置的公网 IP 查询地址（默认 https://ip.gs，可通过 config.NET.public_ip_url 替换或禁用）
-- LuatOS http.request 返回 (code, headers, body)，参考 ref/demo/http/http_app.lua
fetch_public_ip = function()
    local url = resolve_public_ip_url()
    if not url then
        log.info("net", "public IP fetch disabled by config")
        return
    end
    local opts = { timeout = 15000 }
    log.info("net", "fetching public IP from", url)
    local code, headers, body = http.request("GET", url, nil, nil, opts).wait()
    if type(code) == "number" and code >= 200 and code < 300 then
        -- 预期返回纯文本 IP，去除首尾空白
        local ip = tostring(body or ""):match("^%s*(.-)%s*$")
        if ip and #ip > 0 then
            current.public_ip = ip
            log.info("net", "public IP", ip)
        else
            log.warn("net", "public IP response empty", "code=" .. tostring(code))
        end
    else
        log.warn("net", "public IP fetch failed", "code=" .. tostring(code),
            "resp=" .. tostring(body and body:sub(1, 100) or "nil"))
    end
end

local function network_task()
    local order = build_priority_order()
    log.info("net", "set priority order", #order)
    if #order > 0 then
        exnetif.set_priority_order(order)
    end

    -- 等待任一网卡就绪（IP_READY 或 EXNETIF 回调会设置 current.ready 并发布 NET_READY）
    -- 不再使用 socket.dft() 轮询，避免 WiFi 优先时因 WiFi 未连接而忽略已就绪的 4G
    while not current.ready do
        log.warn("net", "wait NET_READY", socket.dft())
        sys.waitUntil("NET_READY", 1000)
    end
    log.info("net", "network ready", current.adapter, current.ip)

    -- 网络就绪后请求公网 IP
    sys.taskInit(function()
        fetch_public_ip()
    end)
end

--- 获取公网 IP（可能为空，需等待网络就绪后异步获取）
function net.get_public_ip()
    return current.public_ip
end

local function request_network_recover(failure_count)
    log.warn("net", "request network recover", failure_count)

    -- MQTT 属于 TCP 长连接，先通知 MQTT 断开重连；再让 exnetif 主动检查当前网卡。
    sys.publish("NETWORK_RECOVER", failure_count)

    if exnetif and exnetif.check_network_status then
        local ok, err = pcall(exnetif.check_network_status)
        if not ok then
            log.warn("net", "check_network_status failed", err)
        end
    end

    if current.ready then
        sys.publish("NET_READY", current.adapter, current.ip)
    end
end

local function watchdog_task()
    local timeout = net_config().watchdog_timeout_ms or 300000
    local recover_wait = net_config().watchdog_recover_wait_ms or 60000
    local reboot_after = net_config().watchdog_reboot_after_failures or 3
    local failure_count = 0

    while true do
        if not sys.waitUntil("FEED_NETWORK_WATCHDOG", timeout) then
            failure_count = failure_count + 1
            log.error("net", "network watchdog timeout", failure_count, reboot_after)
            pcall(errDump.record,
                "[net] watchdog timeout #" .. tostring(failure_count) .. " of " .. tostring(reboot_after))

            request_network_recover(failure_count)

            if reboot_after > 0 and failure_count >= reboot_after then
                log.error("net", "network watchdog reboot", failure_count)
                -- 重启前捕获错误日志并通过 MQTT + 设备端通知双通道发送
                local ok, log_mod = pcall(require, "util_log")
                if ok and log_mod and log_mod.capture_error_and_notify then
                    log_mod.capture_error_and_notify()
                end
                failure_count = 0
                if rtos and rtos.reboot then
                    rtos.reboot()
                end
            elseif sys.waitUntil("FEED_NETWORK_WATCHDOG", recover_wait) then
                log.info("net", "network watchdog recovered", failure_count)
                failure_count = 0
            end
        elseif failure_count > 0 then
            log.info("net", "network watchdog feed recovered", failure_count)
            failure_count = 0
        end
    end
end

-- 复用 ref/project/sms_call_forward/sntp_app.lua 的校时循环。
-- WiFi-only 不依赖基站授时，定时重启和短信任务都需要有效墙钟。
local function time_sync_task()
    if not socket or type(socket.sntp) ~= "function" then
        log.warn("net", "SNTP unavailable")
        return
    end
    while true do
        while not current.ready do sys.waitUntil("NET_READY", 1000) end
        local started_ok, err = pcall(socket.sntp)
        local synced = started_ok and sys.waitUntil("NTP_UPDATE", 30000)
        if synced then
            log.info("net", "time synchronized", common.now_text())
            sys.wait(3600000)
        else
            log.warn("net", "time synchronization failed", tostring(err))
            sys.wait(10000)
        end
    end
end

function net.start()
    if started then
        return
    end
    started = true

    sys.subscribe("IP_READY", ip_ready_func)
    sys.subscribe("IP_LOSE", ip_lose_func)
    sys.subscribe("WLAN_STA_INC", wlan_sta_func)
    exnetif.notify_status(netdrv_notify_cbfunc)

    sys.taskInit(network_task)
    sys.taskInit(watchdog_task)
    sys.taskInit(time_sync_task)
end

function net.is_ready()
    return current.ready
end

return net
