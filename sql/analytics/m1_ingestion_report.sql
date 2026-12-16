-- =====================================================================
-- m1_ingestion_report.sql — Milestone 1 deliverable
-- Records received per minute compared with activeBuses / 5 per second,
-- and the load-audit table.
-- =====================================================================

-- 1. Per /status poll: the records whose server time st falls in the minute before the poll,
--    against the expected activeBuses / 5 per second (= activeBuses * 12 per minute) and against the
--    simulator's own count of reports sent in that minute.
SELECT s.polled_at, s.runs, s.running, s.active_buses,
       n.records                                                          AS records_last_minute,
       s.active_buses * 12                                                AS expected_active_div_5,
       (s.payload -> 'reporting' ->> 'reportsLastMinute')::int            AS simulator_sent_last_minute,
       round(n.records / nullif(s.active_buses * 12.0, 0), 2)             AS ratio_to_expected
FROM raw.sim_status s
CROSS JOIN LATERAL (
    SELECT count(*) AS records FROM raw.position p
    WHERE p.st >  extract(epoch FROM s.polled_at) * 1000 - 60000
      AND p.st <= extract(epoch FROM s.polled_at) * 1000) n
ORDER BY s.polled_at;

-- 2. The whole capture: every received record is in raw.position, every batch is audited.
SELECT (SELECT count(*) FROM raw.position)                        AS raw_rows,
       (SELECT sum(rows_loaded) FROM raw.load_audit)              AS rows_in_load_audit,
       (SELECT count(*) FROM raw.position WHERE batch_id IS NULL) AS rows_without_batch,
       (SELECT max((payload ->> 'reportsSent')::bigint) FROM raw.sim_status) AS simulator_reports_sent;

-- 3. The load audit: batches, rows per batch, time between batches.
SELECT count(*)                                         AS batches,
       sum(rows_loaded)                                 AS rows_loaded,
       min(batch_time)                                  AS first_batch,
       max(batch_time)                                  AS last_batch,
       round(avg(rows_loaded), 1)                       AS avg_rows_per_batch,
       max(rows_loaded)                                 AS max_rows_per_batch,
       round(extract(epoch FROM (max(batch_time) - min(batch_time)) / nullif(count(*) - 1, 0))::numeric, 2)
                                                        AS avg_seconds_between_batches
FROM raw.load_audit;

-- 4. The last ten batches, as stored.
SELECT * FROM raw.load_audit ORDER BY batch_id DESC LIMIT 10;
