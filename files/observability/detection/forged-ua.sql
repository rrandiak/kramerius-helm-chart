WITH forged AS
(
    SELECT
        hdr_fp,
        count() AS requests,
        any(http_user_agent) AS sample_ua,
        any(header_names) AS header_names,
        topK(3)(endpoint) AS top_endpoints,
        topK(3)(organization) AS top_asns
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND hdr_fp != ''
      AND match(http_user_agent, '(?i)(Chrome|Chromium|Edg|Edge)/[0-9]{2,}')
      AND http_sec_ch_ua = ''
      AND http_sec_fetch_site = ''
      -- Googlebot and Bingbot send Chrome-like UAs without client hints; a claim
      -- crawler-verify.sh confirmed by PTR and forward lookup is not a forgery.
      AND remote_addr NOT IN
      (
          SELECT ip FROM default.crawler_verifications FINAL
          WHERE verified AND checked_at >= now64(3) - INTERVAL 7 DAY
      )
    GROUP BY hdr_fp
)
SELECT
    'forged-ua' AS detector,
    hdr_fp AS entity,
    'warning' AS severity,
    format('Forged Chromium UA: {}; headers {}; endpoints {}; ASNs {}',
        sample_ua, header_names, arrayStringConcat(top_endpoints, ', '),
        arrayStringConcat(top_asns, ', ')) AS summary,
    toFloat64(requests) AS value,
    toFloat64({forged_ua_min_requests:UInt64}) AS threshold
FROM forged
WHERE requests >= {forged_ua_min_requests:UInt64}
