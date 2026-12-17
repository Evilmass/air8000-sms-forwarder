$ErrorActionPreference = "Stop"

$ScriptsDir = Join-Path $PSScriptRoot "scripts"

function Get-ActiveLuaText {
    param([string]$Path)

    $raw = Get-Content -Raw -Encoding UTF8 $Path
    $withoutBlockComments = [regex]::Replace($raw, '--\[\[[\s\S]*?\]\]', '')
    return (($withoutBlockComments -split "`r?`n" | Where-Object { $_ -notmatch '^\s*--' }) -join "`n")
}

function Assert-Contains {
    param(
        [string]$Text,
        [string]$Pattern,
        [string]$Message
    )

    if ($Text -notmatch $Pattern) {
        throw $Message
    }
}

$required = @(
    "main.lua",
    "config.example.lua",
    "util_net.lua",
    "util_sim.lua",
    "util_mqtt_client.lua",
    "util_sms.lua",
    "util_commands.lua",
    "util_scheduler.lua",
    "util_notify.lua",
    "util_status.lua",
    "util_kv.lua",
    "util_log.lua",
    "util_led.lua",
    "util_common.lua",
    "util_carrier.lua",
    "util_notify_channels.lua"
)

foreach ($removedFile in @("util_location.lua", "util_ap_config.lua", "util_call_forward.lua")) {
    if (Test-Path (Join-Path $ScriptsDir $removedFile)) {
        throw "$removedFile must be removed from the streamlined device package"
    }
}

$headerFields = @("@module", "@summary", "@version", "@date", "@usage")

foreach ($file in $required) {
    $path = Join-Path $ScriptsDir $file
    if (-not (Test-Path $path)) {
        throw "Missing required Lua file: $file"
    }

    $raw = Get-Content -Raw -Encoding UTF8 $path
    if ($raw -notmatch '^\s*--\[\[') {
        throw "$file is missing LuatOS style header block comment"
    }
    foreach ($field in $headerFields) {
        if ($raw -notlike "*$field*") {
            throw "$file header is missing $field"
        }
    }
}

$mainPath = Join-Path $ScriptsDir "main.lua"
$activeMain = Get-ActiveLuaText $mainPath

foreach ($module in @("util_net", "util_sim", "util_sms", "util_commands", "util_mqtt_client", "util_status", "util_scheduler", "util_notify", "util_log", "util_led")) {
    if ($activeMain -notmatch "(^|`n)\s*(local\s+\w+\s*=\s*)?require\s+`"$module`"") {
        throw "main.lua does not require $module"
    }
}

foreach ($call in @(
    "net.start()",
    "sim.start()",
    "sms.start()",
    "commands.start()",
    "mqtt.start()",
    "status.start()",
    "scheduler.start()",
    "notify.start()",
    "log_mod.start()",
    "led.start()"
)) {
    $pattern = [regex]::Escape($call) -replace '\\\(', '\s*\(' -replace '\\\)', '\s*\)'
    if ($activeMain -notmatch $pattern) {
        throw "main.lua does not call $call"
    }
}

$activeMainLines = ($activeMain -split "`n" | Where-Object { $_.Trim() -ne "" })
if ($activeMainLines[-1] -notmatch '^\s*sys\.run\s*\(\s*\)\s*$') {
    throw "sys.run() must be the last active statement in main.lua"
}

$forbiddenCoreRequire = '\brequire\b[^\r\n]*["''](?:sms|mobile)["'']'
$forbiddenGlueRequire = '\brequire\b[^\r\n]*["''](?:sms_app|netdrv_device|mqtt_main|mqtt_sender|mqtt_receiver|network_watchdog)["'']'

foreach ($luaFile in Get-ChildItem -Path $ScriptsDir -Filter "*.lua") {
    if ($luaFile.Name -eq "config_dev.lua") {
        throw "config_dev.lua has been removed; use config.lua as the only device configuration file"
    }
    $activeLua = Get-ActiveLuaText $luaFile.FullName
    if ($activeLua -match $forbiddenCoreRequire) {
        throw "LuatOS core libraries sms/mobile must be used as globals; local business code must use util_* modules"
    }
    if ($activeLua -match $forbiddenGlueRequire) {
        throw "Old demo glue entry files must not be required by scripts"
    }
    if ($activeLua -match '\brequire\b[^\r\n]*["''](?:util_location|util_ap_config)["'']') {
        throw "Location and AP configuration modules must not be required by scripts"
    }
}

$configPath = Join-Path $ScriptsDir "config.example.lua"
$configRaw = Get-Content -Raw -Encoding UTF8 $configPath
$configText = Get-ActiveLuaText $configPath
if ($configText -match 'config_dev|DEV_CONFIG') {
    throw "config.example.lua must not reference config_dev; use config.example.lua -> local config.lua"
}

$mqtt = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_mqtt_client.lua")
$status = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_status.lua")
$mqttTopics = $mqtt + "`n" + $status
foreach ($fragment in @("SEND_DATA_REQ", "MQTT_DOWNLINK", "FEED_NETWORK_WATCHDOG", "/down/command", "/up/")) {
    if ($mqttTopics -notlike "*$fragment*") {
        throw "MQTT/status modules are missing topic or flow fragment $fragment"
    }
}

$sms = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_sms.lua")
foreach ($fragment in @("SMS_INC", "SMS_SENT", "CC_IND", "SMS_READY", "sms.send")) {
    if ($sms -notlike "*$fragment*") {
        throw "util_sms.lua is missing SMS flow fragment $fragment"
    }
}

$net = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_net.lua")
foreach ($fragment in @("exnetif.set_priority_order", "IP_READY", "IP_LOSE", "NET_READY", "network_mode", "WIFI_ONLY", "WIFI_AND_4G")) {
    if ($net -notlike "*$fragment*") {
        throw "util_net.lua is missing network flow fragment $fragment"
    }
}
foreach ($fragment in @("wifi_saved_list")) {
    if ($net -notlike "*$fragment*") {
        throw "util_net.lua is missing WiFi credential fragment $fragment"
    }
}
if ($net -match 'ap_config_wifi_list|legacy wifi') {
    throw "legacy WiFi credential migration must not remain in util_net.lua"
}
if ($net -match 'NETWORK_RESTART|LWIP_AP') {
    throw "util_net.lua must not retain AP runtime or network restart handling"
}

foreach ($fragment in @("network_mode", "WIFI_ONLY", "WIFI_AND_4G")) {
    if ($configRaw -notlike "*$fragment*") {
        throw "config.example.lua is missing network mode option $fragment"
    }
}
if ($configRaw -notmatch 'config\.DEVICE_MODEL\s*=\s*"air8000"') {
    throw "config.example.lua must use lowercase MQTT device model prefix air8000"
}

$notifyPath = Join-Path $ScriptsDir "util_notify.lua"
$notifyText = Get-ActiveLuaText $notifyPath
$notifyChannelsText = Get-ActiveLuaText (Join-Path $ScriptsDir "util_notify_channels.lua")
foreach ($fragment in @("util_notify_channels", "NOTIFY_QUEUE_UPDATED")) {
    if ($notifyText -notlike "*$fragment*") {
        throw "util_notify.lua is missing notification queue fragment $fragment"
    }
}
foreach ($fragment in @("send_webhook_like", "send_smtp", "send_vocechat")) {
    if ($notifyChannelsText -notmatch $fragment) {
        throw "util_notify_channels.lua must implement recommended standalone notification sender $fragment"
    }
}
foreach ($fragment in @("User-Agent", "X-API-Key", "http_post_form")) {
    if ($notifyChannelsText -notlike "*$fragment*") {
        throw "util_notify_channels.lua is missing notification HTTP fragment $fragment"
    }
}
$notifyAllText = $notifyText + "`n" + $notifyChannelsText
foreach ($removedChannel in @("inotify", "pushdeer", "pushover", "next_smtp_proxy", "ntfy")) {
    if (($configText + "`n" + $notifyAllText) -match $removedChannel) {
        throw "removed device notification channel $removedChannel must not remain in scripts"
    }
}

# Guard against tracking local deployment configs or unsafe local AI permissions in Git.
if ((Test-Path (Join-Path $PSScriptRoot ".git")) -and (Get-Command git -ErrorAction SilentlyContinue)) {
    foreach ($forbiddenTracked in @("scripts/config.lua", "scripts/config_local.lua", ".claude/settings.json")) {
        $tracked = & git -C $PSScriptRoot ls-files -- $forbiddenTracked 2>$null
        if ($tracked) {
            throw "$forbiddenTracked must not be tracked by Git (keep real credentials local and ignored)"
        }
    }
}

$secretKeyPattern = '\b([A-Za-z_][A-Za-z0-9_]*(?:password|token|api_key|push_key|secret)[A-Za-z0-9_]*)\s*=\s*"([^"]*)"'
$placeholderSecretPattern = '^(?:|change-me(?:-[A-Za-z0-9_-]+)?|replace-with(?:-[A-Za-z0-9_-]+)?|your-[A-Za-z0-9_-]+|example-[A-Za-z0-9_-]+|A8-)$'
$forbiddenLeakPatterns = @(
    @{ Name = "Telegram bot token"; Pattern = '\b\d{8,12}:[A-Za-z0-9_-]{30,}\b' },
    @{ Name = "Feishu webhook token"; Pattern = 'open\.feishu\.cn/open-apis/bot/v2/hook/(?!your-|example-|change-me)[0-9A-Za-z_-]{16,}' },
    @{ Name = "DingTalk access token"; Pattern = 'oapi\.dingtalk\.com/robot/send\?access_token=(?!your-|example-|change-me)[0-9A-Za-z_-]{16,}' },
    @{ Name = "WeCom webhook key"; Pattern = 'qyapi\.weixin\.qq\.com/cgi-bin/webhook/send\?key=(?!your-|example-|change-me)[0-9A-Za-z_-]{16,}' },
    @{ Name = "URL credential parameter"; Pattern = '[?&](?:token|access_token|key|api_key)=(?!your-|example-|change-me)[A-Za-z0-9._-]{8,}' },
    @{ Name = "non-example email address"; Pattern = '[A-Za-z0-9._%+-]+@(?!example\.(?:com|org|net|invalid)\b)[A-Za-z0-9.-]+\.[A-Za-z]{2,}' },
    @{ Name = "non-placeholder phone number"; Pattern = '(?:\+44(?!1234567890\b)\d{9,11}|\+852(?!12345678\b)\d{8}|\+861(?!3800000000\b|3900000000\b)[3-9]\d{9})' }
)
foreach ($luaFile in Get-ChildItem -Path $ScriptsDir -Filter "*.lua") {
    # scripts/config.lua and scripts/config_local.lua are gitignored local deployment files;
    # all tracked scripts (including config.example.lua) must remain free of real secrets/PII.
    if ($luaFile.Name -eq "config_local.lua" -or $luaFile.Name -eq "config.lua") {
        continue
    }
    $rawLua = Get-Content -Raw -Encoding UTF8 $luaFile.FullName
    $activeLua = Get-ActiveLuaText $luaFile.FullName
    foreach ($match in [regex]::Matches($activeLua, $secretKeyPattern, "IgnoreCase")) {
        $value = $match.Groups[2].Value
        if ($value -notmatch $placeholderSecretPattern) {
            throw "$($luaFile.Name) contains a non-placeholder secret assignment for $($match.Groups[1].Value)"
        }
    }
    foreach ($leak in $forbiddenLeakPatterns) {
        if ([regex]::IsMatch($rawLua, $leak.Pattern, "IgnoreCase")) {
            throw "$($luaFile.Name) contains potential sensitive data ($($leak.Name))"
        }
    }
}

$commands = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_commands.lua")
foreach ($command in @("send_sms", "switch_sim", "device_info", "report_status", "set_poll_interval", "test_notify", "scheduled_sms_sync", "reboot")) {
    if ($commands -notlike "*$command*") {
        throw "util_commands.lua is missing command $command"
    }
}
foreach ($removedCommand in @("report_location", "ap_config_start", "ap_config_stop", "ap_config_status", "led_config", "set_log_interval", "query_balance", "query_traffic", "rndis_enable", "rndis_disable", "carrier_query")) {
    if ($commands -like "*$removedCommand*") {
        throw "util_commands.lua still contains removed command $removedCommand"
    }
}

foreach ($removedConfig in @("config.AP_CONFIG", "config.AIRLBS", "config.LBSLOC2", "config.GNSS", "location_report_ms", "config.CARRIER_QUERY", "config.RNDIS", "config.CC")) {
    if ($configRaw -like "*$removedConfig*") {
        throw "config.example.lua still contains removed setting $removedConfig"
    }
}
if (($configRaw + "`n" + $net) -match 'apply_rndis|rndis_ready|CONF_USB_ETHERNET') {
    throw "RNDIS handling must not remain in config.example.lua or util_net.lua"
}

$logModule = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_log.lua")
foreach ($fragment in @(
    "errDump.TYPE_SYS",
    "errDump.TYPE_USR",
    "capture_error_and_notify",
    'publish_event("device_error"'
)) {
    if ($logModule -notlike "*$fragment*") {
        throw "util_log.lua is missing critical error reporting fragment $fragment"
    }
}
foreach ($removedLogFragment in @("device_log", "set_report_interval", "LOG_INTERVAL_UPDATED", "report_interval_ms")) {
    if (($logModule + "`n" + $commands + "`n" + $configRaw) -like "*$removedLogFragment*") {
        throw "periodic realtime log feature still contains $removedLogFragment"
    }
}
if ($activeMain -notmatch 'VERSION\s*=\s*"002\.000\.002"' -or $configRaw -notmatch 'config\.VERSION\s*=\s*"002\.000\.002"') {
    throw "main.lua and config.example.lua must use firmware version 002.000.002"
}

$scheduler = Get-Content -Raw -Encoding UTF8 (Join-Path $ScriptsDir "util_scheduler.lua")
foreach ($fragment in @("scheduled_sms_sync", "sync_tasks", "SCHEDULED_SMS_UPDATED", "next_run_ts")) {
    if (($commands + "`n" + $scheduler) -notlike "*$fragment*") {
        throw "scheduled SMS flow is missing fragment $fragment"
    }
}

if ($sms -match 'cc\.init') {
    throw "util_sms.lua must not initialize call control"
}

if (($sms + "`n" + $commands + "`n" + $configRaw) -match 'incoming_call|call_received') {
    throw "call forward feature must not remain in scripts"
}

Write-Host "Lua static check passed."
