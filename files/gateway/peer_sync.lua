-- Best-effort replication of GCRA charges between gateway pods. Charges are
-- additive: merging a peer's final TAT would lose requests when both pods
-- have advanced the same key independently.
local cjson = require "cjson.safe"
local common = require "gateway_common"
local RC = require "ratelimit_config"
local _M = {}

local peers, pending, outboxes = {}, {}, {}
local cfg = RC.peer_sync

local function peer_set()
  local host = cfg.service
  local ips = common.resolve_all(host, 1000, 1)
  if not ips then return end
  local own = os.getenv("POD_IP")
  local found = {}
  for _, ip in ipairs(ips) do
    if ip ~= own then found[ip] = true end
  end
  peers = found
  for ip in pairs(peers) do outboxes[ip] = outboxes[ip] or { order = {}, items = {} } end
  for ip in pairs(outboxes) do if not peers[ip] then outboxes[ip] = nil end end
end

function _M.record(dict_name, key, delta, ttl)
  if not next(peers) or (dict_name ~= "rl" and dict_name ~= "dl") then return end
  local row = pending[key]
  if row then
    row[1], row[2] = row[1] + delta, math.max(row[2], ttl)
  else
    pending[key] = { delta, ttl, dict_name }
  end
end

local function trim(queue)
  while #queue.order > cfg.max_pending_keys do
    local key = table.remove(queue.order, 1)
    queue.items[key] = nil
    ngx.log(ngx.WARN, "peer_sync: dropped oldest pending charge for ", key)
  end
end

local function drain()
  if not next(peers) then pending = {}; return end
  local rows = pending
  pending = {}
  for ip in pairs(peers) do
    local queue = outboxes[ip] or { order = {}, items = {} }
    outboxes[ip] = queue
    for key, row in pairs(rows) do
      local old = queue.items[key]
      if old then
        old[1], old[2] = old[1] + row[1], math.max(old[2], row[2])
      else
        queue.items[key] = row
        queue.order[#queue.order + 1] = key
      end
    end
    trim(queue)
  end
  for ip in pairs(peers) do
    local queue = outboxes[ip]
    while #queue.order > 0 do
      local batch, count = {}, math.min(#queue.order, cfg.max_batch_keys)
      for i = 1, count do
        local key = queue.order[i]
        batch[key] = queue.items[key]
      end
      local body = cjson.encode({ from = os.getenv("POD_IP") or "", d = batch })
      if not body or not _M.post(ip, body) then break end
      for _ = 1, count do
        local key = table.remove(queue.order, 1)
        queue.items[key] = nil
      end
    end
  end
end

function _M.post(ip, body)
  local sock = ngx.socket.tcp()
  sock:settimeouts(200, 1000, 1000)
  local ok = sock:connect(ip, 8081)
  if not ok then sock:close(); return false end
  local req = "POST /_gw/sync HTTP/1.1\r\nHost: " .. ip .. "\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\nConnection: keep-alive\r\n\r\n" .. body
  local sent = sock:send(req)
  if not sent then sock:close(); return false end
  local status = sock:receive("*l")
  local content_length = 0
  while status do
    local line = sock:receive("*l")
    if not line or line == "" or line == "\r" then break end
    local name, value = line:match("^([^:]+):%s*(.-)%s*\r?$")
    if name and name:lower() == "content-length" then
      content_length = tonumber(value) or 0
    end
  end
  if content_length > 0 then
    local _, err = sock:receive(content_length)
    if err then sock:close(); return false end
  end
  sock:setkeepalive(1000, 16)
  return status and status:match("^HTTP/1%.[01] 2%d%d") ~= nil
end

function _M.handle_sync()
  if ngx.req.get_method() ~= "POST" then
    ngx.header.allow = "POST"
    return ngx.exit(405)
  end
  local sender = ngx.var.remote_addr
  if not peers[sender] then return ngx.exit(403) end
  ngx.req.read_body()
  local body = ngx.req.get_body_data()
  if not body then
    local path = ngx.req.get_body_file()
    if path then
      local file = io.open(path, "rb")
      if file then body = file:read("*a"); file:close() end
    end
  end
  local payload = body and cjson.decode(body)
  if type(payload) ~= "table" or type(payload.d) ~= "table" then return ngx.exit(400) end
  for key, row in pairs(payload.d) do
    local delta, ttl, name
    if type(row) == "table" then delta, ttl, name = row[1], row[2], row[3] end
    local dict = name == "rl" and ngx.shared.gateway_rl or name == "dl" and ngx.shared.gateway_dl
    if type(key) == "string" and dict and tonumber(delta) and tonumber(delta) > 0 and tonumber(ttl) and tonumber(ttl) > 0 then
      local tat = dict:get(key) or 0
      if not dict:set(key, math.max(ngx.now(), tat) + delta, ttl) then
        return ngx.exit(503)
      end
    end
  end
  ngx.header.content_type = "text/plain"
  ngx.header.content_length = 3
  ngx.say("ok")
end

function _M.handle_healthz()
  ngx.header.content_type = "text/plain"
  ngx.say("ok")
end

function _M.init()
  local function refresh(premature) if not premature then peer_set() end end
  ngx.timer.at(0, refresh)
  ngx.timer.every(cfg.peer_refresh_seconds, refresh)
  ngx.timer.every(cfg.sync_interval_seconds, function(premature)
    if not premature then drain() end
  end)
end

-- Kept public for deterministic unit tests; production uses the timer above.
_M._state = function() return peers, pending, outboxes end
_M._drain = drain
_M._set_peers = function(value) peers = value end
return _M
