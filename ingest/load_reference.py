"""Load the reference data into raw staging tables (Milestone 1, steps 2 and 3).

    data/plans.csv  -> raw.plan_csv   (all columns as text, exactly as in the file)
    data/buses.csv  -> raw.bus_csv
    GET /buses      -> raw.bus_api    (5,000 buses per page; this is the bus-to-plan bridge)

sql/transform/10_ref.sql then builds the normalized `ref` model from these tables
(WKT -> geometry with ST_GeomFromText(col, 4326)).

    python ingest/load_reference.py
"""
import csv
import json
import os
import urllib.request

import psycopg
from psycopg.types.json import Jsonb

DB_URL = os.environ.get("DB_URL", "postgresql://student:student@localhost:5432/transit")
SIM_URL = os.environ.get("SIM_URL", "http://localhost:8080").rstrip("/")
SIM_TOKEN = os.environ.get("SIM_TOKEN", "")
PAGE_SIZE = 5000

csv.field_size_limit(2 ** 31 - 1)   # the WKT geometry columns are very long


def load_csv(db, path, table):
    """Copy a CSV file into a table whose columns have the same names as the CSV header."""
    with open(path, encoding="utf-8-sig", newline="") as f:   # utf-8 (and drop a BOM if there is one)
        reader = csv.reader(f)
        header = next(reader)
        rows = list(reader)
    db.execute(f"TRUNCATE {table}")
    with db.cursor().copy(f"COPY {table} ({', '.join(header)}) FROM STDIN") as copy:
        for row in rows:
            copy.write_row([value if value != "" else None for value in row])
    print(f"{path}: {len(rows)} rows -> {table}")


def get_json(path):
    headers = {"Authorization": f"Bearer {SIM_TOKEN}"} if SIM_TOKEN else {}
    with urllib.request.urlopen(urllib.request.Request(SIM_URL + path, headers=headers), timeout=60) as response:
        return json.load(response)


def load_buses_api(db):
    buses, offset = [], 0
    while True:
        page = get_json(f"/buses?limit={PAGE_SIZE}&offset={offset}")
        buses.extend(page["items"])
        offset += PAGE_SIZE
        if offset >= page["total"]:
            break
    db.execute("TRUNCATE raw.bus_api")
    with db.cursor().copy("COPY raw.bus_api (b_id, payload) FROM STDIN") as copy:
        for bus in buses:
            copy.write_row((bus["bId"], Jsonb(bus)))
    print(f"GET /buses: {len(buses)} buses ({page['total']} expected) -> raw.bus_api")


def main():
    with psycopg.connect(DB_URL) as db:      # one transaction: all three tables or nothing
        load_csv(db, "data/plans.csv", "raw.plan_csv")
        load_csv(db, "data/buses.csv", "raw.bus_csv")
        load_buses_api(db)


if __name__ == "__main__":
    main()
