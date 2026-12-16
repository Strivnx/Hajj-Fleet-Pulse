-- =====================================================================
-- m2_dq_report.sql — Milestone 2: the numbers of the data-quality report
-- Run with psql from the project folder (it reads logs/faults.jsonl with \copy).
-- =====================================================================

-- 1. Records per rule over the whole capture.
SELECT rule, sum(records) AS records, round(100.0 * sum(records) / sum(sum(records)) OVER (), 2) AS pct
FROM dq.summary GROUP BY rule ORDER BY records DESC;

-- 2. dq.summary: counts per rule per hour.
SELECT * FROM dq.summary ORDER BY hour, records DESC;

-- 3. One example per rule.
SELECT DISTINCT ON (r.reason) r.reason, r.position_id, p.b_id, p.dt, r.detail
FROM dq.rejected_position r JOIN raw.position p USING (position_id)
ORDER BY r.reason, r.position_id;

-- 4. Comparison with the faults the LOCAL simulator injected (its log: logs/faults.jsonl).
--    For the shared simulator we have no fault log: 4a and 4b are then empty.
--    A faulty record is identified by the (bId, dt) that was sent; a clock-skewed device by its bus and run.
CREATE TEMP TABLE fault_log (line text);
\copy fault_log FROM 'logs/faults.jsonl'

CREATE TEMP TABLE fault AS
SELECT f ->> 'fault'                                                    AS fault,
       coalesce((f ->> 'emitted_bId')::bigint, (f ->> 'bId')::bigint)   AS b_id,   -- unknown_bus: the id that was sent
       (f ->> 'dt')::bigint                                             AS dt,
       (SELECT max(run_no) FROM silver.run r WHERE r.window_start_ms <= (f ->> 'wall_ms')::bigint + 1000) AS run_no
FROM (SELECT line::jsonb AS f FROM fault_log) x
WHERE f ->> 'fault' IN ('duplicate', 'null_field', 'zero_island', 'unknown_bus', 'clock_skew',
                        'late', 'out_of_order', 'gps_jump')
  -- the log is appended to across simulator runs: keep the faults injected while we were capturing
  AND (f ->> 'wall_ms')::bigint + 1000 >= (SELECT min(window_start_ms) FROM silver.run)
  AND (f ->> 'wall_ms')::bigint <= (SELECT max(st) FROM raw.position);

-- 4a. Recall: how many injected faults reached us, and how many of those we rejected.
SELECT f.fault,
       count(*)                                     AS injected,
       count(*) FILTER (WHERE m.received > 0)       AS received,
       count(*) FILTER (WHERE m.rejected > 0)       AS rejected,
       round(100.0 * count(*) FILTER (WHERE m.rejected > 0) / nullif(count(*) FILTER (WHERE m.received > 0), 0), 1) AS recall_pct
FROM fault f
CROSS JOIN LATERAL (
    SELECT count(*) AS received, count(r.position_id) AS rejected
    FROM raw.position p LEFT JOIN dq.rejected_position r USING (position_id)
    WHERE p.b_id = f.b_id
      AND (p.dt = f.dt OR (f.fault = 'clock_skew' AND p.run_no = f.run_no))) m
GROUP BY f.fault ORDER BY f.fault;

-- 4b. Precision: rejected rows that match no injected fault are false positives.
SELECT r.reason,
       count(*)                                  AS rejected,
       count(*) FILTER (WHERE e.explained)       AS match_an_injected_fault,
       count(*) FILTER (WHERE NOT e.explained)   AS false_positives
FROM dq.rejected_position r
JOIN raw.position p USING (position_id)
CROSS JOIN LATERAL (SELECT EXISTS (
    SELECT 1 FROM fault f
    WHERE f.b_id = p.b_id AND (f.dt = p.dt OR (f.fault = 'clock_skew' AND r.reason = 'clock_skew'))) AS explained) e
WHERE EXISTS (SELECT 1 FROM fault)
GROUP BY r.reason ORDER BY rejected DESC;
