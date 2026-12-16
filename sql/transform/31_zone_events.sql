-- =====================================================================
-- 31_zone_events.sql — mob.bus_run x ref.zone -> mob.zone_visit
--
-- Each bus is joined only to the zones of its own plan. A zone (ref.zone.geom_utm) is the
-- polygon from the plan plus a 50 m disc round the key point where buses stop, in meters.
-- As in the handout, a bus counts as inside when it is within 30 m of the zone (GPS margin).
-- tDwithin accepts only points, so we buffer the zone and use tIntersects:
--     whenTrue(tIntersects(traj, buffered zone))   the periods the bus was inside (tstzspanset)
--     spans(...)                                    one span per visit: lower = enter, upper = exit
-- eDwithin in the WHERE clause skips bus/zone pairs that never come within 30 m.
-- =====================================================================
TRUNCATE mob.zone_visit;

INSERT INTO mob.zone_visit (b_id, run_no, zone_id, visit_no, enter_ts, exit_ts)
SELECT r.b_id, r.run_no, z.zone_id, v.visit_no, lower(v.span), upper(v.span)
FROM mob.bus_run r
JOIN ref.bus_plan bp ON bp.b_id = r.b_id
JOIN (SELECT DISTINCT plan_id, zone_id FROM ref.plan_zone) pz ON pz.plan_id = bp.plan_id  -- a parking zone is often both get and set
JOIN ref.zone z      ON z.zone_id = pz.zone_id
CROSS JOIN LATERAL unnest(spans(whenTrue(tIntersects(r.traj, ST_Buffer(z.geom_utm, 30))))) WITH ORDINALITY AS v(span, visit_no)
WHERE eDwithin(r.traj, z.geom_utm, 30);

ANALYZE mob.zone_visit;

-- Every bus and every role of its plan, with or without a visit: the number of visits, the total dwell,
-- and how near the bus came to the zone (meters; 0 = inside).
CREATE OR REPLACE VIEW mob.bus_role AS
SELECT r.b_id, r.run_no, pz.role, pz.zone_id, v.visits, v.dwell_min,
       r.traj |=| z.geom_utm                                        AS nearest_m,
       numSequences(r.traj) > 1                                     AS has_gap
FROM mob.bus_run r
JOIN ref.bus_plan bp  ON bp.b_id = r.b_id
JOIN ref.plan_zone pz ON pz.plan_id = bp.plan_id
JOIN ref.zone z       ON z.zone_id = pz.zone_id
CROSS JOIN LATERAL (SELECT count(*) AS visits, sum(extract(epoch FROM zv.dwell)) / 60 AS dwell_min
                    FROM mob.zone_visit zv
                    WHERE zv.b_id = r.b_id AND zv.run_no = r.run_no AND zv.zone_id = pz.zone_id) v;

-- 1. Per role: how many buses visited the zone, and how long they stayed.
SELECT role,
       count(*)                                     AS bus_runs,
       count(*) FILTER (WHERE visits > 0)           AS visited,
       round(100.0 * count(*) FILTER (WHERE visits > 0) / count(*), 1) AS pct,
       round(avg(dwell_min), 1)                     AS avg_dwell_min
FROM mob.bus_role
GROUP BY role
ORDER BY min(CASE role WHEN 'get_parking' THEN 1 WHEN 'pickup' THEN 2 WHEN 'entrance' THEN 3
                       WHEN 'dropoff' THEN 4 ELSE 5 END);

-- 2. The missing visits, explained: each bus without a visit gets the first reason that applies.
--    A bus drives up to about 750 m between two normal reports (50 s simulated).
SELECT CASE WHEN m.role LIKE '%parking' THEN 'parking' ELSE 'pickup, entrance, dropoff' END AS zones,
       CASE WHEN m.has_gap THEN 'tracker drop-out (gap over 5 min)'
            WHEN m.role = 'entrance' AND EXISTS (
                 SELECT 1 FROM mob.bus_run r JOIN ref.zone o ON eDwithin(r.traj, o.geom_utm, 30)
                 WHERE r.b_id = m.b_id AND r.run_no = m.run_no AND o.zone_kind = 'entrance' AND o.zone_id <> m.zone_id)
                 THEN 'used the gate of another plan'
            WHEN m.nearest_m <= 750 THEN 'passed between two reports'
            ELSE 'reports stopped before the zone' END                                      AS reason,
       count(DISTINCT (m.b_id, m.run_no, m.zone_id)) AS missing_visits,
       round(max(m.nearest_m))                       AS farthest_m
FROM mob.bus_role m
WHERE m.visits = 0
GROUP BY 1, 2 ORDER BY 1, 3 DESC;
