/* One header fingerprint from hundreds of addresses in an hour with no local presence:
 * no cookies, (almost) no address in a local country, no local browser language, and spread
 * over many documents. Real visitors of the library always bring some local traffic, and a
 * link shared abroad brings many addresses to few documents. On prod (2026-12-23) only
 * crawlers matched: a residential-proxy headless Chrome (22k US addresses a day, no Czech
 * request) and a narrow bot. Fingerprints of self-declared or DNS-verified crawlers are skipped. */
WITH fleet AS
(
    SELECT
        hdr_fp,
        count() AS requests,
        uniqExact(remote_addr) AS ips,
        100.0 * countIf(has_cookie) / requests AS cookie_pct,
        100.0 * uniqExactIf(remote_addr,
            has(splitByChar(',', {fleet_local_countries:String}), country_code)) / ips AS local_ip_pct,
        100.0 * countIf(arrayExists(tag -> has(splitByChar(',', {fleet_local_languages:String}),
            lower(extract(tag, '^ *([A-Za-z]+)'))), splitByChar(',', http_accept_language)))
            / requests AS local_language_pct,
        uniqExactIf(extract(path, 'uuid:[0-9a-f-]{36}'), extract(path, 'uuid:[0-9a-f-]{36}') != '')
            AS documents,
        100.0 * countIf(ua_class IN ('search-bot', 'ai-crawler')) / requests AS declared_crawler_pct,
        any(http_user_agent) AS sample_ua,
        topK(3)(endpoint) AS top_endpoints,
        topK(3)(organization) AS top_asns
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND hdr_fp != ''
      AND remote_addr != ''
    GROUP BY hdr_fp
    HAVING ips >= {fleet_min_ips:UInt64}
       AND cookie_pct <= {fleet_max_cookie_pct:Float64}
       AND local_ip_pct <= {fleet_max_local_pct:Float64}
       AND local_language_pct <= {fleet_max_local_pct:Float64}
       AND documents / ips >= {fleet_min_doc_spread:Float64}
       -- A crawler that names itself is governed by rate-limit rules; this is for fleets
       -- posing as browsers.
       AND declared_crawler_pct < 50
)
SELECT
    'foreign-fleet' AS detector,
    hdr_fp AS entity,
    'warning' AS severity,
    format('Foreign fleet: {} IPs, {} documents, {}% local IPs; UA {}; endpoints {}; ASNs {}',
        toString(ips), toString(documents), toString(round(local_ip_pct, 1)), sample_ua,
        arrayStringConcat(top_endpoints, ', '), arrayStringConcat(top_asns, ', ')) AS summary,
    toFloat64(ips) AS value,
    toFloat64({fleet_min_ips:UInt64}) AS threshold
FROM fleet
WHERE hdr_fp NOT IN
(
    SELECT hdr_fp FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 1 HOUR
      AND timestamp < now64(3)
      AND remote_addr IN
      (
          SELECT ip FROM default.crawler_verifications FINAL
          WHERE verified AND checked_at >= now64(3) - INTERVAL 7 DAY
      )
)
