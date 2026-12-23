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
    HAVING ips >= {min_ips:UInt64}
       AND asns >= {min_asns:UInt64}
       AND cookie_pct <= {max_cookie_pct:Float64}
       AND endpoints <= {max_endpoints:UInt64}
),
-- A browser on the Kramerius client splits one visitor into several fingerprints (XHR,
-- image, search), each with few endpoints, so few endpoints per fingerprint also matches
-- real visitors. A narrow bot does not reach other endpoints under any fingerprint:
-- count how many of the cohort's addresses do, across all their requests in the hour.
members AS
(
    SELECT DISTINCT hdr_fp, remote_addr
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND hdr_fp IN (SELECT hdr_fp FROM cohort)
),
breadth AS
(
    SELECT remote_addr, uniqExact(endpoint) AS ip_endpoints
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND remote_addr IN (SELECT remote_addr FROM members)
    GROUP BY remote_addr
),
browsing AS
(
    SELECT m.hdr_fp AS hdr_fp,
           100.0 * countIf(b.ip_endpoints >= {browse_min_endpoints:UInt64}) / count() AS browsing_pct
    FROM members AS m
    INNER JOIN breadth AS b ON b.remote_addr = m.remote_addr
    GROUP BY m.hdr_fp
)
SELECT
    hdr_fp AS target,
    'fp' AS target_type,
    'throttle' AS kind,
    'header-cohort' AS detector,
    hdr_fp AS identity,
    map('requests', toString(requests), 'ips', toString(ips), 'asns', toString(asns),
        'cookie_pct', toString(cookie_pct), 'endpoints', toString(endpoints),
        'browsing_pct', toString(round(browsing_pct, 1))) AS evidence,
    unhex({query:String}) AS query
FROM cohort
INNER JOIN browsing USING hdr_fp
WHERE browsing_pct <= {max_browsing_pct:Float64}
FORMAT JSONEachRow
