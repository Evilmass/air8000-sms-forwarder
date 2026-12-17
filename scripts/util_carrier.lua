--[[
@module  util_carrier
@summary 中国大陆运营商识别（基站 MCC/MNC 与 IMSI 解析）
@version 002.000.001
@date    2026.09.14
@usage
被 util_sim.lua 复用：优先通过基站信息识别当前注册运营商（含漫游场景），
基站信息不可用时回退到 IMSI 归属运营商识别。

仅识别中国大陆运营商（MCC=460）。运营商缓存与持久化由 util_sim.lua 维护，
本模块无状态、不订阅事件。
]]

local carrier = {}

-- MCC/MNC -> 运营商代码映射表
-- 仅覆盖中国大陆运营商 (MCC=460)
-- CM=中国移动, CU=中国联通, CT=中国电信, CBN=中国广电
local CARRIER_MNC_MAP = {
    ["00"] = "CM",
    ["02"] = "CM",
    ["04"] = "CM",
    ["07"] = "CM",
    ["08"] = "CM",
    ["01"] = "CU",
    ["06"] = "CU",
    ["09"] = "CU",
    ["10"] = "CU",
    ["03"] = "CT",
    ["05"] = "CT",
    ["11"] = "CT",
    ["12"] = "CT",
    ["15"] = "CBN"
}

-- 运营商代码 -> 显示名称
local CARRIER_NAMES = {
    CM = "中国移动",
    CU = "中国联通",
    CT = "中国电信",
    CBN = "中国广电",
    DEFAULT = "未知运营商"
}

--- 无法识别运营商时的显示名称
carrier.DEFAULT_NAME = CARRIER_NAMES.DEFAULT

--- 运营商代码 -> 显示名称
--- @param code string|nil "CM"/"CU"/"CT"/"CBN"
--- @return string 显示名称，未知代码返回 DEFAULT_NAME
function carrier.name(code)
    return CARRIER_NAMES[code] or CARRIER_NAMES.DEFAULT
end

--- 根据 MCC/MNC 字符串识别运营商代码
--- @param mcc string|number 移动国家代码（中国大陆=460）
--- @param mnc string|number 移动网络代码（2-3位，需前导零补齐到2位）
--- @return string|nil carrier_code "CM"/"CU"/"CT"/"CBN"
function carrier.identify(mcc, mnc)
    local mcc_str = tostring(mcc or "")
    if mcc_str ~= "460" then
        return nil -- 仅识别中国大陆运营商
    end
    local mnc_str = tostring(mnc or "")
    -- MNC 补齐到至少 2 位（如 "0" -> "00", "15" -> "15"）
    if #mnc_str < 2 then
        mnc_str = "0" .. mnc_str
    end
    return CARRIER_MNC_MAP[mnc_str]
end

--- 从基站信息中解析当前注册的运营商
--- 通过 mobile.getCellInfo() 获取服务小区 MCC/MNC 进行识别
--- 注意：mobile.getCellInfo() 依赖 CELL_INFO_UPDATE 事件或 mobile.reqCellInfo()
--- 先触发。如果未曾触发，可能返回空表，此时应回退到 IMSI 方式。
--- @return string|nil carrier_code, string|nil carrier_name, table|nil cell_info
function carrier.from_cell()
    if not mobile or not mobile.getCellInfo then
        return nil, nil, nil
    end

    local ok, cells = pcall(mobile.getCellInfo)
    if not ok or type(cells) ~= "table" or #cells == 0 then
        return nil, nil, nil
    end

    -- 第一个小区为当前服务小区
    local serving = cells[1]
    if not serving or not serving.mcc then
        return nil, nil, nil
    end

    local code = carrier.identify(serving.mcc, serving.mnc)
    local name = carrier.name(code)
    return code, name, serving
end

--- 从 IMSI 中解析归属运营商（不依赖网络注册，纯 SIM 卡信息）
--- IMSI 格式：MCC(3位) + MNC(2-3位) + MSIN(剩余位)
--- 中国大陆 MCC = 460，MNC 2 位为主（部分移动号段为 3 位）
--- @return string|nil carrier_code, string|nil carrier_name
function carrier.from_imsi()
    if not mobile or not mobile.imsi then
        return nil, nil
    end

    local ok, imsi = pcall(mobile.imsi)
    if not ok or not imsi or imsi == "" then
        return nil, nil
    end

    local imsi_str = tostring(imsi)
    -- IMSI 至少需要 MCC(3) + MNC(2) = 5 位
    if #imsi_str < 5 then
        return nil, nil
    end

    local mcc = imsi_str:sub(1, 3)
    -- 先尝试 2 位 MNC（中国运营商标准）
    local mnc_2 = imsi_str:sub(4, 5)
    local code = carrier.identify(mcc, mnc_2)
    if code then
        return code, carrier.name(code)
    end

    -- 再尝试 3 位 MNC（中国移动部分号段 46007 等）
    if #imsi_str >= 6 then
        local mnc_3 = imsi_str:sub(4, 6)
        code = carrier.identify(mcc, mnc_3)
        if code then
            return code, carrier.name(code)
        end
    end

    return nil, nil
end

return carrier
