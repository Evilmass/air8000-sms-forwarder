--[[
@module  util_sim
@summary SIM 卡管理与热插拔检测（双卡单持）
@version 002.000.001
@date    2026.09.09
@usage
本模块负责 SIM 卡初始化、自动恢复、热插拔检测（GPIO WAKEUP6 中断）、
SIM 状态监控和切换协调。

**双卡单持硬约束**：Air8000 芯片两个 SIM 槽位物理存在，但同一时刻仅一张 SIM
处于激活状态（可注册网络/收发短信），另一张处于断电离线状态，无法接收短信
或上报状态。因此必须通过 sim_poll_task 周期性切换来轮询两张卡的短信。
sim.get_current() / get_msisdn() 等始终返回当前激活 SIM 的信息。

参考 ref/demo/mobile/sim_switch_test.lua 和 ref/demo/mobile/mobile_test.lua
的 SIM_IND 订阅、mobile.setAuto 和 GPIO 热插拔模式。
]]

local config = require "config"
local status = require "util_status"
local kv = require "util_kv"
local common = require "util_common"
local carrier = require "util_carrier"

local sim = {}
local started = false

-- 当前 SIM 槽位缓存，由 SIM_IND 和 switch_sim 维护
local current_sim_cache = nil

-- 按槽位缓存从 SIM 卡成功读取的 MSISDN
-- 官方库唯一读取接口 mobile.number() 只能读出运营商已写入 SIM 卡
-- （EF_MSISDN 文件）的号码，giffgaff/hahasim 等国际卡普遍为空；
-- 缓存仅在成功读取时更新，拔卡/换卡时由 SIM_IND 清除对应槽位。
local msisdn_cache = {}

-- 标记是否有 SIM 卡正在被物理拔出（热插拔检测）
-- 注意：主动 SIM 切换期间 switching 为 true，NORDY 不更新此标记
local sim_absent = false

-- SIM 就绪标记：SIM_IND "RDY" 后置为 true，"NORDY" 后置为 false
-- 用于上报和通知前的 SIM 就绪判断
-- 注意：主动 SIM 切换期间 switching 为 true，NORDY 不更新此标记
local sim_ready = false

-- SIM 状态脏标记：slot_has_card 或 carrier_cache 变化后置为 true
-- SMS_READY 事件触发时写入 fskv 并清除标记，避免热插拔中间态写入 flash
local slot_dirty = false

-- fskv 持久化键名
local SIM_STATE_KEY = "sim_slot_state"

-- 主动 SIM 切换进行中标记
-- sim.switch_sim 调用 mobile.simid() 切换 SIM 时设为 true，
-- 完成后恢复 false。SIM_IND NORDY 在 switching=true 时不标记槽位无卡、
-- 不设置 sim_absent、不触发 SIM_REMOVED_EVENT
local switching = false
local operation_owner = nil
local operation_queue = {}
local generation = 0
local ready_slot = nil
local sms_ready_slot = nil

-- 轮询、命令与发信共用一个可重入互斥；异常也必须释放，不能永久忙碌。
function sim.with_operation(action, timeout_ms)
    local owner = coroutine.running()
    if operation_owner == owner and owner then return action() end
    -- 一次发信可能依次经历切卡、短信就绪、发送和回执隔离等待。
    -- 等锁预算必须覆盖完整操作；后台轮询传 0，让已排队的命令先执行。
    if timeout_ms == nil then
        local sms_cfg = config.SMS or {}
        timeout_ms = math.max(5000, ((config.SIM or {}).switch_timeout_ms or 60000)
            + (sms_cfg.ready_timeout_ms or 30000) + (sms_cfg.send_timeout_ms or 15000) + 2000)
    end
    local ticket = {}
    operation_queue[#operation_queue + 1] = ticket
    local waited = 0
    while operation_owner or operation_queue[1] ~= ticket do
        if waited >= timeout_ms then
            for i, item in ipairs(operation_queue) do
                if item == ticket then table.remove(operation_queue, i); break end
            end
            if timeout_ms > 0 then log.warn("sim", "operation wait timeout", waited) end
            return false, "SIM busy", nil, { retryable = true }
        end
        sys.wait(100)
        waited = waited + 100
    end
    table.remove(operation_queue, 1)
    operation_owner = owner or action
    local ok, result, err, extra, detail = pcall(action)
    operation_owner = nil
    if not ok then
        log.error("sim", "operation failed", tostring(result))
        return false, tostring(result)
    end
    return result, err, extra, detail
end

function sim.get_generation()
    return generation
end

local function invalidate_ready()
    generation = generation + 1
    sim_ready = false
    ready_slot = nil
    sms_ready_slot = nil
    sys.publish("SIM_STATE_CHANGED")
end

-- 按槽位跟踪 SIM 卡是否在位：slot_has_card[0] / slot_has_card[1]
-- true=已知有卡, false=已知无卡, nil=未知（尚未探测过该槽位）
-- 注意：主动 SIM 切换期间的 NORDY 不会将原槽位标记为无卡
local slot_has_card = {}
local mark_slot_present

-- 缓存最近一次识别到的运营商信息（按 SIM 槽位）
-- 由 fskv persist/restore 和 sim.get_carrier() 共同维护
local carrier_cache = {}
local slot_profiles = {}

-- ========== fskv SIM 状态持久化 ==========

--- 构建当前 SIM 状态快照并写入 fskv
--- SMS_READY 后调用，确保 SIM 状态已稳定
local function persist_sim_state()
    local state = {}
    for s = 0, 1 do
        local entry = { present = slot_has_card[s] }
        for key, value in pairs(slot_profiles[s] or {}) do entry[key] = value end
        -- 附带当前 SIM 的 ICCID 和运营商缓存（用于下次启动校验）
        local cached = carrier_cache[s]
        if cached and cached.code then
            entry.carrier_code = cached.code
            entry.carrier_name = cached.name
        end
        -- 尝试读取 ICCID（仅当前激活 SIM 可读）
        if s == sim.get_current() and slot_has_card[s] == true and mobile and mobile.iccid then
            local ok, iccid = pcall(mobile.iccid)
            if ok and iccid then
                entry.iccid = tostring(iccid)
            end
        end
        state[tostring(s)] = entry
    end
    local ok = kv.set(SIM_STATE_KEY, state)
    if ok then
        slot_dirty = false
        log.info("sim", "fskv state persisted")
    else
        log.warn("sim", "fskv state persist failed")
    end
end

--- 从 fskv 恢复 SIM 槽位状态和运营商缓存
--- 在 sim.start() 中调用，仅填充内存，不触发 IO
local function restore_sim_state()
    local stored = kv.get(SIM_STATE_KEY, {})
    if type(stored) ~= "table" then
        return
    end
    local restored_slots = 0
    local restored_carriers = 0
    for s = 0, 1 do
        local entry = stored[tostring(s)]
        if type(entry) == "table" and entry.present ~= nil then
            slot_has_card[s] = entry.present
            restored_slots = restored_slots + 1
        end
        if type(entry) == "table" and entry.carrier_code then
            carrier_cache[s] = { code = entry.carrier_code, name = entry.carrier_name }
            restored_carriers = restored_carriers + 1
        end
        -- 离线槽位身份仅作历史观察，重启后恢复供 sim_slots 上报与保号核卡参考
        if type(entry) == "table" and entry.iccid then
            slot_profiles[s] = { iccid = entry.iccid, msisdn = entry.msisdn,
                observed_ts = entry.observed_ts, carrier_code = entry.carrier_code,
                carrier_name = entry.carrier_name }
        end
    end
    if restored_slots > 0 then
        log.info("sim", "fskv state restored", "slots=" .. tostring(restored_slots),
            "carriers=" .. tostring(restored_carriers))
    end
end

--- 查询指定槽位是否已知有 SIM 卡
--- @param slot number 0 或 1
--- @return boolean|nil true=有卡, false=无卡, nil=尚未探测
function sim.slot_has_card(slot)
    return slot_has_card[slot]
end

--- 统计已知在位的 SIM 卡数量（仅统计 slot_has_card[s] == true 的槽位）
--- 未知状态（nil）不计入，因此实际在位卡数可能 >= 返回值
--- @return number 0, 1 或 2
function sim.get_slot_count()
    local count = 0
    for s = 0, 1 do
        if slot_has_card[s] == true then
            count = count + 1
        end
    end
    return count
end

--- 标记指定槽位无 SIM 卡（供轮询任务在探测空槽后调用）
--- @param slot number 0 或 1
function sim.mark_slot_empty(slot)
    mark_slot_present(slot, false)
end

--- 标记指定槽位 SIM 在位状态
--- @param slot number 0 或 1
--- @param present boolean true=有卡, false=无卡
mark_slot_present = function(slot, present)
    if slot == nil or slot < 0 or slot > 1 then
        log.warn("sim", "mark_slot_present invalid slot", tostring(slot))
        return
    end
    if slot_has_card[slot] == present then
        return -- 状态未变化，跳过
    end
    slot_has_card[slot] = present
    slot_dirty = true            -- 延迟到 SMS_READY 后写入 fskv
    if not present then
        msisdn_cache[slot] = nil -- 拔卡后清除该槽位号码缓存
    end
    log.info("sim", "slot" .. tostring(slot), present and "card present" or "no card")
end

-- ========== 内部辅助 ==========

-- 安全调用统一由 util_common 提供，避免与 util_status 重复实现
local safe_call = common.safe_call

--- 获取当前 SIM 槽位
--- 注意：mobile.simid() 返回 -1 表示无 SIM 或未就绪，视为无效值
function sim.get_current()
    if mobile and mobile.simid then
        local ok, simid = pcall(mobile.simid)
        if ok and (simid == 0 or simid == 1) then
            current_sim_cache = simid
            return simid
        end
    end
    return current_sim_cache
end

--- 当前 SIM 是否处于拔出状态
function sim.is_absent()
    return sim_absent
end

--- 是否正在进行主动 SIM 切换（sim.switch_sim 调用中）
--- SIM_IND NORDY 在切换期间不应标记槽位无卡
--- @return boolean
function sim.is_switching()
    return switching
end

--- SIM 是否已完成初始化（SIM_IND "RDY" 已触发）
--- @return boolean
function sim.is_ready()
    return sim_ready and ready_slot == sim.get_current() and not sim_absent
end

function sim.is_sms_ready()
    return sim.is_ready() and sms_ready_slot == sim.get_current()
end

function sim.wait_sms_ready(timeout_ms)
    local slot, epoch = sim.get_current(), generation
    local waited = 0
    while not sim.is_sms_ready() do
        if waited >= (timeout_ms or 30000) or epoch ~= generation or slot ~= sim.get_current() then
            return false
        end
        sys.wait(100)
        waited = waited + 100
    end
    return true
end

-- 离线槽位只上报最近一次采样；active/sms_ready 不从历史缓存推断。
function sim.slot_snapshots()
    local result = {}
    local current = sim.get_current()
    for slot = 0, 1 do
        local item = { sim_id = slot, present = slot_has_card[slot],
            active = slot == current, sms_ready = slot == current and sim.is_sms_ready() }
        for key, value in pairs(slot_profiles[slot] or {}) do item[key] = value end
        result[#result + 1] = item
    end
    return result
end

local function observe_current_card()
    local slot = sim.get_current()
    local iccid = common.safe_call(mobile and mobile.iccid)
    if slot == nil or not sim.is_ready() or not iccid or tostring(iccid) == "" then return end
    local code, name = sim.get_carrier()
    slot_profiles[slot] = { iccid = tostring(iccid), msisdn = sim.get_msisdn(),
        observed_ts = status.now(), carrier_code = code, carrier_name = name }
    slot_dirty = true
end

--- 等待 SIM 就绪（阻塞当前协程）
--- 在需要 SIM 信息（ICCID/IMSI/运营商等）的上报和通知前调用
--- @param timeout_ms number 超时时间（毫秒），默认 60000（1 分钟）
--- @return boolean true=就绪, false=超时
function sim.wait_ready(timeout_ms)
    if sim.is_ready() then
        return true
    end
    timeout_ms = timeout_ms or 60000
    local ok = sys.waitUntil("SIM_READY_EVENT", timeout_ms)
    return ok and sim.is_ready() or false
end

--- 获取当前 SIM 的手机号码（MSISDN）
--- 官方库获取号码的唯一接口是 mobile.number(id)，只能读出运营商已写入
--- SIM 卡（EF_MSISDN 文件）的号码，LuatOS 官方文档注明"可能为空"。
--- 读取顺序：
---   1. 按槽位内存缓存（GET_NUMBER 或上次成功读取）
---   2. mobile.number(当前槽位)，兼容按 id 读取的固件
---   3. mobile.number() 默认槽位读取（兼容旧固件签名）
---   4. config.SIM.phone_numbers 手动配置兜底
--- 国际卡（giffgaff/hahasim）普遍不写 MSISDN，1-3 会失败，4 是唯一来源。
--- @return string|nil
function sim.get_msisdn()
    local slot = sim.get_current()

    -- 1. 按槽位内存缓存
    if slot ~= nil and msisdn_cache[slot] then
        return msisdn_cache[slot]
    end

    -- 2/3. 从 SIM 卡读取（官方唯一读取接口 mobile.number）
    if mobile and mobile.number then
        local ok, number
        if slot ~= nil and slot >= 0 then
            ok, number = pcall(mobile.number, slot)
        end
        if not (ok and number and number ~= "") then
            ok, number = pcall(mobile.number)
        end
        if ok and number and number ~= "" then
            local msisdn = tostring(number)
            if slot ~= nil and slot >= 0 then
                msisdn_cache[slot] = msisdn
            end
            return msisdn
        end
    end

    -- 4. 兜底：从 config 手动配置获取
    local sim_cfg = config.SIM or {}
    local phone_numbers = sim_cfg.phone_numbers or {}
    if slot ~= nil and slot >= 0 and phone_numbers[slot] and phone_numbers[slot] ~= "" then
        return tostring(phone_numbers[slot])
    end

    return nil
end

-- ========== 运营商识别 ==========
-- MCC/MNC 映射、基站与 IMSI 解析统一由 util_carrier 提供，
-- 本模块只维护按槽位的运营商缓存和持久化。

-- mobile.status() 返回值 -> 中文描述映射表
-- 参考 ref/demo/mobile/mobile_test.lua 和 air780e-forwarder util_mobile.lua
local MOBILE_STATUS_NAMES = {
    [0] = "网络未注册",
    [1] = "网络已注册",
    [2] = "网络搜索中",
    [3] = "网络注册被拒绝",
    [4] = "网络状态未知",
    [5] = "网络已注册,漫游",
    [6] = "网络已注册,仅SMS",
    [7] = "网络已注册,漫游,仅SMS",
    [8] = "网络已注册,紧急服务",
    [9] = "网络已注册,非主要服务",
    [10] = "网络已注册,非主要服务,漫游",
}

--- 获取当前激活 SIM 的运营商代码（带缓存）
--- 优先通过基站信息识别当前注册运营商，不可用时回退到 IMSI 识别归属运营商
--- SIM 切换后缓存自动失效
--- @return string|nil carrier_code "CM"/"CU"/"CT"/"CBN", string carrier_name
function sim.get_carrier()
    local slot = sim.get_current()
    if slot == nil then
        return nil, carrier.DEFAULT_NAME
    end

    -- 检查缓存
    local cached = carrier_cache[slot]
    if cached and cached.code then
        return cached.code, cached.name or carrier.DEFAULT_NAME, cached.cell_info
    end

    -- 优先从基站信息识别（当前注册的运营商，含漫游场景）
    local code, name, cell = carrier.from_cell()
    if code then
        if not carrier_cache[slot] or carrier_cache[slot].code ~= code then
            slot_dirty = true -- 运营商变化，标记需要持久化
        end
        carrier_cache[slot] = { code = code, name = name, cell_info = cell }
        return code, name, cell
    end

    -- 基站信息不可用时（如开机初期、WiFi-only 模式、无信号），
    -- 回退到 IMSI 识别归属运营商
    code, name = carrier.from_imsi()
    if code then
        if not carrier_cache[slot] or carrier_cache[slot].code ~= code then
            slot_dirty = true -- 运营商变化，标记需要持久化
        end
        carrier_cache[slot] = { code = code, name = name }
        return code, name
    end

    -- 基站和 IMSI 均无法识别
    return nil, carrier.DEFAULT_NAME
end

--- 清除指定槽位的运营商缓存（SIM 切换或状态变化时调用）
--- @param slot number|nil 不传则清除全部缓存
function sim.clear_carrier_cache(slot)
    if slot ~= nil then
        carrier_cache[slot] = nil
    else
        carrier_cache = {}
    end
end

--- 获取当前 SIM 的 CSQ（信号强度）的增强信息
--- 返回 CSQ 原始值以及 rssi/rsrq/rsrp/snr（4G 综合信号指标）
--- @return table { csq, rssi, rsrq, rsrp, snr }
function sim.get_signal_info()
    local info = {
        csq = mobile and safe_call(mobile.csq) or nil,
        rssi = mobile and safe_call(mobile.rssi) or nil,
        rsrq = mobile and safe_call(mobile.rsrq) or nil,
        rsrp = mobile and safe_call(mobile.rsrp) or nil,
        snr = mobile and safe_call(mobile.snr) or nil
    }
    return info
end

--- 将 mobile.status() 返回值翻译为中文描述
--- @param code number|nil mobile.status() 返回的注册状态码
--- @return string|nil 中文描述，code 为 nil 时返回 nil，未知码返回 "未知(N)"
function sim.mobile_status_name(code)
    if code == nil then
        return nil
    end
    return MOBILE_STATUS_NAMES[code] or ("未知(" .. tostring(code) .. ")")
end

-- ========== SIM 状态上报 ==========

-- 去重：同一事件类型在窗口内仅上报一次，避免 SIM_IND RDY/GET_NUMBER 重复触发
local _last_sim_event_ts = {}
local SIM_EVENT_DEDUP_SEC = 30

local function _should_dedup_sim_event(event_type)
    local now = os.time and os.time() or 0
    if now <= 0 then return false end
    local last = _last_sim_event_ts[event_type]
    if last and (now - last) < SIM_EVENT_DEDUP_SEC then
        log.info("sim", "dedup skip", event_type, "last=" .. (now - last) .. "s ago")
        return true
    end
    _last_sim_event_ts[event_type] = now
    return false
end

--- 上报 SIM 状态变化事件
--- sim_changed / sim_number_updated 只使用当时就绪状态；订阅回调不得等待另一张卡。
--- @param event_type string "sim_ready" / "sim_removed" / "sim_changed" / "sim_number_updated"
--- @param extra table 附加字段
local function report_sim_event(event_type, extra)
    extra = extra or {}

    -- sim_ready / sim_number_updated 去重：同一类型 30 秒内仅上报一次
    if event_type == "sim_ready" or event_type == "sim_number_updated" then
        if _should_dedup_sim_event(event_type) then return end
    end

    -- sim_ready 和 sim_removed 是 SIM 状态变化的源头事件，无需等待
    -- sim_changed 和 sim_number_updated 依赖 SIM 已就绪才能获取完整信息
    if event_type ~= "sim_ready" and event_type ~= "sim_removed" then
        if not sim.is_ready() then
            log.warn("sim", "report_sim_event SIM not ready, reporting failure",
                "event=" .. tostring(event_type))
            local fail_payload = {
                event = "sim_event_failed",
                device_id = status.device_id(),
                ts = status.now(),
                original_event = event_type,
                sim_ready = false,
                error = "SIM not ready for event",
                sim_id = sim.get_current()
            }
            for k, v in pairs(extra) do
                fail_payload[k] = v
            end
            status.publish_event("sim_event_failed", fail_payload)
            return
        end
    end

    local carrier_code, carrier_name, cell_info = sim.get_carrier()
    local signal = sim.get_signal_info()
    local mob_stat = mobile and safe_call(mobile.status) or nil
    local payload = {
        event = event_type,
        device_id = status.device_id(),
        ts = status.now(),
        sim_id = sim.get_current(),
        imei = mobile and safe_call(mobile.imei) or nil,
        iccid = mobile and safe_call(mobile.iccid) or nil,
        imsi = mobile and safe_call(mobile.imsi) or nil,
        msisdn = sim.get_msisdn(),
        mobile_status = mob_stat,
        mobile_status_name = sim.mobile_status_name(mob_stat),
        carrier_code = carrier_code,
        carrier_name = carrier_name,
        csq = signal.csq,
        rssi = signal.rssi,
        rsrq = signal.rsrq,
        rsrp = signal.rsrp,
        snr = signal.snr
    }
    if cell_info then
        payload.cell_info = cell_info
    end
    for k, v in pairs(extra) do
        payload[k] = v
    end
    status.publish_event(event_type, payload)
end

-- ========== SIM 切换 ==========

--- 切换到指定 SIM 槽位
--- 使用事件驱动等待（SMS_READY）替代固定盲等，大幅缩短切换耗时
--- 注意：WiFi 模式下 IP_READY 已经为真，不能用作 SIM 切换完成的信号
--- 仅接受物理槽位 0 或 1，不支持自适应/AUTO 模式（与双卡轮询冲突）
--- @param target number 0 或 1
--- @return boolean ok, string|nil err
function sim.switch_sim(target)
    if target ~= 0 and target ~= 1 then return false, "invalid sim_id" end
    if not mobile or not mobile.simid then return false, "mobile.simid unavailable" end
    return sim.with_operation(function()
        local before = sim.get_current()
        if before == target and sim.is_sms_ready() then return true end
        local timeout = (config.SIM or {}).switch_timeout_ms or 60000
        if before == target then
            if sim.wait_sms_ready(timeout) then return true end
            return false, "SMS_READY timeout"
        end

        switching = true
        invalidate_ready()
        sim.clear_carrier_cache(target)
        sys.publish("SIM_SWITCH_START")
        -- pcall 支持 LuatOS 协程等待，保证所有异常路径清理切换状态。
        local ran, switched, err = pcall(function()
            local ret = mobile.simid(target)
            if ret == false then return false, "SIM switch rejected" end
            current_sim_cache = target
            local waited = 0
            while waited < timeout do
                local actual = common.safe_call(mobile.simid)
                if actual == target and sim.is_sms_ready() then return true end
                sys.wait(100)
                waited = waited + 100
            end
            return false, "SIM switch timeout"
        end)
        switching = false
        sys.publish("SIM_SWITCH_DONE")
        if not ran then
            invalidate_ready()
            log.error("sim", "switch exception", tostring(switched))
            return false, tostring(switched)
        end
        if not switched then
            log.warn("sim", "switch failed", before, target, err)
            return false, err
        end
        report_sim_event("sim_changed", {
            before_sim = before, target_sim = target, after_sim = sim.get_current()
        })
        return true
    end)
end

-- ========== SIM_IND 状态订阅 ==========

--- SIM_IND 回调：处理 SIM 卡就绪、拔出、号码获取等状态
--- @param event_type string RDY / NORDY / GET_NUMBER / SIM_WC
--- @param value any 附加参数
local function sim_ind_handler(event_type, value)
    log.info("sim", "SIM_IND", tostring(event_type), tostring(value or ""))

    if event_type == "RDY" then
        -- SIM 卡就绪：更新缓存、清除拔出标记、清除运营商缓存、上报事件
        -- 先清除缓存强制重新读取 mobile.simid()，避免读到启动初期缓存的 -1
        sim_absent = false
        sim_ready = true
        current_sim_cache = nil
        local detected = sim.get_current()
        ready_slot = detected
        if detected ~= nil then
            mark_slot_present(detected, true)
            sim.clear_carrier_cache(detected)
            msisdn_cache[detected] = nil -- 新卡就绪，清旧号码缓存等待 GET_NUMBER/重读
            log.info("sim", "SIM ready", "sim_id=" .. tostring(detected))
        else
            log.warn("sim", "SIM ready but simid unknown, mobile.simid returned nil")
        end
        report_sim_event("sim_ready")

        -- 通知 SMS 轮询任务及其他等待者 SIM 已就绪
        sys.publish("SIM_READY_EVENT")
    elseif event_type == "NORDY" then
        invalidate_ready()
        -- SIM 卡拔出或不可用
        -- 关键：如果正在主动切换 SIM（switching=true），NORDY 是由切换触发的，
        -- 不是物理拔出，不应标记旧槽位无卡或触发拔出事件。
        -- 但必须清除 sim_ready/sim_absent，否则旧卡的状态会"残留"到新槽位，
        -- 导致 switch_sim 超时后无法区分"空槽位"和"慢初始化"。
        if switching then
            log.info("sim", "NORDY during switch, clearing ready/absent for transition",
                "sim_id=" .. tostring(sim.get_current()))
            sim_ready = false
            sim_absent = true
            sim.clear_carrier_cache(sim.get_current())
            return
        end

        sim_absent = true
        sim_ready = false
        local removed_slot = sim.get_current()
        mark_slot_present(removed_slot, false)
        sim.clear_carrier_cache(removed_slot)
        log.warn("sim", "SIM not ready / removed", "sim_id=" .. tostring(removed_slot))
        report_sim_event("sim_removed")

        -- 通知 SMS 轮询任务 SIM 已拔出
        sys.publish("SIM_REMOVED_EVENT")
    elseif event_type == "GET_NUMBER" then
        -- 底层已成功读出 SIM 卡 EF_MSISDN（部分运营商会写入号码）
        -- 清除缓存强制重读，成功后写入按槽位缓存并上报
        local slot = sim.get_current()
        if slot ~= nil then
            msisdn_cache[slot] = nil
        end
        local msisdn = sim.get_msisdn()
        log.info("sim", "number retrieved", "msisdn=" .. tostring(msisdn or "?"))
        report_sim_event("sim_number_updated", { msisdn = msisdn })
    elseif event_type == "SIM_WC" then
        -- SIM 写计数器
        log.info("sim", "write counter", tostring(value))
    end
end

-- ========== GPIO 热插拔检测 ==========

--- GPIO WAKEUP6 热插拔回调
--- 参考 ref/demo/mobile/mobile_test.lua sim_hot_plug
--- @param val number 0=下降沿(插卡), 1=上升沿(拔卡)
local function sim_hot_plug_handler(val)
    if val == 0 then
        -- 插卡：退出飞行模式，让模块重新搜网
        log.info("sim", "hot-plug card inserted")
        -- 插卡后清除对应槽位的无卡标记，等待 SIM_IND RDY 确认真实在位
        -- 由于热插拔无法直接知道插入的是哪个槽位，清除所有已标记为无卡的槽位
        for s = 0, 1 do
            if slot_has_card[s] == false then
                slot_has_card[s] = nil -- 重置为未知，等待 RDY 确认
            end
        end
        if mobile and mobile.flymode then
            sim.with_operation(function()
                invalidate_ready()
                pcall(mobile.flymode, 0, true)
                sys.wait(500)
                pcall(mobile.flymode, 0, false)
                return true
            end)
        end
        -- 通知 SMS 轮询任务有卡插入，单卡模式下可唤醒并探测另一槽位
        sys.publish("SIM_HOTPLUG_INSERT_EVENT")
    else
        -- 拔卡：标记当前槽位无卡，进入飞行模式
        log.info("sim", "hot-plug card removed")
        sim_absent = true
        invalidate_ready()
        local removed = sim.get_current()
        mark_slot_present(removed, false)
        if mobile and mobile.flymode then
            pcall(mobile.flymode, 0, true)
        end
        sys.publish("SIM_REMOVED_EVENT")
    end
end

--- 配置 GPIO 热插拔检测（WAKEUP6 引脚）
local function setup_gpio_hot_plug()
    if not gpio or not gpio.WAKEUP6 then
        log.info("sim", "gpio hot-plug not supported on this hardware")
        return
    end

    -- 500ms 防抖
    gpio.debounce(gpio.WAKEUP6, 500)
    -- 上下边沿触发中断
    gpio.setup(gpio.WAKEUP6, function(val)
        if val ~= 0 then invalidate_ready() end
        sys.taskInit(sim_hot_plug_handler, val)
    end)
    log.info("sim", "gpio hot-plug enabled on WAKEUP6")
end

-- ========== 初始化与启动 ==========

--- 配置 SIM 自动恢复（参考 ref/demo/mobile/sim_switch_test.lua）
local function configure_auto_recover()
    local sim_cfg = config.SIM or {}
    if sim_cfg.auto_recover == false then
        log.info("sim", "auto_recover disabled by config")
        return
    end
    if not mobile or not mobile.setAuto then
        log.info("sim", "mobile.setAuto not supported")
        return
    end

    -- 参数：扫描间隔(ms), 超时(ms), 重试次数, 回调, 搜网间隔(ms)
    mobile.setAuto(10000, 30000, 5, nil, 30000)
    log.info("sim", "auto recover enabled")
end

function sim.start()
    if started then
        return
    end
    started = true

    -- 1. 从 fskv 恢复上次 SIM 槽位状态和运营商缓存
    restore_sim_state()

    -- 2. 配置 SIM 自动恢复
    configure_auto_recover()

    -- 3. 初始化当前 SIM 缓存
    current_sim_cache = sim.get_current()
    log.info("sim", "start", "current_sim=" .. tostring(current_sim_cache))

    -- 4. 订阅 SIM_IND 状态事件
    sys.subscribe("SIM_IND", sim_ind_handler)

    -- 5. 订阅 SMS_READY 事件：SIM 状态稳定后写入 fskv
    sys.subscribe("SMS_READY", function()
        local actual = common.safe_call(mobile and mobile.simid)
        if actual ~= nil and actual == ready_slot and sim.is_ready() then
            sms_ready_slot = actual
            observe_current_card()
            sys.publish("SIM_STATE_CHANGED")
        end
        if slot_dirty then
            persist_sim_state()
        end
    end)
    -- 兼容旧固件的 CC_IND，只允许给已经 RDY 的当前槽位标记能力就绪。
    sys.subscribe("CC_IND", function()
        if sim.is_ready() then
            sms_ready_slot = sim.get_current()
            observe_current_card()
            persist_sim_state()
        end
    end)

    -- 6. 配置 GPIO 热插拔检测
    sys.taskInit(function()
        sys.wait(3000) -- 等待系统初始化完成
        setup_gpio_hot_plug()
    end)
end

return sim
