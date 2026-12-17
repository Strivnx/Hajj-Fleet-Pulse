-- =====================================================================
-- 10_ref.sql — raw staging (plans.csv, buses.csv, GET /buses) -> ref (3NF)
-- Rebuilds the ref tables from scratch. TRUNCATE ... CASCADE also empties
-- the layers built on ref (silver, dq, mob): run 20, 30 and 31 after it.
-- =====================================================================
TRUNCATE ref.company, ref.office, ref.carrier, ref.plan_type, ref.transport_type, ref.zone,
         ref.plan, ref.plan_zone, ref.bus, ref.bus_plan RESTART IDENTITY CASCADE;

-- The "middle" of an area, as the simulator computes it: the mean of the polygon's outer
-- vertices (closing vertex excluded). The centroid of a MULTIPOINT is the mean of its points.
CREATE OR REPLACE FUNCTION ref.vertex_mean(area geometry) RETURNS geometry
LANGUAGE sql IMMUTABLE AS $$
    SELECT ST_Centroid(ST_Collect(v.geom))
    FROM ST_Dump(area) AS poly,
         ST_DumpPoints(ST_ExteriorRing(poly.geom)) AS v
    WHERE v.path[1] < ST_NPoints(ST_ExteriorRing(poly.geom))
$$;

-- ---------- lookup tables ----------------------------------------------------
INSERT INTO ref.company (company_name)
SELECT owner_company_name FROM raw.plan_csv
UNION
SELECT service_company FROM raw.bus_csv;

INSERT INTO ref.office (company_id, office_number)
SELECT DISTINCT c.company_id, p.owner_office_number
FROM raw.plan_csv p JOIN ref.company c ON c.company_name = p.owner_company_name;

INSERT INTO ref.plan_type (plan_type_name) SELECT DISTINCT plan_type_name FROM raw.plan_csv;
INSERT INTO ref.transport_type (transport_type_name) SELECT DISTINCT transport_type_name FROM raw.plan_csv;
INSERT INTO ref.carrier (carrier_code, carrier_name) SELECT DISTINCT carrier_code, carrier_name_en FROM raw.bus_csv;

-- ---------- plans --------------------------------------------------------------
INSERT INTO ref.plan (plan_id, office_id, plan_type_id, transport_type_id, phase, number_of_buses, allocated_haj,
                      pickup_camp, dropoff_camp, start_time, start_hijri_day, end_time, end_hijri_day,
                      approved_path, internal_path, updated_at)
SELECT p.plan_id::uuid, o.office_id, pt.plan_type_id, tt.transport_type_id, p.period,
       p.number_of_buses::int, p.allocated_haj::int, p.start_point_name, p.end_point_name,
       p.timing_start_at::time, p.timing_start_at_hijri::smallint, p.timing_end_at::time, p.timing_end_at_hijri::smallint,
       ST_GeomFromText(p.path_geom, 4326), ST_GeomFromText(p.internal_path, 4326), p.updated_at::timestamp
FROM raw.plan_csv p
JOIN ref.company c         ON c.company_name = p.owner_company_name
JOIN ref.office o          ON o.company_id = c.company_id AND o.office_number = p.owner_office_number
JOIN ref.plan_type pt      ON pt.plan_type_name = p.plan_type_name
JOIN ref.transport_type tt ON tt.transport_type_name = p.transport_type_name;

-- ---------- zones: one row per plan and role first, then deduplicated ----------------
CREATE TEMP TABLE plan_zone_src AS
SELECT plan_id::uuid AS plan_id, 'get_parking' AS role, 'parking' AS zone_kind, get_parking_name AS zone_name,
       ST_GeomFromText(get_parking_geom, 4326) AS area, ref.vertex_mean(ST_GeomFromText(get_parking_geom, 4326)) AS key_point
FROM raw.plan_csv WHERE get_parking_geom IS NOT NULL
UNION ALL
SELECT plan_id::uuid, 'set_parking', 'parking', set_parking_name,
       ST_GeomFromText(set_parking_geom, 4326), ref.vertex_mean(ST_GeomFromText(set_parking_geom, 4326))
FROM raw.plan_csv WHERE set_parking_geom IS NOT NULL
UNION ALL
SELECT plan_id::uuid, 'pickup', 'pickup', start_point_name, NULL, ST_GeomFromText(start_point_geom, 4326)
FROM raw.plan_csv WHERE start_point_geom IS NOT NULL
UNION ALL
SELECT plan_id::uuid, 'entrance', 'entrance', entrance_name,
       ST_GeomFromText(entrance_polygon, 4326), ST_GeomFromText(entrance_point_geom, 4326)
FROM raw.plan_csv WHERE entrance_polygon IS NOT NULL AND entrance_point_geom IS NOT NULL
UNION ALL
SELECT plan_id::uuid, 'dropoff', 'dropoff', end_point_name,
       ST_GeomFromText(end_geom, 4326), ref.vertex_mean(ST_GeomFromText(end_geom, 4326))
FROM raw.plan_csv WHERE end_geom IS NOT NULL;

-- A zone is identified by its kind and geometry. Pickup points are shared by several camps, so a
-- pickup zone gets no name (the camp names stay on the plan); other zones take the name of the area.
INSERT INTO ref.zone (zone_kind, zone_name, area, key_point)
SELECT zone_kind, min(zone_name) FILTER (WHERE zone_kind <> 'pickup'), area, key_point
FROM plan_zone_src
GROUP BY zone_kind, area, key_point;

INSERT INTO ref.plan_zone (plan_id, role, zone_id)
SELECT s.plan_id, s.role, z.zone_id
FROM plan_zone_src s
JOIN ref.zone z ON z.zone_kind = s.zone_kind AND z.key_point = s.key_point
               AND z.area IS NOT DISTINCT FROM s.area;      -- the same equality as GROUP BY above

-- ---------- buses and the bus-to-plan bridge ----------------------------------------------
INSERT INTO ref.bus (b_id, plate, category, seats, carrier_id, company_id)
SELECT b.bus_id::bigint, b.plate, b.category, b.seats::smallint, ca.carrier_id, co.company_id
FROM raw.bus_csv b
JOIN ref.carrier ca ON ca.carrier_code = b.carrier_code
JOIN ref.company co ON co.company_name = b.service_company;

INSERT INTO ref.bus_plan (b_id, plan_id, bus_index)
SELECT b_id, (payload->>'planId')::uuid, split_part(payload->>'busId', ':', 2)::smallint
FROM raw.bus_api;

-- Fresh statistics: without them the planner picks a slow plan for the zone events (31) on a new database.
ANALYZE ref.zone, ref.plan_zone, ref.bus_plan;

-- ---------- check: nothing lost on the way ------------------------------------------------
SELECT (SELECT count(*) FROM raw.plan_csv)  AS plans_in_csv,  (SELECT count(*) FROM ref.plan)      AS plans,
       (SELECT count(*) FROM raw.bus_csv)   AS buses_in_csv,  (SELECT count(*) FROM ref.bus)       AS buses,
       (SELECT count(*) FROM raw.bus_api)   AS buses_in_api,  (SELECT count(*) FROM ref.bus_plan)  AS bus_plan,
       (SELECT count(*) FROM plan_zone_src) AS plan_zone_src, (SELECT count(*) FROM ref.plan_zone) AS plan_zones,
       (SELECT count(*) FROM ref.zone)      AS distinct_zones;
