# Air8000 设备端 Agent 指令

本仓库 skill 主入口：`.agents/skills/air8000-sms-forwarder/SKILL.md`。处理设备端 Lua (`scripts/`) 时先读该 skill，再读取 `.agents/skills/air8000-sms-forwarder/references/project-reference.md`。

## 硬约束

- **双卡单持**：Air8000 同一时刻仅一张 SIM 激活，另一张离线。必须通过 `util_sms.lua` 的 `sim_poll_task` 轮询两张卡；单卡场景停留在有卡槽位并等待热插拔。任何代码不得假设双卡同时在线。
- `scripts/config.example.lua` 是仓库跟踪的配置模板（纯占位符）；本地部署复制为 `scripts/config.lua`（已加入 `.gitignore`，运行时唯一设备端配置源），不恢复 `config_dev.lua`。严禁将 `scripts/config.lua` 或任何真实凭据提交到仓库。
- 不得擅自修改部署配置值，包括 WiFi、MQTT 账号密码、手机号、Webhook token、通知渠道密钥等，除非用户明确要求。
- 设备端代码优先复用 `ref/demo` 和 `ref/project`（本地可选参考目录，已被 `.gitignore` 忽略）的成熟模式：任务循环、事件分发、网络等待、MQTT 发送队列、错误处理和短信示例。
- `scripts` 业务代码禁止 `require "sms"` 或 `require "mobile"`。短信使用全局 `sms.send(...)`，短信逻辑在 `util_sms.lua`。
- 不编写桥接/胶水代码，不恢复 demo 胶水入口文件，如 `sms_app.lua`、`netdrv_device.lua`、`mqtt_main.lua`、`mqtt_sender.lua`、`mqtt_receiver.lua`、`network_watchdog.lua`。
- 日志和通知中禁止 emoji。时间戳文本格式：`yyyy-mm-dd HH:MM:SS`。
- 串口调试日志默认通过 `config.LOG.debug_secrets = false` 对密钥/token 脱敏；本地深度排障时允许用户在本地 `scripts/config.lua` 临时设为 `true`，不得新增硬编码真实凭据。
- 代码风格参照 `ref/demo/netdrv/netdrv_wifi_multiple.lua`：文件头 `@module/@summary/@version/@date/@usage` 块注释，中文分段注释，`log.info`/`log.warn`/`log.error`。

## 当前设备端模块

- `main.lua`：入口、Asia/Shanghai 时区设置和启动顺序。
- `config.example.lua` / `config.lua`：配置模板与本地唯一运行时配置源（`scripts/config.lua` 已加入 `.gitignore`）。
- `util_kv.lua`：fskv 初始化与读写封装。
- `util_common.lua`：跨模块共享工具（`safe_call`、网卡识别、SIM 槽位归一化与时间格式化），各 `util_*` 模块复用同一实现。
- `util_net.lua`：WiFi/4G 多网卡、`NET_READY`/`NET_LOSE`、网络看门狗、可配置公网 IP（`NET.public_ip_url`）、SNTP 校时。
- `util_sim.lua`：SIM 初始化、切换、热插拔、运营商识别、MSISDN 兜底。
- `util_sms.lua`：短信收发、发送结果、双卡轮询、运行时轮询间隔。
- `util_mqtt_client.lua`：MQTT 连接、订阅、遗嘱、重连、发送队列和持久化快照。
- `util_commands.lua`：MQTT 和白名单短信命令路由。
- `util_status.lua`：设备 ID、主题、状态、开机、固件版本和设备信息上报。
- `util_scheduler.lua`：配置型和管理端同步的定时短信任务，以及独立持久化的定时重启计划。
- `util_notify.lua`：设备端兜底通知的渠道启用解析、持久化队列、重试与结果上报。
- `util_notify_channels.lua`：兜底通知渠道实现与注册表（飞书/钉钉/企业微信/Telegram/Bark/Gotify/VoceChat/SMTP）及通知 HTTP 工具。
- `util_carrier.lua`：中国大陆运营商识别（基站 MCC/MNC 与 IMSI 解析）。
- `util_log.lua`：`errDump` 崩溃读取和重启前关键错误上报。
- `util_led.lua`：GPIO146 单灯状态指示。
- `lib_smtp.lua`：SMTP 通知通道依赖。

## 启动顺序

`main.lua` 固定按以下顺序启动模块：

```text
util_sim -> util_net -> util_sms -> util_commands -> util_mqtt_client
-> util_status -> util_scheduler -> util_notify
-> util_log -> util_led
```

SIM 必须先于网络启动，命令模块必须先于 MQTT 下行分发可用，`sys.run()` 必须是 `main.lua` 最后一个有效语句。

## MQTT 约定

- 设备上报：`air8000/{device_id}/up/{event}`
- 设备命令：`air8000/{device_id}/down/command`
- 在线/遗嘱：`air8000/{device_id}/status`

`air8000` 来自 `config.DEVICE_MODEL`，如需支持其他型号，应通过配置前缀扩展，不要在业务模块硬编码分散主题。

- 传输限制：LuatOS `mqtt` 库不支持 MQTT over WebSocket，仅纯 MQTT/MQTTS；`util_mqtt_client.lua` 支持 `MQTT.tls` 与可选单向/双向证书校验，公网直连建议开启 MQTTS 或走加密隧道（CF Tunnel TCP 转发不代 TLS 终结）。

## 命令约定

MQTT 命令由 `util_commands.lua` 处理，当前支持：

`send_sms`、`switch_sim`、`device_info`、`report_status`、`set_poll_interval`、`test_notify`、`scheduled_sms_sync`、`prioritize_sim`、`reboot`、`reboot_schedule_sync`；另有鉴权业务确认 `sms_receipt`，不进入普通命令历史。

白名单短信命令以 `#` 开头，当前支持 `#status`、`#switch_sim 0`、`#send_sms 号码 内容`。

## 工作边界

- 本仓库仅包含设备端 Lua (`scripts/`)。管理后端和前端 (`sms-forwarder-manager`) 为独立项目。
- 修改设备端后运行 `powershell -NoProfile -ExecutionPolicy Bypass -File .\static_check.ps1`。
- 单元测试使用 Python 3 虚拟环境（如 `venv` 或 Conda）安装 `tests/requirements.txt`（`python -m pip install -r tests/requirements.txt`，或使用 `--target .test-deps`）。Windows 环境注意避开应用商店占位 `python`。
- 核心可靠性修改同时运行 `python -B tests/run_lua_tests.py`（依赖见 `tests/requirements.txt`）。恢复语义及真机验收边界见 `docs/reliability.md`。
- MQTT 与短信入口独立鉴权（fail-closed，并支持校时后 `ts` 时间窗防重放）；命令执行意图必须先持久化。SIM 操作共用互斥，发送超时标记 unknown 并隔离后续发送至重启，不自动重发。
- 定时任务按来源和 UUID 标识，版本回执与执行结果分别确认；未确认结果不能因删除任务或 RAM 入队而丢弃。
- 定时重启以北京时间按星期执行，独立 KV 保存版本、下次时间和最近触发；先持久化消费本次再重启，与 SIM 操作共用互斥。未校时/存储异常不执行，启动跳过逾期，忙碌延后最多 5 分钟；同版本同步不重置进度。
- 收件先保存完整内容和槽位身份，稳定 ID 补传至 `sms_receipt`，Broker PUBACK 不删除收件箱；自动兜底逐渠道保存终态，失败也需管理端确认。见 `docs/reliability.md`。
- 保号任务绑定 `expected_iccid`；发信前持 SIM 互斥核卡，只对确定未提交发送的错误有限补偿。临时优先收信限 30–600 秒，到期/重启恢复轮询且补足另一张卡的轮询时间，不能无限续期。
- 修改文档时同步检查 `README.md`、`AGENTS.md`、`.agents/skills/air8000-sms-forwarder/SKILL.md` 和 `.agents/skills/air8000-sms-forwarder/references/project-reference.md`。
- 保留用户已有改动，遇到无关脏改动不擅自回退。
