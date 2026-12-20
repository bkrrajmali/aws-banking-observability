#!/usr/bin/env python3
"""Fault injection on the EC2 branch server for the on-call practice (scripts/chaos.sh).

Each scenario mimics a real culprit and runs as a transient systemd unit with a
believable name, so you find it the way you would for real: top, systemctl,
pg_stat_activity, journalctl.

  python3 chaos_ec2.py cpu | memory | connections | cache | deadlocks
Python 3.9 compatible (Amazon Linux 2023).
"""
import json
import multiprocessing
import os
import sys
import threading
import time

MINUTES = float(os.environ.get("CHAOS_MINUTES", "40"))
DEADLINE = time.time() + MINUTES * 60


def log(msg, **kw):
    print(json.dumps(dict({"service": "chaos-ec2", "message": msg}, **kw)), flush=True)


def db(app):
    import psycopg2
    conn = psycopg2.connect(host=os.environ.get("PGHOST", "/run/postgresql"), port=int(os.environ.get("PGPORT", "5432")),
                            dbname=os.environ.get("PGDATABASE", "branchbank"), user=os.environ.get("PGUSER", "branchapp"),
                            password=os.environ.get("PGPASSWORD") or None, application_name=app)
    conn.autocommit = True
    return conn


def _burn(_):
    x = 0
    while time.time() < DEADLINE:
        x = (x * 31 + 7) % 1000003


def cpu():
    """report-builder: a nightly report started at lunchtime, one process per core."""
    n = os.cpu_count() or 2
    log("burning cpu", processes=n)
    with multiprocessing.Pool(n) as p:
        p.map(_burn, range(n))


def memory():
    """cache-warmer: loads 'everything' into RAM until the box is nearly full."""
    info = dict(line.split(":", 1) for line in open("/proc/meminfo"))
    kb = lambda k: int(info[k].strip().split()[0])
    total, avail = kb("MemTotal"), kb("MemAvailable")
    target_used = int(total * 0.93)
    grab_kb = max(0, target_used - (total - avail))
    log("allocating memory", grab_mib=grab_kb // 1024, total_mib=total // 1024)
    blocks = []
    for _ in range(grab_kb // 1024):
        blocks.append(bytearray(b"x" * (1024 * 1024)))   # touch every page
    while time.time() < DEADLINE:
        time.sleep(10)


def connections():
    """batch-sync: opens a connection per account batch and never closes them."""
    import psycopg2
    c = db("batch-sync")
    with c.cursor() as cur:
        cur.execute("SELECT current_setting('max_connections')::int, count(*) FROM pg_stat_activity")
        mx, now = cur.fetchone()
    want = int(mx * 0.88) - now
    held = [c]
    for _ in range(max(0, want)):
        try:
            held.append(db("batch-sync"))
        except psycopg2.Error as exc:
            log("stopped opening connections", opened=len(held), error=str(exc).strip()[:100])
            break
    log("holding connections", count=len(held), max_connections=mx)
    while time.time() < DEADLINE:
        time.sleep(10)


def cache():
    """analytics-export: full scans of a table far larger than shared_buffers, over and over."""
    c = db("analytics-export")
    with c.cursor() as cur:
        cur.execute("CREATE TABLE IF NOT EXISTS branch.analytics_events (id bigserial PRIMARY KEY, payload text)")
        cur.execute("ALTER TABLE branch.analytics_events ALTER COLUMN payload SET STORAGE EXTERNAL")
        cur.execute("SELECT pg_total_relation_size('branch.analytics_events')")
        size_mb = int(os.environ.get("CHAOS_CACHE_TABLE_MB", "800"))
        if cur.fetchone()[0] < size_mb * 0.85 * 1024 * 1024:
            log("building branch.analytics_events", target_mb=size_mb)
            for _ in range(max(1, size_mb // 400)):
                cur.execute("INSERT INTO branch.analytics_events (payload) SELECT string_agg(md5(random()::text), '') "
                            "FROM generate_series(1, 32) s, generate_series(1, %s) r GROUP BY r", (min(400000, size_mb * 1000),))
        log("scanning")
        while time.time() < DEADLINE:
            cur.execute("SELECT count(*) FROM branch.analytics_events WHERE payload LIKE '%%ffff%%'")


def deadlocks():
    """interest-posting: two workers update the same accounts in opposite order."""
    import psycopg2
    c = db("interest-posting")
    with c.cursor() as cur:
        cur.execute("SELECT account_no FROM branch.accounts WHERE status = 'ACTIVE' ORDER BY account_no LIMIT 2")
        a, b = [r[0] for r in cur.fetchall()]

    def worker(first, second, name):
        conn = db("interest-posting")
        conn.autocommit = False
        while time.time() < DEADLINE:
            try:
                with conn.cursor() as cur:
                    cur.execute("UPDATE branch.accounts SET balance_inr = balance_inr WHERE account_no = %s", (first,))
                    time.sleep(1.5)
                    cur.execute("UPDATE branch.accounts SET balance_inr = balance_inr WHERE account_no = %s", (second,))
                conn.commit()
            except psycopg2.Error as exc:
                conn.rollback()
                log("posting failed", worker=name, error=str(exc).splitlines()[0][:100])
            time.sleep(6)
    ts = [threading.Thread(target=worker, args=(a, b, "A")), threading.Thread(target=worker, args=(b, a, "B"))]
    for t in ts:
        t.start()
    for t in ts:
        t.join()


if __name__ == "__main__":
    fn = {"cpu": cpu, "memory": memory, "connections": connections, "cache": cache, "deadlocks": deadlocks}.get(sys.argv[1] if len(sys.argv) > 1 else "")
    if not fn:
        sys.exit("usage: chaos_ec2.py cpu|memory|connections|cache|deadlocks")
    log("scenario started", scenario=sys.argv[1], minutes=MINUTES)
    fn()
