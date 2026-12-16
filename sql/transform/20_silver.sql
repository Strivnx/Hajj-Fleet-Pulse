-- =====================================================================
-- 20_silver.sql — raw.position -> silver.position | dq.rejected_position
--
-- Rebuilds both tables from all raw rows. Each raw row gets the FIRST rule
-- that catches it (the rules run in the order below), or none: then it is
-- accepted. TRUNCATE ... CASCADE also empties mob: run 30 and 31 after it.
--
-- Simulated time (handout 3.3):
--   run    = the run whose windowStart is the latest one at or before dt
--   sim_ts = windowStart + (dt - windowStart) * speedFactor
-- =====================================================================
TRUNCATE silver.run, silver.position, dq.rejected_position CASCADE;

-- ---------- runs: one per windowStart seen in the /status polls ---------------------
INSERT INTO silver.run (run_no, window_start_ms, speed_factor)
SELECT row_number() OVER (ORDER BY window_start), window_start, min(speed_factor)
FROM raw.sim_status
WHERE window_start IS NOT NULL
GROUP BY window_start;

-- ---------- every raw row with its run, simulated time and the simple field checks ---------
CREATE TEMP TABLE stg AS
SELECT p.position_id, p.b_id, p.st, p.dt, p.lt, p.ln, p.sp, p.ang,
       p.st - p.dt                                       AS lag_ms,      -- normally 0.5 s
       r.run_no,
       to_timestamp((r.window_start_ms + (p.dt - r.window_start_ms) * r.speed_factor) / 1000.0) AS sim_ts,
       ST_SetSRID(ST_MakePoint(p.ln, p.lt), 4326)         AS geom,
       -- the run by SERVER time: a device with a wrong clock still belongs to the run it was sent in
       (SELECT max(x.run_no) FROM silver.run x WHERE x.window_start_ms <= p.st) AS sent_in_run,
       CASE
           WHEN p.b_id IS NULL OR p.st IS NULL OR p.dt IS NULL OR p.lt IS NULL OR p.ln IS NULL OR p.sp IS NULL
                THEN 'missing_field'
           WHEN NOT EXISTS (SELECT 1 FROM ref.bus_plan bp WHERE bp.b_id = p.b_id)
                THEN 'unknown_bus'                       -- not a bus of GET /buses
           WHEN p.lt = 0 AND p.ln = 0
                THEN 'zero_position'
           WHEN p.lt NOT BETWEEN 20.5 AND 22.5 OR p.ln NOT BETWEEN 38.5 AND 41.5   -- outside the Makkah area
                OR p.sp NOT BETWEEN 0 AND 250 OR p.ang NOT BETWEEN 0 AND 359
                THEN 'out_of_range'
       END                                               AS reason,
       NULL::text                                        AS detail
FROM raw.position p
LEFT JOIN LATERAL (SELECT * FROM silver.run x WHERE x.window_start_ms <= p.dt
                   ORDER BY x.window_start_ms DESC LIMIT 1) r ON true;

-- The normal transmission lag st - dt (the same for every bus): the median of all records.
CREATE TEMP TABLE normal AS
SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lag_ms) AS lag_ms FROM stg WHERE reason IS NULL;

-- ---------- duplicates: keep the first record received for each (bus, device time) ----------
UPDATE stg s
SET reason = CASE WHEN d.exact_copy > 1 THEN 'duplicate' ELSE 'duplicate_bus_dt' END
FROM (SELECT position_id,
             row_number() OVER (PARTITION BY b_id, dt ORDER BY position_id)                     AS copy_no,
             row_number() OVER (PARTITION BY b_id, st, dt, lt, ln, sp, ang ORDER BY position_id) AS exact_copy
      FROM stg WHERE reason IS NULL) d
WHERE s.position_id = d.position_id AND d.copy_no > 1;

-- ---------- clock skew: a device whose MEDIAN lag in a run is more than 30 s off the normal lag ----------
-- Its clock is wrong, so its dt and sim_ts cannot be trusted: all its records of that run are rejected.
-- (A late record is one record with a big lag; a skewed clock gives every record the same big lag.)
UPDATE stg s
SET reason = 'clock_skew', detail = format('device clock off by %s s', round(b.lag_ms::numeric / 1000))
FROM (SELECT b_id, sent_in_run, percentile_cont(0.5) WITHIN GROUP (ORDER BY lag_ms) - (SELECT lag_ms FROM normal) AS lag_ms
      FROM stg WHERE reason IS NULL
      GROUP BY b_id, sent_in_run
      HAVING count(*) >= 3) b
WHERE s.reason IS NULL AND s.b_id = b.b_id AND s.sent_in_run = b.sent_in_run AND abs(b.lag_ms) > 30000;

-- ---------- no run: device time before the first windowStart --------------------------------
UPDATE stg SET reason = 'no_run' WHERE reason IS NULL AND run_no IS NULL;

-- ---------- late and out-of-order arrivals ---------------------------------------------------
--   late:         st - dt is more than 30 s above normal (the record was held back)
--   out_of_order: more than 5 s above normal, or it arrived after a newer report of the same bus
UPDATE stg s
SET reason = CASE WHEN a.extra_ms > 30000 THEN 'late' ELSE 'out_of_order' END,
    detail = format('arrived %s s later than normal', round(a.extra_ms::numeric / 1000, 1))
FROM (SELECT position_id, dt, lag_ms - (SELECT lag_ms FROM normal) AS extra_ms,
             max(dt) OVER (PARTITION BY b_id ORDER BY st, position_id
                           ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS newest_dt_before
      FROM stg WHERE reason IS NULL) a
WHERE s.position_id = a.position_id AND (a.extra_ms > 5000 OR a.dt < a.newest_dt_before);

-- ---------- impossible jumps (GPS spikes), on simulated time -----------------------------------
-- Implied speed to the previous and to the next accepted report of the bus in the run (LAG/LEAD +
-- ST_DistanceSphere). Buses here drive below 100 km/h; a GPS jump of 5 km gives several hundred km/h.
-- A spike is a detour: going previous -> point -> next is more than 3 km longer than previous -> next
-- directly, and the point implies more than 150 km/h on at least one side (next to a reporting gap the
-- other side can look slow). A bus covers about 1 km between two normal reports, so a real bus does not do
-- this. The good point after a spike makes no detour, so it is normally not blamed (only in rare cases,
-- e.g. a good point between two spikes).
-- First and last points have one neighbour only: they are checked after the spikes in the middle are gone.
CREATE TEMP VIEW speeds AS
SELECT position_id, kmh_in, kmh_out, m_in, m_out, m_skip
FROM (SELECT position_id,
             ST_DistanceSphere(lag(geom) OVER w, geom)        AS m_in,     -- meters from the previous report
             ST_DistanceSphere(geom, lead(geom) OVER w)       AS m_out,    -- meters to the next report
             ST_DistanceSphere(lag(geom) OVER w, lead(geom) OVER w) AS m_skip,  -- previous to next, skipping this one
             extract(epoch FROM sim_ts - lag(sim_ts) OVER w)  AS s_in,
             extract(epoch FROM lead(sim_ts) OVER w - sim_ts) AS s_out
      FROM stg
      WHERE reason IS NULL
      WINDOW w AS (PARTITION BY b_id, run_no ORDER BY sim_ts)) d
CROSS JOIN LATERAL (SELECT m_in / nullif(s_in, 0) * 3.6 AS kmh_in, m_out / nullif(s_out, 0) * 3.6 AS kmh_out) k;

UPDATE stg s SET reason = 'impossible_jump',
                 detail = format('%s km/h from the previous report, %s km/h to the next', round(v.kmh_in), round(v.kmh_out))
FROM speeds v
WHERE s.position_id = v.position_id
  AND greatest(v.kmh_in, v.kmh_out) > 150
  AND v.m_in + v.m_out - v.m_skip > 3000;

UPDATE stg s SET reason = 'impossible_jump',
                 detail = format('%s km/h to its only neighbour', round(coalesce(v.kmh_in, v.kmh_out)))
FROM speeds v
WHERE s.position_id = v.position_id AND (v.kmh_in IS NULL OR v.kmh_out IS NULL) AND coalesce(v.kmh_in, v.kmh_out) > 150;

-- ---------- write the results ----------------------------------------------------------------
INSERT INTO dq.rejected_position (position_id, reason, detail)
SELECT position_id, reason, detail FROM stg WHERE reason IS NOT NULL;

INSERT INTO silver.position (position_id, b_id, run_no, st, dt, sim_ts, lt, ln, sp, ang, geom)
SELECT position_id, b_id, run_no, st, dt, sim_ts, lt, ln, sp, ang, geom FROM stg WHERE reason IS NULL;

UPDATE raw.position p SET run_no = s.run_no FROM stg s
WHERE p.position_id = s.position_id AND p.run_no IS DISTINCT FROM s.run_no;

ANALYZE silver.position;

-- Every raw row is in exactly one of the two tables:
SELECT (SELECT count(*) FROM stg)                    AS raw_rows,
       (SELECT count(*) FROM silver.position)        AS accepted,
       (SELECT count(*) FROM dq.rejected_position)   AS rejected,
       (SELECT count(*) FROM stg) = (SELECT count(*) FROM silver.position) + (SELECT count(*) FROM dq.rejected_position)
                                                     AS balanced;
