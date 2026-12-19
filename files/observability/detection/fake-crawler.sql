WITH fake_addresses AS
(
    SELECT ip, claimed, ptr
    FROM default.crawler_verifications FINAL
    WHERE checked_at >= now64(3) - INTERVAL 7 DAY
      AND checked_at < now64(3)
      AND verified = false
      AND ptr != ''
),
recent_claims AS
(
    SELECT
        remote_addr AS ip,
        if(match(lower(http_user_agent), 'googlebot'), 'googlebot', 'bingbot') AS claimed,
        count() AS requests,
        any(http_user_agent) AS sample_ua,
        any(header_names) AS header_names,
        topK(3)(endpoint) AS top_endpoints,
        topK(3)(organization) AS top_asns
    FROM default.nginx_access_logs
    WHERE timestamp >= now64(3) - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND ua_class = 'search-bot'
      AND (match(http_user_agent, '(?i)Googlebot') OR match(http_user_agent, '(?i)Bingbot'))
      AND remote_addr != ''
    GROUP BY ip, claimed
)
SELECT
    'fake-crawler' AS detector,
    any(c.remote_net) AS entity,
    'warning' AS severity,
    format('Unverified {} claim: UA {}; headers {}; endpoints {}; ASNs {}',
        f.claimed, any(r.sample_ua), any(r.header_names), arrayStringConcat(any(r.top_endpoints), ', '),
        arrayStringConcat(any(r.top_asns), ', ')) AS summary,
    toFloat64(sum(r.requests)) AS value,
    toFloat64({fake_crawler_min_requests:UInt64}) AS threshold
FROM recent_claims AS r
INNER JOIN fake_addresses AS f ON r.ip = f.ip AND r.claimed = f.claimed
INNER JOIN
(
    SELECT remote_addr, remote_net
    FROM default.nginx_access_logs
    WHERE timestamp >= now64(3) - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND ua_class = 'search-bot'
      AND (match(http_user_agent, '(?i)Googlebot') OR match(http_user_agent, '(?i)Bingbot'))
      AND remote_addr != ''
    GROUP BY remote_addr, remote_net
) AS c ON c.remote_addr = r.ip
GROUP BY f.claimed, c.remote_net
HAVING value >= {fake_crawler_min_requests:UInt64}
