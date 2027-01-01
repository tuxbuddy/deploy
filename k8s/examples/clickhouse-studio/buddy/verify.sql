-- Read-only checks. The client prints one result set per statement.
SELECT now('Asia/Shanghai') AS checked_at,
       count() AS samples_5m,
       uniqExact(agent_id) AS agents,
       uniqExact(metric) AS metric_names,
       maxOrNull(toTimeZone(ts,'Asia/Shanghai')) AS newest_sample,
       dateDiff('second', maxOrNull(ts), now()) AS lag_seconds,
       countIf(NOT isFinite(value)) AS invalid_values
FROM tuxbuddy.manage_metrics
WHERE ts >= now() - INTERVAL 5 MINUTE
FORMAT Vertical;

SELECT metric, uniqExact(agent_id) AS agents, count() AS samples,
       max(toTimeZone(ts,'Asia/Shanghai')) AS newest_sample
FROM tuxbuddy.manage_metrics
WHERE ts >= now() - INTERVAL 5 MINUTE
  AND metric IN ('cpu_usage','mem_usage','disk_usage','net_rx_bytes','net_tx_bytes')
GROUP BY metric
ORDER BY metric
FORMAT PrettyCompactMonoBlock;

SELECT count() AS agents,
       countIf(last_sample >= now() - INTERVAL 90 SECOND) AS active_in_90s,
       countIf(cycles >= 2) AS multiple_samples,
       maxOrNull(dateDiff('second',last_sample,now())) AS oldest_agent_lag_seconds
FROM (
    SELECT agent_id, max(ts) AS last_sample, uniqExact(ts) AS cycles
    FROM tuxbuddy.manage_metrics
    WHERE metric='cpu_usage' AND ts >= now() - INTERVAL 5 MINUTE
    GROUP BY agent_id
)
FORMAT Vertical;

-- Use completed client inserts only, excluding internal async flushes and the probe.
SELECT countIf(type='QueryFinish' AND query_kind='Insert'
               AND has(tables,'tuxbuddy.manage_metrics')) AS finished_metric_inserts,
       sumIf(written_rows, type='QueryFinish' AND query_kind='Insert'
             AND has(tables,'tuxbuddy.manage_metrics')) AS rows_in_metric_inserts,
       quantileExactIf(0.95)(query_duration_ms, type='QueryFinish' AND query_kind='Insert'
                             AND has(tables,'tuxbuddy.manage_metrics')) AS p95_insert_ms,
       countIf(exception_code!=0) AS application_exceptions
FROM system.query_log
WHERE event_date >= today()-1 AND event_time >= now() - INTERVAL 5 MINUTE
  AND user='tuxbuddy_svc' AND type!='QueryStart'
FORMAT Vertical;
