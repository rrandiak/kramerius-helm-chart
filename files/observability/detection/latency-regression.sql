-- Read only the current sustained window and its three matching historical
-- windows. Group each historical bucket onto its corresponding current slot,
-- so the four comparisons need one bounded access-log scan.
WITH
    toStartOfFiveMinute(now()) AS window_end,
    toIntervalMinute({sustained_buckets:UInt64} * 5) AS window_size,
    bucket_metrics AS (
        SELECT endpoint,
            toStartOfFiveMinute(timestamp) + toIntervalWeek(week_offset) AS current_bucket,
            week_offset,
            count() AS requests,
            quantileTDigest(0.99)(response_time_ms) AS p99_ms
        FROM (
            SELECT endpoint, timestamp, response_time_ms,
                multiIf(
                    timestamp >= window_end - window_size, toUInt8(0),
                    timestamp >= window_end - window_size - INTERVAL 1 WEEK, toUInt8(1),
                    timestamp >= window_end - window_size - INTERVAL 2 WEEK, toUInt8(2),
                    toUInt8(3)) AS week_offset
            FROM default.nginx_access_logs
            WHERE (timestamp >= window_end - window_size AND timestamp < window_end)
               OR (timestamp >= window_end - window_size - INTERVAL 1 WEEK AND timestamp < window_end - INTERVAL 1 WEEK)
               OR (timestamp >= window_end - window_size - INTERVAL 2 WEEK AND timestamp < window_end - INTERVAL 2 WEEK)
               OR (timestamp >= window_end - window_size - INTERVAL 3 WEEK AND timestamp < window_end - INTERVAL 3 WEEK)
        )
        GROUP BY endpoint, current_bucket, week_offset
    ),
    bucket_comparisons AS (
        SELECT endpoint, current_bucket,
            maxIf(p99_ms, week_offset = 0) AS p99_now,
            maxIf(requests, week_offset = 0) AS requests_now,
            avgIf(p99_ms, week_offset > 0 AND requests >= {min_requests:UInt64}) AS baseline,
            countIf(week_offset > 0 AND requests >= {min_requests:UInt64}) AS baseline_weeks
        FROM bucket_metrics
        GROUP BY endpoint, current_bucket
    )
SELECT
    'latency-regression' AS detector,
    endpoint AS entity,
    'warning' AS severity,
    format('{} p99 {} ms exceeds {}x three-week hour-of-week baseline {} ms in {} buckets',
        endpoint, toString(round(maxIf(p99_now, qualifies), 1)), toString({factor:Float64}),
        toString(round(maxIf(baseline, qualifies), 1)), toString(countIf(qualifies))) AS summary,
    toFloat64(maxIf(p99_now, qualifies)) AS value,
    toFloat64({factor:Float64} * maxIf(baseline, qualifies)) AS threshold
FROM (
    SELECT *, requests_now >= {min_requests:UInt64}
        AND baseline_weeks = 3
        AND baseline > 0
        AND p99_now > {factor:Float64} * baseline AS qualifies
    FROM bucket_comparisons
)
GROUP BY endpoint
HAVING countIf(qualifies) >= {sustained_buckets:UInt64}
