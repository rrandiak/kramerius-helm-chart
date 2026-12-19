-- body_filter: store small responses in lua_shared_dict when gateway_mem_cache ctx is set.
local cjson = require "cjson.safe"

local _M = {}

-- Decide whether body bytes should be accumulated. Kept separate from the
-- body_filter adapter so the threshold and status rules can be tested directly.
function _M.accumulation_action(ctx, status)
  if not ctx or not ctx.rule then return "ignore" end
  if status ~= 200 then return "discard" end
  if (ctx.hits or 0) < (ctx.rule.minHits or 2) then return "wait" end
  return "accumulate"
end

-- Store an eligible completed body. Headers from hop-by-hop framing are not
-- replayable; the response body and ordinary headers are shared until rule TTL.
function _M.store_response(ctx, body, headers, max_bytes, dict)
  if #body > max_bytes or not dict then return false end
  local hop = {}
  for k, v in pairs(headers) do
    if type(k) == "string" and type(v) == "string" then
      local lk = k:lower()
      if lk ~= "connection" and lk ~= "transfer-encoding" and lk ~= "content-length" then
        hop[k] = v
      end
    end
  end
  local doc = { status = 200, headers = hop, body = body }
  local ok, err = dict:set(ctx.key, cjson.encode(doc), ctx.rule.ttl or 60)
  if not ok then
    ngx.log(ngx.WARN, "gateway_cache_mem:set failed: ", err or "unknown")
  end
  return ok
end

function _M.append_chunk(ctx, chunk)
  if ctx.gateway_mem_body_accum == nil then
    ctx.gateway_mem_body_accum = {}
  end
  if chunk and #chunk > 0 then
    table.insert(ctx.gateway_mem_body_accum, chunk)
  end
  return ctx.gateway_mem_body_accum
end

function _M.is_final_chunk(eof)
  return eof
end

local function filter()
  local ctx = ngx.ctx.gateway_mem_cache
  local st = ngx.status or 0
  local action = _M.accumulation_action(ctx, st)
  if action == "ignore" then return end
  if action == "discard" then
    ngx.ctx.gateway_mem_cache = nil
    ngx.ctx.gateway_mem_body_accum = nil
    return
  end
  if action == "wait" then return end

  local cfg = require "cache_config"
  local max_b = (cfg.memory or {}).maxEntryBytes or 2097152

  local chunk, eof = ngx.arg[1], ngx.arg[2]
  local parts = _M.append_chunk(ngx.ctx, chunk)
  if not _M.is_final_chunk(eof) then
    return
  end

  local body = table.concat(parts)
  local dmem = ngx.shared.gateway_cache_mem
  if not _M.store_response(ctx, body, ngx.header, max_b, dmem) then
    ngx.ctx.gateway_mem_cache = nil
    ngx.ctx.gateway_mem_body_accum = nil
    return
  end
  ngx.ctx.gateway_mem_cache = nil
  ngx.ctx.gateway_mem_body_accum = nil
end

_M.filter = filter
return _M
