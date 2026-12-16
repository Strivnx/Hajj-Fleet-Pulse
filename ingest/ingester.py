"""Hajj Fleet Pulse - streaming ingester (Milestone 1).

Reads the simulator's WebSocket feed and stores every GPS record in raw.position.

* Each frame's "positions" map is flattened into one row per record. The original record is
  kept as jsonb in `payload`; values that are not numbers, or do not fit their column, are
  stored as NULL (validation happens later, in SQL).
* Micro-batches: rows wait in memory and are written with COPY every second (or as soon as
  2,000 rows are waiting). Each batch also writes one raw.load_audit row in the same transaction.
* GET /status every 60 s goes to raw.sim_status: every run's windowStart and speedFactor.
* When the connection drops, the ingester reconnects with exponential backoff
  (1, 2, 4 ... 60 s) and logs the disconnect.
* When the database is down, the rows stay in memory and the write is retried a second later.
* When /status says the run has finished and no record has arrived for 330 s (late records can
  be held back up to 300 s), it writes what is left and stops.

Everything runs in one loop in one thread, with one database connection.

    python ingest/ingester.py            (log: logs/ingester.log)
"""
import json
import logging
import os
import time
import urllib.request

import psycopg
from psycopg.types.json import Jsonb
from websockets.sync.client import connect

DB_URL = os.environ.get("DB_URL", "postgresql://student:student@localhost:5432/transit")
SIM_URL = os.environ.get("SIM_URL", "http://localhost:8080").rstrip("/")
SIM_TOKEN = os.environ.get("SIM_TOKEN", "")

FLUSH_SECONDS = 1.0         # write a batch at least every second ...
FLUSH_ROWS = 2000           # ... or as soon as this many rows are waiting
STATUS_SECONDS = 60         # poll /status every minute
RECV_TIMEOUT = 30           # a frame comes every 250 ms; 30 s of silence means the connection is dead
FINISHED_QUIET_SECONDS = 330
MAX_BACKOFF = 60
BIGINT, SMALLINT, REAL = 2 ** 63, 2 ** 15, 3e38     # the limits of the column types in raw.position

os.makedirs("logs", exist_ok=True)
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s",
                    handlers=[logging.StreamHandler(),
                              logging.FileHandler("logs/ingester.log", encoding="utf-8")])
log = logging.getLogger("ingester")


def number(value, kind=float, limit=1e300):
    """The value as a number, or None if it is missing, not a number, or too big for its column."""
    try:
        n = None if isinstance(value, bool) else kind(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return n if n is not None and abs(n) < limit else None


def payload(record):
    """The original record as jsonb. The few things jsonb cannot hold (NUL characters, NaN, broken
    Unicode) would make the whole batch fail again and again, so such a record is kept as text."""
    try:
        text = json.dumps(record, ensure_ascii=False, allow_nan=False)
        text.encode("utf-8")
        if "\\u0000" not in text:
            return Jsonb(record)
    except ValueError:
        pass
    return Jsonb({"unstorable_record": ascii(record)})


def flatten(frame):
    """One row per record in frame["positions"], in the column order of COPY_SQL."""
    rows = []
    for record in (frame.get("positions") or {}).values():
        r = record if isinstance(record, dict) else {}      # one bad record must not cost the whole frame
        rows.append((number(r.get("bId"), int, BIGINT), number(r.get("st"), int, BIGINT),
                     number(r.get("dt"), int, BIGINT), number(r.get("lt")), number(r.get("ln")),
                     number(r.get("sp"), float, REAL), number(r.get("ang"), int, SMALLINT), payload(record)))
    return rows


COPY_SQL = "COPY raw.position (b_id, st, dt, lt, ln, sp, ang, payload, batch_id) FROM STDIN"


class Ingester:
    def __init__(self):
        self.db = None              # one database connection, opened when needed
        self.buffer = []            # rows received but not written yet
        self.last_flush = 0.0
        self.last_status = 0.0
        self.last_record = time.monotonic()
        self.finished = False       # /status said the run is over
        self.records = 0
        self.batches = 0

    def database(self):
        if self.db is None or self.db.closed:
            self.db = psycopg.connect(DB_URL, autocommit=True, connect_timeout=5)
        return self.db

    def database_failed(self, what, error):
        log.error("%s failed, will retry (%d rows waiting in memory): %s", what, len(self.buffer), error)
        if self.db is not None:
            self.db.close()
        self.db = None

    def flush(self):
        """Write the buffer as one batch: a raw.load_audit row and the rows, in one transaction."""
        self.last_flush = time.monotonic()
        if not self.buffer:
            return
        sts = [row[1] for row in self.buffer if row[1] is not None]
        try:
            db = self.database()
            with db.transaction():
                batch_id = db.execute(
                    "INSERT INTO raw.load_audit (rows_loaded, first_st, last_st) VALUES (%s, %s, %s) "
                    "RETURNING batch_id", (len(self.buffer), min(sts, default=None), max(sts, default=None))
                ).fetchone()[0]
                with db.cursor().copy(COPY_SQL) as copy:
                    for row in self.buffer:
                        copy.write_row((*row, batch_id))
        except psycopg.Error as error:
            self.database_failed("batch write", error)   # the rows stay in the buffer
            return
        self.batches += 1
        self.buffer = []

    def poll_status(self):
        self.last_status = time.monotonic()
        try:
            request = urllib.request.Request(f"{SIM_URL}/status",
                                             headers={"Authorization": f"Bearer {SIM_TOKEN}"} if SIM_TOKEN else {})
            with urllib.request.urlopen(request, timeout=10) as response:
                s = json.load(response)
        except (OSError, ValueError) as error:
            log.warning("GET /status failed: %s", error)
            return
        self.finished = bool(s.get("finished")) and not s.get("running")
        log.info("status: runs=%s running=%s finished=%s activeBuses=%s (expected %.0f records/s) | "
                 "received %d records, %d batches written", s.get("runs"), s.get("running"), s.get("finished"),
                 s.get("activeBuses"), (s.get("activeBuses") or 0) / 5, self.records, self.batches)
        try:
            self.database().execute(
                "INSERT INTO raw.sim_status (running, finished, runs, window_start, speed_factor, active_buses, payload) "
                "VALUES (%s, %s, %s, %s, %s, %s, %s)",
                (s.get("running"), s.get("finished"), s.get("runs"), s.get("windowStart"), s.get("speedFactor"),
                 s.get("activeBuses"), Jsonb(s)))
        except psycopg.Error as error:
            self.database_failed("saving /status", error)

    def feed_is_over(self):
        return self.finished and time.monotonic() - self.last_record > FINISHED_QUIET_SECONDS

    def on_frame(self, message):
        try:
            rows = flatten(json.loads(message))
        except (ValueError, AttributeError) as error:
            log.warning("bad frame skipped (%s): %r", error, message[:200])
            return
        if rows:
            self.buffer.extend(rows)
            self.records += len(rows)
            self.last_record = time.monotonic()

    def run(self):
        url = SIM_URL.replace("http", "ws", 1) + "/ws/positions" + (f"?token={SIM_TOKEN}" if SIM_TOKEN else "")
        attempt = 0
        while not self.feed_is_over():
            try:
                # no keepalive pings: a frame arrives every 250 ms, and RECV_TIMEOUT detects a dead connection
                with connect(url, open_timeout=15, max_size=2 ** 24, max_queue=None, ping_interval=None) as ws:
                    log.info("connected to %s/ws/positions", SIM_URL)     # not `url`: it can contain the token
                    attempt = 0
                    while not self.feed_is_over():
                        self.on_frame(ws.recv(timeout=RECV_TIMEOUT))
                        now = time.monotonic()
                        if len(self.buffer) >= FLUSH_ROWS or now - self.last_flush >= FLUSH_SECONDS:
                            self.flush()
                        if now - self.last_status >= STATUS_SECONDS:
                            self.poll_status()
            except Exception as error:  # any connection problem: wait, then reconnect
                self.flush()
                wait = min(MAX_BACKOFF, 2 ** attempt)
                attempt += 1
                log.warning("disconnected (%s: %s); reconnect attempt %d in %d s",
                            type(error).__name__, error, attempt, wait)
                time.sleep(wait)
                if time.monotonic() - self.last_status >= STATUS_SECONDS:
                    self.poll_status()
        log.info("the run has finished and no record arrived for %d s: stopping", FINISHED_QUIET_SECONDS)


def main():
    ingester = Ingester()
    log.info("ingester started: %s -> raw.position", SIM_URL)
    try:
        ingester.run()
    except KeyboardInterrupt:
        log.info("interrupted")
    finally:
        while ingester.buffer:        # never exit with unwritten rows
            ingester.flush()
            if ingester.buffer:
                time.sleep(2)
        log.info("stopped: %d records received, %d batches written", ingester.records, ingester.batches)


if __name__ == "__main__":
    main()
