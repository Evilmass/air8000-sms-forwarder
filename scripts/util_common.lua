--[[
@module  util_common
@summary 跨模块共享的小工具（安全调用、网卡识别、SIM 槽位与时间格式化）
@version 002.000.001
@date    2026.09.14
@usage
供 util_sim / util_net / util_sms / util_commands / util_status / util_log /
util_scheduler 复用，用于消除各模块内重复实现的 safe_call、adapter_ip、
adapter_name、normalize_sim_id 与时间格式化函数。
本模块不持有业务状态、不订阅任何事件，可被任意模块安全 require。
]]

local common = {}

--- 安全调用可能不存在的 LuatOS 全局函数（pcall 包装）
--- @param func function|nil 目标函数
--- @return any|nil 调用结果；函数不存在或抛错时返回 nil
function common.safe_call(func, ...)
    if type(func) ~= "function" then
        return nil
    end
    local ok, result = pcall(func, ...)
    if ok then
        return result
    end
    return nil
end

--- 读取网卡 IP 地址（socket.localIP 在部分固件版本上不存在）
--- @param adapter userdata|nil 网卡句柄
--- @return string|nil IP 文本
function common.adapter_ip(adapter)
    if socket and socket.localIP and adapter then
        return common.safe_call(socket.localIP, adapter)
    end
    return nil
end

--- 网卡句柄 -> 固件内部名称，用于日志排障
--- @param adapter userdata|nil 网卡句柄
--- @return string 内部名称（WIFI_STA / LWIP_GP / 其他）
function common.adapter_tag(adapter)
    if socket then
        if adapter == socket.LWIP_STA then
            return "WIFI_STA"
        end
        if adapter == socket.LWIP_GP then
            return "LWIP_GP"
        end
    end
    return tostring(adapter)
end

--- 网卡句柄 -> 上报用网络名（wifi / 4g / ethernet）
--- @param adapter userdata|nil 网卡句柄
--- @return string|nil 网络名
function common.adapter_network_name(adapter)
    if not adapter then
        return nil
    end
    if socket then
        if adapter == socket.LWIP_STA then
            return "wifi"
        end
        if adapter == socket.LWIP_GP then
            return "4g"
        end
        if adapter == socket.LWIP_ETH then
            return "ethernet"
        end
    end
    return tostring(adapter)
end

--- 归一化 SIM 槽位：仅接受物理槽位 0 或 1
--- 双卡单持不支持自适应/AUTO 模式，该模式会与 sim_poll_task 显式轮询冲突。
--- @param value any 待解析值
--- @return number|nil 0/1，非法值返回 nil
function common.normalize_sim_id(value)
    local simid = tonumber(value)
    if simid == 0 or simid == 1 then
        return simid
    end
    return nil
end

--- 返回另一个物理槽位（双卡单持轮询用）
--- @param slot number 当前槽位 0/1
--- @return number 另一个槽位
function common.other_slot(slot)
    return slot == 0 and 1 or 0
end

--- 去除号码中的空白字符
--- @param number any 号码
--- @return string 归一化号码
function common.normalize_number(number)
    return (tostring(number or ""):gsub("%s+", ""))
end

--- 号码比较键：去除空白和连字符，并去掉中国大陆手机号的 +86/0086/86 前缀
--- 仅用于白名单等比较场景，不改变实际发信号码。
--- @param number any 号码
--- @return string 比较键
function common.number_key(number)
    local text = tostring(number or ""):gsub("[%s%-]+", "")
    for _, prefix in ipairs({ "^%+86", "^0086", "^86" }) do
        local stripped = text:gsub(prefix, "", 1)
        if stripped ~= text and stripped:match("^1%d%d%d%d%d%d%d%d%d%d$") then
            return stripped
        end
    end
    return text
end

--- 当前系统节拍（毫秒）；无 rtos.tick 时退回 os.clock
--- @return number 毫秒
function common.tick_ms()
    return rtos and rtos.tick and rtos.tick() or math.floor(os.clock() * 1000)
end

--- 自 since 起经过的毫秒数，处理 32 位节拍回绕
--- @param since number 起始节拍
--- @return number 毫秒
function common.elapsed_ms(since)
    return (common.tick_ms() - (since or 0)) % 4294967296
end

--- 当前时间戳（秒）；NTP 未同步时退回 rtos.tick
--- @return number 时间戳
function common.now_ts()
    local ts = tonumber(os.time and os.time() or nil)
    if ts and ts > 0 then
        return ts
    end
    return tonumber(rtos and rtos.tick and rtos.tick() or 0) or 0
end

--- 时间戳 -> "yyyy-mm-dd HH:MM:SS"
--- @param ts number|string|nil 时间戳
--- @return string|nil 时间文本，无效时间戳返回 nil
function common.ts_text(ts)
    ts = tonumber(ts)
    if ts and ts > 0 and os.date then
        return os.date("%Y-%m-%d %H:%M:%S", ts)
    end
    return nil
end

--- 当前本地时间文本（yyyy-mm-dd HH:MM:SS）；无 os.date 时退回时间戳
--- @return string 时间文本
function common.now_text()
    local t = os.date and os.date("*t")
    if not t then
        return tostring(common.now_ts())
    end
    return string.format("%04d-%02d-%02d %02d:%02d:%02d",
        t.year or 0, t.month or 0, t.day or 0,
        t.hour or 0, t.min or 0, t.sec or 0)
end

local SECRET_JSON_KEYS = { "token", "password", "api_key", "bot_token", "access_token", "secret" }

--- 脱敏密钥/Token 文本（用于串口调试日志）
--- @param value any 原始凭据
--- @param reveal boolean|nil 为 true 时返回原文（本地排障）
--- @return string 脱敏或原文文本
function common.mask_secret(value, reveal)
    local text = tostring(value or "")
    if text == "" or reveal == true then
        return text
    end
    if #text <= 6 then
        return "***"
    end
    return text:sub(1, 3) .. "***" .. text:sub(-2)
end

local function is_secret_json_key(key)
    local lower = tostring(key or ""):lower()
    for _, needle in ipairs(SECRET_JSON_KEYS) do
        if lower:find(needle, 1, true) then
            return true
        end
    end
    return false
end

--- 读取从 quote_pos 开始的 JSON 字符串结束引号位置（正确处理转义反斜杠与 \"）
local function find_json_string_end(text, quote_pos)
    local i = quote_pos + 1
    local len = #text
    while i <= len do
        local ch = text:byte(i)
        if ch == 92 then -- '\'
            i = i + 2
        elseif ch == 34 then -- '"'
            return i
        else
            i = i + 1
        end
    end
    return nil
end

--- 脱敏 JSON 文本中的敏感字符串字段（token/password/api_key/bot_token/access_token/secret）
--- 正确处理值内转义引号 \"，避免在转义引号处截断导致后缀泄漏。
--- @param text any 原始文本
--- @param reveal boolean|nil 为 true 时返回原文（本地排障）
--- @return string 脱敏或原文文本
function common.mask_json_secrets(text, reveal)
    local raw = tostring(text or "")
    if reveal == true or raw == "" then
        return raw
    end
    local out = {}
    local pos, len = 1, #raw
    while pos <= len do
        local key_start = raw:find('"', pos, true)
        if not key_start then
            out[#out + 1] = raw:sub(pos)
            break
        end
        local key_end = find_json_string_end(raw, key_start)
        if not key_end then
            out[#out + 1] = raw:sub(pos)
            break
        end
        local key = raw:sub(key_start + 1, key_end - 1)
        local after_key = key_end + 1
        local ws_colon_end = raw:match("^%s*:%s*()", after_key)
        if ws_colon_end and is_secret_json_key(key) and raw:byte(ws_colon_end) == 34 then
            local val_end = find_json_string_end(raw, ws_colon_end)
            if val_end then
                out[#out + 1] = raw:sub(pos, ws_colon_end)
                out[#out + 1] = '***"'
                pos = val_end + 1
            else
                out[#out + 1] = raw:sub(pos, key_end)
                pos = after_key
            end
        else
            out[#out + 1] = raw:sub(pos, key_end)
            pos = after_key
        end
    end
    return table.concat(out)
end

return common
