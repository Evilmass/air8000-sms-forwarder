# Air8000 SMS Forwarder - 设备端

Air8000 / Air8000s LuatOS 短信转发与远程控制设备端脚本。支持两种运行方式：

- **Standalone 独立运行模式（无需管理端）**：保持 `MQTT.enabled = false`，启用 `NOTIFY.enabled = true` 并配置飞书、钉钉、企业微信、Telegram、Bark、Gotify、VoceChat 或 SMTP 任意渠道，即可将收到的短信直接推送到对应渠道，并通过白名单短信（`#status` / `#switch_sim` / `#send_sms`）远程控制设备。
- **MQTT 联机管理模式**：开启 `MQTT.enabled = true`（公网建议启用 `MQTT.tls = true`），接入自建 EMQX/MQTT Broker 或独立维护的配套管理端 [sms-forwarder-manager](https://github.com/Evilmass/sms-forwarder-manager)，上报短信、SIM 状态、设备状态与关键错误，并接收发信、切卡、临时优先收信、定时短信、定时重启等下行命令（完整 MQTT 契约见下文，可对接任意自定义后端）。

命令去重、发送不确定状态、持久化容量、定时任务恢复与测试步骤见 [可靠性与联调说明](docs/reliability.md)，安全披露与部署清单见 [安全政策](SECURITY.md)。

## 快速上手与烧录

### 1. 硬件与固件准备

- **硬件**：合宙 Air8000 / Air8000s 开发板或模组（板载 2.4GHz WiFi、双卡单持 SIM0/SIM1、GPIO146 蓝色网络指示灯）。
- **工具与固件**：从合宙官方获取最新版 **Luatools** 与对应 Air8000 的 **LuatOS `.soc` 固件**（本仓库不包含大型固件与官方示例，`core/` 与 `ref/` 均为已忽略的本地可选目录）。

### 2. 创建本地配置

复制配置模板 `scripts/config.example.lua` 为 `scripts/config.lua`（已加入 `.gitignore`，不会提交到 Git）：

```powershell
# Windows PowerShell
Copy-Item scripts\config.example.lua scripts\config.lua
```

```bash
# Linux / macOS
cp scripts/config.example.lua scripts/config.lua
```

按你的使用模式修改 `scripts/config.lua` 中的最小配置：

- **Standalone 直推模式（最简示例）**：
  1. 填写 `config.WIFI_LIST`（2.4GHz WiFi SSID 与密码），或将 `config.NET.network_mode` 设为 `"MOBILE_ONLY"` 走 4G；
  2. 保持 `config.MQTT.enabled = false`；
  3. 设置 `config.NOTIFY.enabled = true`，在 `config.NOTIFY.channels` 中把目标渠道设为 `enabled = true` 并填入对应 Webhook/Token/SMTP 参数；
  4. 如需屏蔽外联公网 IP 查询，将 `config.NET.public_ip_url` 设为 `""`。
- **MQTT 联机模式**：
  1. 设置 `config.MQTT.enabled = true`，填写 `host`、`port`、`username`、`password` 和 `command_token`；
  2. 公网接入强烈建议设置 `config.MQTT.tls = true`（端口通常为 `8883`；如需单向/双向证书校验，配置 `server_cert` / `client_cert` / `client_key`）；
  3. 保持 `config.COMMAND_AUTH.enabled = true`；需要更严格防重放时可设置 `require_timestamp = true`。

### 3. 使用 Luatools 烧录

1. 打开 Luatools，新建/选择 Air8000 项目并选定下载好的 `.soc` 固件；
2. 将 `scripts/` 目录下的业务脚本与你刚配置好的 `scripts/config.lua` 加入脚本列表（**不要**将 `config.example.lua` 一并刷入，以免混淆）；
3. 若启用了单向/双向 MQTTS 证书校验，同时把对应 `.crt`/`.key` 文件加入资源列表（烧录后位于 `/luadb/` 下）；
4. 点击下载并打开串口日志，看到 `IP_READY` / `NET_READY` 与 `SIM_IND RDY` / `SMS_READY` 即表示运行就绪。

## 当前能力

- MQTT/EMQX 主链路：连接、订阅、retained 在线/遗嘱、重连、上行队列，以及有容量限制的 fskv 双区分片快照。
- 网络接入：支持 `WIFI_ONLY`、`WIFI_AND_4G`、`MOBILE_ONLY`，使用 `NET_READY` / `NET_LOSE` 事件协调各模块，网络看门狗异常时先请求 MQTT 重连，再按配置重启。
- 短信转发：接收 `SMS_INC`、发送 `sms.send(...)`、处理 `SMS_SENT` / `SMS_SEND_RESULT`，上报 `sms_received` / `sms_sent`。
- 双卡单持轮询：Air8000 同一时刻只有一张 SIM 激活，`util_sms.lua` 的 `sim_poll_task` 默认每 1 小时切换 SIM0/SIM1（`config.SIM_POLL.poll_interval_ms = 3600000`）；单卡场景会停留在有卡槽位并等待热插拔。
- SIM 管理：SIM 初始化、切换、热插拔检测、运营商识别、MSISDN 兜底、SIM 事件上报。
- 命令控制：MQTT 下行命令和白名单短信命令统一走 `util_commands.lua` 命令路由表。
- 状态上报：心跳、在线状态、开机事件、固件版本、设备综合信息、基站信息缓存、预留序号段和队列诊断。
- 设备端兜底通知：仅保留飞书、钉钉、企业微信、Telegram、Bark、Gotify、VoceChat、SMTP 共 8 种渠道，渠道分发通过 `CHANNEL_SENDERS` 注册表配置（发送与测试共用同一张表）。
- 定时短信：支持配置型任务和管理端 `scheduled_sms_sync`，持久化任务定义、版本、执行进度和待确认结果，重启后恢复。
- 定时重启：在管理端「设备管理 → 更多 → 定时重启」配置每日或指定星期、北京时间和启停；`reboot_schedule_sync` 持久化后设备本地执行，断网仍有效，错过的时间不补执行。
- 核心可靠收件：完整短信先入独立收件箱（默认 64 项/128000 字节），管理端应用层确认后释放，断网、重启、确认丢失可按同一 ID 补传。
- 保号保护：任务绑定 `expected_iccid`，发信前核卡；仅确定未提交时有限补偿，超时未知暂停。同步最近成功、截止与补偿进度，管理端提供人工核查和迁移交接。
- 临时优先收信：`prioritize_sim` 保持指定 SIM 30–600 秒，到期/重启恢复轮询，另一张卡补足轮询后才能再次优先。
- 自动兜底通知：`NOTIFY.mode="auto"` 等待管理端通知完成确认，超过 `fallback_timeout_seconds` 后使用现有已启用渠道；默认 `direct` 保留原行为。管理端恢复后对账，已在途的外部请求仍可能重复。
- 关键错误：基于 `errDump` 上报崩溃和网络看门狗重启前的 `device_error`；Luatools USB 调试日志仅供现场串口查看，不通过 MQTT 上报。
- LED 指示：GPIO146 单灯按闪烁次数显示 WiFi/SIM 状态，SIM 切换中长亮并支持静默时段。

手动切卡和优先收信命令会排队等待正在进行的 SIM 操作，等待上限按现有切卡及发信超时计算；后台轮询让出互斥，并在取得互斥后重新检查优先槽位。优先时长从切卡成功并核对 ICCID 后开始计算。运营商显示“未知”不代表无卡，也不触发额外切卡；当前识别范围是中国大陆运营商，境外卡需取得国内漫游基站信息才能显示国内运营商。

## 项目结构

```text
scripts/           烧录到 Air8000 的 LuatOS Lua 脚本（含配置模板 config.example.lua）
tests/             无硬件 Lua 仿真单元测试（Python 3 + lupa）
docs/              可靠性与联调文档
.github/           GitHub Actions CI 工作流与 Issue 模板
static_check.ps1   设备端静态检查与防泄露扫描脚本
AGENTS.md          仓库协作约束（本地 AI 辅助开发可选）
.agents/skills/    Agent 使用的本项目 skill 和参考文档（可选）
core/              [本地可选，已忽略] 自行下载的 LuatOS 固件 .soc 文件
ref/               [本地可选，已忽略] Air8000 官方 demo 和参考项目
```

## 设备端模块

- `main.lua`：入口，只做项目元信息、时区设置、模块加载、启动顺序和 `sys.run()`。
- `config.example.lua`：配置模板（纯占位符）。部署前复制为本地 `scripts/config.lua` 并填写部署值；`scripts/config.lua` 已加入 `.gitignore`，严禁提交到仓库。
- `util_kv.lua`：fskv 初始化与读写封装。
- `util_common.lua`：跨模块共享的小工具（`safe_call`、网卡识别、SIM 槽位归一化与时间格式化），供各 `util_*` 模块复用。
- `util_net.lua`：WiFi/4G 多网卡初始化、`NET_READY` / `NET_LOSE`、网络看门狗、可配置公网 IP 获取（`NET.public_ip_url`，支持关闭）与 SNTP 校时（成功后每小时、失败后 10 秒重试）。
- `util_sim.lua`：SIM 状态、热插拔、切换、运营商识别、号码兜底、SIM 事件。
- `util_sms.lua`：短信接收、发送、发送结果、双卡轮询和短信事件上报。
- `util_mqtt_client.lua`：MQTT 连接、订阅、下行分发、发送队列、遗嘱、重连和持久化队列快照。
- `util_commands.lua`：MQTT 命令和白名单短信命令解析、鉴权、路由和结果上报。
- `util_status.lua`：设备 ID、MQTT 主题、状态快照、心跳、开机、固件版本和设备信息上报。
- `util_scheduler.lua`：设备端定时短信、管理端同步任务与持久化定时重启。
- `util_notify.lua`：设备端兜底通知的渠道启用解析、持久化队列、重试与结果上报。
- `util_notify_channels.lua`：兜底通知渠道实现与注册表（飞书/钉钉/企业微信/Telegram/Bark/Gotify/VoceChat/SMTP）及 HTTP 工具。
- `util_carrier.lua`：中国大陆运营商识别（基站 MCC/MNC 与 IMSI 解析）。
- `util_log.lua`：`errDump` 错误日志、崩溃 dump 和重启前错误上报。
- `util_led.lua`：GPIO146 单灯状态指示。
- `lib_smtp.lua`：SMTP 通知通道依赖。

启动顺序由 `main.lua` 固定为：

```text
util_sim -> util_net -> util_sms -> util_commands -> util_mqtt_client
-> util_status -> util_scheduler -> util_notify
-> util_log -> util_led
```

## 配置边界

`scripts/config.example.lua` 是仓库跟踪的纯占位配置模板。烧录部署前请先复制为 `scripts/config.lua` 并填入你的实际配置：

```powershell
Copy-Item scripts\config.example.lua scripts\config.lua
```

`scripts/config.lua` 是设备端运行时唯一配置文件（已加入 `.gitignore`，不提交到仓库），不恢复 `config_dev.lua`。功能开发时不得擅自改动用户本地 `scripts/config.lua` 中的部署值。

重要配置块：

- `PROJECT` / `VERSION` / `DEVICE_MODEL` / `DEVICE_ID`
- `MQTT`、`WIFI_LIST`、`NET`
- `SMS`、`SMS_CONTROL_WHITELIST_NUMBERS`、`SIM`、`SIM_POLL`
- `COMMAND_AUTH`
- `INTERVALS`、`SCHEDULED_SMS`
- `NOTIFY`、`LED`、`LOG`、`ERRORS`

部署注意：

- Docker 部署管理端时，设备端 `MQTT.host` 应填设备可访问的宿主机局域网 IP、公网 IP 或域名，不能填 `127.0.0.1` 或 Docker 服务名。
- `MQTT.command_token` / `COMMAND_AUTH.token` 需要与管理端 `COMMAND_TOKEN` 保持一致。
- 设备端 LuatOS `mqtt` 库只支持纯 MQTT/MQTTS（TCP），不支持 MQTT over WebSocket，不能走 Cloudflare 的 HTTP/WebSocket 类型入口。
- 支持通过 `MQTT.tls = true` 开启 MQTTS 加密，并可选配置 `server_cert` / `client_cert` / `client_key`（证书文件路径或 PEM 内容）进行单向/双向证书校验（证书校验依赖 SNTP 时间同步）。**安全提示：公网接入强烈建议启用 MQTTS/TLS 或走 VPN/加密隧道，切勿直接暴露明文 MQTT 端口。**
- 配套管理端 [sms-forwarder-manager](https://github.com/Evilmass/sms-forwarder-manager) 的 EMQX 默认对外开放 `8883` MQTTS（TLS）端口，明文 `2883` 默认仅绑定宿主机 `127.0.0.1`（供本机开发和 Cloudflare Tunnel TCP 转发使用，CF 不代 TLS 终结）；`MQTT.host`/`MQTT.port`/`MQTT.tls` 请按所选接入路径填写。
- WiFi 只支持 2.4GHz；`WIFI_LIST` 为空或网络模式为 `MOBILE_ONLY` 时依赖 4G。
- `set_poll_interval` 只修改当前运行状态，不写回 `config.lua`。
- WiFi 凭据只从 fskv 的 `wifi_saved_list` 读取；旧 AP 配网键 `ap_config_wifi_list` 已废弃，升级后如设备未联网需重新写入该键或 `WIFI_LIST`。
- 真实密码、token、手机号、私钥和私有域名严禁写入 `config.example.lua` 或任何被 Git 跟踪的文件；`static_check.ps1` 会对跟踪文件执行密钥防泄露检查。

## MQTT 契约

主题前缀由 `config.DEVICE_MODEL` 决定，当前默认是 `air8000`。

- 上行事件：`air8000/{device_id}/up/{event}`
- 设备命令：`air8000/{device_id}/down/command`
- 在线/遗嘱：`air8000/{device_id}/status`

设备内部统一通过：

```lua
sys.publish("SEND_DATA_REQ", tag, topic, payload, qos, cb)
```

交给 MQTT 模块排队发送。MQTT 下行会转为：

```lua
sys.publish("MQTT_DOWNLINK", topic, payload, metas)
```

再由命令模块解析。

常见上报事件：

- `sms_received`、`sms_sent`
- `command_result`
- `status`、`boot`、`firmware_version`、`device_info`
- `scheduled_sms_result`
- `sim_ready`、`sim_removed`、`sim_changed`、`sim_number_updated`、`sim_event_failed`、`sim_init_failed`
- `device_error`

## 下行命令

MQTT 命令格式：

```json
{
  "command_id": "uuid-or-client-id",
  "device_id": "target-device-id-or-*",
  "command": "send_sms",
  "args": {
    "receiver": "+8613800000000",
    "content": "hello",
    "sim_id": 0
  },
  "auth": {
    "token": "same-as-device-config"
  },
  "ts": 1779288000
}
```

支持命令：

- `send_sms`
- `prioritize_sim`（`sim_id`、`duration_seconds`，0 取消；可带 `expected_iccid`）
- `sms_receipt`（管理端鉴权业务确认，不进入普通命令历史）
- `switch_sim`
- `device_info`
- `report_status`
- `set_poll_interval`
- `test_notify`
- `scheduled_sms_sync`
- `reboot`
- `reboot_schedule_sync`：同步定时重启，参数 `version`、`enabled`、`time`（HH:MM）、`weekdays`（1–7，周一至周日）。状态上报 `reboot_schedule_protocol=1` 和 `reboot_schedule`；更新脚本后等待管理端显示设备确认再视为生效。

白名单短信命令以 `#` 开头，发送方必须在 `SMS_CONTROL_WHITELIST_NUMBERS` 中：

- `#status`
- `#switch_sim 0`
- `#send_sms 号码 内容`

## 开发约束

- `scripts` 业务代码禁止 `require "sms"` 或 `require "mobile"`；使用 LuatOS 全局 `sms` / `mobile`。
- 短信发送使用全局 `sms.send(...)`，短信业务集中在 `util_sms.lua`。
- 不恢复 `sms_app.lua`、`mqtt_main.lua`、`mqtt_sender.lua`、`mqtt_receiver.lua`、`network_watchdog.lua`、`netdrv_device.lua` 等 demo 胶水入口。
- 代码风格参考 `ref/demo/netdrv/netdrv_wifi_multiple.lua`：文件头块注释、中文分段注释、`log.info` / `log.warn` / `log.error`。
- 时间戳文本使用 `yyyy-mm-dd HH:MM:SS`。日志和通知中不使用 emoji。
- 串口调试日志默认对敏感凭据脱敏（`config.LOG.debug_secrets = false`），需要本地串口深度排障时可在本地 `scripts/config.lua` 临时开启 `debug_secrets = true`。向公开 Issue 提交串口日志前请务必核查脱敏。
- 下行命令鉴权采用 fail-closed 策略，默认在 SNTP 校时后校验命令 `ts` 防重放时间窗（`COMMAND_AUTH.max_clock_skew_sec = 300`，可选开启 `require_timestamp = true`）。

## 常见问题排查

- **WiFi 无法连接**：Air8000 仅支持 **2.4GHz WiFi**，不支持 5GHz 频段；请检查路由器频段与加密方式（WPA2-PSK）。
- **双卡另一张卡收不到短信**：Air8000 为物理双卡单持，同一时刻仅当前激活槽位在线，另一张卡在轮询切换前离线；如需加快覆盖可减小 `SIM_POLL.poll_interval_ms`（最小 10000ms）或临时使用 `prioritize_sim`。
- **运营商显示“未知”或读不到本机号码**：当前运营商映射仅覆盖中国大陆（MCC=460）；境外漫游卡或未写入 EF_MSISDN 的 SIM 卡（如 giffgaff / hahasim）可直接在 `config.SIM.phone_numbers` 手动填写槽位号码作为展示兜底。
- **内网环境不希望请求外部公网 IP 服务**：将 `config.NET.public_ip_url` 设为 `""` 或 `false` 即可完全禁用外联查询，或指向自建纯文本接口。
- **开启 MQTTS 证书校验握手失败**：证书有效期校验依赖准确系统时间，请确认设备已联网并通过 SNTP 完成校时（日志出现 `time synchronized`），且证书路径以 `/luadb/` 开头并已随脚本烧录。

## 静态检查

修改设备端脚本后，在项目根目录执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\static_check.ps1
```

静态检查会覆盖核心模块存在性、LuatOS 风格文件头、`main.lua` 入口约束、MQTT 主题片段、短信流程、网络模式、通知通道、已移除功能（来电/余额/流量/RNDIS）不残留，以及禁止 `require "sms"` / `require "mobile"` 等约束。

## 单元测试

无硬件 Lua 行为测试基于 Python 3 与 `lupa` 运行（依赖见 `tests/requirements.txt`）：

```powershell
python -m pip install -r tests/requirements.txt
python -B tests/run_lua_tests.py
```

## 安全与免责声明

- 安全漏洞上报与部署加固清单见 [SECURITY.md](SECURITY.md)。
- 本项目仅限合法合规的个人设备管理及获得明确授权的短信转发场景使用。用户需自行承担运营商通信资费、保号策略风险、网络传输加密配置及个人数据安全责任。

## 许可证与致谢

- 本项目基于 [MIT License](LICENSE) 开源。
- 致谢 [openLuat/LuatOS](https://github.com/openLuat/LuatOS)（MIT License）提供的 Air8000 SDK 与示例模式。
- `scripts/lib_smtp.lua` 改编自 [0wQ/air780e-forwarder](https://github.com/0wQ/air780e-forwarder)（MIT License），并补充了 SMTP 邮件头/正文防注入加固、日志脱敏与 socket 释放；完整上游许可声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
