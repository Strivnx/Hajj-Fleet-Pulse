# Hajj Fleet Pulse — bus tracking data platform

CEN2901 Data Engineering team project. The pipeline answers the operations room's question
**"are the buses following their approved plans?"** The full specification is in [ASSIGNMENT.md](ASSIGNMENT.md).

**Team**

- Mahmoud Jad (GitHub: [Strivnx](https://github.com/Strivnx))
- Mohammed Dakhilallah Alosaimi
- Basil Mohammed Ahmed Alzahrani
- Osama Abdulhalim Abdulrazzaq Salaghor
- Bader Mohammed Almahdawi

```mermaid
flowchart LR
  SIM["Simulator"] -->|"positions, /status"| ING["ingester.py"]
  SIM -->|"/buses"| LR["load_reference.py"]
  CSV["plans.csv, buses.csv"] --> LR
  ING --> RAW["raw"]
  LR --> STG["raw staging"]
  RAW --> SIL["silver<br/>clean positions"]
  RAW --> DQ["dq<br/>rejected positions"]
  STG --> REF["ref<br/>plans, buses, zones"]
  SIL --> MOB["mob<br/>trajectories, zone visits"]
  REF --> MOB
  MOB --> DW["dw<br/>speed views"]
```

**Verified run** (local simulator, whole fleet of 2,090 buses, course fault profile): 153,940 records received =
153,940 written in 1,028 batches = the simulator's `reportsSent`; 149,284 accepted and 4,656 rejected, with 100 % recall
for 7 of the 8 injected fault types (GPS jumps: 313 of 314) and 3 false positives; 2,039 trajectories; 98.7 % of the
expected pickup, gate and drop-off visits found (parking: see the report, section 5).
The output of every step is in [docs/results/](docs/results/).

The report is [docs/report.pdf](docs/report.pdf), the one-page data-quality report is
[docs/dq_report.pdf](docs/dq_report.pdf), and the ER diagram is [docs/er_diagram.md](docs/er_diagram.md).

## Repository layout

| Path | What it is |
|---|---|
| `ingest/` | `ingester.py` (WebSocket → `raw.position`), `load_reference.py` (CSVs and `GET /buses` → raw staging), `requirements.txt`, `Dockerfile` (Python + psql) |
| `sql/ddl/` | `01_raw.sql`, `02_ref.sql` (3NF model), `03_silver_dq.sql` (incl. the view `dq.summary`), `04_mob.sql` |
| `sql/transform/` | `10_ref.sql` (raw → ref), `20_silver.sql` (raw → silver / dq: all data-quality rules, run and simulated time), `30_trajectories.sql`, `31_zone_events.sql` |
| `sql/analytics/` | `m1_ingestion_report.sql`, `m2_dq_report.sql`, `q1_bus_speed.sql` (question 1), `q2_index_performance.sql` (question 2) |
| `docs/` | `report.pdf` / `.html`, `dq_report.pdf` / `.html`, `er_diagram.md` / `.png`, `results/` (the output of the verified run, an outage test of the ingester, and a check of the data-quality rules on another company) |
| `run_pipeline.sh` | Every step below, in order |
| `simulator/`, `data/`, `tools/peek.py` | Given with the project (unchanged) |

## How to run everything, in order

Requirements: Docker Desktop (4 GB of memory or more). Nothing else: the Python scripts and `psql` run in the
`ingest` container (`docker compose run --rm ingest ...`).

### Everything with one command

```bash
docker compose up -d --build                                   # simulator + database
docker compose run --rm ingest bash run_pipeline.sh            # capture a run, then all steps (~50 min)
docker compose run --rm ingest bash run_pipeline.sh --no-capture   # all steps on the data already captured
```

The local simulator starts with the course fault profile (`simulator/config.example.json`, faults logged to
`logs/faults.jsonl`) and waits for `POST /simulator/start`; `run_pipeline.sh` starts a run of the whole fleet once the
ingester is listening. The output of every SQL file goes to `docs/results/`.

### Step by step

Run each command as `docker compose run --rm ingest <command>`. Every SQL file stops at
the first error. The transforms (steps 3, 5 and 6) also run as one transaction (`-1`): completely or not at all.

| # | Step | Command |
|---|---|---|
| 1 | Schemas, tables, constraints | `psql -v ON_ERROR_STOP=1 -f sql/ddl/01_raw.sql` (then `02_ref`, `03_silver_dq`, `04_mob`) |
| 2 | Reference data into raw staging: `plans.csv`, `buses.csv`, `GET /buses` (5,000 per page) | `python ingest/load_reference.py` |
| 3 | Raw staging → 3NF `ref` model | `psql -v ON_ERROR_STOP=1 -1 -f sql/transform/10_ref.sql` |
| 4 | Ingestion: runs unattended and stops by itself after the feed ends | `python ingest/ingester.py` |
| 4b | (local simulator only) start a run of the whole fleet: in a second terminal open `docker compose run --rm ingest bash`, then | `curl -X POST $SIM_URL/simulator/start -H 'content-type: application/json' -d '{"filter":{}}'` |
| 5 | Data quality: raw → `silver.position` / `dq.rejected_position` | `psql -v ON_ERROR_STOP=1 -1 -f sql/transform/20_silver.sql` |
| 6 | Trajectories and zone events | `psql -v ON_ERROR_STOP=1 -1 -f sql/transform/30_trajectories.sql` (then `31_zone_events`) |
| 7 | Reports and analytics | `psql -v ON_ERROR_STOP=1 -f sql/analytics/<file>.sql` for `m1_ingestion_report`, `m2_dq_report`, `q1_bus_speed`, `q2_index_performance` |

The transforms rebuild their tables from the layer below, so they can be re-run at any time, in the order 10 → 20 →
30 → 31 (re-running one empties the tables built on it).

**Shared simulator** (graded run, whole feed): give its address and token to the ingester and do not start a run.
Start with an empty database, so that the reports describe this run only (`docker compose down -v` **deletes** everything
captured before). There is no fault log for the shared simulator, so the recall and precision tables stay empty:

```bash
docker compose down -v && docker compose up -d --build
docker compose run --rm -e SIM_URL=https://<shared-host> -e SIM_TOKEN=<token> -e START_LOCAL_RUN=0 ingest bash run_pipeline.sh
```

**Database**: `postgresql://student:student@localhost:5432/transit` (psql: `docker compose run --rm ingest psql`).

**PDF reports**: `docs/report.html` and `docs/dq_report.html` are printed to PDF with Edge or Chrome:

```powershell
Start-Process -Wait "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" -ArgumentList '--headless=new', "--user-data-dir=$env:TEMP\edge-pdf", '--no-pdf-header-footer', "--print-to-pdf=$PWD\docs\report.pdf", "$PWD\docs\report.html"
```

## Design summary

**Ingestion** (`ingest/ingester.py`). One loop, one thread, one database connection. Each frame's `positions` map
is flattened into rows (the original record kept in `payload jsonb`; values that are not numbers or do not fit
their column become NULL and are judged later in SQL; a record `jsonb` cannot hold is kept as text). Rows wait in memory and are written with `COPY` every second, or at once at 2,000 rows;
each batch writes its `raw.load_audit` row (time, rows, first and last `st`) in the same transaction. `/status` is
polled every minute into `raw.sim_status`. A lost connection is retried with exponential backoff (1, 2, 4 … 60 s)
and logged; if the database is down the rows stay in memory and the write is retried. The ingester stops when
`/status` says the run has finished and no record has arrived for 330 s (late records can be held back 300 s).

**Simulated time** (`20_silver.sql`). The run of a record is the run whose `windowStart` is the latest one at or
before its `dt`; `sim_ts = windowStart + (dt − windowStart) × speedFactor`. Every speed, trajectory and dwell
uses `sim_ts`.

**3NF model** (`02_ref.sql`). company, office (company + number), carrier, plan_type, transport_type, plan, zone
(deduplicated: 36 zones for 284 plan–zone links), plan_zone (which zone plays which role in a plan), bus and bus_plan (from `GET /buses`, one
plan per bus). Keys, foreign keys, `NOT NULL`, `UNIQUE` and `CHECK` constraints; zone geometry is transformed
once into stored EPSG:32637 columns with a GiST index.

**Data quality** (`20_silver.sql`). Each rule is one SQL statement; a raw row gets the first rule that catches it,
in this order:

| Rule | Catches | How |
|---|---|---|
| `missing_field` | missing fields | `bId`, `st`, `dt`, `lt`, `ln` or `sp` is NULL |
| `unknown_bus` | unknown bus ids | `bId` not in `GET /buses` (`ref.bus_plan`) |
| `zero_position` | `(0, 0)` positions | `lt = 0 AND ln = 0` |
| `out_of_range` | coordinates out of range | outside the Makkah area (lat 20.5–22.5, lon 38.5–41.5), `sp` not in 0–250, `ang` not in 0–359 |
| `duplicate` | exact duplicates | same `bId, st, dt, lt, ln, sp, ang` as an earlier row (the first copy is kept) |
| `duplicate_bus_dt` | repeated `(b_id, dt)` | same `(bId, dt)`, different content (the first one received is kept) |
| `clock_skew` | devices with a skewed clock | the bus's *median* `st − dt` in a run is more than 30 s from the normal lag (all its records of that run) |
| `no_run` | — | `dt` before the first `windowStart` |
| `late` | late records | `st − dt` more than 30 s above the normal lag (0.5 s) |
| `out_of_order` | out-of-order records | more than 5 s above the normal lag, or it arrived after a newer report of the same bus |
| `impossible_jump` | impossible jumps | a detour: previous → point → next is more than 3 km longer than previous → next, and the implied speed (`LAG`/`LEAD` + `ST_DistanceSphere`, simulated time) is above 150 km/h on one side |

The file ends by checking that raw rows = accepted + rejected. `dq.summary` counts rows per rule per hour.
`sql/analytics/m2_dq_report.sql` compares the rejected rows with the simulator's fault log.

**Trajectories** (`30_trajectories.sql`). One `tgeompoint` per bus and run, built with `tgeompointSeqSetGaps` and
transformed to EPSG:32637. A new sequence starts after a gap of more than 5 minutes of simulated time: normal
reports come every ~50 s simulated, so 5 minutes is far above jitter and splits only real tracker drop-outs.

**Zone events** (`31_zone_events.sql`). Each bus is joined to its own plan's zones only; a zone is the polygon plus
a 50 m disc round the key point where buses stop (some key points lie outside their polygon). Visits come from
`whenTrue(tIntersects(traj, ST_Buffer(zone, 30)))`, split with `spans` into enter, exit and dwell.
The view `mob.bus_role` lists every bus with every role of its plan, also without a visit, and the file counts the reasons
for the missing visits.

**Question 1** (`q1_bus_speed.sql`). `dw.bus_speed` (distance and time-weighted average speed per bus), `dw.plan_speed`
(per plan) and `dw.bus_time` (minutes per zone kind and within 1.5 km of the gate) explain the five slowest plans; the last
query compares the speed near each gate with the speed elsewhere.

**Question 2** (`q2_index_performance.sql`). Plain SQL: inside one transaction that is rolled back, the existing
indexes are dropped, each query runs `EXPLAIN (ANALYZE, BUFFERS)` once to warm up and 5 times measured (median),
the index is built (time and size), and the query is measured again. It also times inserts with and without the
indexes.

## AI tools disclosure

We used **Claude (Anthropic)** as a coding and writing assistant: it helped draft and then simplify the ingester,
the SQL files and the documentation, and it ran the local test captures. Every threshold and design choice was
checked against the data and the simulator source, and every team member reviewed and can explain every line
submitted. Documentation used: the PostgreSQL 17, PostGIS 3.5 and MobilityDB 1.3 manuals.
