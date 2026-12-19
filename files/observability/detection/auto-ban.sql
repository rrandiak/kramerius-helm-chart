/*
Failure-to-back-off trigger. It compares request rates before and after the
first 429 in each completed window. Requiring every window to qualify avoids
turning one short burst into a sustained decision. Both reads are bounded in
their own WHERE clauses; the detector is scheduled every five minutes.
*/
WITH
    now() AS current_time,
    toUInt32({window_minutes:UInt32}) AS window_minutes,
    toUInt32({sustained_windows:UInt32}) AS sustained_windows,
    toStartOfInterval(current_time, toIntervalMinute(window_minutes)) AS finished_at,
    finished_at - toIntervalMinute(window_minutes * sustained_windows) AS since_at,
    per_window AS
    (
        SELECT
            identity,
            client_ip,
            window_start,
            countIf(status = 429) AS rejected_429,
            countIf(timestamp < first_429) / greatest(dateDiff('second', window_start, any(first_429)), 1) AS pre_rate,
            countIf(timestamp >= first_429) / greatest(dateDiff('second', any(first_429), window_start + toIntervalMinute(window_minutes)), 1) AS post_rate
        FROM
        (
            SELECT
                if(actor != '', actor, rl_client) AS identity,
                rl_client AS client_ip,
                toStartOfInterval(timestamp, toIntervalMinute(window_minutes)) AS window_start,
                timestamp,
                status,
                minIf(timestamp, status = 429) OVER (PARTITION BY identity, client_ip, window_start) AS first_429
            FROM default.nginx_access_logs
            WHERE timestamp >= since_at
              AND timestamp < finished_at
              AND (actor != '' OR rl_client != '')
        )
        GROUP BY identity, client_ip, window_start
        HAVING rejected_429 >= {min_429:UInt64}
           AND any(first_429) > window_start
           AND pre_rate > 0
           AND post_rate / pre_rate >= {backoff_ratio:Float64}
    ),
    sustained AS
    (
        SELECT identity, client_ip, count() AS qualifying_windows, sum(rejected_429) AS rejected_429,
               avg(pre_rate) AS pre_rate, avg(post_rate) AS post_rate
        FROM per_window
        GROUP BY identity, client_ip
        HAVING qualifying_windows = sustained_windows
    )
SELECT
    concat(client_ip, '/32') AS target,
    'cidr' AS target_type,
    'ban' AS kind,
    'auto-ban' AS detector,
    identity,
    map('rejected_429', toString(rejected_429), 'pre_rate', toString(pre_rate),
        'post_rate', toString(post_rate), 'qualifying_windows', toString(qualifying_windows)) AS evidence,
    unhex({query:String}) AS query
FROM sustained
WHERE isIPv4String(client_ip)
  AND NOT isIPAddressInRange(client_ip, '10.0.0.0/8')
  AND NOT isIPAddressInRange(client_ip, '172.16.0.0/12')
  AND NOT isIPAddressInRange(client_ip, '192.168.0.0/16')
  AND NOT isIPAddressInRange(client_ip, '127.0.0.0/8')
  AND NOT isIPAddressInRange(client_ip, '169.254.0.0/16')
FORMAT JSONEachRow
