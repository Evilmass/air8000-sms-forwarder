--[[
@module  util_kv
@summary fskv 持久化存储封装
@version 001.999.000
@date    2026.05.29
@usage
本模块统一初始化和访问 LuatOS fskv，并提供双区分片快照 load/save。
读取失败与键不存在分别返回；涉及发信的执行意图持久化失败时禁止执行。
]]

local kv = {}

local initialized = false
local ready = false

local function init()
    if initialized then
        return ready
    end
    initialized = true

    if not fskv or not fskv.init then
        log.warn("kv", "fskv unavailable")
        return false
    end

    local ok, result = pcall(fskv.init)
    if ok and result ~= false then
        ready = true
        log.info("kv", "fskv init ok")
        return true
    end

    log.warn("kv", "fskv init failed", tostring(result))
    return false
end

function kv.read(key, default)
    if not init() then
        return default, false
    end
    local ok, value = pcall(fskv.get, key)
    if ok then
        if value == nil then
            return default, true
        end
        return value, true
    end
    log.warn("kv", "get failed", tostring(key), tostring(value))
    return default, false
end

function kv.get(key, default)
    local value = kv.read(key, default)
    return value
end

function kv.set(key, value)
    if not init() then
        return false, "fskv unavailable"
    end
    local ok, result = pcall(fskv.set, key, value)
    if ok and result ~= false then
        return true
    end
    log.warn("kv", "set failed", tostring(key), tostring(result))
    return false, tostring(result)
end

function kv.del(key)
    if not init() or not fskv.del then
        return false
    end
    local ok, result = pcall(fskv.del, key)
    return ok and result ~= false
end

-- 分片快照采用双区提交：先写非活动区，最后切换索引；掉电或写失败保留旧快照。
-- 字符串按字节分片，避免 table 序列化后超过 fskv 单值 4095 字节限制。
local CHUNK_BYTES = 3000

function kv.load(key, default)
    local manifest, readable = kv.read(key .. ":meta")
    if not readable then return default, false end
    if manifest == nil then
        return kv.read(key, default) -- 兼容旧单值，首次成功 save 后才删除
    end
    if type(manifest) ~= "table" or (manifest.bank ~= 0 and manifest.bank ~= 1)
        or type(manifest.count) ~= "number" or manifest.count < 1 or manifest.count > 256
        or manifest.count ~= math.floor(manifest.count) then
        log.error("kv", "invalid snapshot index", key)
        return default, false
    end
    local chunks = {}
    for i = 1, manifest.count do
        local part = kv.get(key .. ":" .. manifest.bank .. ":" .. i)
        if type(part) ~= "string" then
            log.error("kv", "missing snapshot chunk", key, i)
            return default, false
        end
        chunks[i] = part
    end
    local encoded = table.concat(chunks)
    local ok, value = pcall(json.decode, encoded)
    if #encoded ~= manifest.bytes or not ok or type(value) ~= "table" then
        log.error("kv", "corrupt snapshot", key)
        return default, false
    end
    return value, true
end

function kv.save(key, value, max_bytes)
    local ok, encoded = pcall(json.encode, value)
    if not ok or type(encoded) ~= "string" then
        return false, "snapshot encoding failed"
    end
    if #encoded > (max_bytes or 64000) then
        log.error("kv", "snapshot capacity exceeded", key, #encoded, max_bytes or 64000)
        return false, "snapshot capacity exceeded"
    end
    local previous, readable = kv.read(key .. ":meta")
    if not readable then return false, "snapshot index unreadable" end
    local bank = type(previous) == "table" and previous.bank == 0 and 1 or 0
    local count = math.max(1, math.ceil(#encoded / CHUNK_BYTES))
    for i = 1, count do
        local saved, err = kv.set(key .. ":" .. bank .. ":" .. i,
            encoded:sub((i - 1) * CHUNK_BYTES + 1, i * CHUNK_BYTES))
        if not saved then return false, err end
    end
    local saved, err = kv.set(key .. ":meta", { bank = bank, count = count, bytes = #encoded })
    if not saved then return false, err end
    if type(previous) == "table" and previous.bank ~= bank then
        for i = 1, previous.count or 0 do
            kv.del(key .. ":" .. previous.bank .. ":" .. i)
        end
    end
    kv.del(key)
    return true
end

return kv
