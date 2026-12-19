-- gateway_config.lua
-- Worker-local Redis config polling for gateway rate limiting.
-- Polls every RC.poll_secs; only re-reads gw:state when gw:version changes.

local common = require "gateway_common"
local RC     = require "ratelimit_config"
local redis  = require "resty.redis"
local cjson  = require "cjson.safe"
local sticky = require "sticky_balancer"

local _M = {}

local _cache        = nil   -- preprocessed config table
local _last_version = nil
local _body_cache   = {}    -- { profile_name|"" → partial 429 body (no __TITLE__) }

-- ── Redis connection ──────────────────────────────────────────────────────────

local function redis_connect()
  local r = redis:new()
  r:set_timeout(1000)
  -- Resolve first: set_timeout() does not bound cosocket name resolution, which falls back to
  -- nginx's resolver_timeout (30s by default). Same reason gateway_common resolves its own host.
  local addr = common.resolve_host(RC.redis.host)
  if not addr then
    ngx.log(ngx.WARN, "gateway_config: cannot resolve redis host ", RC.redis.host)
    return nil
  end
  local ok, err = r:connect(addr, RC.redis.port)
  if not ok then
    ngx.log(ngx.WARN, "gateway_config: redis connect failed: ", err)
    return nil
  end
  if RC.redis.password and RC.redis.password ~= "" then
    local res, auth_err = r:auth(RC.redis.password)
    if not res then
      ngx.log(ngx.WARN, "gateway_config: redis auth failed: ", auth_err)
      r:close()
      return nil
    end
  end
  return r
end

-- ── preprocessing ─────────────────────────────────────────────────────────────

function _M.preprocess(raw)
  if RC.policy_store then
    local bans = {}
    for _, item in ipairs((raw.bans or {}).cidrs or {}) do table.insert(bans, item) end
    local fingerprints = {}
    for _, item in ipairs((raw.bans or {}).fingerprints or {}) do
      table.insert(fingerprints, item)
    end
    bans = common.active_bans(bans, ngx.time())
    fingerprints = common.active_bans(fingerprints, ngx.time())
    local ban_targets = {}
    for _, item in ipairs(bans) do ban_targets[#ban_targets + 1] = item.target end
    local fingerprint_bans = {}
    local function priority(item)
      if item.source == "operator" then return 3 end
      if item.kind == "ban" then return 2 end
      return 1
    end
    for _, item in ipairs(fingerprints) do
      local old = fingerprint_bans[item.target]
      if not old or priority(item) > priority(old) then
        fingerprint_bans[item.target] = item
      end
    end
    local allow = raw.allowlist or {}
    return {
      peak = raw.peak, bans = ban_targets, ban_entries = bans,
      ban_fingerprints = fingerprint_bans, profiles = raw.profiles or {},
      global_rules = raw.global_rules or {}, profile_rules = raw.profile_rules or {},
      needs_username = raw.needs_username or false,
      allowlist = { cidrs = allow.cidrs or {}, fingerprints = allow.fingerprints or {} },
    }
  end
  local cfg = {
    peak          = raw.peak,
    -- Expiry is applied here, on every poll, so it does not depend on the
    -- management client being up: a ban stops at most one poll after it expires.
    bans          = common.active_ban_targets(raw.bans, ngx.time()),
    profiles      = raw.users or {},
    global_rules  = {},
    profile_rules = {},
  }
  cfg.needs_username = common.profiles_use_username(cfg.profiles)
  for _, r in ipairs(raw.rules or {}) do
    local lua_rule = {
      pathTemplates      = r.endpoints or {},
      windowSeconds      = r.rl_window,
      peakMaxRequests    = r.rl_peak,
      offPeakMaxRequests = r.rl_off,
      dlWindowSeconds    = r.dl_window,
      peakMaxBytes       = r.dl_peak,
      offPeakMaxBytes    = r.dl_off,
    }
    if not r.user_refs or #r.user_refs == 0 then
      table.insert(cfg.global_rules, lua_rule)
    else
      for _, uref in ipairs(r.user_refs) do
        cfg.profile_rules[uref] = cfg.profile_rules[uref] or {}
        table.insert(cfg.profile_rules[uref], lua_rule)
      end
    end
  end
  return cfg
end

-- ── polling ───────────────────────────────────────────────────────────────────

function _M.poll(premature)
  if premature then return end

  local r = redis_connect()
  if not r then return end

  local version_key = RC.policy_store and "gw:snapshot:version" or "gw:version"
  local state_key = RC.policy_store and "gw:snapshot" or "gw:state"
  local ver, ver_err = r:get(version_key)
  if not ver or ver == ngx.null then
    if ver_err then
      ngx.log(ngx.WARN, "gateway_config: GET ", version_key, ": ", ver_err)
    end
    r:close()
    return
  end

  if ver == _last_version then
    r:close()
    return
  end

  local raw_json, state_err = r:get(state_key)
  r:close()

  if not raw_json or raw_json == ngx.null then
    if state_err then
        ngx.log(ngx.WARN, "gateway_config: GET ", state_key, ": ", state_err)
    end
    return
  end

  local ok, state = pcall(cjson.decode, raw_json)
  if not ok or type(state) ~= "table" then
    ngx.log(ngx.WARN, "gateway_config: JSON decode failed")
    return
  end

  _last_version = ver
  _cache        = _M.preprocess(state)
  _body_cache   = {}
end

function _M.init()
  ngx.timer.at(0, _M.poll)
  ngx.timer.every(RC.poll_secs, _M.poll)

  -- Load balancer: register backends and start DNS refresh.
  -- Always active (required for headless services); session_affinity.enabled
  -- controls whether selection uses sticky hashing or round-robin.
  local sa = RC.session_affinity or {}
  for _, b in ipairs(sa.backends or {}) do
    sticky.add_backend(b.name, b.dns_name, b.port, b.fallback)
  end
  sticky.init(sa.enabled ~= false, sa.refresh_interval)
end

-- ── public API ────────────────────────────────────────────────────────────────

-- Returns the current preprocessed config, or nil if not yet loaded.
-- Callers must handle nil (fail open — do not rate limit).
function _M.get()
  return _cache
end

-- Returns (rule, match_token) for path and profile, or (nil, nil).
-- Tries per-profile rules first, then global rules.
function _M.find_rule(path, profile_name)
  if not _cache then return nil, nil end
  if profile_name and _cache.profile_rules[profile_name] then
    local rule, tok = common.pick_rule(path, _cache.profile_rules[profile_name])
    if rule then return rule, tok end
  end
  return common.pick_rule(path, _cache.global_rules)
end

-- Returns and caches a partially-rendered 429 body (__LIMITS_BLOCK__ substituted,
-- __TITLE__ left as placeholder). Cache cleared on config change.
function _M.get_partial_429(profile_name, build_fn)
  local ck = profile_name or ""
  if not _body_cache[ck] then
    _body_cache[ck] = build_fn(_cache, profile_name)
  end
  return _body_cache[ck]
end

return _M
