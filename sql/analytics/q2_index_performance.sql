-- =====================================================================
-- q2_index_performance.sql — Question 2: what does an index change? (Milestone 4.2)
-- Run with psql. Everything happens inside one transaction that is ROLLED BACK,
-- so the table and its indexes are unchanged afterwards.
--
-- For each query: EXPLAIN (ANALYZE, BUFFERS) without the index — 1 warm-up run + 5 measured
-- runs, median — then CREATE INDEX (build time, size), then the same 1 + 5 runs with the index.
-- =====================================================================

-- Parameters, picked from the data: the bus with the most reports, and the gate most plans use.
SELECT b_id AS bus, run_no AS run
FROM silver.position GROUP BY b_id, run_no ORDER BY count(*) DESC, b_id LIMIT 1 \gset
SELECT round(ST_X(z.key_point_utm)) AS gate_x, round(ST_Y(z.key_point_utm)) AS gate_y, z.zone_name AS gate
FROM ref.zone z JOIN ref.plan_zone pz ON pz.zone_id = z.zone_id AND pz.role = 'entrance'
GROUP BY z.zone_id ORDER BY count(*) DESC, z.zone_id LIMIT 1 \gset
\echo bus :bus, run :run, gate :gate (:gate_x, :gate_y)

-- The indexes that exist already (\di silver.*): the PRIMARY KEY (position_id) and the
-- UNIQUE (b_id, run_no, sim_ts) constraint, which would serve query 1. Both are dropped for the
-- measurement; the ROLLBACK at the end brings them back.
SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = 'silver' AND tablename = 'position';
BEGIN;
ALTER TABLE silver.position DROP CONSTRAINT position_pkey, DROP CONSTRAINT position_bus_run_ts_key;
ANALYZE silver.position;

-- EXPLAIN (ANALYZE, BUFFERS) a query 6 times; the first run only warms the cache.
-- Returns the plan's node types, the median execution time of runs 2-6, and the shared buffers used.
CREATE FUNCTION pg_temp.measure(query text, OUT plan text, OUT median_ms numeric, OUT buffers bigint)
LANGUAGE plpgsql AS $$
DECLARE
    result jsonb;
    times  numeric[] := '{}';
BEGIN
    FOR i IN 0..5 LOOP
        EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || query INTO result;
        IF i > 0 THEN
            times := times || (result -> 0 ->> 'Execution Time')::numeric;
        END IF;
    END LOOP;
    SELECT string_agg(node #>> '{}', ' > ') INTO plan
    FROM jsonb_path_query(result -> 0 -> 'Plan', 'strict $.** ? (@."Node Type" != null)."Node Type"') AS node;
    SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY t)::numeric, 2) INTO median_ms FROM unnest(times) AS t;
    buffers := (result -> 0 -> 'Plan' ->> 'Shared Hit Blocks')::bigint + (result -> 0 -> 'Plan' ->> 'Shared Read Blocks')::bigint;
END $$;

-- Measure a query without and with an index, then drop the index again.
CREATE FUNCTION pg_temp.compare(query text, index_ddl text)
RETURNS TABLE (plan_without text, ms_without numeric, buffers_without bigint, index_build_ms numeric,
               index_size text, plan_with text, ms_with numeric, buffers_with bigint)
LANGUAGE plpgsql AS $$
DECLARE
    t0 timestamptz;
BEGIN
    SELECT * INTO plan_without, ms_without, buffers_without FROM pg_temp.measure(query);
    t0 := clock_timestamp();
    EXECUTE index_ddl;
    index_build_ms := round((extract(epoch FROM clock_timestamp() - t0) * 1000)::numeric, 1);
    index_size := pg_size_pretty(pg_relation_size('silver.bench_idx'));
    ANALYZE silver.position;
    SELECT * INTO plan_with, ms_with, buffers_with FROM pg_temp.measure(query);
    DROP INDEX silver.bench_idx;
    RETURN NEXT;
END $$;

\x on
-- Query 1: the reports of one bus in one run, in time order. B-tree: equality columns, then the sort column.
SELECT 'Q1 one bus, one run' AS query, * FROM pg_temp.compare(
    format('SELECT position_id, sim_ts, lt, ln, sp FROM silver.position WHERE b_id = %s AND run_no = %s ORDER BY sim_ts', :bus, :run),
    'CREATE INDEX bench_idx ON silver.position (b_id, run_no, sim_ts)');

-- Query 2: the buses that reported within 200 m of one gate (meters: UTM 37N).
-- GiST on the SAME expression as the query, otherwise the planner cannot use it.
SELECT 'Q2 within 200 m of a gate' AS query, * FROM pg_temp.compare(
    format('SELECT DISTINCT b_id FROM silver.position WHERE ST_DWithin(ST_Transform(geom, 32637), ST_SetSRID(ST_MakePoint(%s, %s), 32637), 200)', :gate_x, :gate_y),
    'CREATE INDEX bench_idx ON silver.position USING gist (ST_Transform(geom, 32637))');

-- Query 3: reports per bus with a speed above 5 km/h. B-tree on sp: expected NOT to help (see the share below).
SELECT 'Q3 reports above 5 km/h per bus' AS query, * FROM pg_temp.compare(
    'SELECT b_id, count(*) FROM silver.position WHERE sp > 5 GROUP BY b_id',
    'CREATE INDEX bench_idx ON silver.position (sp)');
\x off

SELECT round(100.0 * count(*) FILTER (WHERE sp > 5) / count(*), 1) AS pct_of_rows_with_sp_above_5 FROM silver.position;

-- What indexes cost the ingester: insert all silver rows into an empty copy of the table,
-- without and with the three indexes above (median of 3 runs each).
CREATE FUNCTION pg_temp.insert_ms(index_ddls text[]) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE
    t0  timestamptz;
    ddl text;
BEGIN
    DROP TABLE IF EXISTS pg_temp.insert_test;
    CREATE TEMP TABLE insert_test (LIKE silver.position);
    FOREACH ddl IN ARRAY index_ddls LOOP
        EXECUTE ddl;
    END LOOP;
    t0 := clock_timestamp();
    INSERT INTO insert_test SELECT * FROM silver.position;
    RETURN extract(epoch FROM clock_timestamp() - t0) * 1000;
END $$;

SELECT (SELECT count(*) FROM silver.position) AS rows_inserted,
       (SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY pg_temp.insert_ms('{}'))::numeric, 1)
          FROM generate_series(1, 3)) AS ms_no_index,
       (SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY pg_temp.insert_ms(ARRAY[
                   'CREATE INDEX ON insert_test (b_id, run_no, sim_ts)',
                   'CREATE INDEX ON insert_test USING gist (ST_Transform(geom, 32637))',
                   'CREATE INDEX ON insert_test (sp)']))::numeric, 1)
          FROM generate_series(1, 3)) AS ms_three_indexes;

ROLLBACK;
