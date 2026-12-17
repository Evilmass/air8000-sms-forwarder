# 安全政策 (Security Policy)

## 支持的版本

当前仅对 `main` 分支及最新 `002.x` 设备端脚本提供安全修复与维护。

## 报告安全漏洞

如发现鉴权绕过、命令注入、凭据泄露或协议级安全漏洞，请**勿**直接在公开 Issue 中披露细节：

1. 优先通过仓库页面 **Security -> Advisories -> Report a vulnerability**（GitHub Private Vulnerability Reporting）私密提交报告；
2. 报告请尽量包含受影响的模块、复现条件、潜在影响及建议修复方案，便于快速确认与发布补丁。

## 部署安全检查清单

短信转发设备涉及高敏感度验证码、通信凭据与远程控制权限，部署前请逐项确认：

- **禁止提交本地配置**：`scripts/config.lua` 已加入 `.gitignore`，切勿使用 `git add -f` 提交真实 WiFi、MQTT、邮箱、Webhook 或手机号配置；提交 PR 前请运行 `static_check.ps1`。
- **加密传输链路**：公网连接 MQTT Broker 时务必启用 `MQTT.tls = true`（建议同时配置 `server_cert` 进行证书校验），或经内网/VPN/加密隧道接入，切勿在公网暴露明文 MQTT 端口。
- **强制命令鉴权与防重放**：保持 `COMMAND_AUTH.enabled = true`，使用高熵随机 `command_token`；在管理端每条指令都携带 `ts` 时，建议开启 `COMMAND_AUTH.require_timestamp = true` 并将 `max_clock_skew_sec` 控制在合理范围（默认 300 秒）。
- **串口日志脱敏**：保持 `config.LOG.debug_secrets = false`；向公开 Issue 或社群粘贴串口日志前，请务必人工复查并清除任何密码、Token、API Key、Webhook URL、手机号、ICCID/IMSI 及短信验证码。
- **最小化外联**：内网或隐私敏感部署可将 `config.NET.public_ip_url` 设为 `""` 或 `false` 以禁用外联公网 IP 查询。
- **谨慎启用白名单短信控制**：蜂窝网络短信发送方号码（Sender ID）在特定场景下存在伪造可能。非必要请保持 `SMS_CONTROL_WHITELIST_NUMBERS` 为空，优先通过开启 TLS 与强 `command_token` 的 MQTT 链路远程控制设备。
- **禁止使用模板占位口令**：`scripts/config.example.lua` 默认将 `MQTT.command_token` 留空以保持 fail-closed，运行时亦会拒绝 `change-me*` / `your-*` / `example-*` 等常见占位值，请在本地 `scripts/config.lua` 中使用高熵随机口令。
