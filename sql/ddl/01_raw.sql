-- =====================================================================
-- 01_raw.sql — raw layer (Milestone 1)
-- Data lands here exactly as received. No constraints that could make an
-- insert fail: a bad record must be stored (and judged later), not lost.
-- CREATE ... IF NOT EXISTS: running this file again never deletes data.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS raw;

-- One row per GPS record from /ws/positions (the handout's table + batch_id).
CREATE TABLE IF NOT EXISTS raw.position (
    position_id  bigserial PRIMARY KEY,
    b_id         bigint,
    st           bigint,             -- server send time, epoch ms (wall clock)
    dt           bigint,             -- device time, epoch ms (wall clock)
    lt           double precision,
    ln           double precision,
    sp           real,
    ang          smallint,
    run_no       integer,            -- filled by sql/transform/20_silver.sql
    payload      jsonb NOT NULL,     -- the original record
    batch_id     bigint,             -- the micro-batch that wrote it (raw.load_audit)
    ingested_at  timestamptz NOT NULL DEFAULT now()
);

-- One row per micro-batch, written in the same transaction as the batch.
CREATE TABLE IF NOT EXISTS raw.load_audit (
    batch_id     bigserial PRIMARY KEY,
    batch_time   timestamptz NOT NULL DEFAULT now(),
    rows_loaded  integer NOT NULL,
    first_st     bigint,
    last_st      bigint
);

-- One row per GET /status poll (every minute).
CREATE TABLE IF NOT EXISTS raw.sim_status (
    status_id     bigserial PRIMARY KEY,
    polled_at     timestamptz NOT NULL DEFAULT now(),
    running       boolean,
    finished      boolean,
    runs          integer,
    window_start  bigint,             -- epoch ms
    speed_factor  double precision,
    active_buses  integer,
    payload       jsonb NOT NULL      -- the whole /status answer
);

-- Reference data staging: the CSV files as text (column names = CSV header) and GET /buses.
CREATE TABLE IF NOT EXISTS raw.plan_csv (
    plan_id text, owner_company_name text, owner_office_number text, plan_type_name text,
    period text, transport_type_name text, number_of_buses text, allocated_haj text,
    timing_start_at text, timing_start_at_hijri text, timing_end_at text, timing_end_at_hijri text,
    get_parking_name text, get_parking_geom text, set_parking_name text, set_parking_geom text,
    start_point_name text, start_point_geom text, entrance_name text, entrance_point_geom text,
    entrance_polygon text, end_point_name text, end_geom text, path_geom text, internal_path text,
    updated_at text
);

CREATE TABLE IF NOT EXISTS raw.bus_csv (
    service_company text, bus_id text, carrier_code text, carrier_name_en text,
    plate text, category text, seats text
);

CREATE TABLE IF NOT EXISTS raw.bus_api (
    b_id     bigint PRIMARY KEY,
    payload  jsonb NOT NULL           -- one item of GET /buses
);
