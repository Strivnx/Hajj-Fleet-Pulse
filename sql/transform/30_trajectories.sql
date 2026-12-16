-- =====================================================================
-- 30_trajectories.sql — silver.position -> mob.bus_run (one trajectory per bus per run)
--
-- * Timestamps are simulated time (sim_ts). silver guarantees UNIQUE (b_id, run_no, sim_ts),
--   so the timestamps of each trajectory are strictly increasing.
-- * transform(..., 32637): UTM zone 37N, so distances are in meters.
-- * Long gaps: a sequence joins consecutive points with a straight line, even when the tracker
--   was silent for a long time. tgeompointSeqSetGaps starts a new sequence when two consecutive
--   points are more than 5 minutes of simulated time apart:
--     - a bus reports on average every 5 s wall clock = 50 s simulated; the query at the end
--       shows that 99.9 % of the gaps between accepted points are far below 5 minutes;
--     - a tracker drop-out lasts minutes, and a straight line over it would cut corners and
--       distort distance, speed and zone visits.
-- =====================================================================
TRUNCATE mob.bus_run CASCADE;

INSERT INTO mob.bus_run (b_id, run_no, traj)
SELECT b_id, run_no,
       transform(tgeompointSeqSetGaps(array_agg(tgeompoint(geom, sim_ts) ORDER BY sim_ts),
                                      interval '5 minutes'),
                 32637)
FROM silver.position
GROUP BY b_id, run_no;

ANALYZE mob.bus_run;

-- The gaps between consecutive accepted reports of a bus (simulated seconds): the 5-minute threshold.
WITH gap AS (
    SELECT extract(epoch FROM sim_ts - lag(sim_ts) OVER (PARTITION BY b_id, run_no ORDER BY sim_ts)) AS s
    FROM silver.position
)
SELECT count(s)                                                       AS gaps,
       round(avg(s)::numeric, 1)                                      AS mean_s,
       percentile_cont(0.5)   WITHIN GROUP (ORDER BY s)               AS median_s,
       round(percentile_cont(0.999) WITHIN GROUP (ORDER BY s)::numeric) AS p999_s,
       max(s)                                                         AS max_s,
       count(*) FILTER (WHERE s > 300)                                AS gaps_over_5_min
FROM gap;

SELECT count(*)                                         AS trajectories,
       sum(numSequences(traj))                          AS sequences,
       count(*) FILTER (WHERE numSequences(traj) > 1)   AS split_at_a_gap
FROM mob.bus_run;
