# Gateway load checks

Run all short scenarios with `make load-check`, or one with
`LOAD_SCENARIO=ratelimit make load-check` (`overhead`, `ratelimit`, `fingerprint`,
`redis-down` are the available standard names; `replicas` starts three gateway
containers sharing a Docker DNS alias and checks distributed global/profile GCRA
limits, peer failover, rejection of a sync POST from k6, and the single-pod path
after the other gateways stop. The harness renders the chart using
`ci/values.ci.yaml` and `ci/load/values.load.yaml`, seeds an isolated Redis,
and runs the rendered gateway and a small OpenResty stub on a private Docker
network. The gateway's `/etc/resolv.conf` is checked and its Lua DNS lookups
resolve the service FQDN aliases through Docker's embedded nameserver. Every
container has a CPU and memory limit and is removed when the command exits.

`LOAD_DURATION` sets the k6 scenario duration (default `30s`); it must remain
two 15 second rate windows for the rate-limit expectation to describe this
fixture. `REDIS_DOWN_AFTER_SECONDS` selects when the harness stops Redis in the
fail-open scenario (default `15`). `LOAD_PORT` changes the loopback readiness
port (default `18089`). The `k6` summary prints the percentile latency values;
the overhead scenario also prints gateway-minus-direct percentiles. The
fingerprint scenario checks gateway access-log JSON after k6 exits. A failed
k6 threshold or log assertion fails `make load-check`.

The rate-limit fixture offers each of ten independent client identities three
times its configured rate. The GCRA expectation is calculated in `ratelimit.js`:
with limit `L` per window, burst fraction `b`, and `W` windows, the initial
burst permits about `(W+b)L` requests, so expected rejection is
`1 - ((W+b)L)/(3LW)` for independently keyed clients. The profile header maps
all ten clients to one profile identity and therefore one shared GCRA bucket;
its expectation includes ten clients' offered traffic in the denominator.
The two groups run sequentially so their ten VU identities remain distinct.
Thresholds check each client's rejected share in both groups within ±10
percentage points of the matching expectation.

## Laptop baseline

CPU: AMD Ryzen 5 4600H with Radeon Graphics. The full run measured direct
p50/p95/p99 of 0.40/0.64/0.95 ms, gateway 1.17/1.63/1.99 ms, and
gateway-minus-direct 0.74/1.21/1.55 ms. The overhead p95 threshold is 5 ms,
about 4.1 times the observed p95, leaving more than 2x headroom while still
catching a material regression.
