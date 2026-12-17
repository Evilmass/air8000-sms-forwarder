--[[
@module  util_log
@summary 设备端错误日志模块（基于 errDump，仅捕获关键错误和崩溃）
@version 002.000.001
@date    2026.07.22
@usage
本模块封装 LuatOS errDump 能力，仅关注错误场景：

1. 启动后读取历史系统崩溃 dump（errDump.TYPE_SYS），通过 MQTT 上报 device_error
2. capture_error_and_notify() 在重启前读取崩溃日志 + 用户日志，
   通过 MQTT 上报 device_error 并同时调用设备端通知渠道直推（双保险）

注意：本模块不接管全局 log.*，避免对设备运行时性能造成负担。

参考 ref/demo/errdump/errdump_read.lua 的 errDump 用法。
errDump 日志容量上限 4KB，超过后新日志覆盖旧日志。
]]

local config = require "config"
local common = require "util_common"

local logger = {}
local started = false

-- 日志缓冲 zbuff，复用避免反复创建
local log_buff = nil

local function log_config()
    return config.LOG or {}
end

-- ========== 内部工具 ==========

-- 时间戳与时间文本统一由 util_common 提供
local now_ts = common.now_ts

local function init_buff()
    if not log_buff then
        log_buff = zbuff.create(4096)
    end
    log_buff:del()
end

local function read_dump(dump_type)
    if not errDump or not log_buff then
        return nil
    end
    init_buff()
    errDump.dump(log_buff, dump_type)
    if log_buff:used() > 0 then
        return log_buff:toStr(0, log_buff:used())
    end
    return nil
end

local function delete_dump(dump_type)
    if not errDump then
        return
    end
    pcall(errDump.dump, nil, dump_type, true)
end

-- 截断过长日志内容，保留头尾（errDump 缓冲区上限 4KB）
local function truncate_log(content, max_len)
    max_len = max_len or 4096
    if #content <= max_len then
        return content
    end
    local head = content:sub(1, math.floor(max_len * 0.7))
    local tail = content:sub(-math.floor(max_len * 0.3))
    return head .. "\n... [truncated " .. (#content - max_len) .. " bytes] ...\n" .. tail
end

-- ========== MQTT 上报 ==========

local function publish_event(event, payload, cb)
    local ok, status = pcall(require, "util_status")
    if not ok or not status then
        log.warn("log", "status module unavailable, skip mqtt publish")
        return
    end
    status.publish_event(event, payload, 1, cb)
end

-- ========== 启动时读取历史崩溃 dump ==========

local function report_crash_on_boot()
    sys.waitUntil("NET_READY", 30000)
    sys.wait(5000)

    if not errDump then
        return
    end

    local crash_log = read_dump(errDump.TYPE_SYS)
    if crash_log and #crash_log > 0 then
        log.info("log", "found crash dump from previous boot", #crash_log, "bytes")
        local payload = {
            device_id = (function()
                local ok, status = pcall(require, "util_status")
                if ok and status then
                    return status.device_id()
                end
                return "unknown"
            end)(),
            ts = now_ts(),
            error_type = "crash",
            log_content = truncate_log(crash_log),
            log_size = #crash_log,
            boot_reason = "watchdog_reboot",
            device_model = config.DEVICE_MODEL or "air8000",
        }
        publish_event("device_error", payload, { func = function(sent)
            if sent then
                delete_dump(errDump.TYPE_SYS)
                log.info("log", "crash dump acknowledged and deleted")
            end
        end })
    else
        log.info("log", "no crash dump from previous boot")
    end
end

-- ========== 公共接口 ==========

--- 重启前捕获错误日志并通过 MQTT + 设备端通知渠道双通道发送
--- 由 util_net.lua watchdog_task 在 rtos.reboot() 前调用
function logger.capture_error_and_notify()
    local cfg = log_config()
    local timeout = cfg.error_notify_timeout_ms or 5000

    log.info("log", "capturing error before reboot, timeout=" .. timeout .. "ms")

    -- 1. 读取系统崩溃 dump
    local crash_log = nil
    if errDump then
        crash_log = read_dump(errDump.TYPE_SYS)
    end

    -- 2. 读取用户错误日志
    local user_log = nil
    if errDump then
        user_log = read_dump(errDump.TYPE_USR)
    end

    -- 3. 合并日志内容
    local parts = {}
    if crash_log and #crash_log > 0 then
        parts[#parts + 1] = "=== System Crash Dump ===\n" .. crash_log
    end
    if user_log and #user_log > 0 then
        parts[#parts + 1] = "=== Error Log ===\n" .. user_log
    end
    if #parts == 0 then
        parts[#parts + 1] = "No crash dump or error log available."
    end
    local full_log = table.concat(parts, "\n\n")

    -- 4. 构建 device_error payload
    local payload = {
        device_id = (function()
            local ok, status = pcall(require, "util_status")
            if ok and status then return status.device_id() end
            return "unknown"
        end)(),
        ts = now_ts(),
        error_type = "crash",
        log_content = truncate_log(full_log),
        log_size = #full_log,
        boot_reason = "watchdog_reboot",
        device_model = config.DEVICE_MODEL or "air8000",
        uptime = rtos and rtos.tick and rtos.tick() or 0,
    }

    -- 5. 通过 MQTT 上报 device_error
    publish_event("device_error", payload, { func = function(sent)
        if sent then
            delete_dump(errDump.TYPE_SYS)
            delete_dump(errDump.TYPE_USR)
        end
    end })

    -- 6. 设备端通知渠道直推（双保险兜底）
    local ok, notify = pcall(require, "util_notify")
    if ok and notify and notify.send then
        log.info("log", "sending device-side direct notify for device_error")
        local notify_payload = {
            device_id = payload.device_id,
            message = "设备即将重启，错误日志:\n" .. (full_log:sub(1, 2000)),
        }
        notify.send("device_error", notify_payload)
    end

    -- 7. 等待 MQTT 发送完成
    log.info("log", "waiting for mqtt send before reboot, " .. timeout .. "ms")
    sys.wait(timeout)

    log.info("log", "error capture complete, ready for reboot")
end

-- ========== 模块启动 ==========

function logger.start()
    if started then
        return
    end
    started = true

    local cfg = log_config()
    if cfg.enabled == false then
        log.info("log", "disabled by config")
        return
    end

    if not errDump then
        log.warn("log", "errDump not available on this firmware, log module disabled")
        return
    end

    -- 配置 errDump 为手动模式（不自动上报到合宙平台）
    errDump.config(true, 0)

    -- 初始化日志缓冲
    init_buff()

    log.info("log", "critical error reporting started")

    -- 启动后检查历史崩溃 dump（延迟任务，等网络和 MQTT 就绪）
    sys.taskInit(report_crash_on_boot)
end

return logger
