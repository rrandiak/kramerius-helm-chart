WITH cohort AS
(
    SELECT
        hdr_fp,
        count() AS requests,
        uniqExact(remote_addr) AS ips,
        uniqExactIf(organization, organization != '') AS asns,
        100.0 * countIf(has_cookie) / count() AS cookie_pct,
        uniqExact(endpoint) AS endpoints,
        any(http_user_agent) AS sample_ua,
        any(header_names) AS header_names,
        topK(3)(endpoint) AS top_endpoints,
        topK(3)(organization) AS top_asns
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
    'header-cohort' AS detector,
    hdr_fp AS entity,
    'warning' AS severity,
    format('Header cohort: UA {}; headers {}; endpoints {}; ASNs {}; {}% of its IPs browse',
        sample_ua, header_names, arrayStringConcat(top_endpoints, ', '),
        arrayStringConcat(top_asns, ', '), toString(round(browsing_pct))) AS summary,
    toFloat64(ips) AS value,
    toFloat64({min_ips:UInt64}) AS threshold
FROM cohort
INNER JOIN browsing USING hdr_fp
WHERE browsing_pct <= {max_browsing_pct:Float64}
