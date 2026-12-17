package.loaded.util_net = nil
package.loaded.exnetif = { notify_status = function() end, set_priority_order = function() end }
cfg.NET = { network_mode = "WIFI_ONLY", watchdog_timeout_ms = 1000000000 }
http = { request = function() return { wait = function() return 200, {}, "192.0.2.1" end } end }
local calls, succeed = 0, false
socket = { LWIP_STA = 1, dft = function() return 1 end,
    localIP = function() return "192.0.2.2" end,
    sntp = function()
        calls = calls + 1
        if succeed then defer(10, function() sys.publish("NTP_UPDATE") end) end
    end }
local net = require "util_net"
net.start()
run_for(1000)
assert(calls == 0, "SNTP requested without a network")
sys.publish("IP_READY", "192.0.2.2", 1)
run_for(1)
assert(calls == 1)
run_for(39998)
assert(calls == 1, "failed SNTP retried too early")
succeed = true
run_for(12)
assert(calls == 2)
run_for(3599998)
assert(calls == 2, "successful SNTP did not wait one hour")
run_for(2)
assert(calls == 3)
sys.publish("IP_LOSE", 1)
run_for(3601000)
assert(calls == 3, "offline device kept requesting SNTP")
sys.publish("IP_READY", "192.0.2.2", 1)
run_for(20)
assert(calls == 4, "network recovery did not resume SNTP")

-- 验证 public_ip_url 可配置化：默认地址、自定义地址、以及空串/false 禁用外联查询。
local function run_public_ip_case(public_ip_url)
    tasks, subscriptions, events = {}, {}, {}
    local requested_urls = {}
    http = {
        request = function(_, url)
            requested_urls[#requested_urls + 1] = url
            return { wait = function() return 200, {}, "198.51.100.42\n" end }
        end
    }
    cfg.NET = { network_mode = "WIFI_ONLY", watchdog_timeout_ms = 1000000000, public_ip_url = public_ip_url }
    package.loaded.util_net = nil
    local net_mod = require "util_net"
    net_mod.start()
    sys.publish("IP_READY", "192.0.2.2", 1)
    run_for(10)
    return requested_urls, net_mod.get_public_ip()
end

local urls, ip = run_public_ip_case(nil)
assert(#urls == 1 and urls[1] == "https://ip.gs" and ip == "198.51.100.42", "default public_ip_url failed")

urls, ip = run_public_ip_case("https://ip.example.invalid/plain")
assert(#urls == 1 and urls[1] == "https://ip.example.invalid/plain" and ip == "198.51.100.42", "custom public_ip_url failed")

urls, ip = run_public_ip_case("")
assert(#urls == 0 and ip == nil, "empty public_ip_url still made outbound request")

urls, ip = run_public_ip_case(false)
assert(#urls == 0 and ip == nil, "false public_ip_url still made outbound request")
