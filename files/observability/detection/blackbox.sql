-- Outside-in state is deliberately independent of gateway and JVM health.
-- The probe's own status and latency are both required to remain bad for the
-- configured interval before a transition is emitted. "Recent" is 5 minutes, not
-- 1: Vector polls every intervalSecs (60 by default), so the newest row is often
-- over a minute old, and a 1-minute cut flaps firing/resolved on every run.
WITH
    now64(3) AS now,
    toIntervalMinute({sustained_minutes:UInt32}) AS sustained,
    status_window AS
    (
        SELECT source, minIf(timestamp, status != 'OK') AS first_bad,
               maxIf(timestamp, status = 'OK') AS last_ok, max(timestamp) AS last_seen,
               argMax(status, timestamp) AS latest_status
        FROM default.blackbox_measurements FINAL
        WHERE probe = 'T1' AND timestamp >= now - sustained - INTERVAL 3 MINUTE
        GROUP BY source
    ),
    latency_baseline AS
    (
        SELECT source, quantileTDigest(0.5)(value_s) AS median_s
        FROM default.blackbox_measurements FINAL
        WHERE probe = 'T2' AND timestamp >= now - INTERVAL 24 HOUR
        GROUP BY source
    ),
    latency_bad AS
    (
        SELECT m.source,
               minIf(m.timestamp, m.value_s > b.median_s * {latency_factor:Float64}) AS first_bad,
               maxIf(m.timestamp, m.value_s <= b.median_s * {latency_factor:Float64}) AS last_good,
               max(m.timestamp) AS last_seen, argMax(m.value_s, m.timestamp) AS value_s,
               any(b.median_s) AS median_s
        FROM default.blackbox_measurements AS m FINAL
        INNER JOIN latency_baseline AS b USING (source)
        WHERE m.probe = 'T2' AND m.timestamp >= now - sustained - INTERVAL 3 MINUTE
        GROUP BY m.source
    )
SELECT 'blackbox' AS detector, concat('status:', source) AS entity, 'critical' AS severity,
       concat('Outside-in probe status is ', latest_status, ' for at least ', toString({sustained_minutes:UInt32}), ' minutes') AS summary,
       toFloat64(dateDiff('second', first_bad, last_seen)) AS value, toFloat64({sustained_minutes:UInt32}) AS threshold
FROM status_window
WHERE latest_status != 'OK' AND first_bad > last_ok AND first_bad <= now - sustained
  AND last_seen >= now - INTERVAL 5 MINUTE
UNION ALL
SELECT 'blackbox' AS detector, concat('latency:', source) AS entity, 'warning' AS severity,
       concat('T2 latency exceeds ', toString({latency_factor:Float64}), 'x its 24h median for at least ', toString({sustained_minutes:UInt32}), ' minutes') AS summary,
       toFloat64(value_s) AS value, toFloat64(median_s * {latency_factor:Float64}) AS threshold
FROM latency_bad
WHERE first_bad > last_good AND first_bad <= now - sustained AND value_s > median_s * {latency_factor:Float64}
  AND last_seen >= now - INTERVAL 5 MINUTE
