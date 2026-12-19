-- crowdsec_bans.lua
-- Enforcement of CrowdSec ban decisions at the gateway edge.
--
-- Decisions are not fetched from the CrowdSec LAPI here. A single syncer process
-- (sidecar of the LAPI Deployment) owns the decisions-stream cursor and publishes a
-- full snapshot to Redis; every OpenResty worker mirrors that snapshot into the
-- crowdsec_bans shared dict and answers lookups from memory.
--
-- Three consequences of that split, all deliberate:
--   * the stream cursor lives in exactly one place, so the gateway stays
--     horizontally scalable — each pod converges on the same snapshot on its own,
--     with no coordination between replicas;
--   * a /32 decision costs one shared-dict lookup regardless of blocklist size,
--     which matters because community blocklists run to tens of thousands of entries;
--   * the operator-curated ban list in gw:state is left completely alone. It is
--     audited via gw:removed_bans and must never be rewritten by machine decisions.

local common = require "gateway_common"
local CS     = require "crowdsec_config"
local cjson  = require "cjson.safe"
local redis  = require "resty.redis"

local _M = {}

local DICT = ngx.shared.crowdsec_bans

-- Reserved keys. Real entries are prefixed "ip:", so they can never collide.
local K_VERSION = "meta:version"   -- snapshot version currently materialised in DICT
local K_RANGES  = "meta:ranges"    -- JSON list of CIDR decisions (normally tiny)
local K_LOCK    = "meta:rebuild"   -- ensures one worker rebuilds per new snapshot

local _ranges     = {}    -- worker-local decode of K_RANGES
local _ranges_ver = nil

-- ── ip helpers ────────────────────────────────────────────────────────────────
-- Deliberately local rather than reused from gateway_common: that module keeps its
-- equivalents private, and this feature is meant to be removable without editing
-- any file the rate limiter depends on.

local function ip_to_int(ip)
  local o1, o2, o3, o4 = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not o1 then return nil end
  o1, o2, o3, o4 = tonumber(o1), tonumber(o2), tonumber(o3), tonumber(o4)
  if o1 > 255 or o2 > 255 or o3 > 255 or o4 > 255 then return nil end
  return o1 * 16777216 + o2 * 65536 + o3 * 256 + o4
end

local function ip_in_cidr(ip_int, cidr)
  local net, mask_len = cidr:match("^(.+)/(%d+)$")
  if not net then return false end
  local net_int = ip_to_int(net)
  local bits    = tonumber(mask_len)
  if not net_int or not bits or bits < 0 or bits > 32 then return false end
  local shift = 2 ^ (32 - bits)
  return math.floor(ip_int / shift) == math.floor(net_int / shift)
end

-- ── redis ─────────────────────────────────────────────────────────────────────

local function redis_connect()
  local r = redis:new()
  r:set_timeout(CS.redis.timeout_ms)
  local ok, err = r:connect(CS.redis.host, CS.redis.port)
  if not ok then
    ngx.log(ngx.WARN, "crowdsec_bans: redis connect failed: ", err)
    return nil
  end
  if CS.redis.password and CS.redis.password ~= "" then
    local res, auth_err = r:auth(CS.redis.password)
    if not res then
      ngx.log(ngx.WARN, "crowdsec_bans: redis auth failed: ", auth_err)
      r:close()
      return nil
    end
  end
  return r
end

-- ── snapshot materialisation ──────────────────────────────────────────────────

local function clear()
  -- flush_all only marks entries expired; flush_expired reclaims their memory, so
  -- repeated blocklist churn does not slowly starve the dict.
  DICT:flush_all()
  DICT:flush_expired()
end

local function rebuild(version, payload)
  local snap = cjson.decode(payload)
  if type(snap) ~= "table" then
    ngx.log(ngx.ERR, "crowdsec_bans: snapshot is not valid JSON, keeping previous state")
    return false
  end

  clear()

  local stored, evicted = 0, 0
  for _, ip in ipairs(snap.ips or {}) do
    local ok, _, forcible = DICT:set("ip:" .. ip, true)
    if ok then
      stored = stored + 1
      if forcible then evicted = evicted + 1 end
    end
  end

  local ranges = snap.ranges or {}
  DICT:set(K_RANGES, cjson.encode(ranges))
  DICT:set(K_VERSION, version)

  if evicted > 0 then
    -- Never silent: an undersized dict means bans are being dropped at random.
    ngx.log(ngx.ERR, "crowdsec_bans: shared dict too small — ", evicted,
            " entries evicted while loading ", stored,
            " addresses. Raise crowdsec.luaSharedDict.bans or lower crowdsec.sync.maxDecisions.")
  end

  ngx.log(ngx.INFO, "crowdsec_bans: snapshot ", version, " loaded — ",
          stored, " addresses, ", #ranges, " ranges")
  return true
end

local function poll(premature)
  if premature then return end

  local r = redis_connect()
  if not r then return end

  local version, err = r:get(CS.keys.version)
  if not version then
    ngx.log(ngx.WARN, "crowdsec_bans: version read failed: ", err)
    r:close()
    return
  end

  if version == ngx.null then
    -- The syncer publishes both keys with a TTL. Their absence means it stopped
    -- refreshing them, so we drop the blocklist and fail open rather than enforce
    -- a frozen one indefinitely.
    if DICT:get(K_VERSION) then
      ngx.log(ngx.WARN, "crowdsec_bans: snapshot expired, releasing all bans (fail-open)")
      clear()
    end
    r:set_keepalive(CS.redis.keepalive_ms, CS.redis.pool_size)
    return
  end

  if version == DICT:get(K_VERSION) then
    r:set_keepalive(CS.redis.keepalive_ms, CS.redis.pool_size)
    return
  end

  -- One worker per snapshot does the work; the rest pick it up from the dict.
  if not DICT:add(K_LOCK, true, 60) then
    r:set_keepalive(CS.redis.keepalive_ms, CS.redis.pool_size)
    return
  end

  local payload, perr = r:get(CS.keys.snapshot)
  r:set_keepalive(CS.redis.keepalive_ms, CS.redis.pool_size)

  if payload and payload ~= ngx.null then
    rebuild(version, payload)
  else
    ngx.log(ngx.WARN, "crowdsec_bans: snapshot read failed: ", perr or "missing")
  end

  DICT:delete(K_LOCK)
end

-- ── lookup ────────────────────────────────────────────────────────────────────

local function ranges_for_current_version()
  local ver = DICT:get(K_VERSION)
  if ver ~= _ranges_ver then
    local raw = DICT:get(K_RANGES)
    _ranges     = raw and cjson.decode(raw) or {}
    if type(_ranges) ~= "table" then _ranges = {} end
    _ranges_ver = ver
  end
  return _ranges
end

local function is_banned(ip)
  if DICT:get("ip:" .. ip) then return true end

  local ranges = ranges_for_current_version()
  if #ranges == 0 then return false end

  local ip_int = ip_to_int(ip)
  if not ip_int then return false end
  for _, cidr in ipairs(ranges) do
    if ip_in_cidr(ip_int, cidr) then return true end
  end
  return false
end

-- ── public API ────────────────────────────────────────────────────────────────

function _M.init()
  local ok, err = ngx.timer.every(CS.poll_secs, poll)
  if not ok then
    ngx.log(ngx.ERR, "crowdsec_bans: failed to start poll timer: ", err)
    return
  end
  -- Load once immediately so a fresh worker does not serve a poll interval unprotected.
  ngx.timer.at(0, poll)
end

function _M.check()
  -- Internal sub-requests (cache named locations) already passed the check.
  if ngx.req.is_internal() then return end

  local ip = common.client_ip()
  if not is_banned(ip) then return end

  ngx.log(ngx.WARN, "crowdsec_bans: denied ", ip)
  ngx.status = ngx.HTTP_FORBIDDEN
  ngx.header["Content-Type"] = "text/plain; charset=utf-8"
  ngx.say(CS.ban_message)
  return ngx.exit(ngx.HTTP_FORBIDDEN)
end

return _M
