/* Optional fingerprint throttle candidates, using the header-cohort detector's
 * same conditions. The source table read is bounded independently. */
WITH cohort AS
(
    SELECT hdr_fp, count() AS requests,
           uniqExact(remote_addr) AS ips,
           uniqExactIf(organization, organization != '') AS asns,
           100.0 * countIf(has_cookie) / count() AS cookie_pct,
           uniqExact(endpoint) AS endpoints
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND hdr_fp != ''
      AND remote_addr != ''
    GROUP BY hdr_fp
)
SELECT
    hdr_fp AS target,
    'fp' AS target_type,
    'throttle' AS kind,
    'header-cohort' AS detector,
    hdr_fp AS identity,
    map('requests', toString(requests), 'ips', toString(ips), 'asns', toString(asns),
        'cookie_pct', toString(cookie_pct), 'endpoints', toString(endpoints)) AS evidence,
    unhex({query:String}) AS query
FROM cohort
WHERE ips >= {min_ips:UInt64}
  AND asns >= {min_asns:UInt64}
  AND cookie_pct <= {max_cookie_pct:Float64}
  AND endpoints <= {max_endpoints:UInt64}
FORMAT JSONEachRow
