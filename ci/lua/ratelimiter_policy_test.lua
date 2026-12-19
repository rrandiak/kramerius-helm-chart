-- Policy snapshot request-path cases against the real common/ratelimiter modules.
local checks, failures = 0, 0
local function check(label, ok)
  checks = checks + 1
  print((ok and "ok   " or "FAIL ") .. label)
  if not ok then failures = failures + 1 end
end

local current
package.loaded["ratelimit_config"] = {
  trusted_proxy_cidrs = {}, user_resolution = { enabled = false },
  rl_burst = 0.5, dl_burst = 0.5,
}
package.loaded["gateway_config"] = {
  get = function() return current end,
  find_rule = function() return nil, nil end,
  get_partial_429 = function(profile_name, build_fn) return build_fn(current, profile_name) end,
}
package.loaded["response_cache"] = { on_access = function() end }
local counters, now = {}, 100
local function dict()
  return {
    get = function(_, key) return counters[key] end,
    set = function(_, key, value) counters[key] = value; return true end,
  }
end
ngx = {
  var = { remote_addr = "192.0.2.44", request_uri = "/test", uri = "/test", curator_path_prefix = "", hdr_fp = "0123456789abcdef0123456789abcdef" },
  ctx = {}, shared = { rate_misc = { incr = function() return 1 end }, gateway_rl = dict() },
  header = {},
  time = function() return now end, now = function() return now end,
  req = { is_internal = function() return false end, get_headers = function() return {} end },
  exit = function(code) ngx.exited = code end,
  say = function(body) ngx.body = body end,
  log = function() end,
}
local ratelimiter = require "ratelimiter"

local function request(cfg)
  current, ngx.exited = cfg, nil
  ngx.ctx, ngx.var.actor, ngx.var.rl_client = {}, "", ""
  ratelimiter.on_access()
  return ngx.var.actor, ngx.exited
end

local actor, status = request({
  bans = { "192.0.2.0/24" }, ban_fingerprints = {},
  allowlist = { cidrs = { "192.0.2.0/24" }, fingerprints = {} },
  profiles = {}, global_rules = {}, profile_rules = {},
})
check("CIDR allowlist skips a CIDR ban and rate path", actor == "allowlist" and status == nil)

actor, status = request({
  bans = {}, ban_fingerprints = {},
  allowlist = { cidrs = {}, fingerprints = { "0123456789abcdef0123456789abcdef" } },
  profiles = {}, global_rules = {}, profile_rules = {},
})
check("fingerprint allowlist sets the access-log actor", actor == "allowlist" and status == nil)

actor, status = request({
  bans = {}, ban_fingerprints = { ["0123456789abcdef0123456789abcdef"] = true },
  allowlist = { cidrs = {}, fingerprints = {} },
  profiles = {}, global_rules = {}, profile_rules = {},
})
check("fingerprint ban returns 403", status == 403)

actor, status = request({
  bans = { "192.0.2.0/24" }, ban_fingerprints = {},
  allowlist = { cidrs = {}, fingerprints = {} },
  profiles = {}, global_rules = {}, profile_rules = {},
})
check("CIDR ban still returns 403", status == 403)

actor, status = request({
  bans = { "192.0.2.0/24" }, ban_entries = {
    { target = "192.0.2.0/24", source = "auto", kind = "ban",
      expires_at = "1970-01-01T00:03:20Z" },
  }, ban_fingerprints = {}, allowlist = { cidrs = {}, fingerprints = {} },
  profiles = {}, global_rules = {}, profile_rules = {},
})
check("automatic CIDR ban returns 429 with Retry-After and temporary notice",
  status == 429 and actor == "autoban" and ngx.header["Retry-After"] == "100"
    and ngx.body:find("temporary automatic restriction", 1, true) ~= nil)

actor, status = request({
  bans = {}, ban_entries = {},
  ban_fingerprints = { [ngx.var.hdr_fp] = {
    target = ngx.var.hdr_fp, source = "auto", kind = "ban",
    expires_at = "1970-01-01T00:03:20Z",
  } }, allowlist = { cidrs = {}, fingerprints = {} },
  profiles = {}, global_rules = {}, profile_rules = {},
})
check("automatic fingerprint ban returns 429", status == 429 and actor == "autoban")

local throttle = {
  bans = {}, ban_entries = {},
  ban_fingerprints = { [ngx.var.hdr_fp] = {
    target = ngx.var.hdr_fp, source = "auto", kind = "throttle",
  } }, allowlist = { cidrs = {}, fingerprints = {} },
  profiles = {}, global_rules = {}, profile_rules = {},
}
package.loaded.ratelimit_config.auto_ban = { throttle = { max_requests = 2, window_seconds = 60 } }
actor, status = request(throttle)
local other_fp = ngx.var.hdr_fp
ngx.var.hdr_fp = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
local other_cfg = {
  bans = {}, ban_entries = {}, ban_fingerprints = {},
  allowlist = { cidrs = {}, fingerprints = {} }, profiles = {},
  global_rules = {}, profile_rules = {},
}
local other_actor, other_status = request(other_cfg)
ngx.var.hdr_fp = other_fp
actor, status = request(throttle)
local throttle_status = status
actor, status = request(throttle)
check("fingerprint throttle allows its configured burst then returns 429; other fingerprint passes",
  throttle_status == nil and status == 429 and actor == "autoban-throttle"
    and other_status == nil and other_actor == "")

if failures > 0 then os.exit(1) end
