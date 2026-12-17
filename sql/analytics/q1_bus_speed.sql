-- =====================================================================
-- q1_bus_speed.sql — Question 1: bus speed (Milestone 4.1)
-- Distance and average speed per bus (one view on mob.bus_run: meters,
-- simulated time), average speed per plan, the five slowest plans, and
-- where their buses spent their time (zone visits + time near the gate).
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS dw;
DROP VIEW IF EXISTS dw.bus_speed, dw.plan_speed, dw.bus_time CASCADE;

-- Distance and time-weighted average speed of every bus (the handout's query, plus the plan).
CREATE VIEW dw.bus_speed AS
SELECT r.b_id, r.run_no, bp.plan_id,
       round((twAvg(speed(r.traj)) * 3.6)::numeric, 1) AS avg_kmh,
       round((length(r.traj) / 1000)::numeric, 1)       AS km
FROM mob.bus_run r
JOIN ref.bus_plan bp ON bp.b_id = r.b_id;

-- Average speed per plan (the mean of its buses' average speeds).
CREATE VIEW dw.plan_speed AS
SELECT s.run_no, s.plan_id, c.company_name, pt.plan_type_name, g.zone_name AS entrance,
       count(s.avg_kmh)          AS buses,
       round(avg(s.avg_kmh), 1)  AS avg_kmh,
       round(avg(s.km), 1)       AS avg_km
FROM dw.bus_speed s
JOIN ref.plan p            ON p.plan_id = s.plan_id
JOIN ref.office o          ON o.office_id = p.office_id
JOIN ref.company c         ON c.company_id = o.company_id
JOIN ref.plan_type pt      ON pt.plan_type_id = p.plan_type_id
LEFT JOIN ref.plan_zone pz ON pz.plan_id = p.plan_id AND pz.role = 'entrance'
LEFT JOIN ref.zone g       ON g.zone_id = pz.zone_id
GROUP BY s.run_no, s.plan_id, c.company_name, pt.plan_type_name, g.zone_name;

-- Where each bus spent its time, in minutes of simulated time: in each kind of zone of its plan
-- (from the zone visits) and within 1.5 km of its plan's gate, the radius in which buses queue
-- (simulator setting congestion_radius_m). The near-gate time includes the time in the gate zone.
CREATE VIEW dw.bus_time AS
SELECT r.b_id, r.run_no, bp.plan_id,
       extract(epoch FROM duration(r.traj)) / 60                                          AS tracked_min,
       coalesce(extract(epoch FROM duration(whenTrue(tDwithin(r.traj, g.key_point_utm, 1500)))) / 60, 0) AS near_gate_min,
       coalesce(v.parking_min, 0) AS parking_min, coalesce(v.pickup_min, 0)  AS pickup_min,
       coalesce(v.gate_min, 0)    AS gate_min,    coalesce(v.dropoff_min, 0) AS dropoff_min
FROM mob.bus_run r
JOIN ref.bus_plan bp       ON bp.b_id = r.b_id
LEFT JOIN ref.plan_zone pz ON pz.plan_id = bp.plan_id AND pz.role = 'entrance'
LEFT JOIN ref.zone g       ON g.zone_id = pz.zone_id
LEFT JOIN LATERAL (
    SELECT sum(extract(epoch FROM zv.dwell)) FILTER (WHERE z.zone_kind = 'parking')  / 60 AS parking_min,
           sum(extract(epoch FROM zv.dwell)) FILTER (WHERE z.zone_kind = 'pickup')   / 60 AS pickup_min,
           sum(extract(epoch FROM zv.dwell)) FILTER (WHERE z.zone_kind = 'entrance') / 60 AS gate_min,
           sum(extract(epoch FROM zv.dwell)) FILTER (WHERE z.zone_kind = 'dropoff')  / 60 AS dropoff_min
    FROM mob.zone_visit zv JOIN ref.zone z ON z.zone_id = zv.zone_id
    WHERE zv.b_id = r.b_id AND zv.run_no = r.run_no) v ON true;

-- 1. Distance and speed per bus (slowest first).
SELECT * FROM dw.bus_speed ORDER BY run_no, avg_kmh NULLS FIRST;

-- 2. Average speed per plan (slowest first).
SELECT * FROM dw.plan_speed ORDER BY run_no, avg_kmh;

-- 3. The five slowest plans, and where their buses spent their time (average minutes per bus),
--    next to the average over all plans.
WITH per_plan AS (
    SELECT s.run_no, s.plan_id, s.entrance, s.buses, s.avg_kmh, s.avg_km,
           round(avg(t.tracked_min)::numeric, 1)                                   AS tracked_min,
           round(avg(t.near_gate_min)::numeric, 1)                                 AS near_gate_min,
           round((100 * sum(t.near_gate_min) / nullif(sum(t.tracked_min), 0))::numeric) AS near_gate_pct,
           round(avg(t.parking_min)::numeric, 1)                                   AS parking_min,
           round(avg(t.pickup_min)::numeric, 1)                                    AS pickup_min,
           round(avg(t.gate_min)::numeric, 1)                                      AS gate_zone_min,
           round(avg(t.dropoff_min)::numeric, 1)                                   AS dropoff_min,
           -- ranked by the unrounded average, so that two plans do not tie only because of rounding
           rank() OVER (PARTITION BY s.run_no ORDER BY avg(b.avg_kmh))             AS slowest_rank
    FROM dw.plan_speed s
    JOIN dw.bus_time t  ON t.plan_id = s.plan_id AND t.run_no = s.run_no
    JOIN dw.bus_speed b ON b.b_id = t.b_id AND b.run_no = t.run_no
    GROUP BY s.run_no, s.plan_id, s.entrance, s.buses, s.avg_kmh, s.avg_km
)
SELECT slowest_rank::text AS plan_rank, left(plan_id::text, 8) AS plan, entrance, buses, avg_kmh, avg_km,
       tracked_min, near_gate_min, near_gate_pct, parking_min, pickup_min, gate_zone_min, dropoff_min
FROM per_plan WHERE slowest_rank <= 5
UNION ALL
SELECT 'all plans', NULL, NULL, sum(buses), round(avg(avg_kmh), 1), round(avg(avg_km), 1),
       round(avg(tracked_min), 1), round(avg(near_gate_min), 1), round(avg(near_gate_pct)),
       round(avg(parking_min), 1), round(avg(pickup_min), 1), round(avg(gate_zone_min), 1), round(avg(dropoff_min), 1)
FROM per_plan;

-- 4. Per gate: the average speed of its plans, and how fast their buses drive within 1.5 km of the gate
--    (where they queue) and elsewhere.
WITH bus AS (
    SELECT g.zone_id, g.zone_name, r.traj, s.avg_kmh, s.plan_id,
           atTime(r.traj, whenTrue(tDwithin(r.traj, g.key_point_utm, 1500))) AS near
    FROM mob.bus_run r
    JOIN dw.bus_speed s   ON s.b_id = r.b_id AND s.run_no = r.run_no
    JOIN ref.plan_zone pz ON pz.plan_id = s.plan_id AND pz.role = 'entrance'
    JOIN ref.zone g       ON g.zone_id = pz.zone_id
), total AS (
    SELECT zone_id, zone_name AS entrance, count(DISTINCT plan_id) AS plans, count(*) AS buses,
           round(avg(avg_kmh), 1)                        AS avg_bus_kmh,
           sum(length(near))                             AS near_m,
           sum(extract(epoch FROM duration(near)))       AS near_s,
           sum(length(traj))                             AS all_m,
           sum(extract(epoch FROM duration(traj)))       AS all_s
    FROM bus GROUP BY zone_id, zone_name
)
SELECT entrance, plans, buses, avg_bus_kmh,
       round((near_m / near_s * 3.6)::numeric, 1)                        AS kmh_near_gate,
       round(((all_m - near_m) / (all_s - near_s) * 3.6)::numeric, 1)    AS kmh_elsewhere
FROM total ORDER BY kmh_near_gate;
