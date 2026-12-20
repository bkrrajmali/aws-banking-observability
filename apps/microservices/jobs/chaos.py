"""Fault injection against RDS for the on-call practice (scripts/chaos.sh).

Every scenario is something that really happens in production: a report with a
bad plan, a connection leak, a schema migration holding a lock, a bulk import,
a permissions clean-up. Sessions carry a believable application_name so you can
find them in pg_stat_activity and Database Insights, the way you would for real.

Usage (inside the cluster, as the db-bootstrap service account):
  python -m jobs.chaos <scenario> [arg]
  python -m jobs.chaos sql "SELECT ..."     # run SQL as the master user, print rows

Stopping the Job closes the client sockets. Lock holders and idle sessions end at
once; long-running queries keep running on the server until you cancel them with
pg_cancel_backend / pg_terminate_backend, exactly as in real life.
"""
from __future__ import annotations

import json
import os
import random
import sys
import threading
import time

import psycopg2

from jobs.db_bootstrap import master_credentials

MINUTES = float(os.environ.get("CHAOS_MINUTES", "30"))
DEADLINE = time.time() + MINUTES * 60
GIB = 1024 ** 3


def log(msg: str, **kw):
    print(json.dumps({"service": "chaos", "message": msg, **kw}), flush=True)


def connect(app: str, autocommit: bool = True, statement_timeout_s: int | None = None):
    user, password = master_credentials()
    local = os.environ.get("BOOTSTRAP_MODE") == "local"
    opts = f"-c statement_timeout={statement_timeout_s * 1000}" if statement_timeout_s else None
    conn = psycopg2.connect(
        host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", "5432")),
        dbname=os.environ.get("DB_NAME", "bankdb"), user=user, password=password,
        connect_timeout=10, application_name=app, options=opts,
        sslmode=os.environ.get("DB_SSLMODE", "prefer" if local else "verify-full"),
        sslrootcert=os.environ.get("DB_SSLROOTCERT"),
    )
    conn.autocommit = autocommit
    return conn


def run_threads(n: int, target, *args):
    ts = [threading.Thread(target=target, args=(i, *args), daemon=True) for i in range(n)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()


def safe_loop(fn):
    """Repeat fn until the deadline; reconnect after errors (e.g. after you terminate the session)."""
    def worker(i, *args):
        while time.time() < DEADLINE:
            try:
                fn(i, *args)
            except psycopg2.Error as exc:
                log("session ended", worker=i, error=type(exc).__name__, detail=str(exc).strip()[:120])
                time.sleep(5)
    return worker


# ------------------------------------------------------------------ scenarios
def sql(statement: str):
    conn = connect("dba-console")
    with conn.cursor() as cur:
        cur.execute(statement)
        if cur.description:
            cols = [d[0] for d in cur.description]
            rows = cur.fetchall()
            widths = [max(len(c), *(len(str(r[i])) for r in rows)) if rows else len(c) for i, c in enumerate(cols)]
            print(" | ".join(c.ljust(w) for c, w in zip(cols, widths)))
            print("-+-".join("-" * w for w in widths))
            for r in rows:
                print(" | ".join(str(v).ljust(w) for v, w in zip(r, widths)))
            print(f"({len(rows)} rows)")
        else:
            print(cur.statusmessage)


def revoke_stock():
    """A 'least privilege' clean-up script removes the inventory service's access to its own table."""
    conn = connect("iam-cleanup-script")
    with conn.cursor() as cur:
        cur.execute("REVOKE ALL ON inventory.card_stock FROM svc_inventory")
    log("revoked privileges on inventory.card_stock from svc_inventory")


def cpu(threads: str = "3"):
    """Month-end report with a terrible plan: pure CPU on the database."""
    @safe_loop
    def work(i):
        conn = connect("month-end-report", statement_timeout_s=int(MINUTES * 60) + 600)
        with conn.cursor() as cur:
            cur.execute("SELECT sum(sqrt(g::float8) * ln(g::float8 + 1)) FROM generate_series(1, 2000000000) g")
    run_threads(int(threads), work)


def connections(n: str = "130"):
    """A mailer opens a new connection per batch and never closes them."""
    held = []
    for i in range(int(n)):
        try:
            held.append(connect("statement-mailer"))
        except psycopg2.Error as exc:
            log("could not open more connections", opened=len(held), error=str(exc).strip()[:120])
            break
        if i % 10 == 9:
            log("connections open", count=len(held))
    while time.time() < DEADLINE:
        time.sleep(15)


def fill(gib: str = "1"):
    """Archive import that nobody sized: writes incompressible rows (one-shot, per GiB requested)."""
    conn = connect("archive-import")
    with conn.cursor() as cur:
        cur.execute("CREATE SCHEMA IF NOT EXISTS chaos")
        cur.execute("CREATE TABLE IF NOT EXISTS chaos.archive_2019 (id bigserial PRIMARY KEY, payload text)")
        cur.execute("ALTER TABLE chaos.archive_2019 ALTER COLUMN payload SET STORAGE EXTERNAL")
        target = float(gib) * GIB
        written = 0
        while written < target:
            cur.execute("INSERT INTO chaos.archive_2019 (payload) SELECT string_agg(md5(random()::text), '') "
                        "FROM generate_series(1, 256) s, generate_series(1, 16384) r GROUP BY r")
            written += 16384 * 8192
        cur.execute("SELECT pg_size_pretty(pg_total_relation_size('chaos.archive_2019'))")
        log("archive import finished", table_size=cur.fetchone()[0])


def write_load(threads: str = "12"):
    """Bulk card-order import committing as fast as it can: saturates storage throughput."""
    c = connect("bulk-import")
    with c.cursor() as cur:
        cur.execute("CREATE SCHEMA IF NOT EXISTS chaos")
        cur.execute("CREATE TABLE IF NOT EXISTS chaos.bulk_import (id bigserial, payload text)")
        cur.execute("ALTER TABLE chaos.bulk_import ALTER COLUMN payload SET STORAGE EXTERNAL")

    @safe_loop
    def work(i):
        conn = connect("bulk-import")
        with conn.cursor() as cur:
            while time.time() < DEADLINE:
                cur.execute("INSERT INTO chaos.bulk_import (payload) SELECT string_agg(md5(random()::text), '') "
                            "FROM generate_series(1, 256) s, generate_series(1, 256) r GROUP BY r")
                if i == 0 and random.random() < 0.05:
                    cur.execute("SELECT pg_total_relation_size('chaos.bulk_import')")
                    if cur.fetchone()[0] > 3 * GIB:
                        cur.execute("TRUNCATE chaos.bulk_import")
    run_threads(int(threads), work)


def read_load(gib: str = "8", threads: str = "24"):
    """Fraud-scoring job doing random lookups on a table far bigger than the instance's memory."""
    c = connect("fraud-scoring")
    with c.cursor() as cur:
        cur.execute("CREATE SCHEMA IF NOT EXISTS chaos")
        cur.execute("CREATE TABLE IF NOT EXISTS chaos.customer_events (id bigint PRIMARY KEY, payload text)")
        cur.execute("ALTER TABLE chaos.customer_events ALTER COLUMN payload SET STORAGE EXTERNAL")
        cur.execute("SELECT coalesce(max(id), 0) FROM chaos.customer_events")
        have = cur.fetchone()[0]
        want = int(float(gib) * GIB / 8192)
        log("building table", have_rows=have, want_rows=want)
        while have < want:
            n = min(16384, want - have)
            cur.execute("INSERT INTO chaos.customer_events SELECT %s + r, string_agg(md5(random()::text), '') "
                        "FROM generate_series(1, 256) s, generate_series(1, %s) r GROUP BY r", (have, n))
            have += n
        rows = have

    @safe_loop
    def work(i):
        conn = connect("fraud-scoring")
        with conn.cursor() as cur:
            while time.time() < DEADLINE:
                cur.execute("SELECT length(payload) FROM chaos.customer_events WHERE id = %s", (random.randint(1, rows),))
    log("random reads started", rows=rows)
    run_threads(int(threads), work)


def memory(threads: str = "10", work_mem: str = "256MB"):
    """Risk model with work_mem raised 'to make it faster': every session sorts in RAM."""
    @safe_loop
    def work(i):
        conn = connect("risk-model")
        with conn.cursor() as cur:
            cur.execute(f"SET work_mem = '{work_mem}'")
            cur.execute("SET hash_mem_multiplier = 2")
            while time.time() < DEADLINE:
                cur.execute("SELECT count(*) FROM (SELECT g, md5(g::text) AS h FROM generate_series(1, 6000000) g ORDER BY h) s")
    run_threads(int(threads), work)


def _lock(table: str, holder_app: str, waiter_app: str, waiters: int):
    holder = connect(holder_app, autocommit=False)
    with holder.cursor() as cur:
        cur.execute(f"LOCK TABLE {table} IN ACCESS EXCLUSIVE MODE")
    log("lock taken and transaction left open", table=table)

    @safe_loop
    def wait(i):
        conn = connect(waiter_app)
        with conn.cursor() as cur:
            cur.execute(f"SELECT count(*) FROM {table}")
            time.sleep(2)
    t = threading.Thread(target=run_threads, args=(waiters, wait), daemon=True)
    t.start()
    while time.time() < DEADLINE:
        time.sleep(10)
        try:
            with holder.cursor() as cur:   # still holding? (you may have terminated it)
                cur.execute("SELECT 1")
        except psycopg2.Error:
            log("lock holder was terminated: lock released")
            return
    holder.rollback()


def lock_payments():
    """A migration (ALTER TABLE) left a transaction open on orders.payments: statement exports pile up behind it."""
    _lock("orders.payments", "schema-migration", "statement-export", 8)


def lock_stock():
    """The same mistake on inventory.card_stock, which checkout reads: customers are hit too."""
    _lock("inventory.card_stock", "schema-migration", "stock-report", 4)


SCENARIOS = {
    "sql": sql, "revoke-stock": revoke_stock, "cpu": cpu, "connections": connections, "fill": fill,
    "write-load": write_load, "read-load": read_load, "memory": memory,
    "lock-payments": lock_payments, "lock-stock": lock_stock,
}


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] not in SCENARIOS:
        print("usage: python -m jobs.chaos {" + "|".join(SCENARIOS) + "} [args]", file=sys.stderr)
        return 2
    name, args = sys.argv[1], sys.argv[2:]
    if name != "sql":
        log("scenario started", scenario=name, args=args, minutes=MINUTES)
    SCENARIOS[name](*args)
    if name != "sql":
        log("scenario finished", scenario=name)
    return 0


if __name__ == "__main__":
    sys.exit(main())
