# 10-minute demo — Hajj Fleet Pulse

Before the demo: `docker compose up -d` and a finished pipeline run (`docs/results/` filled).
Keep a psql session open: `docker compose run --rm ingest psql` (or DBeaver on
`postgresql://student:student@localhost:5432/transit`).

| Time | Show | Say |
|---|---|---|
| 0:00–1:00 | `docs/report.pdf`, page 1 (architecture) | One question: are the buses following their plans? Stream → `raw` → `silver` / `dq` → `mob` → `dw`. Ingestion is streaming; every transform is a re-runnable batch SQL file. Simulated time and EPSG:32637 everywhere. |
| 1:00–3:00 | `ingest/ingester.py` (one loop); then `SELECT * FROM raw.load_audit ORDER BY batch_id DESC LIMIT 5;` and `docs/results/m1_ingestion_report.txt` | Frames → rows → buffer → `COPY` every second, audit row in the same transaction, original JSON in `payload`. Reconnect with backoff 1, 2, 4 … 60 s. Stops by itself after the feed ends. Records per minute match `activeBuses / 5`. |
| 3:00–4:30 | `docs/er_diagram.md`; `sql/ddl/02_ref.sql` | 3NF: the office belongs to a company, so the plan stores only the office; zones are deduplicated (36 zones for 284 plan–zone links); zone geometry is transformed once into stored UTM columns. |
| 4:30–6:00 | `sql/transform/20_silver.sql`; `SELECT rule, sum(records) FROM dq.summary GROUP BY 1;`; `docs/results/m2_dq_report.txt` (recall and precision) | Each rule is one SQL statement, applied in order; every raw row ends in silver or in `dq.rejected_position`, and the file checks that the totals balance. Clock skew = the bus's *median* lag is off; a late record = one record with a big lag. Jumps use `LAG`/`LEAD` + `ST_DistanceSphere` on simulated time. Scored against the simulator's fault log. |
| 6:00–7:30 | `sql/transform/30_trajectories.sql`, `31_zone_events.sql`; `SELECT * FROM mob.zone_visit WHERE b_id = … ORDER BY enter_ts;` | `tgeompointSeqSetGaps` splits at gaps > 5 min of simulated time (normal gap ≈ 50 s). Zone = polygon + 50 m disc round the key point; `whenTrue(tIntersects(...))` → enter, exit, dwell. |
| 7:30–9:00 | `docs/results/q1_bus_speed.txt` (part 3) | Buses of the five slowest plans spend 55–66 % of their time within 1.5 km of their gate, against 41 % for all plans; on average, buses that use these gates drive 9–12 km/h near the gate and 42–47 elsewhere: queuing at the gate. |
| 9:00–10:00 | `docs/results/q2_index_performance.txt` | B-tree and GiST turn a Seq Scan into an index scan (the GiST index must use the same expression as the query); the index on `sp` is not used because ~95 % of rows have `sp > 5`. Every index makes the ingester's inserts slower. |
