-- Run by ci/lua-cases.sh with `resty` against the real files/gateway module.
-- Asserts the share of clients a scale event moves to another pod: rendezvous
-- hashing moves ~1/(N+1); `crc32 % N`, which the balancer used before, moves
-- ~N/(N+1). The modulo figure is asserted too, to prove the test can tell them apart.
local balancer = require "sticky_balancer"

local CLIENTS = 10000
local failures = 0

local function check(description, ok, detail)
  if ok then
    print("ok   " .. description)
    return
  end
  print("FAIL " .. description .. ": " .. detail)
  failures = failures + 1
end

local function pods(count)
  local list = {}
  for i = 1, count do
    list[i] = "10.0.0." .. i
  end
  return list
end

local function client(i)
  return "198.51." .. math.floor(i / 256) % 256 .. "." .. i % 256
end

-- moved_fraction(pick) — share of clients whose pod changes when 3 pods become 4
local function moved_fraction(pick)
  local before, after, moved = pods(3), pods(4), 0
  for i = 1, CLIENTS do
    if pick(before, client(i)) ~= pick(after, client(i)) then
      moved = moved + 1
    end
  end
  return moved / CLIENTS
end

local rendezvous = moved_fraction(function(list, key)
  return balancer.pick_pod(list, key, 1)
end)
check("scaling 3 -> 4 pods moves ~1/4 of clients",
  rendezvous > 0.20 and rendezvous < 0.30, string.format("moved %.3f", rendezvous))

local modulo = moved_fraction(function(list, key)
  return list[ngx.crc32_long(key) % #list + 1]
end)
check("the old modulo hashing moves ~3/4 (the test can tell them apart)",
  modulo > 0.65, string.format("moved %.3f", modulo))

local list, seen = pods(4), {}
for try = 1, 4 do
  seen[balancer.pick_pod(list, "203.0.113.7", try)] = true
end
local distinct = 0
for _ in pairs(seen) do
  distinct = distinct + 1
end
check("retries reach every pod once before repeating", distinct == 4,
  "distinct pods over 4 tries: " .. distinct)

check("the same client always lands on the same pod",
  balancer.pick_pod(list, "203.0.113.7", 1) == balancer.pick_pod(pods(4), "203.0.113.7", 1),
  "pick changed between identical calls")

if failures > 0 then
  os.exit(1)
end
