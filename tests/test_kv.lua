local kv = require "util_kv"
local payload = { content = string.rep("短信", 2200) }
assert(kv.save("queue", payload))
assert(kv.load("queue").content == payload.content)
fail_write = function(key) return key:match(":meta$") end
assert(not kv.save("queue", { content = "replacement" }))
assert(kv.load("queue").content == payload.content, "failed commit replaced previous snapshot")
fail_write = nil
storage.legacy = { content = "legacy" }
assert(kv.load("legacy").content == "legacy")
local legacy = kv.load("legacy")
assert(kv.save("legacy", legacy))
assert(storage.legacy == nil)
local manifest = storage["queue:meta"]
storage["queue:" .. manifest.bank .. ":1"] = nil
local _, valid = kv.load("queue", {})
assert(not valid, "missing shard must be visible to caller")
local status = require "util_status"
local first = status.message_id("test")
package.loaded.util_status = nil
local second = require("util_status").message_id("test")
assert(first ~= second, "sequence reused after reboot")
local old_get = fskv.get
fskv.get = function() error("flash unavailable") end
assert(select(2, kv.load("queue", {})) == false, "read error silently became missing key")
package.loaded.util_status = nil
local before = writes
assert(require("util_status").message_id("test"):find("volatile"))
assert(writes == before, "unreadable sequence was overwritten")
fskv.get = old_get
