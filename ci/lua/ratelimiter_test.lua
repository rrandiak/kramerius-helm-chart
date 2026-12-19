-- Run by ci/lua-cases.sh with `resty` against the real rate limiter module.
package.loaded.gateway_config = {}
package.loaded.ratelimit_config = {}
package.loaded.gateway_config.find_rule = function(path, profile)
  if path == "/document/1" and profile == "editors" then
    return { peakMaxRequests = 5 }, "/document/{id}"
  end
  if path == "/public" then return { peakMaxRequests = 2 }, "/public" end
  return nil, nil
end
local limiter = require "ratelimiter"

local failures = 0
local function check(description, ok)
  print((ok and "ok   " or "FAIL ") .. description)
  if not ok then failures = failures + 1 end
end

local dict = ngx.shared.gateway_rl
local key = "qa3-gcra:" .. ngx.md5(tostring(ngx.now()))
dict:delete(key)

local allowed = limiter.gcra_check(dict, key, 100, 10, 10, 40)
check("GCRA permits the first request", allowed == true)
allowed = limiter.gcra_check(dict, key, 100, 10, 10, 40)
check("GCRA permits requests within the burst", allowed == true)
allowed = limiter.gcra_check(dict, key, 100, 10, 10, 40)
check("GCRA denies requests beyond the burst", allowed == false)
local denied, retry = limiter.gcra_check(dict, key, 100, 10, 10, 40)
check("GCRA retry-after rounds up to the next second", denied == false and retry == 10)
local ttl = dict:ttl(key)
check("GCRA sets the counter expiry", ttl > 39 and ttl <= 40)
check("GCRA permits again after enough time", limiter.gcra_check(dict, key, 130, 10, 10, 40))

local daytime = { from = 8, to = 18 }
check("peak hours include the start hour", limiter.is_peak_hour(daytime, 8))
check("peak hours exclude the end hour", not limiter.is_peak_hour(daytime, 18))
local overnight = { from = 22, to = 6 }
check("overnight peak spans midnight", limiter.is_peak_hour(overnight, 23)
  and limiter.is_peak_hour(overnight, 2) and not limiter.is_peak_hour(overnight, 12))
check("equal peak bounds select off-peak", not limiter.is_peak_hour({ from = 8, to = 8 }, 8))

check("ban check matches CIDR ranges", limiter.is_banned("192.0.2.14", { "192.0.2.0/24" }))
check("ban check leaves addresses outside CIDR ranges", not limiter.is_banned("192.0.3.14",
  { "192.0.2.0/24" }))
check("download quota charges bytes at the configured rate",
  limiter.download_cost(1000, 10, 250) == 2.5)
check("download quota skips missing or empty content lengths",
  limiter.download_cost(1000, 10, nil) == nil and limiter.download_cost(1000, 10, 0) == nil)

check("byte formatting covers GiB, MiB, KiB and bytes",
  limiter.fmt_bytes(1073741824) == "1.0 GiB"
    and limiter.fmt_bytes(1048576) == "1.0 MiB"
    and limiter.fmt_bytes(1024) == "1.0 KiB"
    and limiter.fmt_bytes(17) == "17 B")
check("window formatting covers hours, minutes and seconds",
  limiter.fmt_window(3600) == "1h" and limiter.fmt_window(60) == "1m"
    and limiter.fmt_window(7) == "7s")
check("request limits format equal and peak/off-peak rates",
  limiter.fmt_rate(4, 4, 60) == "4 req per 1m"
    and limiter.fmt_rate(4, 2, 60) == "4/2 req per 1m peak/off-peak")
check("download limits format equal and peak/off-peak quotas",
  limiter.fmt_dl(1024, 1024, 60) == "1.0 KiB per 1m"
    and limiter.fmt_dl(2048, 1024, 3600) == "2.0 KiB/1.0 KiB per 1h peak/off-peak")
local line = limiter.fmt_rule_line({ pathTemplates = {}, peakMaxRequests = 4,
  offPeakMaxRequests = 2, windowSeconds = 60, peakMaxBytes = 1024,
  offPeakMaxBytes = 512, dlWindowSeconds = 3600 })
check("limit line names the catch-all and both quota types",
  line:find("(all endpoints)", 1, true) ~= nil
    and line:find("4/2 req per 1m peak/off-peak", 1, true) ~= nil
    and line:find("1.0 KiB/512 B per 1h peak/off-peak", 1, true) ~= nil)
check("limits block reports missing config and empty global limits",
  limiter.build_limits_block(nil) == "(limits not available)"
    and limiter.build_limits_block({ global_rules = {}, profile_rules = {} })
      :find("(none configured)", 1, true) ~= nil)
check("limits block includes profile-specific rules when present",
  limiter.build_limits_block({ global_rules = {}, profile_rules = {
    editors = { { pathTemplates = {}, peakMaxRequests = 1, offPeakMaxRequests = 1,
      windowSeconds = 60, peakMaxBytes = 0, offPeakMaxBytes = 0, dlWindowSeconds = 60 } },
  } }, "editors"):find("Your profile [editors]", 1, true) ~= nil)

check("backend selection pins curator paths and leaves public paths public",
  limiter.backend_for_request("/curator/doc", "/curator") == "curator"
    and limiter.backend_for_request("/search", "/curator") == "public"
    and limiter.backend_for_request("/search", "") == "public")
local request_cfg = { profiles = { { name = "editors", ip = "192.0.2.0/24" } } }
local request = limiter.request_context(request_cfg, "192.0.2.9", "/document/1")
check("request context selects the profile and profile rule", request.profile == "editors"
  and request.identity == "editors" and request.rule ~= nil
  and request.match_token == "/document/{id}")
request = limiter.request_context(request_cfg, "198.51.100.2", "/public")
check("request context falls back to IP identity and global rule", request.profile == nil
  and request.identity == "198.51.100.2" and request.rule ~= nil)
request = limiter.request_context(request_cfg, "198.51.100.2", "/missing")
check("request context leaves unmatched paths without a rule", request.rule == nil
  and request.match_token == nil)

local rule = { peakMaxRequests = 5, offPeakMaxRequests = 3,
  peakMaxBytes = 5000, offPeakMaxBytes = 3000 }
local peak_rate, peak_bytes = limiter.select_limits(rule, true)
local off_rate, off_bytes = limiter.select_limits(rule, false)
check("peak and off-peak selection uses the matching request and download caps",
  peak_rate == 5 and peak_bytes == 5000 and off_rate == 3 and off_bytes == 3000)

if failures > 0 then os.exit(1) end
