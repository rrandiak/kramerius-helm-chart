-- The first branch finds a pod taking an excessive fraction of requests;
-- the second compares gateway p95 with upstream p95 to isolate queueing.
WITH recent AS (
    SELECT upstream_addr, sum(requests) AS requests,
           quantileTDigest(0.95)(upstream_p95_ms) AS upstream_p95_ms,
           quantileTDigest(0.95)(total_p95_ms) AS gateway_p95_ms
    FROM default.v_upstream_balance
    WHERE bucket >= now() - INTERVAL 30 MINUTE
      AND upstream_addr != ''
    GROUP BY upstream_addr
),
population AS (
    SELECT count() AS pods, sum(requests) AS total_requests
    FROM recent
)
SELECT
    'upstream-skew' AS detector,
    concat('pod:', upstream_addr) AS entity,
    'warning' AS severity,
    format('Upstream {} handled {}% of requests across {} pods', upstream_addr,
        toString(round(requests / total_requests * 100, 1)), toString(pods)) AS summary,
    toFloat64(requests / (total_requests / pods)) AS value,
    toFloat64({share_factor:Float64}) AS threshold
FROM recent CROSS JOIN population
WHERE pods >= 2
  AND requests / (total_requests / pods) > {share_factor:Float64}

UNION ALL

-- Gateway time includes sending the body to the client: for a large image on a
-- slow connection it exceeds upstream time by seconds without any queueing.
-- Only small responses show the gap that queueing in front of the pods causes.
SELECT
    'upstream-skew' AS detector,
    concat('queue:', upstream_addr) AS entity,
    'warning' AS severity,
    format('Gateway p95 {} ms exceeds upstream p95 {} ms by {} ms for {} (responses under 64 KiB)',
        toString(round(gateway_p95_ms, 1)), toString(round(upstream_p95_ms, 1)),
        toString(round(gateway_p95_ms - upstream_p95_ms, 1)), upstream_addr) AS summary,
    toFloat64(gateway_p95_ms - upstream_p95_ms) AS value,
    toFloat64({queue_ms:Float64}) AS threshold
FROM (
    SELECT upstream_addr,
           quantileTDigest(0.95)(response_time_ms) AS gateway_p95_ms,
           quantileTDigest(0.95)(upstream_response_time_ms) AS upstream_p95_ms
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 30 MINUTE
      AND upstream_addr != ''
      AND body_bytes_sent < 65536
    GROUP BY upstream_addr
)
WHERE gateway_p95_ms - upstream_p95_ms > {queue_ms:Float64}
