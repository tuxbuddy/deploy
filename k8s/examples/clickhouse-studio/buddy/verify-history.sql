-- Read-only. The historical counts decrease as TTLs expire.
-- This range includes the 1,324 live samples received during the overlap.
SELECT count() AS samples_through_handoff,
       uniqExact(agent_id) AS agents, uniqExact(metric) AS metrics,
       minOrNull(toTimeZone(ts, 'Asia/Shanghai')) AS oldest_sample,
       maxOrNull(toTimeZone(ts, 'Asia/Shanghai')) AS last_sample
FROM tuxbuddy.manage_metrics
WHERE ts < toDateTime('2026-12-24 12:09:07', 'Asia/Shanghai')
SETTINGS max_threads = 2
FORMAT Vertical;

-- Measurements in the ten minutes on either side of the transition minute.
-- Origin was checked before append. This query uses clock time only.
WITH toDateTime('2026-12-24 12:09:00', 'Asia/Shanghai') AS cut
SELECT metric, uniqExactIf(agent_id, ts < cut) AS agents_before,
       uniqExactIf(agent_id, ts >= cut) AS agents_after,
       count() AS measurements
FROM tuxbuddy.manage_metrics
WHERE ts >= cut - INTERVAL 10 MINUTE AND ts < cut + INTERVAL 10 MINUTE
  AND metric IN ('cpu_usage','mem_usage','disk_usage','net_rx_bytes','net_tx_bytes')
GROUP BY metric
ORDER BY metric
SETTINGS max_threads = 2;

SELECT step_sec, count() AS archived_rollups
FROM tuxbuddy.manage_metric_rollups_history
GROUP BY step_sec ORDER BY step_sec;

SELECT agent_id, count() AS outside_retention,
       min(toTimeZone(ts_wall,'Asia/Shanghai')) AS first_sample,
       max(toTimeZone(ts_wall,'Asia/Shanghai')) AS last_sample
FROM tuxbuddy.manage_metrics_time_outliers GROUP BY agent_id;
