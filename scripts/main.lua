--[[
@module  main
@summary Air8000 短信转发设备端入口
@version 002.000.002
@date    2026.09.14
@usage
本文件只负责项目元信息、配置加载、模块加载、启动调用和最终 sys.run()。
业务代码收敛在 util_* 模块内，demo 胶水入口不在 scripts 中恢复。
]]

PROJECT = "air8000_sms_forwarder"
VERSION = "002.000.002"

require "sys"

-- 设置时区为 Asia/Shanghai (UTC+8)
-- rtc.timezone 参数 = 时区偏移小时数 * 4，东八区 = 8 * 4 = 32
-- 在 NTP 同步前设置，确保 os.date() 和 os.time() 返回东八区时间
pcall(rtc.timezone, 32)

local config = require "config"

PROJECT = config.PROJECT or PROJECT
VERSION = config.VERSION or VERSION
log.info("main", PROJECT, VERSION)

local net = require "util_net"
local sim = require "util_sim"
local sms = require "util_sms"
local commands = require "util_commands"
local mqtt = require "util_mqtt_client"
local status = require "util_status"
local scheduler = require "util_scheduler"
local notify = require "util_notify"
local log_mod = require "util_log"
local led = require "util_led"

-- 启动顺序：SIM -> 网络 -> 短信 -> 命令 -> MQTT -> 状态/定时/通知/日志/LED
sim.start()
net.start()
sms.start()
commands.start()
mqtt.start()
status.start()
scheduler.start()
notify.start()
log_mod.start()
led.start()

sys.run()
