-- =====================================================================
-- 02_ref.sql — normalized (3NF) reference model (Milestone 2.1)
--
--   company 1─* office 1─* plan *─1 plan_type
--                          plan *─1 transport_type
--                          plan 1─* plan_zone *─1 zone   (zones are shared by many plans)
--   company 1─* bus *─1 carrier
--               bus 1─1 bus_plan *─1 plan                (from GET /buses)
--
-- Every non-key column depends on the key, the whole key and nothing but the key:
-- a plan's company is not stored on the plan (it follows from the office), a carrier's
-- name is stored once in carrier, and a zone's geometry is stored once, not once per plan.
-- Geometries are kept in WGS84 (4326) as delivered, and transformed ONCE into stored
-- UTM 37N columns (EPSG:32637, meters) that the analysis uses.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS ref;

CREATE TABLE IF NOT EXISTS ref.company (
    company_id    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_name  text NOT NULL UNIQUE CHECK (company_name <> '')
);

CREATE TABLE IF NOT EXISTS ref.office (
    office_id      smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_id     smallint NOT NULL REFERENCES ref.company,
    office_number  text NOT NULL CHECK (office_number ~ '^[0-9]+$'),
    UNIQUE (company_id, office_number)          -- the same office number exists in two companies
);

CREATE TABLE IF NOT EXISTS ref.carrier (
    carrier_id    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    carrier_code  text NOT NULL UNIQUE,
    carrier_name  text NOT NULL UNIQUE
);

CREATE TABLE IF NOT EXISTS ref.plan_type (
    plan_type_id    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    plan_type_name  text NOT NULL UNIQUE           -- e.g. افاضة, تصعيد تروية
);

CREATE TABLE IF NOT EXISTS ref.transport_type (
    transport_type_id    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transport_type_name  text NOT NULL UNIQUE      -- تقليدي رد (one trip per bus)
);

-- A place a bus must visit: parking area, pickup point, entrance gate or drop-off area.
-- Deduplicated: one row per distinct (kind, area, key point), shared by all plans that use it.
--   area       the polygon from plans.csv (NULL for a pickup point)
--   key_point  where buses stop: the pickup point, the gate point, or the middle of the area
--   geom_utm   the zone used for zone events = area ∪ a 50 m disc round the key point, in meters
--              (some key points lie outside their polygon; the disc makes the zone contain them)
CREATE TABLE IF NOT EXISTS ref.zone (
    zone_id        integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    zone_kind      text NOT NULL CHECK (zone_kind IN ('parking', 'pickup', 'entrance', 'dropoff')),
    zone_name      text,
    area           geometry(Geometry, 4326) CHECK (ST_GeometryType(area) IN ('ST_Polygon', 'ST_MultiPolygon')),
    key_point      geometry(Point, 4326) NOT NULL,
    key_point_utm  geometry(Point, 32637) GENERATED ALWAYS AS (ST_Transform(key_point, 32637)) STORED,
    geom_utm       geometry(Geometry, 32637) GENERATED ALWAYS AS (
                       CASE WHEN area IS NULL THEN ST_Buffer(ST_Transform(key_point, 32637), 50)
                            ELSE ST_Union(ST_Transform(area, 32637), ST_Buffer(ST_Transform(key_point, 32637), 50))
                       END) STORED,
    CHECK (zone_kind = 'pickup' OR area IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS zone_geom_utm_gist ON ref.zone USING gist (geom_utm);

CREATE TABLE IF NOT EXISTS ref.plan (
    plan_id            uuid PRIMARY KEY,
    office_id          smallint NOT NULL REFERENCES ref.office,
    plan_type_id       smallint NOT NULL REFERENCES ref.plan_type,
    transport_type_id  smallint NOT NULL REFERENCES ref.transport_type,
    phase              text     NOT NULL,           -- فترة اولى / ثانية / ثالثة
    number_of_buses    integer  NOT NULL CHECK (number_of_buses > 0),
    allocated_haj      integer  NOT NULL CHECK (allocated_haj >= 0),
    pickup_camp        text,                        -- start_point_name, e.g. C-036
    dropoff_camp       text,                        -- end_point_name
    start_time         time     NOT NULL,
    start_hijri_day    smallint NOT NULL CHECK (start_hijri_day BETWEEN 1 AND 30),
    end_time           time     NOT NULL,
    end_hijri_day      smallint NOT NULL CHECK (end_hijri_day BETWEEN 1 AND 30),
    approved_path      geometry(LineString, 4326),  -- path_geom: the approved road to the entrance
    internal_path      geometry(LineString, 4326),  -- the approved route inside the holy site
    updated_at         timestamp NOT NULL,
    CHECK (approved_path IS NOT NULL OR internal_path IS NOT NULL)
);

-- Which zone plays which role in a plan (get_parking and set_parking are often the same zone).
CREATE TABLE IF NOT EXISTS ref.plan_zone (
    plan_id  uuid    NOT NULL REFERENCES ref.plan,
    role     text    NOT NULL CHECK (role IN ('get_parking', 'pickup', 'entrance', 'dropoff', 'set_parking')),
    zone_id  integer NOT NULL REFERENCES ref.zone,
    PRIMARY KEY (plan_id, role)
);

CREATE TABLE IF NOT EXISTS ref.bus (
    b_id        bigint   PRIMARY KEY CHECK (b_id > 0),
    plate       text     NOT NULL UNIQUE,
    category    text     NOT NULL,                  -- COATCH, ...
    seats       smallint NOT NULL CHECK (seats BETWEEN 1 AND 100),
    carrier_id  smallint NOT NULL REFERENCES ref.carrier,
    company_id  smallint NOT NULL REFERENCES ref.company   -- the bus's service company
);

-- Bus-to-plan assignment from GET /buses (busId = "<planId>:<index>"). One plan per bus.
CREATE TABLE IF NOT EXISTS ref.bus_plan (
    b_id       bigint   PRIMARY KEY REFERENCES ref.bus,
    plan_id    uuid     NOT NULL REFERENCES ref.plan,
    bus_index  smallint NOT NULL CHECK (bus_index >= 0),
    UNIQUE (plan_id, bus_index)
);
