#!/usr/bin/env bash
# =====================================================================
# Hajj Fleet Pulse — the whole pipeline, in order. Runs in the `ingest` container:
#
#   docker compose up -d --build
#   docker compose run --rm ingest bash run_pipeline.sh               # capture a new run, then everything
#   docker compose run --rm ingest bash run_pipeline.sh --no-capture  # everything except the capture
#
# The capture starts the ingester, starts a run of the whole fleet on the LOCAL simulator and
# waits until the ingester stops by itself at the end of the feed (about 50 minutes).
# For the shared simulator: add  -e SIM_URL=https://... -e SIM_TOKEN=... -e START_LOCAL_RUN=0
# The output of every step is saved in docs/results/.
# =====================================================================
set -euo pipefail
export PGOPTIONS="-c client_min_messages=warning"   # hide NOTICEs such as "schema already exists"
mkdir -p docs/results logs
touch logs/faults.jsonl     # the local simulator's fault log; stays empty when only the shared simulator is used

run_sql() {   # run one SQL file in one transaction, stop at the first error, save its output
    echo "--- $1"
    psql -X -q -v ON_ERROR_STOP=1 -1 -f "$1" | tee "docs/results/$(basename "$1" .sql).txt"
}

echo "=== 1. schemas and tables"
for f in sql/ddl/*.sql; do psql -X -q -v ON_ERROR_STOP=1 -f "$f"; done

echo "=== 2. reference data: plans.csv, buses.csv, GET /buses -> raw -> ref"
python ingest/load_reference.py
run_sql sql/transform/10_ref.sql

if [ "${1:-}" != "--no-capture" ]; then
    echo "=== 3. capture the feed (log: logs/ingester.log)"
    python ingest/ingester.py &
    ingester_pid=$!
    sleep 5
    if [ "${START_LOCAL_RUN:-1}" = "1" ]; then
        curl -fsS -X POST "$SIM_URL/simulator/start" -H 'content-type: application/json' \
             -d '{"filter": {}}'     # the whole fleet; for a quick test: {"filter": {"companies": ["شركة ج"]}}
        echo
    fi
    wait "$ingester_pid"    # it stops by itself when the run has finished; if it failed, the script stops here
fi

echo "=== 4. data quality: raw -> silver | dq"
run_sql sql/transform/20_silver.sql

echo "=== 5. trajectories and zone events"
run_sql sql/transform/30_trajectories.sql
run_sql sql/transform/31_zone_events.sql

echo "=== 6. reports and analytics"
for f in sql/analytics/m1_ingestion_report.sql sql/analytics/m2_dq_report.sql \
         sql/analytics/q1_bus_speed.sql sql/analytics/q2_index_performance.sql; do
    echo "--- $f"
    psql -X -q -v ON_ERROR_STOP=1 -f "$f" > "docs/results/$(basename "$f" .sql).txt"
done

echo "=== done: results in docs/results/"
