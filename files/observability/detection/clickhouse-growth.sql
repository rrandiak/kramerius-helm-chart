-- ClickHouse protecting itself. A disk that fills slowly over weeks is the
-- failure nobody notices: this instance once grew 162 GiB of system.* tables
-- unobserved. Fires on low free space on any ClickHouse disk, and on any single
-- table larger than the configured size.
SELECT
    'clickhouse-growth' AS detector,
    concat('disk:', name) AS entity,
    'warning' AS severity,
    format('ClickHouse disk {} has {}% free ({} of {})', name, toString(round(free_pct, 1)),
        formatReadableSize(free_space), formatReadableSize(total_space)) AS summary,
    toFloat64(free_pct) AS value,
    toFloat64({min_free_pct:Float64}) AS threshold
FROM (
    SELECT name, free_space, total_space, free_space / total_space * 100 AS free_pct
    FROM system.disks
    WHERE total_space > 0
)
WHERE free_pct < {min_free_pct:Float64}

UNION ALL

SELECT
    'clickhouse-growth' AS detector,
    concat('table:', database, '.', table) AS entity,
    'warning' AS severity,
    format('{}.{} is {} on disk', database, table, formatReadableSize(bytes)) AS summary,
    toFloat64(bytes / 1073741824) AS value,
    toFloat64({max_table_gib:Float64}) AS threshold
FROM (
    SELECT database, table, sum(bytes_on_disk) AS bytes
    FROM system.parts
    WHERE active
    GROUP BY database, table
)
WHERE bytes > {max_table_gib:Float64} * 1073741824
