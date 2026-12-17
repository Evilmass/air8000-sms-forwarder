# Air8000 短信转发项目参考

## 目录

- 架构来源
- ref/demo 风格基线
- 本地参考路径
- 设备端模块职责
- MQTT 主题与负载
- 下行命令
- 验证清单

## 架构来源

- 本项目采用中心 MQTT Broker 思路：所有 Air8000 设备和 API 服务都接入同一台 EMQX/MQTT 服务器。
- 设备订阅自己的命令主题和广播主题，收到消息后先做设备匹配、命令格式校验和认证，再执行短信、SIM、状态、通知测试和定时任务同步等操作。
- API 服务通过 HTTP 接收用户操作，再向 MQTT 主题发布命令；设备执行后通过 MQTT 上报命令结果。
- 设备把收信、发信结果、设备信息、开机事件、存活状态、SIM 事件、定时短信结果、关键错误和命令结果统一发布到 MQTT；后端订阅后负责入库、查询和通知推送。
- 接入传输限制：LuatOS `mqtt` 库只支持纯 MQTT/MQTTS（TCP），不支持 MQTT over WebSocket；Cloudflare Tunnel 对 TCP 转发不做 TLS 终结。`util_mqtt_client.lua` 支持通过 `MQTT.tls` 与可选证书配置启用 MQTTS，公网接入建议使用 MQTTS 或加密隧道。
- 设备端配置思路与 `lib_smtp.lua` 参考/改编自 `0wQ/air780e-forwarder`（MIT License）：多通知渠道、开机通知、定时上报、重试次数、手机号码兜底和短信控制白名单。

## ref/demo 风格基线

- 实现设备端功能时，优先复用 demo 已有代码模式。只有 demo 无对应能力时，才在现有模块内补充本项目逻辑。
- 新增或重写 Lua 文件时，优先参考 `ref/demo/netdrv/netdrv_wifi_multiple.lua` 的注释风格，同时参考 `ref/demo/sms/main.lua`、`ref/demo/sms/sms_app.lua`、`ref/demo/mqtt/mqtt/*.lua` 和 `ref/project/sms_call_forward/*.lua`。
- 文件开头使用 `--[[ ... ]]` 块注释写清 `@module`、`@summary`、`@version`、`@date` 和 `@usage`；小范围修改现有文件时保持原文件风格。
- 关键功能块使用中文注释说明用途，尤其是网络等待、MQTT 重连、发送队列、短信收发、SIM 切换、命令校验、LED 状态和错误上报。
- 日志使用 `log.info`、`log.warn`、`log.error`，第一个参数使用稳定模块名或函数名，后续参数写明事件、结果、错误码、主题、命令 ID 等定位信息。
- 串口调试日志默认通过 `config.LOG.debug_secrets = false` 对密钥与下行命令 token 脱敏；本地排障可在本地 `scripts/config.lua` 临时设为 `true`，不得新增硬编码真实凭据。
- 任务和消息优先使用 `sys.taskInit`、`sys.taskInitEx`、`sys.subscribe`、`sys.publish`、`sys.waitUntil`、`sys.waitMsg`；`sys.run()` 必须留在入口文件最后。
- 不直接 require demo 入口文件，不恢复旧 `sms_app.lua`、`mqtt_main.lua`、`mqtt_sender.lua`、`mqtt_receiver.lua`、`network_watchdog.lua` 或 `netdrv_device.lua`；需要的 demo 逻辑复制或改写进当前 `util_*` 模块。

## 本地参考路径（可选，已加入 `.gitignore`）

- `ref/project/sms_call_forward/main.lua`：LuatOS 入口结构，包含 `PROJECT`、`VERSION`、模块加载和最终 `sys.run()`。
- `ref/project/sms_call_forward/sms_forward.lua`：使用 `SMS_INC` 接收短信，使用全局 `sms.send` 发送短信，读取 SIM/手机号信息。
- `ref/demo/sms/sms_app.lua`：短信接收、发送、`SMS_SENT` 处理和通知示例。
- `ref/demo/mqtt/mqtt/mqtt_main.lua`：MQTT 创建、认证、连接、订阅、事件回调和重连模式。
- `ref/demo/mqtt/mqtt/mqtt_sender.lua`：通过 `SEND_DATA_REQ` 消息维护发送队列。
- `ref/demo/mqtt/mqtt/mqtt_receiver.lua`：处理 MQTT 下行 publish，并转成应用内部事件。
- `ref/demo/mqtt/network_watchdog.lua`：网络看门狗和喂狗模式。
- `ref/demo/netdrv/netdrv_wifi_multiple.lua`：文件头块注释、中文行内注释、WiFi STA/AP/ETH 多网卡任务组织和 `IP_READY` 短等待风格。
- `ref/project/sms_call_forward/netdrv/netdrv_wifi.lua`：使用 `exnetif.set_priority_order` 配置 WiFi STA。
- `ref/project/sms_call_forward/netdrv/netdrv_multiple.lua`：多网卡优先级和网络状态回调。
- `ref/project/sms_call_forward/sntp_app.lua`：联网后 SNTP 校时，成功每小时、失败 10 秒后重试，逻辑吸收到 util_net。
- `ref/demo/mobile/sim_switch_test.lua`：`mobile.simid(...)` 切换 SIM 和 `SIM_IND` 状态监控。
- `ref/demo/led_blink/led_blink_app.lua`、`ref/demo/gpio/gpio_output_task.lua`：GPIO LED 控制模式。

## 设备端模块职责

- `config.example.lua`（部署前复制为本地忽略的 `config.lua`）保存配置占位：`DEVICE_ID`、`MQTT`、`WIFI_LIST`、`NET`、`SMS`、`SMS_CONTROL_WHITELIST_NUMBERS`、`SIM`、`SIM_POLL`、`COMMAND_AUTH`、`NOTIFY`、`INTERVALS`、`SCHEDULED_SMS`、`LED`、`LOG`、`ERRORS`。
- `main.lua` 定义项目元信息，设置 Asia/Shanghai 时区，加载 `config` 和各 `util_*` 模块，按固定顺序启动并最终调用 `sys.run()`。
- `util_kv.lua` 封装 fskv 初始化、读写删除、可诊断读取与双区分片快照。
- `util_common.lua` 提供跨模块共享工具（`safe_call`、`adapter_ip`/`adapter_tag`/`adapter_network_name`、`normalize_sim_id`、`normalize_number`、`now_ts`/`ts_text`/`now_text`），各 `util_*` 模块必须复用，不要重复实现同名函数。
- `util_net.lua` 初始化 WiFi/4G/多网卡，订阅 `IP_READY`/`IP_LOSE`，发布 `NET_READY`/`NET_LOSE`，维护网络看门狗，按 `NET.public_ip_url` 异步获取公网 IP（可关闭），并通过 SNTP 校时，WiFi-only 也可执行定时任务。
- `util_mqtt_client.lua` 在网络就绪后连接 EMQX，订阅设备命令和广播命令，维护发送队列，处理重连和遗嘱；非状态消息会写入有界双区分片 fskv 快照，状态类消息队列满时优先丢弃。
- `util_sms.lua` 通过 `SMS_INC` 接收入站短信，调用全局 `sms.send(receiver, content)` 发送短信，等待 `SMS_SENT` 或 `SMS_SEND_RESULT`；通过 `sim_poll_task` 覆盖双卡单持场景。
- `util_sim.lua` 管理 SIM 初始化、槽位探测、热插拔、切换、运营商识别、号码兜底和 SIM 事件上报。
- `util_commands.lua` 校验 MQTT 命令和短信控制命令，支持短信、SIM、设备信息、状态、通知测试和定时任务同步命令。
- `util_scheduler.lua` 负责配置型定时短信任务和管理端同步任务，任务定义、版本、下一次执行时间与待确认结果写入 fskv；另以独立 KV/任务循环运行定时重启。
- `util_notify.lua` 保留设备端兜底直推的渠道启用解析、持久化队列、重试和通道测试；正常通知由后端统一处理。
- `util_notify_channels.lua` 提供兜底通知渠道实现与 `channels.senders` 注册表（仅飞书、钉钉、企业微信、Telegram、Bark、Gotify、VoceChat、SMTP 共 8 种）、通知文本/HTTP 工具，发送与测试共用同一张注册表。
- `util_carrier.lua` 提供中国大陆运营商识别（MCC/MNC 映射、基站与 IMSI 解析），仅识别 MCC=460，运营商缓存仍由 `util_sim.lua` 维护。
- `util_status.lua` 上报开机、心跳、在线状态、固件版本和设备信息；状态包含 IMEI、ICCID、IMSI、当前 SIM、运营商、信号、网络类型、IP、公网 IP、固件版本、启动时长、内存状态和最近基站信息。
- `util_log.lua` 读取 `errDump` 崩溃日志并发布 `device_error`，网络看门狗重启前调用错误捕获和通知；Luatools USB 调试日志不通过设备 Lua/MQTT 回传。
- `util_led.lua` 使用 GPIO146 单灯显示 WiFi/SIM 状态，SIM 切换中长亮并支持静默时段。

## MQTT 主题与负载

入站短信上报主题：

`air8000/{device_id}/up/sms_received`

```json
{
  "event": "sms_received",
  "device_id": "imei-or-configured-id",
  "message_id": "device-generated-id",
  "ts": 1779288000,
  "sender": "+8613800000000",
  "receiver": "+8613900000000",
  "content": "短信内容",
  "sim_id": 0,
  "iccid": "current-sim-iccid",
  "imsi": "current-sim-imsi",
  "carrier_code": "CMCC",
  "carrier_name": "中国移动",
  "direction": "inbound",
  "status": "received",
  "source": "SMS_INC"
}
```

发信结果上报主题：

`air8000/{device_id}/up/sms_sent`

```json
{
  "event": "sms_sent",
  "device_id": "imei-or-configured-id",
  "message_id": "device-generated-id",
  "command_id": "uuid",
  "ts": 1779288001,
  "sender": "+8613900000000",
  "receiver": "+8613800000000",
  "content": "hello",
  "sim_id": 0,
  "direction": "outbound",
  "status": "sent",
  "error": null
}
```

后端命令主题：

`air8000/{device_id}/down/command`

```json
{
  "command_id": "uuid",
  "device_id": "imei-or-configured-id-or-*",
  "command": "send_sms",
  "args": {
    "receiver": "+8613800000000",
    "content": "你好",
    "sim_id": 0
  },
  "ts": 1779288000,
  "auth": {
    "token": "configured-or-signed-token"
  }
}
```

命令结果上报主题：

`air8000/{device_id}/up/command_result`

```json
{
  "event": "command_result",
  "device_id": "imei-or-configured-id",
  "command_id": "uuid",
  "command": "send_sms",
  "success": true,
  "error": null,
  "ts": 1779288001
}
```

状态主题：

- `air8000/{device_id}/up/status`
- `air8000/{device_id}/status`

## 下行命令

MQTT 命令由 `util_commands.lua` 的路由表处理：

- `send_sms`：参数 `receiver`、`content`、可选 `sim_id`、`schedule_task_id`、`schedule_name`。
- 保号发信附带 `expected_iccid`、任务 UUID/revision/attempt_no；ICCID 在 SIM 互斥内就绪后核对，不匹配则拒绝发送。
- `sms_receipt`：鉴权后按 `message_id` 确认 `stored` 与 `notification`，可附带最终 `fallback_state="failed"`；只改变已存在的收件记录，不消耗命令历史。
- `prioritize_sim`：`sim_id`、`duration_seconds`（30–600 秒，0 取消）、可选 `expected_iccid`；到期/重启恢复双卡单持轮询，不能无限续期。
- `switch_sim`：参数 `sim_id` / `sim` / `target`，只接受物理槽位 `0` 或 `1`。
- `device_info`：立即上报设备信息，并在命令结果中附带状态快照。
- `report_status`：立即上报状态，并在命令结果中附带状态快照。
- `set_poll_interval`：临时设置 SIM 轮询间隔，参数 `interval_ms` 或 `interval`，最小 10000ms，不写回 `config.lua`。
- `test_notify`：测试通知通道，参数 `channel` 或 `type`。
- `scheduled_sms_sync`：同步管理端运行时定时短信任务，参数 `tasks`、`sync_version`，任务增量字段为 UUID、revision、next_run_ts。
- `reboot_schedule_sync`：参数 `version`（正整数）、`enabled`（布尔）、`time`（24 小时 HH:MM）、`weekdays`（非空、不重复的 1–7，周一至周日）。北京时间；先持久化再回执 `version` 和 `reboot_schedule`。同版本同内容幂等，旧版本或同版本不同内容拒绝。状态含 `reboot_schedule_protocol=1` 和计划的 `version/enabled/time/weekdays/next_run_ts/last_trigger_ts/persistence_valid/clock_ready`。
- `reboot`：无参数；先回执 `command_result`，等待 `config.INTERVALS.reboot_delay_ms`（默认 3000ms）后调用 `rtos.reboot()` 整机重启，重启后通过 `boot` 事件重新报到。

白名单短信命令以 `#` 开头，发送方必须在 `SMS_CONTROL_WHITELIST_NUMBERS` 中：

- `#status`
- `#switch_sim 0`
- `#send_sms 号码 内容`

## 验证清单

- 设备脚本位于 `./scripts`。
- `main.lua` 引入现有业务模块，按固定顺序调用 `start()`，最后调用 `sys.run()`。
- 有效 Lua 代码不包含 `require "sms"`；短信业务模块是 `util_sms.lua`，短信发送使用全局 `sms.send(...)`。
- 有效 Lua 代码不包含 `require "mobile"`；SIM 和设备信息能力使用 LuatOS 全局 `mobile`。
- 有效 Lua 代码不 require 旧 demo 胶水入口：`sms_app`、`netdrv_device`、`mqtt_main`、`mqtt_sender`、`mqtt_receiver`、`network_watchdog`。
- 设备和 MQTT 管理端主题一致，管理端通过 MQTT 下发命令。
- 入站短信使用 `message_id` 幂等，命令使用 `command_id` 幂等。
- 非白名单手机号发送的短信控制命令被拒绝并上报结果。
- SIM 切换结果包含切换前 SIM、目标 SIM、切换后 SIM、网络状态和错误信息。
- 设备信息、状态、通知测试和定时任务同步命令都有命令结果。
- 存活上报、重试次数、通知渠道、鉴权参数、LED、日志和 SIM 轮询间隔可配置。
- 日志覆盖网络、MQTT、短信、SIM、命令、LED、定时任务和错误上报；默认对密钥/token 脱敏，并支持通过 `config.LOG.debug_secrets` 在本地排障时显式开启。
- `static_check.ps1` 通过。


## 可靠性约定

- MQTT 与白名单短信分别鉴权，共用命令路由；command_id 有界历史在副作用前持久化，processing/unknown 不重发。
- SIM 轮询、切换和发信共用互斥，就绪绑定槽位与代次；收信立即保存内容与当时槽位。发信超时标记 unknown，隔离本次启动的后续发送，重启解除。
- retain 贯穿在线/遗嘱队列；确认匹配客户端和消息 ID；dump 确认后删除，序号预留 64 个再消费。KV 使用 3000 字节分片、双区索引最后提交，容量沿用 config.lua，失败/溢出通过 diagnostics 及日志报告。
- 定时任务按来源和 UUID 隔离，持久化定义、版本、进度和独立待确认结果；结果 64 项满时暂停新执行，删除任务不删除结果。
- 定时重启独立 KV `reboot_schedule`，未校时/读取异常不执行，启动跳过逾期。重启持 SIM 互斥，最多延后 5 分钟，先持久化下一次和最近触发再等待 reboot_delay_ms；同版本同步不重置进度，断网可执行。最近触发不等同于重启完成，完成需看后续 boot。
- 入站短信 `receipt_protocol=1` 使用独立持久收件箱，PUBACK 不释放；管理端提交事务后回传 sms_receipt，确认丢失重放恢复。NOTIFY.mode 默认 direct，可选 auto 等待管理端通知结果后超时兜底。
- 状态发布 sms_receipt_protocol=1、sim_identity_protocol=1、sim_priority_protocol=1、schedule_result_protocol=2、sim_slots、sim_priority 和 notification_mode。离线槽位身份为历史观察，不能解释为同时在线。
- 定时进度增加 cycle_due_ts/deadline_ts/attempt_no/last_success_ts/paused_reason；同步策略含 grace_days/max_retries/retry_interval_minutes。unknown 人工核查，只有确定未提交的失败才在截止前有限补偿。
- 修改核心行为同时在已安装 `tests/requirements.txt` 的 Python 3 环境中运行 `python -B tests/run_lua_tests.py` 和 `static_check.ps1`。恢复步骤、双端通知重复及真机验收边界见仓库 `docs/reliability.md`。
