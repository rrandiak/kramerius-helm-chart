-- The connector emits exact delta call counts, with the original span kind
-- and route dimensions. SERVER spans measure route requests; every other
-- span's calls are divided by those requests for that route.
WITH span_totals AS (
    SELECT
        Attributes['http.route'] AS route,
        ServiceName AS service,
        Attributes['span.name'] AS span,
        Attributes['span.kind'] AS span_kind,
        sumIf(Value, TimeUnix >= now() - INTERVAL 24 HOUR) AS calls_now,
        sumIf(Value, TimeUnix >= now() - INTERVAL 8 DAY
                    AND TimeUnix < now() - INTERVAL 7 DAY) AS calls_then
    FROM default.otel_metrics_sum
    WHERE MetricName = 'traces.span.metrics.calls'
      AND Attributes['http.route'] != ''
      AND ((TimeUnix >= now() - INTERVAL 24 HOUR AND TimeUnix < now())
        OR (TimeUnix >= now() - INTERVAL 8 DAY AND TimeUnix < now() - INTERVAL 7 DAY))
    GROUP BY route, service, span, span_kind
),
per_route AS (
    SELECT *,
        sumIf(calls_now, span_kind IN ('SERVER', 'SPAN_KIND_SERVER')) OVER (PARTITION BY route) AS requests_now,
        sumIf(calls_then, span_kind IN ('SERVER', 'SPAN_KIND_SERVER')) OVER (PARTITION BY route) AS requests_then
    FROM span_totals
)
SELECT
    'span-fanout' AS detector,
    concat(service, ':', span, ':', route) AS entity,
    'warning' AS severity,
    format('{} calls/request, up {}% week over week',
        concat(service, ':', span, ':', route),
        toString(round(((calls_now / requests_now) /
            greatest(calls_then / requests_then, 0.000001) - 1) * 100, 1))) AS summary,
    toFloat64(calls_now / requests_now) AS value,
    toFloat64((calls_then / requests_then) * (1 + {week_over_week_pct:Float64} / 100)) AS threshold
FROM per_route
WHERE span_kind NOT IN ('SERVER', 'SPAN_KIND_SERVER')
  AND calls_now >= {min_calls:UInt64}
  AND requests_now > 0
  AND requests_then > 0
  AND calls_then > 0
  AND calls_now / requests_now >
      (calls_then / requests_then) * (1 + {week_over_week_pct:Float64} / 100)
