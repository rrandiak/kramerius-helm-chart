-- Run by ci/lua-cases.sh with `resty` against the real files/gateway module.
local common = require "gateway_common"

local failures = 0
local function check(description, ok)
  print((ok and "ok   " or "FAIL ") .. description)
  if not ok then
    failures = failures + 1
  end
end

check("no profiles: no username lookup", common.profiles_use_username({}) == false)
check("IP and header profiles: no username lookup", common.profiles_use_username({
  { name = "lan", ip = "10.0.0.0/8" },
  { name = "bot", headers = { ["X-Bot"] = "1" } },
  { name = "blank", username = "" },
}) == false)
check("one username profile turns the lookup on", common.profiles_use_username({
  { name = "lan", ip = "10.0.0.0/8" },
  { name = "editor", username = "jan.novak" },
}) == true)

-- iso_to_epoch against values computed independently (date -u -d ... +%s)
check("iso_to_epoch: isoformat() with microseconds and +00:00",
  common.iso_to_epoch("2026-11-20T06:00:00.123456+00:00") == 1795154400)
check("iso_to_epoch: Z suffix", common.iso_to_epoch("2026-11-20T06:00:00Z") == 1795154400)
check("iso_to_epoch: a non-UTC offset is applied",
  common.iso_to_epoch("2026-11-20T07:00:00+01:00") == 1795154400)
check("iso_to_epoch: leap day", common.iso_to_epoch("2028-02-29T00:00:00+00:00") == 1835395200)
check("iso_to_epoch: garbage is nil", common.iso_to_epoch("tomorrow") == nil)

local now = 1795154400
local active = common.active_ban_targets({
  { target = "192.0.2.1/32" },
  { target = "192.0.2.2/32", expires_at = "2026-11-20T05:59:59+00:00" },
  { target = "192.0.2.3/32", expires_at = "2026-11-20T06:00:01+00:00" },
  { target = "192.0.2.4/32", expires_at = "not a date" },
}, now)
check("bans: permanent, unexpired and unreadable are enforced; expired is not",
  table.concat(active, ",") == "192.0.2.1/32,192.0.2.3/32,192.0.2.4/32")
local metadata = common.active_bans({
  { target = "192.0.2.1/32", source = "auto", kind = "ban",
    expires_at = "2099-01-01T00:00:00Z" },
  { target = "192.0.2.2/32", source = "auto", kind = "ban",
    expires_at = "2000-01-01T00:00:00Z" },
}, now)
check("active ban filtering preserves decision metadata", #metadata == 1
  and metadata[1].source == "auto" and metadata[1].kind == "ban")

local terms = '<https://www.example.org/terms>; rel="terms-of-service"'
check("link: added when the upstream sent none", common.with_link(nil, terms) == terms)
local merged = common.with_link('<https://x/next>; rel="next"', terms)
check("link: an upstream value stays, ours follows",
  type(merged) == "table" and merged[1] == '<https://x/next>; rel="next"' and merged[2] == terms)
check("link: the same value is not added twice", common.with_link(terms, terms) == terms)
local listed = '<https://x/next>; rel="next", ' .. terms
check("link: nor when it is one of a comma-separated list", common.with_link(listed, terms) == listed)
local several = common.with_link({ "a", "b" }, terms)
check("link: appended to several upstream headers", #several == 3 and several[3] == terms)

local ignore = { "host", "x-forwarded-for", "x-envoy-*" }
local browser = {
  ["accept"] = "application/json",
  ["accept-language"] = "cs-CZ,cs;q=0.9",
  ["accept-encoding"] = "gzip, br",
  ["user-agent"] = "Mozilla/5.0",
  ["host"] = "api.example.org",
  ["x-forwarded-for"] = "192.0.2.1",
  ["x-envoy-external-address"] = "192.0.2.1",
}
local names, fp = common.header_fingerprint(browser, ignore)
check("fingerprint: names sorted, proxy headers and prefixes left out",
  names == "accept,accept-encoding,accept-language,user-agent")
check("fingerprint: hdr_fp is an MD5 hex", #fp == 32 and fp:match("^%x+$") ~= nil)

local rotated = {}
for k, v in pairs(browser) do
  rotated[k] = v
end
rotated["user-agent"] = "curl/8.0"
rotated["host"] = "other.example.org"
rotated["x-forwarded-for"] = "198.51.100.7"
check("fingerprint: a new UA, host or forwarded IP keeps hdr_fp",
  select(2, common.header_fingerprint(rotated, ignore)) == fp)

rotated["accept-language"] = "en-US"
check("fingerprint: another Accept-Language changes hdr_fp",
  select(2, common.header_fingerprint(rotated, ignore)) ~= fp)

local saved_var = ngx.var
ngx.var = { hdr_fp = fp }
check("profile: exact hdr_fp match selects the ordered profile",
  common.match_profile({
    { name = "other", hdr_fp = string.rep("0", 32) },
    { name = "bot", hdr_fp = fp },
  }, "192.0.2.1", nil) == "bot")
check("profile: hdr_fp mismatch does not match",
  common.match_profile({ { name = "bot", hdr_fp = string.rep("0", 32) } }, "192.0.2.1", nil) == nil)
ngx.var = saved_var

local extra = {}
for k, v in pairs(browser) do
  extra[k] = v
end
extra["dnt"] = "1"
check("fingerprint: one more header changes hdr_fp",
  select(2, common.header_fingerprint(extra, ignore)) ~= fp)

local repeated = { ["accept"] = { "text/html", "application/json" } }
check("fingerprint: a repeated header counts once in the names",
  common.header_fingerprint(repeated, {}) == "accept")

if failures > 0 then
  os.exit(1)
end
