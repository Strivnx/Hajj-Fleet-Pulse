-- =====================================================================
-- 03_silver_dq.sql — cleaned layer and data-quality quarantine (Milestone 2.2–2.4)
-- Every raw.position row ends up in exactly ONE of
--     silver.position        accepted, with run_no and simulated time
--     dq.rejected_position   rejected, with the rule that caught it
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS silver;
CREATE SCHEMA IF NOT EXISTS dq;

-- One row per simulator run, from the /status polls.
CREATE TABLE IF NOT EXISTS silver.run (
    run_no           integer PRIMARY KEY,               -- 1, 2, ... in windowStart order
    window_start_ms  bigint  NOT NULL UNIQUE,
    speed_factor     double precision NOT NULL CHECK (speed_factor > 0)
);

CREATE TABLE IF NOT EXISTS silver.position (
    position_id  bigint PRIMARY KEY REFERENCES raw.position,
    b_id         bigint  NOT NULL REFERENCES ref.bus,
    run_no       integer NOT NULL REFERENCES silver.run,
    st           bigint  NOT NULL,
    dt           bigint  NOT NULL,
    sim_ts       timestamptz NOT NULL,                  -- windowStart + (dt - windowStart) * speedFactor
    lt           double precision NOT NULL CHECK (lt BETWEEN 20.5 AND 22.5),    -- Makkah area
    ln           double precision NOT NULL CHECK (ln BETWEEN 38.5 AND 41.5),
    sp           real NOT NULL CHECK (sp BETWEEN 0 AND 250),
    ang          smallint CHECK (ang BETWEEN 0 AND 359),
    geom         geometry(Point, 4326) NOT NULL,
    -- tgeompointSeq needs strictly increasing timestamps per bus and run: guaranteed here
    CONSTRAINT position_bus_run_ts_key UNIQUE (b_id, run_no, sim_ts)
);

CREATE TABLE IF NOT EXISTS dq.rejected_position (
    position_id  bigint PRIMARY KEY REFERENCES raw.position,
    reason       text NOT NULL CHECK (reason IN (
                     'missing_field', 'unknown_bus', 'zero_position', 'out_of_range', 'duplicate',
                     'duplicate_bus_dt', 'clock_skew', 'no_run', 'late', 'out_of_order', 'impossible_jump')),
    detail       text
);

-- Counts per rule per hour (the hour the record was received). 'accepted' = in silver.
CREATE OR REPLACE VIEW dq.summary AS
SELECT date_trunc('hour', p.ingested_at)                                         AS hour,
       coalesce(r.reason, CASE WHEN s.position_id IS NULL THEN 'not processed yet' ELSE 'accepted' END) AS rule,
       count(*)                                                                    AS records
FROM raw.position p
LEFT JOIN dq.rejected_position r ON r.position_id = p.position_id
LEFT JOIN silver.position s      ON s.position_id = p.position_id
GROUP BY 1, 2;
