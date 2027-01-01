-- Read-only plugin verification for prod-studio. Retention reduces these counts over time.
-- The latest MySQL creation and first ClickHouse creation are on opposite sides of 12:09:30.
WITH toDateTime64('2026-12-24 12:09:30', 3, 'Asia/Shanghai') AS handoff
SELECT plugin, count() AS historical_rows, uniqExact(agent_id) AS agents,
       uniqExact(tuple(agent_id, group_name)) AS agent_groups,
       countIf(isNotNull(num_value)) AS numeric_rows,
       countIf(str_value != '') AS nonempty_strings,
       min(toTimeZone(ts, 'Asia/Shanghai')) AS first_sample,
       max(toTimeZone(ts, 'Asia/Shanghai')) AS last_sample
FROM tuxbuddy.manage_plugin_data
WHERE created_at < handoff
GROUP BY plugin ORDER BY plugin
SETTINGS max_threads = 2;

SELECT agent_id, plugin, count() AS outliers,
       min(toTimeZone(ts, 'Asia/Shanghai')) AS sample_time,
       max(toTimeZone(created_at, 'Asia/Shanghai')) AS received_time
FROM tuxbuddy.manage_plugin_data_time_outliers
GROUP BY agent_id, plugin;

-- Agent 21 example. No host configuration values or tags are printed.
SELECT 'history' AS mode, count() AS n, max(toTimeZone(ts, 'Asia/Shanghai')) AS newest
FROM tuxbuddy.manage_plugin_data
WHERE agent_id = 21 AND plugin = 'sysinfo_collector' AND group_name = 'base_info'
UNION ALL
SELECT 'latest' AS mode, count() AS n, max(toTimeZone(ts, 'Asia/Shanghai')) AS newest
FROM tuxbuddy.manage_plugin_data_latest FINAL
WHERE agent_id = 21 AND plugin = 'sysinfo_collector' AND group_name = 'base_info';

SELECT now('Asia/Shanghai') AS checked_at, count() AS inserted_last_5m,
       uniqExact(agent_id) AS active_plugin_agents,
       maxOrNull(toTimeZone(created_at, 'Asia/Shanghai')) AS latest_ingest
FROM tuxbuddy.manage_plugin_data
WHERE created_at >= now() - INTERVAL 5 MINUTE
SETTINGS max_threads = 2;
