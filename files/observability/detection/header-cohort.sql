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
)
SELECT
    'header-cohort' AS detector,
    hdr_fp AS entity,
    'warning' AS severity,
    format('Header cohort: UA {}; headers {}; endpoints {}; ASNs {}',
        sample_ua, header_names, arrayStringConcat(top_endpoints, ', '),
        arrayStringConcat(top_asns, ', ')) AS summary,
    toFloat64(ips) AS value,
    toFloat64({min_ips:UInt64}) AS threshold
FROM cohort
WHERE ips >= {min_ips:UInt64}
  AND asns >= {min_asns:UInt64}
  AND cookie_pct <= {max_cookie_pct:Float64}
  AND endpoints <= {max_endpoints:UInt64}
