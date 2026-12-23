/* Optional fingerprint ban candidates, using the foreign-fleet detector's same conditions.
 * A fleet fingerprint carries no local visitor, so it is banned (429 until expiry), not
 * throttled. The source table read is bounded independently. */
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
        100.0 * countIf(ua_class IN ('search-bot', 'ai-crawler')) / requests AS declared_crawler_pct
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
    hdr_fp AS target,
    'fp' AS target_type,
    'ban' AS kind,
    'foreign-fleet' AS detector,
    hdr_fp AS identity,
    map('requests', toString(requests), 'ips', toString(ips), 'documents', toString(documents),
        'cookie_pct', toString(round(cookie_pct, 1)), 'local_ip_pct', toString(round(local_ip_pct, 1)),
        'local_language_pct', toString(round(local_language_pct, 1))) AS evidence,
    unhex({query:String}) AS query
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
FORMAT JSONEachRow
