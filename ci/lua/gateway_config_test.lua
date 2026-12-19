-- Drive the real poll callback with a deterministic Redis client.
local failures = 0
local function check(description, ok)
  print((ok and "ok   " or "FAIL ") .. description)
  if not ok then failures = failures + 1 end
end

local common = require "gateway_common"
local resolve_ok = true
common.resolve_host = function(host) return resolve_ok and host or nil end
package.loaded.gateway_common = common
local connect_ok, auth_ok = true, true
local configured_timeout, auth_called
package.loaded.ratelimit_config = { redis = { host = "127.0.0.1", port = 6379,
  password = "test-password" },
  poll_secs = 30, session_affinity = { enabled = false, backends = {} } }
package.loaded.sticky_balancer = { init = function() end }

local version, state, version_error = "1", nil, nil
package.loaded["resty.redis"] = { new = function()
  return {
    set_timeout = function(_, timeout) configured_timeout = timeout end,
    connect = function() return connect_ok end,
    auth = function(_, password) auth_called = password; return auth_ok end,
    get = function(_, key)
      if key == "gw:version" then return version, version_error end
      return state
    end,
    close = function() end,
  }
end }

local config = require "gateway_config"
local function poll() config.poll(false) end
state = [[{"peak":{"from":8,"to":18},"users":[{"name":"editors","username":"ada"}],
  "bans":[{"target":"192.0.2.1/32"},{"target":"192.0.2.2/32",
    "expires_at":"2000-01-01T00:00:00Z"}],
  "rules":[{"endpoints":["/first"],"rl_window":60,"rl_peak":4,"rl_off":2,
    "dl_window":300,"dl_peak":1000,"dl_off":500},
    {"endpoints":[],"user_refs":["editors"],"rl_window":30,"rl_peak":3,"rl_off":1,
    "dl_window":60,"dl_peak":200,"dl_off":100}]}]]
poll()
local cfg = config.get()
check("poll preprocesses peak hours and detects username profiles", cfg.peak.from == 8
  and cfg.needs_username == true)
check("Redis connection applies timeout and configured authentication",
  configured_timeout == 1000 and auth_called == "test-password")
check("poll keeps permanent bans and filters expired bans", #cfg.bans == 1
  and cfg.bans[1] == "192.0.2.1/32")
check("global rules preserve source order and map quota fields", #cfg.global_rules == 1
  and cfg.global_rules[1].peakMaxRequests == 4 and cfg.global_rules[1].offPeakMaxBytes == 500)
check("profile rules preserve source order and map endpoint templates", #cfg.profile_rules.editors == 1
  and #cfg.profile_rules.editors[1].pathTemplates == 0)
check("profile rule takes priority over global rule", config.find_rule("/first", "editors")
  == cfg.profile_rules.editors[1])
check("global rule is used when profile has no matching path", config.find_rule("/first", "other")
  == cfg.global_rules[1])

local before = cfg
version = "1"
state = "not valid JSON"
poll()
check("same version does not replace loaded config", config.get() == before)
version, version_error = nil, "redis unavailable"
poll()
check("Redis version error keeps the previous config", config.get() == before)
version_error, version, state = nil, "2", [[{"users":[],"rules":[],"bans":[]}]]
resolve_ok = false
poll()
check("Redis DNS failure keeps the previous config", config.get() == before)
resolve_ok, connect_ok = true, false
poll()
check("Redis connection failure keeps the previous config", config.get() == before)
connect_ok, auth_ok = true, false
poll()
check("Redis authentication failure keeps the previous config", config.get() == before)
auth_ok = true
poll()
check("a new version replaces the previous config", config.get() ~= before
  and #config.get().global_rules == 0)

package.loaded.ratelimit_config.policy_store = true
config.get = function() return nil end
local policy = config.preprocess({
  bans = {
    cidrs = {
      { target = "198.51.100.1/32", source = "auto", kind = "ban",
        expires_at = "2099-01-01T00:00:00Z" },
      { target = "198.51.100.2/32", source = "operator", kind = "ban",
        expires_at = "2000-01-01T00:00:00Z" },
    },
    fingerprints = {
      { target = "0123456789abcdef0123456789abcdef", source = "auto",
        kind = "throttle", expires_at = "2099-01-01T00:00:00Z" },
    },
  },
})
check("policy snapshot keeps active ban metadata and filters expired entries",
  #policy.ban_entries == 1 and policy.ban_entries[1].source == "auto"
    and policy.ban_fingerprints["0123456789abcdef0123456789abcdef"].kind == "throttle"
    and #policy.bans == 1)

if failures > 0 then os.exit(1) end
