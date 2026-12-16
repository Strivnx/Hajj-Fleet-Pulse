-- =====================================================================
-- 04_mob.sql — moving objects (Milestone 3), MobilityDB 1.3
-- Trajectories are in UTM zone 37N (EPSG:32637) and simulated time, so
-- length() is in meters and speed() in m/s.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS mob;

-- One trajectory per bus per run.
CREATE TABLE IF NOT EXISTS mob.bus_run (
    b_id    bigint  NOT NULL REFERENCES ref.bus,
    run_no  integer NOT NULL REFERENCES silver.run,
    traj    tgeompoint NOT NULL,          -- split into sequences at reporting gaps > 5 min
    PRIMARY KEY (b_id, run_no)
);
CREATE INDEX IF NOT EXISTS bus_run_traj_gist ON mob.bus_run USING gist (traj);

-- One row per visit of a bus to one of its plan's zones. The zone's role in the plan
-- follows from ref.bus_plan and ref.plan_zone, so it is not stored again here.
CREATE TABLE IF NOT EXISTS mob.zone_visit (
    b_id      bigint  NOT NULL,
    run_no    integer NOT NULL,
    zone_id   integer NOT NULL REFERENCES ref.zone,
    visit_no  integer NOT NULL CHECK (visit_no > 0),     -- 1st, 2nd ... visit of this bus to this zone
    enter_ts  timestamptz NOT NULL,
    exit_ts   timestamptz NOT NULL,
    dwell     interval GENERATED ALWAYS AS (exit_ts - enter_ts) STORED,
    PRIMARY KEY (b_id, run_no, zone_id, visit_no),
    FOREIGN KEY (b_id, run_no) REFERENCES mob.bus_run,
    CHECK (exit_ts >= enter_ts)
);
