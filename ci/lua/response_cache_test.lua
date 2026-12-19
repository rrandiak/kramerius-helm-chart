-- Exercise the real cache rule lookup without requiring ngx.var in init_worker.
local uri = "/records/123"
package.loaded.cache_config = {
  enabled = true,
  methods = { "GET", "HEAD" },
  rules = {
    { pathTemplates = { "/no-match" }, cacheType = "lua_shared_dict", ttl = 30 },
    { pathTemplates = { "/records/{id}" }, cacheType = "lua_shared_dict", ttl = 30, minHits = 3 },
  },
  memory = { maxEntryBytes = 1024 },
}
package.loaded.response_cache = nil
local cache = require "response_cache"

local failures = 0
local function check(description, ok)
  print((ok and "ok   " or "FAIL ") .. description)
  if not ok then failures = failures + 1 end
end

local rule, token = cache.find_rule("GET", uri)
check("GET matches the configured path template", rule ~= nil and token == "/records/{id}"
  and rule.minHits == 3)
check("path templates match one segment only", cache.find_rule("GET", "/records/1/child") == nil)
check("unconfigured methods do not match cache rules", cache.find_rule("POST", uri) == nil)
check("cache key separates method, host and request URI",
  cache.make_cache_key("GET", "example.test", "/records/1")
    == "GET\0example.test\0/records/1")
check("missing host and URI use stable cache-key defaults",
  cache.make_cache_key("GET", nil, nil) == "GET\0\0/")
check("per-user rules bypass authenticated callers while shared rules allow them",
  not cache.is_cacheable_for_caller({ shared = false }, "1")
    and cache.is_cacheable_for_caller({ shared = true }, "1")
    and cache.is_cacheable_for_caller({ shared = false }, nil))
check("memory cache requires both shared dictionaries",
  cache.has_memory_storage({}, {}) and not cache.has_memory_storage(nil, {})
    and not cache.has_memory_storage({}, nil))

package.loaded.cache_config = nil
package.preload.cache_config = function() error("cache config unavailable") end
local fallback = cache.load_cfg()
check("missing cache config disables caching with safe defaults", fallback.enabled == false
  and fallback.methods[1] == "GET" and fallback.memory.maxEntryBytes == 2097152)
package.loaded.cache_config = nil
package.preload.cache_config = function() return "invalid config" end
fallback = cache.load_cfg()
check("non-table cache config falls back to disabled defaults", type(fallback) == "table"
  and fallback.enabled == false)
package.preload.cache_config = nil

if failures > 0 then os.exit(1) end
