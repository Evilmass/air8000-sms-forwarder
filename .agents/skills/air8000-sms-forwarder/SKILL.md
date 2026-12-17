---
name: air8000-sms-forwarder
description: "构建或修改 Air8000/LuatOS 短信转发设备端 Lua 脚本。用于在 ./scripts 编写设备端 Lua；包括 MQTT/EMQX 设备接入、短信收发和控制、SIM 切换、状态及关键错误上报。执行时必须遵守 ref/demo 与 ref/project/sms_call_forward 的 LuatOS 风格，且不得在 scripts 业务代码中 require LuatOS 核心库同名模块。"
---

# Air8000 短信转发 - 设备端

本 skill 仅覆盖设备端 Lua 脚本 (`scripts/`)。管理端（后端 + 前端）由 `sms-forwarder-manager` 项目独立维护。

## 工作流程

1. 先读取 `references/project-reference.md`，确认参考路径、模块职责、MQTT 主题、命令和验收清单。
2. 再检查当前 `./scripts`，保留用户已有改动。
3. 设备端实现优先复用 `ref/demo` 和 `ref/project`（本地可选参考目录，已 `.gitignore` 忽略；若本地未放置则参照现有 `scripts/util_*` 风格）的成熟代码模式；先搬运或改写 demo 中的任务循环、事件分发、网络等待、MQTT 发送队列和错误处理，再适配本项目主题与模块边界。
4. 只实现用户请求的设备端行为，不重排无关代码，不创建无职责的桥接/胶水层。
5. 修改设备端后运行 `static_check.ps1` 验证。

## 设备端硬约束

- **双卡单持**：Air8000 芯片两个 SIM 槽位物理存在，但同一时刻只有一张 SIM 激活（可收发短信/注册网络），另一张处于断电离线状态。因此必须通过 SIM 轮询 (`sim_poll_task`) 周期性切换来覆盖两张卡的短信；单卡场景停留在有卡槽位并等待热插拔。任何代码不得假设两张 SIM 可同时在线。
- Lua 代码按 `ref/demo/netdrv/netdrv_wifi_multiple.lua`、`ref/demo/sms` 和 `ref/project/sms_call_forward` 的风格编写：文件头使用 `--[[ ... ]]` 块注释说明 `@module`、`@summary`、`@version`、`@date` 和 `@usage`；复杂流程前写中文分段注释；关键状态和错误路径必须有日志。
- 复用 demo 的优先级高于手写新流程：短信参考 `ref/demo/sms`，MQTT 参考 `ref/demo/mqtt/mqtt/*`，网络参考 `ref/project/sms_call_forward/netdrv` 和 `ref/demo/netdrv/netdrv_wifi_multiple.lua`，SIM 切换参考 `ref/demo/mobile/sim_switch_test.lua`。
- 设备端 MQTT 仅支持纯 MQTT/MQTTS：LuatOS `mqtt` 库不支持 MQTT over WebSocket。接入管理端 EMQX 时公网推荐走 8883 MQTTS，内网或隧道场景可走 2883 或 Cloudflare Tunnel TCP 转发，不得实现或依赖 HTTP/WebSocket 类型的 MQTT 传输。
- 入口保持 `main.lua`，仓库配置模板为 `config.example.lua`（部署前复制为本地忽略的 `config.lua`），本地业务模块使用 `util_*` 命名，避免与 LuatOS 核心库同名。
- `scripts` 业务代码不得写 `require "sms"`、`require "mobile"` 等核心库同名引用；短信发送直接使用全局 `sms.send(...)`，短信业务逻辑放在 `util_sms.lua`。
- 不恢复 `sms_app.lua`、`netdrv_device.lua`、`mqtt_main.lua`、`mqtt_sender.lua`、`mqtt_receiver.lua`、`network_watchdog.lua` 等旧 demo 胶水入口；把必要 demo 逻辑吸收到当前职责模块内。
- `main.lua` 负责定义 `PROJECT`/`VERSION`、设置本地时区、加载必要模块、打印 `log.info("main", PROJECT, VERSION)`，并把 `sys.run()` 放在最后。
- 优先使用 LuatOS 事件模型：`sys.taskInit`、`sys.taskInitEx`、`sys.subscribe`、`sys.publish`、`sys.waitUntil`、`sys.waitMsg`。
- 日志使用稳定模块标签，覆盖网络、MQTT、短信、SIM 切换、命令执行、LED、定时任务和状态上报。串口调试日志默认对 token/密钥脱敏（`config.LOG.debug_secrets = false`），本地深度排障时可临时开启；不得新增硬编码真实凭据。

## 设备端架构

`main.lua` 模块启动顺序：

```text
util_sim -> util_net -> util_sms -> util_commands -> util_mqtt_client
-> util_status -> util_scheduler -> util_notify
-> util_log -> util_led
```

SIM 先于网络启动，确保状态订阅和 SIM 事件在 WiFi/4G 连接前就绪。各模块通过 `sys.publish("NET_READY")` 等待网络就绪，通过 `SEND_DATA_REQ` 事件排队 MQTT 发送。

## 模块边界

- `main.lua`：应用入口，只做项目元信息、时区设置、模块加载、启动调用和 `sys.run()`。
- `config.example.lua`（部署前复制为本地忽略的 `config.lua`）：设备 ID、MQTT、WiFi、网络模式、短信、SIM、命令鉴权、通知、上报间隔、定时短信、LED、日志和错误码配置占位。
- `util_kv.lua`：fskv 初始化与读写封装，供 MQTT 队列、通知队列、定时任务、WiFi 凭据迁移和消息序列号使用。
- `util_common.lua`：跨模块共享工具（`safe_call`、`adapter_ip`/`adapter_tag`/`adapter_network_name`、`normalize_sim_id`、`normalize_number`、`now_ts`/`ts_text`/`now_text`）；这是唯一允许存放公共工具的位置，各模块通过 require 复用，不要再各自重复实现。
- `util_sim.lua`：SIM 初始化、自动恢复、热插拔检测（GPIO 中断）、运营商识别、MSISDN 兜底、SIM 事件上报和 `sim.switch_sim(target)`。
- `util_net.lua`：WiFi/4G/多网卡初始化、`IP_READY`/`IP_LOSE` 处理、`NET_READY`/`NET_LOSE` 转发、网络看门狗、可配置公网 IP 获取（`NET.public_ip_url`）和 SNTP 校时；复用参考项目 sntp_app 的成功每小时/失败 10 秒重试循环。
- `util_mqtt_client.lua`：EMQX 连接、订阅、重连、遗嘱、发送队列、低优先级状态消息丢弃、有界双区分片队列快照和 MQTT 下行分发。
- `util_sms.lua`：`SMS_INC` 接收、`sms.send(...)` 发送、`SMS_SENT`/`SMS_SEND_RESULT` 结果处理、双卡轮询 (`sim_poll_task`)、运行时轮询间隔和短信事件上报。
- `util_commands.lua`：MQTT 命令和白名单短信命令的匹配（命令路由表）、格式校验、鉴权、执行和结果上报。
- `util_scheduler.lua`：配置型定时短信和管理端 `scheduled_sms_sync` 运行时任务，定义、版本、下一次执行时间与待确认结果写入 fskv；`reboot_schedule_sync` 独立保存重启计划并在设备本地执行。
- `util_notify.lua`：设备端兜底通知的渠道启用解析、持久化队列、重试与结果上报；正常业务通知仍优先由管理端统一处理。
- `util_notify_channels.lua`：兜底通知渠道实现与 `channels.senders` 注册表（飞书、钉钉、企业微信、Telegram、Bark、Gotify、VoceChat、SMTP 共 8 种）及通知 HTTP/文本工具；发送与测试共用同一张注册表，新增渠道只需在此登记。
- `util_carrier.lua`：中国大陆运营商识别（基站 MCC/MNC 与 IMSI 解析，仅 MCC=460）；缓存与持久化由 `util_sim.lua` 维护。
- `util_status.lua`：设备 ID、状态快照、基站信息缓存、MQTT 主题封装、心跳、在线 retained 状态、开机、固件版本和设备信息上报。
- `util_log.lua`：`errDump` 崩溃日志读取、`device_error` 上报和重启前错误通知。
- `util_led.lua`：GPIO146 单灯综合指示，支持 WiFi/SIM 状态、SIM 切换长亮和静默时段。
- `lib_smtp.lua`：SMTP 通知通道依赖。

## MQTT 约定

设备与管理端的 MQTT 契约（管理端项目 `sms-forwarder-manager` 负责实现后端订阅和命令下发）。

- 设备上报：`air8000/{device_id}/up/{event}`
- 设备命令：`air8000/{device_id}/down/command`
- 遗嘱/在线状态：`air8000/{device_id}/status`

`air8000` 来自 `config.DEVICE_MODEL`。上报事件包含 `event`、`device_id`、`ts` 和事件主体。短信事件包含 `message_id`、`direction`、`sender`、`receiver`、`content`、`sim_id`、`status`。命令结果包含 `command_id`、`command`、`success`、`error` 和必要结果字段。

常见上报事件：`sms_received`、`sms_sent`、`command_result`、`status`、`boot`、`firmware_version`、`device_info`、`scheduled_sms_result`、`sim_ready`、`sim_removed`、`sim_changed`、`sim_number_updated`、`sim_event_failed`、`sim_init_failed`、`device_error`。

## 命令约定

MQTT 命令由 `util_commands.lua` 处理，当前支持：

`send_sms`、`switch_sim`、`device_info`、`report_status`、`set_poll_interval`、`test_notify`、`scheduled_sms_sync`、`prioritize_sim`、`reboot`、`reboot_schedule_sync`；另有鉴权业务确认 `sms_receipt`，不进入普通命令历史。

白名单短信命令以 `#` 开头，发送方必须在 `SMS_CONTROL_WHITELIST_NUMBERS` 中，当前支持：

`#status`、`#switch_sim 0`、`#send_sms 号码 内容`。

## 验收要求

- 不改变既有设备端模块接口和 MQTT 主题约定，除非用户明确要求。
- 不新增 skill 内 `templates/` 或 `scripts/`，除非出现可复用且必要的确定性资源。
- 搜索确认有效 Lua 代码中没有 `require "sms"` 或 `require "mobile"`。
- 修改设备端后运行 `static_check.ps1`，确保核心模块、LuatOS 风格文件头、MQTT 主题片段、短信流程、网络模式、通知通道和 LuatOS 核心库引用约束通过，并确认来电/余额/流量/RNDIS 功能无残留。


## 可靠性约定

- MQTT 与白名单短信分别鉴权，共用命令路由；command_id 有界历史在副作用前持久化，processing/unknown 不重发。
- SIM 轮询、切换和发信共用互斥，就绪绑定槽位与代次；收信立即保存内容与当时槽位。发信超时标记 unknown，隔离本次启动的后续发送，重启解除。
- retain 贯穿在线/遗嘱队列；确认匹配客户端和消息 ID；dump 确认后删除，序号预留 64 个再消费。KV 使用 3000 字节分片、双区索引最后提交，容量沿用 config.lua，失败/溢出通过 diagnostics 及日志报告。
- 定时任务按来源和 UUID 隔离，持久化定义、版本、进度和独立待确认结果；结果 64 项满时暂停新执行，删除任务不删除结果。
- 定时重启使用独立 `reboot_schedule` KV 和北京时间，星期一为 1；先保存下次时间再重启，持 SIM 互斥，忙碌最多延后 5 分钟。未校时/存储异常不执行，启动跳过逾期，同版本不重置进度；能力和计划通过状态上报。
- 收件独立持久化完整短信，稳定 ID 重放至管理端事务后 `sms_receipt`，不能用 PUBACK 删除；auto 通知等待管理端结果，终态持久化和恢复对账。默认 direct 保持原通知配置语义。
- 保号任务要求 expected_iccid，互斥内发信核卡；失败仅确定未提交才补偿，unknown 暂停。prioritize_sim 限 30–600 秒，取消/到期恢复轮询并补足另一张卡的实际停留时间，重启不保留优先状态。
- 修改核心行为同时在已安装 `tests/requirements.txt` 的 Python 3 环境中运行 `python -B tests/run_lua_tests.py` 和 `static_check.ps1`。恢复步骤、双端通知重复及真机验收边界见仓库 `docs/reliability.md`。
