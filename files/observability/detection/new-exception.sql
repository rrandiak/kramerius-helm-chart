-- A signature is new only when the exact service/logger/type tuple has no
-- observation in the configured lookback window before the current hour.
WITH recent AS (
    SELECT service, logger, exception_type, sum(occurrences) AS occurrences,
           any(sample_message) AS sample_message
    FROM default.v_logs_errors
    WHERE hour >= toStartOfHour(now())
      AND hour < toStartOfHour(now()) + INTERVAL 1 HOUR
      AND exception_type != ''
    GROUP BY service, logger, exception_type
),
previous AS (
    SELECT DISTINCT service, logger, exception_type
    FROM default.v_logs_errors
    WHERE hour >= toStartOfHour(now()) - INTERVAL {lookback_days:UInt64} DAY
      AND hour < toStartOfHour(now())
      AND exception_type != ''
)
SELECT
    'new-exception' AS detector,
    concat(service, ':', logger, ':', exception_type) AS entity,
    'warning' AS severity,
    format('New exception {} in {} ({} occurrences): {}', exception_type, service,
        toString(occurrences), left(sample_message, 180)) AS summary,
    toFloat64(occurrences) AS value,
    toFloat64(0) AS threshold
FROM recent
LEFT ANTI JOIN previous USING (service, logger, exception_type)
