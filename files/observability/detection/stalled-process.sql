-- Process Manager schema: pcp_process.status uses ProcessState values
-- (RUNNING=6, PLANNED=5); profile_id joins pcp_profile to plugin_id, the
-- process definition used for the configured runtime budget.
WITH process_rows AS
(
    SELECT process_id, status, started, planned, profile_id
    FROM postgresql(process_manager, table = 'pcp_process')
), profiles AS
(
    SELECT profile_id, plugin_id
    FROM postgresql(process_manager, table = 'pcp_profile')
), running AS
(
    SELECT p.process_id, p.started, coalesce(pr.plugin_id, p.profile_id) AS definition
    FROM process_rows AS p
    LEFT JOIN profiles AS pr USING (profile_id)
    WHERE p.status = 6 AND p.started IS NOT NULL
), queue AS
(
    SELECT pr.plugin_id, countIf(p.status = 5) AS queued,
        dateDiff('minute', minIf(p.planned, p.status = 5), now()) AS age_minutes,
        countIf(p.started IS NOT NULL AND p.started >= now() - toIntervalMinute({no_progress_minutes:UInt64})) AS recent_starts
    FROM process_rows AS p
    LEFT JOIN profiles AS pr USING (profile_id)
    GROUP BY pr.plugin_id
)
SELECT
    'stalled-process' AS detector,
    concat('running:', process_id) AS entity,
    'warning' AS severity,
    format('Process {} ({}) has been running for {} minutes; limit is {} minutes',
        process_id, definition, toString(dateDiff('minute', started, now())), toString(limit_minutes)) AS summary,
    toFloat64(dateDiff('minute', started, now())) AS value,
    toFloat64(limit_minutes) AS threshold
FROM
(
    SELECT *, coalesce(nullIf(JSONExtractUInt({max_running_minutes:String}, definition), 0),
        JSONExtractUInt({max_running_minutes:String}, 'default')) AS limit_minutes
    FROM running
)
WHERE dateDiff('minute', started, now()) > limit_minutes
UNION ALL
SELECT
    'stalled-process' AS detector,
    concat('queue:', coalesce(plugin_id, '<unknown>')) AS entity,
    'warning' AS severity,
    format('{} planned process(es) for {} have made no worker progress for {} minutes',
        toString(queued), coalesce(plugin_id, '<unknown>'), toString(age_minutes)) AS summary,
    toFloat64(age_minutes) AS value,
    toFloat64({no_progress_minutes:UInt64}) AS threshold
FROM
(
    SELECT plugin_id, queued, age_minutes
    FROM queue
    WHERE queued > 0 AND age_minutes >= {no_progress_minutes:UInt64} AND recent_starts = 0
)
