#!/usr/bin/env python3
"""Kestrel Bank branch-operations monolith (EC2, systemd, local PostgreSQL).

GET /          branch operations web app
GET /healthz   process health only (never touches PostgreSQL)
GET /stock     DB-backed: ATM cash cassettes + card stock for the branch -> 200 or 503
GET /api/summary  DB-backed: branch accounts snapshot for the UI
GET /api/dbstats  self-managed PostgreSQL internals (connections, longest query, cache hit, size, uptime)

Only the standard library plus psycopg2. JSON logs go to
/var/log/branch-monolith/app.log (shipped by the CloudWatch Agent) and stdout (journald).
"""
from __future__ import annotations

import json
import logging
import os
import sys
import time
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import psycopg2
import psycopg2.extras

APP = os.environ.get("APP_NAME", "ec2-branch-monolith")
PORT = int(os.environ.get("PORT", "8080"))
STATIC = Path(__file__).with_name("static") / "index.html"
LOG_FILE = os.environ.get("APP_LOG_FILE", "/var/log/branch-monolith/app.log")
STARTED = time.time()


class JsonFormatter(logging.Formatter):
    def format(self, record):
        payload = {
            "timestamp": datetime.fromtimestamp(record.created, tz=timezone.utc).isoformat(timespec="milliseconds"),
            "level": record.levelname,
            "service": APP,
            "message": record.getMessage(),
        }
        payload.update(getattr(record, "fields", {}))
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload, default=str)


log = logging.getLogger(APP)
log.setLevel(logging.INFO)
_stdout = logging.StreamHandler(sys.stdout)
_stdout.setFormatter(JsonFormatter())
log.addHandler(_stdout)
try:
    Path(LOG_FILE).parent.mkdir(parents=True, exist_ok=True)
    _file = logging.FileHandler(LOG_FILE)
    _file.setFormatter(JsonFormatter())
    log.addHandler(_file)
except OSError:
    pass  # local runs without /var/log access


def db_connect():
    # Unix-socket peer auth on EC2; PGHOST/PGPORT/PGUSER/PGPASSWORD override for local tests.
    return psycopg2.connect(
        host=os.environ.get("PGHOST", "/run/postgresql"),
        port=int(os.environ.get("PGPORT", "5432")),
        dbname=os.environ.get("PGDATABASE", "branchbank"),
        user=os.environ.get("PGUSER", "branchapp"),
        password=os.environ.get("PGPASSWORD") or None,
        connect_timeout=3,
        application_name=APP,
        options="-c statement_timeout=3000 -c client_encoding=UTF8",
    )


def query(sql: str):
    conn = db_connect()
    try:
        with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute(sql)
            return [dict(r) for r in cur.fetchall()]
    finally:
        conn.close()  # psycopg2's context manager only ends the transaction


def stock_payload():
    started = time.perf_counter()
    cassettes = query(
        "SELECT atm_id, location, denomination, notes_loaded, notes_capacity, "
        "round(100.0 * notes_loaded / notes_capacity, 1)::float AS fill_pct, "
        "(denomination * notes_loaded)::bigint AS value_inr FROM branch.atm_cassettes ORDER BY atm_id, denomination DESC"
    )
    cards = query("SELECT card_type, units_on_hand, reorder_level, units_on_hand <= reorder_level AS reorder FROM branch.card_stock ORDER BY card_type")
    branch = query("SELECT branch_code, name, city, ifsc FROM branch.info LIMIT 1")
    return {
        "status": "ok",
        "branch": branch[0] if branch else None,
        "atm_cassettes": cassettes,
        "card_stock": cards,
        "cash_total_inr": sum(c["value_inr"] for c in cassettes),
        "db_latency_ms": round((time.perf_counter() - started) * 1000, 1),
    }


def db_stats():
    row = query(
        "SELECT current_setting('server_version') AS version, "
        "(SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend')::int AS connections, "
        "current_setting('max_connections')::int AS max_connections, "
        "round(coalesce((SELECT max(extract(epoch FROM now() - query_start)) FROM pg_stat_activity "
        "  WHERE state = 'active' AND backend_type = 'client backend' AND pid <> pg_backend_pid()), 0)::numeric, 1)::float AS longest_query_s, "
        "(SELECT round(coalesce(100.0 * sum(blks_hit) / nullif(sum(blks_hit) + sum(blks_read), 0), 100)::numeric, 2)::float FROM pg_stat_database) AS cache_hit_pct, "
        "(SELECT coalesce(sum(deadlocks), 0)::int FROM pg_stat_database) AS deadlocks_total, "
        "pg_database_size(current_database())::bigint AS db_size_bytes, "
        "extract(epoch FROM now() - pg_postmaster_start_time())::int AS uptime_s"
    )[0]
    row["connections_used_pct"] = round(100.0 * row["connections"] / row["max_connections"], 1)
    return {"status": "ok", "engine": "PostgreSQL (self-managed on EC2)", **row}


class Handler(BaseHTTPRequestHandler):
    server_version = "KestrelBranch/1.0"

    def log_message(self, *_):  # silence default access log; we log JSON ourselves
        pass

    def _send(self, status: int, body, content_type="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body, default=str).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Request-ID", self.request_id)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)
        return status

    def do_GET(self):
        self.request_id = self.headers.get("X-Request-ID") or f"req-{uuid.uuid4().hex[:16]}"
        started = time.perf_counter()
        path = self.path.split("?", 1)[0]
        error = None
        try:
            if path == "/healthz":
                status = self._send(200, {"status": "ok", "service": APP, "pid": os.getpid(), "uptime_s": int(time.time() - STARTED)})
            elif path == "/stock":
                try:
                    status = self._send(200, stock_payload())
                except psycopg2.Error as exc:
                    error = type(exc).__name__
                    status = self._send(503, {"status": "unavailable", "error": "database_unreachable", "detail": str(exc).strip().splitlines()[0][:200], "request_id": self.request_id})
            elif path == "/api/summary":
                try:
                    rows = query("SELECT account_no, holder, product, balance_inr::text AS balance_inr, status FROM branch.accounts ORDER BY balance_inr DESC LIMIT 12")
                    totals = query("SELECT count(*)::int AS account_count, coalesce(sum(balance_inr), 0)::text AS deposits_inr FROM branch.accounts")[0]
                    txns = query(
                        "SELECT txn_id, account_no, txn_type, amount_inr::text AS amount_inr, channel, created_at::text AS created_at "
                        "FROM branch.transactions ORDER BY created_at DESC, txn_id DESC LIMIT 10"
                    )
                    today = query(
                        "SELECT count(*)::int AS txns_today, coalesce(sum(amount_inr), 0)::text AS value_today_inr "
                        "FROM branch.transactions WHERE created_at >= date_trunc('day', now()) - interval '1 day'"
                    )[0]
                    status = self._send(200, {"status": "ok", "accounts": rows, **totals, "transactions": txns, **today})
                except psycopg2.Error as exc:
                    error = type(exc).__name__
                    status = self._send(503, {"status": "unavailable", "error": "database_unreachable"})
            elif path == "/api/dbstats":
                try:
                    status = self._send(200, db_stats())
                except psycopg2.Error as exc:
                    error = type(exc).__name__
                    status = self._send(503, {"status": "unavailable", "error": "database_unreachable"})
            elif path in ("/", "/index.html"):
                status = self._send(200, STATIC.read_bytes(), "text/html; charset=utf-8")
            else:
                status = self._send(404, {"error": "not_found"})
        except Exception as exc:  # noqa: BLE001
            log.exception("unhandled error", extra={"fields": {"request_id": self.request_id, "path": path}})
            error = type(exc).__name__
            status = self._send(500, {"error": "internal_error"})
        if path != "/healthz" or status != 200:
            level = logging.ERROR if status >= 500 else logging.INFO
            log.log(level, "request completed", extra={"fields": {
                "request_id": self.request_id, "method": "GET", "path": path, "status": status,
                "latency_ms": round((time.perf_counter() - started) * 1000, 1), "error": error}})


def main():
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    log.info("branch monolith starting", extra={"fields": {"port": PORT, "pid": os.getpid()}})
    server.serve_forever()


if __name__ == "__main__":
    main()
