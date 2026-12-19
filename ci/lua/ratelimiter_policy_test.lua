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
}
package.loaded["response_cache"] = { on_access = function() end }
ngx = {
  var = { remote_addr = "192.0.2.44", request_uri = "/test", uri = "/test", curator_path_prefix = "", hdr_fp = "0123456789abcdef0123456789abcdef" },
  ctx = {}, shared = { rate_misc = { incr = function() return 1 end } },
  req = { is_internal = function() return false end, get_headers = function() return {} end },
  exit = function(code) ngx.exited = code end,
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

if failures > 0 then os.exit(1) end
