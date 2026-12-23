-- ratelimiter.lua
-- nginx phase handlers: on_access (GCRA rate), on_header_filter (GCRA download),
-- on_body_filter (429 body swap), build_429 (response body).

local common      = require "gateway_common"
local gw_config   = require "gateway_config"
local RC          = require "ratelimit_config"

local _M = {}

-- ── helpers ───────────────────────────────────────────────────────────────────

local function is_peak_hour(peak, hour)
  if not peak then return false end
  local f, t = peak.from, peak.to
  if f == t then return false end
  if f < t then return hour >= f and hour < t end
  return hour >= f or hour < t
end

local function fmt_bytes(n)
  n = tonumber(n) or 0
  if n >= 1073741824 then return string.format("%.1f GiB", n / 1073741824)
  elseif n >= 1048576 then return string.format("%.1f MiB", n / 1048576)
  elseif n >= 1024    then return string.format("%.1f KiB", n / 1024)
  else return tostring(n) .. " B" end
end

local function fmt_window(secs)
  secs = tonumber(secs) or 0
  if secs >= 3600 then return string.format("%gh",  secs / 3600)
  elseif secs >= 60 then return string.format("%gm", secs / 60)
  else return secs .. "s" end
end

local function fmt_rate(peak_req, off_req, window)
  if peak_req == off_req then
    return string.format("%d req per %s", peak_req, fmt_window(window))
  end
  return string.format("%d/%d req per %s peak/off-peak", peak_req, off_req, fmt_window(window))
end

local function fmt_dl(peak_b, off_b, window)
  if peak_b == off_b then
    return string.format("%s per %s", fmt_bytes(peak_b), fmt_window(window))
  end
  return string.format("%s/%s per %s peak/off-peak",
    fmt_bytes(peak_b), fmt_bytes(off_b), fmt_window(window))
end

local function fmt_rule_line(r)
  local ep = (#(r.pathTemplates or {}) == 0)
    and "(all endpoints)"
    or  table.concat(r.pathTemplates, ", ")
  return string.format("    %-45s  %s  |  %s",
    ep,
    fmt_rate(r.peakMaxRequests, r.offPeakMaxRequests, r.windowSeconds),
    fmt_dl(r.peakMaxBytes, r.offPeakMaxBytes, r.dlWindowSeconds))
end

local function build_limits_block(cfg, profile_name)
  if not cfg then return "(limits not available)" end
  local lines = { "Active limits:\n", "  All users:" }
  for _, r in ipairs(cfg.global_rules) do
    table.insert(lines, fmt_rule_line(r))
  end
  if #cfg.global_rules == 0 then
    table.insert(lines, "    (none configured)")
  end
  if profile_name and cfg.profile_rules[profile_name] then
    table.insert(lines, "")
    table.insert(lines, "  Your profile [" .. profile_name .. "]:")
    for _, r in ipairs(cfg.profile_rules[profile_name]) do
      table.insert(lines, fmt_rule_line(r))
    end
  end
  return table.concat(lines, "\n")
end

local function backend_for_request(request_uri, curator_prefix)
  return (#curator_prefix > 0 and request_uri:sub(1, #curator_prefix) == curator_prefix)
    and "curator" or "public"
end

local function request_context(cfg, req_ip, path, req_username)
  local profile_name = common.match_profile(cfg.profiles, req_ip, req_username)
  local rule, match_tok = gw_config.find_rule(path, profile_name)
  return {
    profile = profile_name,
    identity = profile_name or req_ip,
    rule = rule,
    match_token = match_tok,
  }
end

local function select_limits(rule, peak)
  return peak and rule.peakMaxRequests or rule.offPeakMaxRequests,
    peak and rule.peakMaxBytes or rule.offPeakMaxBytes
end

-- ── 429 body ─────────────────────────────────────────────────────────────────

local TMPL, TITLES   -- loaded lazily on first 429

local function ensure_templates_loaded()
  if TMPL then return end
  local f = io.open("/etc/nginx/errors/429.body", "r")
  TMPL = f and f:read("*a") or "__TITLE__\nToo Many Requests\n"
  if f then f:close() end

  TITLES = {}
  local f2 = io.open("/etc/nginx/errors/429.titles", "r")
  if f2 then
    for line in f2:read("*a"):gmatch("[^\n]+") do
      if #line > 0 then table.insert(TITLES, line) end
    end
    f2:close()
  end
  if #TITLES == 0 then TITLES = { "Too Many Requests" } end
end

local function build_partial_429(cfg, profile_name)
  ensure_templates_loaded()
  return TMPL:gsub("__LIMITS_BLOCK__", build_limits_block(cfg, profile_name))
end

local function build_429(cfg, profile_name, notice)
  ensure_templates_loaded()
  local partial = gw_config.get_partial_429(profile_name, build_partial_429)
  local idx = (ngx.shared.rate_misc:incr("t429_idx", 1, 0) - 1) % #TITLES + 1
  local body = partial:gsub("__TITLE__", TITLES[idx])
  if notice then body = body .. "\n" .. notice .. "\n" end
  return body
end

-- ── GCRA ─────────────────────────────────────────────────────────────────────

local function gcra_check(dict, key, tat_now, increment, burst_gap, ttl, dict_name)
  -- Returns true (allow) or false, retry_after_secs
  local tat = dict:get(key) or 0
  local now = tat_now
  if now < tat - burst_gap then
    return false, math.ceil((tat - burst_gap) - now)
  end
  if dict:set(key, math.max(now, tat) + increment, ttl) then
    require("peer_sync").record(dict_name, key, increment, ttl)
  end
  return true
end

local function is_banned(req_ip, bans)
  return common.ip_in_cidrs(req_ip, bans)
end

-- An automatic throttle decision: one GCRA bucket per decision target, shared by every
-- client it covers (all IPs of a fingerprint, all addresses of a CIDR). The decision's own
-- rate_per_minute when it has one, else gateway.autoBan.throttle.
local function throttle_allows(key, decision)
  local throttle = RC.auto_ban and RC.auto_ban.throttle or {}
  local max_requests = throttle.max_requests or 30
  local window_seconds = throttle.window_seconds or 60
  local rate = tonumber(decision.rate_per_minute)
  if rate and rate >= 1 then
    max_requests, window_seconds = rate, 60
  end
  return gcra_check(
    ngx.shared.gateway_rl, key, ngx.now(), window_seconds / max_requests,
    (max_requests - 1) * window_seconds / max_requests, window_seconds * 2, "rl")
end

local function download_cost(max_bytes, window_seconds, content_length)
  if not content_length or content_length <= 0 then return nil end
  local byte_rate = max_bytes / window_seconds
  return content_length / byte_rate
end

-- Keep the time-dependent choice and the GCRA state transition independently
-- testable; the access handlers still provide the request's current hour/time.
_M.is_peak_hour = is_peak_hour
_M.gcra_check = gcra_check
_M.is_banned = is_banned
_M.download_cost = download_cost
_M.fmt_bytes = fmt_bytes
_M.fmt_window = fmt_window
_M.fmt_rate = fmt_rate
_M.fmt_dl = fmt_dl
_M.fmt_rule_line = fmt_rule_line
_M.build_limits_block = build_limits_block
_M.backend_for_request = backend_for_request
_M.request_context = request_context
_M.select_limits = select_limits

-- ── phase handlers ────────────────────────────────────────────────────────────

function _M.on_access()
  -- Set client IP and backend for the balancer (persists across internal redirects)
  if not ngx.ctx.sticky_client_ip then
    ngx.ctx.sticky_client_ip = common.client_ip()
  end
  local uri = ngx.var.request_uri or "/"
  local cp  = ngx.var.curator_path_prefix or ""
  ngx.ctx.sticky_backend = backend_for_request(uri, cp)

  -- internal sub-requests (e.g. cache named locations): skip rate limiting
  if ngx.req.is_internal() then return end

  local cfg = gw_config.get()
  if not cfg then return end  -- config not yet loaded, fail open

  -- CDK readers are limited by their own IP; backend pinning stays on the connecting address.
  local req_ip = common.cdk_reader_ip(ngx.ctx.sticky_client_ip, RC.trusted_proxy_cidrs)
                 or ngx.ctx.sticky_client_ip
  ngx.var.rl_client = req_ip

  -- The compiled allowlist is an explicit bypass, not a high-limit profile:
  -- these clients avoid both bans and counters and are visible in access logs.
  local fp = ngx.var.hdr_fp or ""
  local allow = cfg.allowlist or {}
  local allowlisted = common.ip_in_cidrs(req_ip, allow.cidrs or {})
  for _, target in ipairs(allow.fingerprints or {}) do
    if target == fp then allowlisted = true; break end
  end
  if allowlisted then
    ngx.ctx.rl_identity = "allowlist"
    ngx.ctx.rl_profile = nil
    ngx.var.actor = "allowlist"
    local rc_mod = require "response_cache"
    rc_mod.on_access()
    return
  end

  -- 1. ban check
  if not cfg.ban_entries and is_banned(req_ip, cfg.bans) then
    ngx.exit(403)
    return
  end

  -- Policy-store bans retain their decision metadata. Human bans remain a
  -- plain 403; a temporary automatic ban is a rate-limit response whose
  -- Retry-After points at the decision's actual expiry.
  local fingerprint_ban = cfg.ban_fingerprints and cfg.ban_fingerprints[fp]
  if type(fingerprint_ban) == "table" and fingerprint_ban.source == "auto"
      and fingerprint_ban.kind == "throttle" then
    -- Handled below after the access identity is established.
  elseif type(fingerprint_ban) == "table" and fingerprint_ban.source == "auto"
      and fingerprint_ban.kind == "ban" then
    local expires = fingerprint_ban.expires_at and common.iso_to_epoch(fingerprint_ban.expires_at)
    local retry_after = expires and math.max(1, math.ceil(expires - ngx.time())) or 60
    ngx.var.actor = "autoban"
    ngx.status = 429
    ngx.header["Content-Type"] = "text/plain; charset=utf-8"
    ngx.header["Retry-After"] = tostring(retry_after)
    ngx.say(build_429(cfg, nil, "This is a temporary automatic restriction."))
    ngx.exit(429)
    return
  elseif fingerprint_ban then
    ngx.exit(403)
    return
  end

  local cidr_ban
  for _, entry in ipairs(cfg.ban_entries or {}) do
    if entry.target and common.ip_in_cidrs(req_ip, { entry.target }) then
      if not cidr_ban or entry.source == "operator"
          or (cidr_ban.source == "auto" and entry.kind == "ban"
            and cidr_ban.kind == "throttle") then
        cidr_ban = entry
      end
    end
  end
  local cidr_throttle
  if cidr_ban and cidr_ban.source == "auto" and cidr_ban.kind == "throttle" then
    -- Handled below after the access identity is established, like a fingerprint throttle.
    cidr_throttle = cidr_ban
  elseif cidr_ban then
    if cidr_ban.source == "auto" and cidr_ban.kind == "ban" then
      local expires = cidr_ban.expires_at and common.iso_to_epoch(cidr_ban.expires_at)
      local retry_after = expires and math.max(1, math.ceil(expires - ngx.time())) or 60
      ngx.var.actor = "autoban"
      ngx.status = 429
      ngx.header["Content-Type"] = "text/plain; charset=utf-8"
      ngx.header["Retry-After"] = tostring(retry_after)
      ngx.say(build_429(cfg, nil, "This is a temporary automatic restriction."))
      ngx.exit(429)
    else
      ngx.exit(403)
    end
    return
  end

  -- 2. optional username resolution, only while a profile can match on it
  local req_username = nil
  if RC.user_resolution.enabled and cfg.needs_username then
    req_username = common.resolve_username(
      RC.user_resolution.cache_ttl,
      RC.user_resolution.url,
      RC.user_resolution.timeouts
    )
  end

  -- 3. profile match → identity key
  local path = ngx.var.uri or "/"
  local request = request_context(cfg, req_ip, path, req_username)
  local profile_name, identity = request.profile, request.identity
  local rule, match_tok = request.rule, request.match_token
  ngx.ctx.rl_identity = identity
  ngx.ctx.rl_profile  = profile_name
  ngx.var.actor       = profile_name or ""

  local throttles = {}
  if type(fingerprint_ban) == "table" and fingerprint_ban.source == "auto"
      and fingerprint_ban.kind == "throttle" then
    throttles[#throttles + 1] = { "autoban:throttle:" .. fp, fingerprint_ban }
  end
  if cidr_throttle then
    throttles[#throttles + 1] = { "autoban:throttle:cidr:" .. cidr_throttle.target, cidr_throttle }
  end
  for _, throttle in ipairs(throttles) do
    local allowed, retry_after = throttle_allows(throttle[1], throttle[2])
    ngx.var.actor = "autoban-throttle"
    if not allowed then
      ngx.status = 429
      ngx.header["Content-Type"] = "text/plain; charset=utf-8"
      ngx.header["Retry-After"] = tostring(retry_after)
      ngx.say(build_429(cfg, profile_name))
      ngx.exit(429)
      return
    end
  end

  if rule then
    local is_peak = is_peak_hour(cfg.peak, os.date("*t").hour)
    local max_req, max_bytes = select_limits(rule, is_peak)

    -- 5. GCRA rate check (fixed cost = 1 request)
    if max_req and max_req > 0 then
      local increment = rule.windowSeconds / max_req
      local burst_gap = RC.rl_burst * rule.windowSeconds
      local key       = "rl:v2:" .. identity .. ":" .. common.ep_token(match_tok)
      local ttl       = rule.windowSeconds * 2

      local allowed, retry_after = gcra_check(
        ngx.shared.gateway_rl, key, ngx.now(), increment, burst_gap, ttl, "rl")
      if not allowed then
        ngx.status = 429
        ngx.header["Content-Type"] = "text/plain; charset=utf-8"
        ngx.header["Retry-After"]  = tostring(retry_after)
        ngx.say(build_429(cfg, profile_name))
        ngx.exit(429)
        return
      end
    end

    -- 6. store download context for on_header_filter
    if max_bytes and max_bytes > 0 then
      ngx.ctx.dl_key       = "dl:v2:" .. identity .. ":" .. common.ep_token(match_tok)
      ngx.ctx.dl_max       = max_bytes
      ngx.ctx.dl_window    = rule.dlWindowSeconds
      ngx.ctx.dl_burst_gap = RC.dl_burst * rule.dlWindowSeconds
    end
  end

  -- 7. upstream set by balancer_by_lua (no action needed here)

  local rc_mod = require "response_cache"
  rc_mod.on_access()
end

function _M.on_header_filter()
  if not ngx.ctx.dl_key then return end

  local increment = download_cost(ngx.ctx.dl_max, ngx.ctx.dl_window,
    tonumber(ngx.var.upstream_http_content_length))
  if not increment then return end   -- no Content-Length → skip

  local burst_gap = ngx.ctx.dl_burst_gap
  local ttl       = ngx.ctx.dl_window * 2

  local allowed, retry_after = gcra_check(
    ngx.shared.gateway_dl, ngx.ctx.dl_key,
    ngx.now(), increment, burst_gap, ttl, "dl")

  if not allowed then
    ngx.ctx.dl_429 = true
    ngx.status     = ngx.HTTP_TOO_MANY_REQUESTS
    ngx.header["Content-Type"]   = "text/plain; charset=utf-8"
    ngx.header["Retry-After"]    = tostring(retry_after)
    ngx.header["Content-Length"] = nil
  end
end

function _M.on_body_filter()
  if not ngx.ctx.dl_429 then return end
  local cfg = gw_config.get()
  ngx.arg[1] = build_429(cfg, ngx.ctx.rl_profile)
  ngx.arg[2] = true   -- EOF
end

return _M
