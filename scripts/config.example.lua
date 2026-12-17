--[[
@module  config
@summary Air8000 短信转发设备端配置模板
@version 002.000.002
@date    2026.09.14
@usage
本文件是仓库跟踪的配置模板（不含任何真实凭据）。部署前请复制本文件为
scripts/config.lua，并填入你的真实 WiFi、MQTT、手机号和通知渠道配置；
scripts/config.lua 已加入 .gitignore，严禁提交到版本库。

配置读取方式：
1. main.lua 先 require "config"（即本地复制后的 scripts/config.lua），再启动 util_* 模块。
2. util_* 模块只从 config 表读取配置，不再读取 config_dev.lua 或其它环境文件。
3. 多数配置只在启动时读取；需要运行时修改的配置应通过 MQTT 命令或管理端同步。

注意：
- 时间间隔默认单位为毫秒，字段名以 _sec 结尾时单位为秒。
- Air8000 为双卡单持，同一时刻只有当前激活 SIM 可用。
- 请勿在 config.example.lua 中填入真实密码、token、手机号或私有域名。
]]

local config = {}

-- ========== 项目信息 ==========
-- PROJECT / VERSION 会被 main.lua 同步到全局变量，用于日志、设备状态上报和固件版本识别。
-- 管理端会从 status / firmware_version 事件里展示这些字段。
config.PROJECT = "air8000_sms_forwarder"
config.VERSION = "002.000.002"
config.PROFILE = "standalone"

-- 设备型号标识，用于 MQTT 主题前缀和 client_id 前缀
-- 不同型号（如 air8000 / esp32c3 / air780e）接入同一 EMQX 集群时以此区分
-- 主题格式：{DEVICE_MODEL}/{device_id}/up/{event}
-- 管理端依赖该前缀自动识别设备型号，请保持小写且稳定。
config.DEVICE_MODEL = "air8000"

-- 设备 ID：
-- - nil / 空字符串：运行时优先使用 mobile.imei()。
-- - 固定字符串：强制使用该 ID，适合 IMEI 读取失败或需要自定义 ID 的场景。
-- - MQTT client_id 不再等同于 DEVICE_ID，避免重连/多设备冲突。
config.DEVICE_ID = nil

-- ========== MQTT / EMQX 连接 ==========
-- util_mqtt_client.lua 使用本块配置连接 Broker、订阅下行命令并发布上行事件。
-- 管理端项目中的 MQTT 配置需要与这里保持一致：host/port/username/password/command_token。
-- 若 MQTT.enabled=false，设备端仍可通过短信接收/兜底通知等本地能力运行，但管理端不会收到 MQTT 上报。
config.MQTT = {
    -- 是否启用 MQTT 主链路。standalone 模板默认关闭，避免未配置 Broker 时堆积上报队列。
    enabled = false,
    -- Broker 地址，可以是公网 IP、域名，或局域网 EMQX 地址。
    host = "mqtt.example.com",
    -- MQTT TCP 端口；明文直连通常为 2883，启用 MQTTS/TLS 时通常为 8883。
    port = 2883,
    -- 是否启用 MQTTS (TLS) 加密连接。公网直连强烈建议开启 TLS，或通过内网/VPN/加密隧道接入，
    -- 切勿在公网明文传输 MQTT 密码、command_token 和短信内容。
    tls = false,
    -- 可选：单向证书校验用的 CA 证书路径（如 "/luadb/ca.crt"）或 PEM 字符串；
    -- 证书校验依赖 SNTP 同步正确时间，留空且 tls=true 时仅加密不校验证书。
    server_cert = nil,
    -- 可选：双向 TLS 认证用的客户端证书与私钥路径（如 "/luadb/client.crt"、"/luadb/client.key"）或 PEM 字符串。
    client_cert = nil,
    client_key = nil,
    -- EMQX 认证用户名；生产环境应关闭匿名连接。
    username = "your-mqtt-username",
    -- EMQX 认证密码；请在本地 scripts/config.lua 中替换为强密码。
    password = "your-mqtt-password",
    -- 可选：显式 MQTT 客户端 ID。设置后按字面使用，不再拼接 device_id。
    -- 多设备不能共用同一个 client_id，否则会互相踢下线。
    client_id = nil,                               -- 可选：显式 MQTT 客户端 ID。设置后按字面使用，不再拼接 device_id
    -- client_id 为空时的回退前缀，实际值通常为 "{prefix}{device_id}"。
    client_id_prefix = config.DEVICE_MODEL .. "-", -- client_id 为空时的回退前缀
    -- true：断线后不保留服务端会话；适合设备端重连简单恢复。
    clean_session = true,
    -- MQTT 心跳秒数；过小会增加流量，过大可能导致离线检测变慢。
    keepalive = 120,
    -- 上行 QoS；1 表示至少一次投递，管理端通过 message_id/command_id 做幂等。
    qos = 1,
    -- 断网或 Broker 离线时的发送队列上限，超过后按 util_mqtt_client.lua 策略丢弃。
    max_queue = 64,
    -- 断电恢复快照最多保存的业务消息数。状态/在线类消息不持久化。
    persist_max_items = 16,
    -- 单条持久化 payload 最大字节数；超过则跳过持久化，避免恢复半截 JSON。
    persist_max_payload_bytes = 2048,
    -- MQTT 断线后的重连等待时间。
    reconnect_delay_ms = 5000,
    -- 下行命令鉴权 token；管理端 COMMAND_TOKEN 应与此值一致。
    -- COMMAND_AUTH.token 为空时会回退使用本字段；留空时默认 fail-closed 拒绝所有下行命令，
    -- 请在本地 scripts/config.lua 中替换为高熵随机字符串。
    command_token = ""
}

-- ========== WiFi 配置 ==========
-- STA 模式：已知 WiFi 列表，设备启动时按顺序尝试连接。
-- 只支持 2.4GHz WiFi；建议把最稳定的网络放在前面。
-- ping_ip 用于连通性检测，优先使用稳定公网 DNS 或网关地址。
config.WIFI_LIST = {
    { ssid = "your-2.4g-wifi", password = "your-wifi-password", ping_ip = "223.5.5.5" }
}

-- ========== 网络模式 ==========
-- util_net.lua 负责根据本块初始化 WiFi / 4G / 多网卡，并发布 NET_READY / NET_LOSE。
config.NET = {
    -- WIFI_ONLY：仅 WiFi；MOBILE_ONLY：仅 4G；WIFI_AND_4G：WiFi + 4G 双网
    -- WIFI_ONLY 只允许 WiFi STA 作为业务数据出口；蜂窝网即使注册并产生 IP_READY，
    -- 也不会触发 NET_READY、MQTT、HTTP 或公网 IP。SIM 短信/通话仍可工作。
    network_mode = "WIFI_ONLY",
    -- 多网卡模式下优先选择 WiFi，降低蜂窝流量消耗。
    prefer_wifi = true,
    -- DNS 服务器列表；在部分网络环境中可提高域名解析稳定性。
    dns = { "223.5.5.5", "114.114.114.114" },
    -- 网络看门狗 ping 目标，用于判断链路是否仍可用。
    ping_ip = "223.5.5.5",
    -- 可选：联网后查询出口公网 IP 的纯文本接口地址；设为空字符串 "" 或 false 可禁用外联查询。
    public_ip_url = "https://ip.gs",
    -- 网络看门狗超时时间；超过该时间未恢复时触发恢复流程。
    watchdog_timeout_ms = 300000,
    -- 首次超时后先触发 MQTT/网络恢复，并等待一段时间观察是否重新收到喂狗事件。
    watchdog_recover_wait_ms = 60000,
    -- 连续失败达到该次数后才整机重启；设为 0 可禁用 watchdog 自动重启。
    watchdog_reboot_after_failures = 3
}

-- ========== 短信能力 ==========
-- util_sms.lua 通过 SMS_READY / SMS_SENT 等事件判断短信模块状态。
config.SMS = {
    -- 等待短信模块就绪的最长时间。SIM 切换或开机初期可能需要等待。
    ready_timeout_ms = 30000,
    -- 调用 sms.send 后等待发送结果事件的最长时间。
    send_timeout_ms = 15000,
    -- 入站短信先持久化，收到管理端业务确认后释放；容量满时不覆盖未确认短信。
    inbox_max_items = 64,
    inbox_max_bytes = 128000,
    receipt_retry_ms = 30000
}

-- ========== 短信控制白名单 ==========
-- 白名单号码可通过短信发送 "#status"、"#switch_sim 0"、"#send_sms 号码 内容" 控制命令。
-- 为空表示短信控制入口存在，但没有任何外部号码可通过白名单校验。
-- 建议号码格式与实际来信 sender 完全一致，避免国际区号、前导 0 差异导致校验失败。
config.SMS_CONTROL_WHITELIST_NUMBERS = {
    -- "+8613800000000"
}

-- ========== 下行命令鉴权 ==========
-- util_commands.lua 会校验 MQTT 下行 command.auth.token 与可选防重放时间戳 command.ts。
-- 采用 fail-closed 策略：仅在显式配置 enabled=false 且两处 token 均为空时才跳过鉴权。
config.COMMAND_AUTH = {
    -- true：强制校验 token；默认开启。
    enabled = true,
    -- 专用命令 token。为空时回退 config.MQTT.command_token。
    token = "",
    -- 下行命令时间戳允许偏差（秒），默认 300 秒；设为 0 可关闭时间窗防重放校验。
    -- 仅在设备完成 SNTP 校时后生效。
    max_clock_skew_sec = 300,
    -- true：设备已校时后强制要求每条 MQTT 命令携带 ts；false：仅在携带 ts 时校验时效（兼容旧管理端）。
    require_timestamp = false
}

-- ========== 周期任务间隔 ==========
-- util_status / util_scheduler 读取本块。
-- 注意：Air8000 长时间等待应使用分段等待；util_scheduler.lua 已处理 180 天这类超长周期。
config.INTERVALS = {
    -- 心跳/在线状态上报间隔。管理端用 last_seen 判断设备是否在线。
    status_report_ms = 10000,
    -- 设备综合信息上报间隔，包含 IMEI/ICCID/IMSI/SIM/信号/网络等。
    device_info_report_ms = 600000,
    -- 设备端配置型定时短信启动后的首次等待时间。
    -- 管理端同步的设备端任务会携带自己的 initial_delay_ms。
    scheduled_sms_initial_delay_ms = 30000,
    -- 默认定时短信周期：180 天。
    -- 180 * 24 * 60 * 60 * 1000 = 15552000000。
    scheduled_sms_default_interval_ms = 15552000000,
    -- MQTT reboot 命令先回执 command_result，再等待该延时后调用 rtos.reboot()；
    -- 留出时间让 MQTT 发送队列把命令回执发出去。
    reboot_delay_ms = 3000
}

-- ========== 设备端配置型定时短信 ==========
-- util_scheduler.lua 读取本块，默认关闭。
-- 管理端也支持通过 MQTT 下发 scheduled_sms_sync，运行时替换设备端任务表。
-- 建议生产中优先由管理端维护任务；只有需要设备离线也能执行时才使用设备端任务。
-- 重启恢复流程：读取 tasks -> 用稳定 name 查 fskv.next_run_ts -> 等 RTC/NTP 有效
-- -> 比较当前时间 -> 到期发送 -> 写入新的 next_run_ts = 当前时间 + interval_ms。
-- 注意：不要随意修改任务 name，否则会被当成新任务；刷机/清空 flash 后 fskv 丢失，
-- 会退回 initial_delay_ms 重新计算；长期无网络且 RTC 不准时，需等同步时间后才可靠。
config.SCHEDULED_SMS = {
    enabled = false,
    -- 静态任务列表。管理端同步任务不会写回 config.lua，只在运行时生效。
    tasks = {
        -- {
        --     enabled = true,
        --     name = "sim0-keepalive",
        --     sim_id = 0,
        --     expected_iccid = "填写目标卡 ICCID", -- 发信前核卡；缺少身份会暂停
        --     grace_days = 3,
        --     max_retries = 3, -- 仅确定未提交发送时补偿
        --     retry_interval_minutes = 60,
        --     receiver = "10001",
        --     content = "102",
        --     initial_delay_ms = 60000, -- 开机/任务启动 1 分钟后首次发送
        --     interval_ms = 15552000000 -- 之后每 180 天发送一次
        -- },
        -- {
        --     enabled = true,
        --     name = "sim1-keepalive",
        --     sim_id = 1,
        --     expected_iccid = "填写目标卡 ICCID",
        --     receiver = "10001",
        --     content = "102",
        --     initial_delay_ms = 120000, -- 2 分钟后首次发送
        --     interval_ms = 15552000000
        -- }
    }
}

-- ========== 设备端兜底通知 ==========
-- util_notify.lua 使用本块。
-- 正常部署时建议由管理端统一通知，设备端通知只作为 MQTT 不可用时的兜底。
-- 每个渠道独立 enabled；NOTIFY.enabled=false 时全局关闭。
config.NOTIFY = {
    -- direct 保留现有直推行为；auto 等管理端通知完成确认，超时后才设备兜底。
    mode = "direct",
    fallback_timeout_seconds = 120,
    -- 全局通知开关；单渠道 enabled=true 仍受此开关控制。
    enabled = false,
    -- HTTP/SMTP 等通知请求超时时间。
    timeout_ms = 10000,
    -- 设备端兜底通知持久化队列上限，超过后丢弃最旧任务。
    max_queue = 64,
    -- 通知渠道失败后的重试间隔。
    retry_interval_ms = 300000,
    -- 单个通知任务最大重试次数，超过后丢弃并记录日志。
    max_retry = 3,
    -- 多渠道通知配置；enabled = true 启用该渠道，false 禁用。
    -- 请在本地 scripts/config.lua 中填写你的真实配置。
    channels = {
        -- SMTP, SSL:465 / TLS:587。
        { type = "smtp",     enabled = false, config = { host = "smtp.example.com", port = 465, username = "sender@example.com", password = "your-smtp-password", mail_from = "sender@example.com", mail_to = "receiver@example.com", subject = "", tls_enable = true } },
        -- VoceChat bot。
        { type = "vocechat", enabled = false, config = { server_url = "https://vocechat.example.com", api_key = "your-vocechat-api-key", target_type = "group", target_id = "1" } },
        -- Webhook 类机器人（飞书 / 钉钉 / 企业微信）。
        { type = "feishu",   enabled = false, config = { url = "https://open.feishu.cn/open-apis/bot/v2/hook/your-feishu-hook-id" } },
        { type = "dingding", enabled = false, config = { url = "https://oapi.dingtalk.com/robot/send?access_token=your-dingding-token" } },
        { type = "wecom",    enabled = false, config = { url = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=your-wecom-key" } },
        -- Bot / Push 类渠道。
        { type = "telegram", enabled = false, config = { bot_token = "your-telegram-bot-token", chat_id = "your-chat-id" } },
        { type = "gotify",   enabled = false, config = { url = "https://gotify.example.com/message?token=your-gotify-token", priority = 5 } },
        { type = "bark",     enabled = false, config = { endpoint = "https://api.day.app", key = "" } },
    }
}

-- ========== SIM 配置 ==========
-- util_sim.lua 读取本块。
-- Air8000 双卡单持：两个槽位物理存在，但同一时刻只有一个槽位上电并注册网络。
-- 任何发送短信、读取 ICCID/IMSI/MSISDN、查询运营商的操作都针对当前激活 SIM。
config.SIM = {
    -- 双卡单持：同一时刻仅一张 SIM 激活，auto_recover 处理 SIM 脱离后自动恢复
    -- 开启后 LuatOS mobile.setAuto 会尝试自动恢复网络注册。
    auto_recover = true,
    -- 默认槽位策略占位。当前轮询逻辑显式切换 0/1，不使用 AUTO 作为命令目标。
    default = "AUTO",
    -- SIM 切换后等待 IP_READY 的最大超时（毫秒），超时后尝试 SMS_READY 兜底
    -- WiFi-only 模式下 IP_READY 可能与 SIM 无关，因此 util_sim.lua 实际更依赖 SMS_READY。
    switch_timeout_ms = 60000,
    -- 手动指定手机号码（当 SIM 卡不存储 MSISDN 时作为兜底）
    -- 官方库获取号码的唯一接口是 mobile.number()，只能读出运营商已写入
    -- SIM 卡（EF_MSISDN 文件）的号码，LuatOS 官方文档注明"可能为空"。
    -- giffgaff / hahasim 等国际卡普遍不写 MSISDN，固件层没有任何其它
    -- 官方 API 能获取号码，只能通过本表手动配置。
    -- 按 SIM 槽位配置：phone_numbers = { [0] = "+44xxxxxxxxxx", [1] = "+852xxxxxxxx" }
    -- 仅作为上报 receiver/msisdn 展示兜底，不会改变 SIM 卡真实号码。
    phone_numbers = {
        -- [0] = "+8613800000000",
        -- [1] = "+8613900000000",
    }
}

config.SIM_POLL = {
    -- 是否启用双卡轮询。关闭后设备会停留在当前 SIM，另一张卡无法被主动覆盖。
    enabled = true,
    -- 双卡单持轮询间隔：一张 SIM 停留此时间后切换到另一张（默认 1 小时）
    -- 另一张 SIM 在此期间处于离线状态，无法接收短信
    -- 如果需要更快接收两张卡短信，可减小该值；太小会增加注册/切换开销。
    -- 运行中可通过 set_poll_interval MQTT 命令临时调整，不会写回 config.lua。
    poll_interval_ms = 3600000
}

-- LED 状态指示配置（仅使用板载 GPIO146 蓝色网络指示灯，不支持多色）
-- 通过不同闪烁次数在单个 LED 上同时反映 WiFi 和 SIM 状态。
-- LED 仅使用本地静态配置，不提供远程修改命令。
--
-- 闪烁含义（默认）：
--   no_sim=1      WiFi 已连接，当前无 SIM 在位 → 闪 1 次
--   sim0=2        WiFi 已连接，SIM0 槽激活 → 闪 2 次
--   sim1=3        WiFi 已连接，SIM1 槽激活 → 闪 3 次
--   unknown_sim=1  未知 SIM 槽兜底 → 闪 1 次
--   长亮           SIM 切换中（等待切换完成后恢复闪烁）
--   不闪           WiFi 未连接
--   熄灭           静默时段（LED 强制关闭）
--
-- patterns 中各项的 count 设为 0 时该状态下不亮灯。
-- pin 由硬件固定。
config.LED = {
    -- 总开关；关闭后不初始化 GPIO146 指示灯。
    enabled = true,
    -- GPIO 引脚（板载网络指示灯）
    pin = 146,
    -- 闪烁周期（毫秒），每 10 秒一组闪烁
    interval_ms = 10000,
    -- 单次点亮时长（毫秒）
    pulse_ms = 150,
    -- 多次闪烁之间的间隔（毫秒）
    gap_ms = 300,
    -- 静默时段（Asia/Shanghai 本地时间）：LED 在此期间保持关闭
    -- quiet_start_hour 到 quiet_end_hour 区间内不亮灯，左闭右开
    quiet_start_hour = 0,
    quiet_end_hour = 8,
    -- 各状态下闪烁次数
    -- count 为 0-10 整数，0=该状态下不亮灯
    patterns = {
        no_sim = 1,     -- WiFi OK, 无 SIM 在位
        sim0 = 2,       -- WiFi OK, SIM0 槽激活
        sim1 = 3,       -- WiFi OK, SIM1 槽激活
        unknown_sim = 1 -- 未知 SIM 槽兜底
    }
}

-- ========== 设备端日志 ==========
-- util_log.lua 读取本块，基于 errDump 模块实现崩溃 dump 和重启前关键错误上报。
-- errDump 日志容量上限 4KB，超过后新日志覆盖旧日志。
config.LOG = {
    -- 是否启用设备端关键错误模块（崩溃 dump 上报 + 重启前错误通知）
    enabled = true,
    -- 单次上报最大日志字节数（对应 errDump 4KB 上限）
    max_log_size = 4096,
    -- 重启前等待 MQTT 发送完成的最大时间（毫秒）
    error_notify_timeout_ms = 5000,
    -- 是否在本地 Luatools 串口调试日志中输出完整密钥/token/下行原始命令负载。
    -- 默认 false（自动脱敏），避免分享排障日志时意外泄露凭据；本地深度排障时可临时设为 true。
    debug_secrets = false
}

-- ========== 标准错误码 ==========
-- 设备端统一错误码，各 util_* 模块引用 config.ERRORS 替换字符串 error
config.ERRORS = {
    -- 通用错误 (1xxx)
    -- UNKNOWN：未分类异常兜底。
    UNKNOWN = { code = 1000, msg = "未知错误" },
    -- INVALID_PARAM：参数类型、范围或格式不符合要求。
    INVALID_PARAM = { code = 1001, msg = "无效参数" },
    -- TIMEOUT：等待事件或外部响应超过配置时间。
    TIMEOUT = { code = 1002, msg = "操作超时" },
    -- NOT_CONFIGURED：功能需要配置但缺少必要字段。
    NOT_CONFIGURED = { code = 1003, msg = "未配置" },
    -- NOT_ENABLED：功能被显式关闭。
    NOT_ENABLED = { code = 1004, msg = "功能未启用" },
    -- BUSY：串行资源占用中，例如短信发送槽位未释放。
    BUSY = { code = 1005, msg = "设备忙" },
    -- UNSUPPORTED：当前硬件、固件或模式不支持。
    UNSUPPORTED = { code = 1006, msg = "不支持的操作" },

    -- SIM 错误 (2xxx)
    -- 当前槽位未检测到 SIM 或 SIM 已拔出。
    SIM_ABSENT = { code = 2001, msg = "SIM 不在位" },
    -- mobile.simid 切换失败或切换后未达到期望状态。
    SIM_SWITCH_FAILED = { code = 2002, msg = "SIM 切换失败" },
    -- SIM_IND RDY / SMS_READY 未就绪。
    SIM_NOT_READY = { code = 2003, msg = "SIM 未就绪" },
    -- SIM 槽位只能是 0 或 1。
    SIM_INVALID_SLOT = { code = 2004, msg = "无效的 SIM 槽位" },
    -- mobile.number() 和 config.SIM.phone_numbers 都无法提供号码。
    SIM_MSISDN_UNKNOWN = { code = 2005, msg = "无法获取手机号码" },

    -- 短信错误 (3xxx)
    -- sms.send 返回失败或底层短信模块拒绝发送。
    SMS_SEND_FAILED = { code = 3001, msg = "短信发送失败" },
    -- 调用 sms.send 后未收到 SMS_SENT / SMS_SEND_RESULT。
    SMS_SEND_TIMEOUT = { code = 3002, msg = "短信发送超时" },
    -- 发送前等待 SMS_READY 超时。
    SMS_READY_TIMEOUT = { code = 3003, msg = "等待 SMS_READY 超时" },
    -- 接收号码为空。
    SMS_EMPTY_RECEIVER = { code = 3004, msg = "收件人为空" },
    -- 短信正文为空。
    SMS_EMPTY_CONTENT = { code = 3005, msg = "短信内容为空" },

    -- 网络错误 (4xxx)
    -- 当前没有可用网络承载。
    NET_NOT_READY = { code = 4001, msg = "网络未就绪" },
    -- WiFi 模式下没有有效 WiFi 配置。
    NET_WIFI_NOT_CONFIGURED = { code = 4002, msg = "WiFi 未配置" },
    -- 未找到可用网卡或 socket adapter。
    NET_NO_ADAPTER = { code = 4003, msg = "无可用网络适配器" },
    -- DNS 解析失败。
    NET_DNS_FAILED = { code = 4004, msg = "DNS 解析失败" },

    -- MQTT 错误 (5xxx)
    -- MQTT 配置缺失或未启用。
    MQTT_NOT_CONFIGURED = { code = 5001, msg = "MQTT 未配置" },
    -- MQTT TCP/协议连接失败。
    MQTT_CONNECT_FAILED = { code = 5002, msg = "MQTT 连接失败" },
    -- Broker 拒绝用户名、密码或 token。
    MQTT_AUTH_FAILED = { code = 5003, msg = "MQTT 认证失败" },
    -- 订阅下行命令主题失败。
    MQTT_SUBSCRIBE_FAILED = { code = 5004, msg = "MQTT 订阅失败" },
    -- 发布上行事件失败。
    MQTT_PUBLISH_FAILED = { code = 5005, msg = "MQTT 发布失败" },
    -- MQTT 上行队列达到 max_queue。
    MQTT_QUEUE_FULL = { code = 5006, msg = "MQTT 发送队列已满" },

    -- 命令错误 (6xxx)
    -- MQTT 下行 auth.token 不匹配。
    CMD_AUTH_FAILED = { code = 6001, msg = "命令认证失败" },
    -- 短信控制命令发送方不在白名单。
    CMD_NOT_WHITELISTED = { code = 6002, msg = "发送方不在白名单" },
    -- 命令路由表没有对应 command。
    CMD_UNSUPPORTED = { code = 6003, msg = "不支持的命令" },
    -- 命令 JSON 或短信命令格式不合法。
    CMD_INVALID_FORMAT = { code = 6004, msg = "命令格式无效" },
    -- 下行命令指定 device_id 与本机不匹配。
    CMD_DEVICE_MISMATCH = { code = 6005, msg = "设备 ID 不匹配" },

    -- 通知错误 (7xxx)
    -- 没有任何启用的通知渠道。
    NOTIFY_NO_CHANNEL = { code = 7001, msg = "没有启用的通知渠道" },
    -- 某个通知渠道发送失败。
    NOTIFY_CHANNEL_FAILED = { code = 7002, msg = "通知渠道发送失败" },
    -- 指定通知渠道不存在。
    NOTIFY_CHANNEL_NOT_FOUND = { code = 7003, msg = "通知渠道未找到" },
}

--- 获取错误码对象
--- @param key string 错误码键名（如 "SMS_SEND_FAILED"）
--- @return table {code=number, msg=string}
--- 用法：local err = config.error_obj("SMS_SEND_FAILED")
--- 返回新 table，调用方可安全附加上下文字段而不污染 config.ERRORS。
function config.error_obj(key)
    local err = config.ERRORS[key] or config.ERRORS.UNKNOWN
    return { code = err.code, msg = err.msg }
end

return config
