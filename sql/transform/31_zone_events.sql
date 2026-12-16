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

-- Every bus, every role of its plan: how many buses visited it, and how long they stayed.
SELECT pz.role,
       count(*)                                     AS bus_runs,
       count(*) FILTER (WHERE v.visits > 0)         AS visited,
       round(avg(v.dwell_min) FILTER (WHERE v.visits > 0), 1) AS avg_dwell_min
FROM mob.bus_run r
JOIN ref.bus_plan bp  ON bp.b_id = r.b_id
JOIN ref.plan_zone pz ON pz.plan_id = bp.plan_id
CROSS JOIN LATERAL (SELECT count(*) AS visits, sum(extract(epoch FROM zv.dwell)) / 60 AS dwell_min
                    FROM mob.zone_visit zv
                    WHERE zv.b_id = r.b_id AND zv.run_no = r.run_no AND zv.zone_id = pz.zone_id) v
GROUP BY pz.role
ORDER BY min(CASE pz.role WHEN 'get_parking' THEN 1 WHEN 'pickup' THEN 2 WHEN 'entrance' THEN 3
                          WHEN 'dropoff' THEN 4 ELSE 5 END);
