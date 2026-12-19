-- Availability SLO burn rate per endpoint, from the complete access log (not
-- traces: those are tail-sampled and under-count). Fires only when the 1 h AND
-- the 6 h window both burn faster than their thresholds, so a brief spike alone
-- does not. Burn rate = observed 5xx ratio / error budget (1 - SLO target).
SELECT
    'error-budget-burn' AS detector,
    endpoint AS entity,
    'warning' AS severity,
    format('{}: 5xx {}% over 1h ({}x budget), {}% over 6h ({}x budget)',
        endpoint,
        toString(round(ratio_1h * 100, 2)), toString(round(ratio_1h / budget, 1)),
        toString(round(ratio_6h * 100, 2)), toString(round(ratio_6h / budget, 1))) AS summary,
    toFloat64(ratio_1h / budget) AS value,
    toFloat64({burn_rate_1h:Float64}) AS threshold
FROM (
    SELECT
        endpoint,
        1 - {slo_target:Float64} AS budget,
        countIf(timestamp >= now() - INTERVAL 1 HOUR) AS requests_1h,
        countIf(status >= 500 AND timestamp >= now() - INTERVAL 1 HOUR) / greatest(requests_1h, 1) AS ratio_1h,
        countIf(status >= 500) / count() AS ratio_6h
    FROM default.nginx_access_logs
    WHERE timestamp >= now() - INTERVAL 6 HOUR
    GROUP BY endpoint
)
WHERE requests_1h >= {min_requests:UInt64}
  AND ratio_1h / budget >= {burn_rate_1h:Float64}
  AND ratio_6h / budget >= {burn_rate_6h:Float64}
