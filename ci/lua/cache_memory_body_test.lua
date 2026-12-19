-- Exercise the body filter's decisions and storage helper without body_filter context.
local memory_body = require "cache_memory_body"
local cjson = require "cjson.safe"

local failures = 0
local function check(description, ok)
  print((ok and "ok   " or "FAIL ") .. description)
  if not ok then failures = failures + 1 end
end

check("missing context is ignored", memory_body.accumulation_action(nil, 200) == "ignore")
check("context without a rule is ignored", memory_body.accumulation_action({ hits = 2 }, 200) == "ignore")
check("non-200 responses are discarded", memory_body.accumulation_action({ rule = {} }, 404) == "discard")
check("response below minHits waits", memory_body.accumulation_action({ hits = 1,
  rule = { minHits = 2 } }, 200) == "wait")
check("response at minHits is accumulated", memory_body.accumulation_action({ hits = 2,
  rule = { minHits = 2 } }, 200) == "accumulate")
check("missing hits use the default threshold", memory_body.accumulation_action({ rule = {} }, 200) == "wait")
check("body chunks append, ignore empty chunks and join in order", (function()
  local ctx = {}
  local parts = memory_body.append_chunk(ctx, "first")
  memory_body.append_chunk(ctx, "")
  memory_body.append_chunk(ctx, nil)
  memory_body.append_chunk(ctx, "second")
  return table.concat(parts) == "firstsecond" and #parts == 2
end)())
check("only the final body chunk completes a response",
  memory_body.is_final_chunk(true) and not memory_body.is_final_chunk(false))

local dict = ngx.shared.gateway_cache_mem
local key = "qa3-body:" .. ngx.md5(tostring(ngx.now()))
dict:delete(key)
local ctx = { key = key, rule = { ttl = 120 } }
local headers = {
  ["Content-Type"] = "text/plain",
  Connection = "close",
  ["Transfer-Encoding"] = "chunked",
  ["Content-Length"] = "4",
  [1] = "numeric header name",
  ["X-Invalid"] = false,
}
check("body exactly at maxEntryBytes stores", memory_body.store_response(ctx, "abcd", headers, 4, dict))
local doc = cjson.decode(dict:get(key))
check("stored response keeps ordinary headers", doc ~= nil and doc.status == 200
  and doc.body == "abcd" and doc.headers["Content-Type"] == "text/plain")
check("stored response strips hop-by-hop and non-string headers", doc ~= nil
  and doc.headers.Connection == nil and doc.headers["Transfer-Encoding"] == nil
  and doc.headers["Content-Length"] == nil and doc.headers["X-Invalid"] == nil)
check("stored response uses rule TTL", dict:ttl(key) == 120)
check("body above maxEntryBytes is rejected", not memory_body.store_response(ctx, "large", headers, 4, dict)
  and dict:get(key) ~= nil)
check("missing shared dict is handled", not memory_body.store_response(ctx, "body", headers, 4, nil))

if failures > 0 then os.exit(1) end
