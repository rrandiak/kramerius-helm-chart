-- Run against the real peer_sync module in OpenResty via ci/lua-cases.sh.
local failures = 0
local function check(name, ok, detail)
  if ok then print("ok   " .. name)
  else print("FAIL " .. name .. ": " .. detail); failures = failures + 1 end
end

local stores = {}
local function dict()
  return {
    get = function(_, key) return stores[key] end,
    set = function(_, key, value) stores[key] = value; return true end,
  }
end
ngx = {
  var = { remote_addr = "10.0.0.2" },
  shared = { gateway_rl = dict(), gateway_dl = dict() },
  header = {},
  log = function() end,
  WARN = 1,
  now = function() return 100 end,
  say = function() end,
  exit = function(code) return code end,
  req = { get_method = function() return "POST" end, read_body = function() end,
    get_body_data = function() return ngx._body end },
}
package.loaded["gateway_common"] = { resolve_all = function() return {} end }
package.loaded["ratelimit_config"] = { peer_sync = {
  service = "peers", sync_interval_seconds = 2, peer_refresh_seconds = 5,
  max_batch_keys = 2, max_pending_keys = 3,
} }
local sync = require "peer_sync"

sync.record("rl", "ignored", 1, 10)
local _, single_pending = sync._state()
check("single replica records nothing", next(single_pending) == nil,
  "a charge was queued without peers")

sync._set_peers({ ["10.0.0.2"] = true })
sync.record("rl", "rate", 0.25, 30)
sync.record("rl", "rate", 0.5, 40)
local _, pending = sync._state()
check("charges for one key are merged", pending.rate and pending.rate[1] == 0.75
  and pending.rate[2] == 40 and pending.rate[3] == "rl", tostring(pending.rate))

sync.post = function() return true end
sync._drain()
local sent = {}
sync.post = function(ip, body)
  sent[#sent + 1] = { ip, require("cjson.safe").decode(body) }
  return false
end
sync.record("rl", "a", 1, 10)
sync._drain()
sync.record("rl", "a", 2, 20)
sync._drain()
sync.record("dl", "b", 2, 20)
sync._drain()
local _, _, boxes = sync._state()
check("failed peer batches merge into its outbox", #boxes["10.0.0.2"].order == 2,
  "queued " .. #boxes["10.0.0.2"].order .. " keys")
check("retries merge repeated keys without losing charges",
  boxes["10.0.0.2"].items.a[1] == 3 and boxes["10.0.0.2"].items.a[2] == 20,
  "merged charge was not preserved")
sync.record("rl", "c", 3, 30)
sync.record("rl", "d", 4, 40)
sync._drain()
check("pending queue is capped", #boxes["10.0.0.2"].order == 3,
  "queued " .. #boxes["10.0.0.2"].order .. " keys")

sync._set_peers({ ["10.0.0.2"] = true })
sync._drain() -- failed batches still remain; use a fresh peer queue for batch sizing.
sync._set_peers({ ["10.0.0.3"] = true })
sync.post = function(ip, body)
  local payload = require("cjson.safe").decode(body)
  check("sync batch respects configured cap", (function()
    local count = 0
    for _ in pairs(payload.d) do count = count + 1 end
    return count <= 2
  end)(), "batch exceeded 2 keys")
  return true
end
sync.record("rl", "e", 1, 10)
sync.record("rl", "f", 1, 10)
sync.record("rl", "g", 1, 10)
sync._drain()

sync._set_peers({ ["10.0.0.2"] = true })
ngx.var.remote_addr = "10.0.0.99"
local code = sync.handle_sync()
check("sync rejects non-peer source", code == 403, "returned " .. tostring(code))

if failures > 0 then os.exit(1) end
