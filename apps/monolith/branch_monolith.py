#!/usr/bin/env python3
"""Kestrel Bank branch-operations monolith (EC2, systemd, local PostgreSQL).

GET /          branch operations web app
GET /healthz   process health only (never touches PostgreSQL)
GET /stock     DB-backed: ATM cash cassettes + card stock for the branch -> 200 or 503
GET /api/summary  DB-backed: branch accounts snapshot for the UI
GET  /api/atms           all ATMs with cash, status, simulation settings, recent activity
POST /api/atm/withdraw   {"atm_id", "amount_inr", "account_no"?}: dispense notes, debit the account
POST /api/atm/refill     {"atm_id"} or {"all_low": true}: fill cassettes to capacity
POST /api/atm/settings   {"traffic_enabled", "per_minute", "auto_refill"}: control simulated customers
POST /api/transactions  teller deposit / withdrawal: {"account_no", "txn_type": "CASH_DEPOSIT"|"CASH_WITHDRAWAL", "amount_inr"}
GET /api/dbstats  self-managed PostgreSQL internals (connections, longest query, cache hit, size, uptime)

Only the standard library plus psycopg2. JSON logs go to
/var/log/branch-monolith/app.log (shipped by the CloudWatch Agent) and stdout (journald).
"""
from __future__ import annotations

import json
import logging
import os
import random
import sys
import threading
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


class TxnRejected(Exception):
    def __init__(self, status: int, error: str, **detail):
        super().__init__(error)
        self.status, self.error, self.detail = status, error, detail


def post_transaction(req: dict) -> dict:
    from decimal import Decimal, InvalidOperation

    account_no = str(req.get("account_no", "")).strip().upper()
    txn_type = str(req.get("txn_type", "")).upper()
    try:
        amount = Decimal(str(req.get("amount_inr"))).quantize(Decimal("0.01"))
    except (InvalidOperation, TypeError):
        raise TxnRejected(400, "invalid_amount")
    if txn_type not in ("CASH_DEPOSIT", "CASH_WITHDRAWAL"):
        raise TxnRejected(400, "invalid_txn_type", allowed=["CASH_DEPOSIT", "CASH_WITHDRAWAL"])
    if amount <= 0 or amount > Decimal("1000000"):
        raise TxnRejected(400, "amount_out_of_range", min_inr="0.01", max_inr="1000000.00")

    conn = db_connect()
    try:
        with conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:  # one DB transaction
            cur.execute("SELECT account_no, holder, balance_inr, status FROM branch.accounts WHERE account_no = %s FOR UPDATE", (account_no,))
            acct = cur.fetchone()
            if not acct:
                raise TxnRejected(404, "account_not_found", account_no=account_no)
            if acct["status"] != "ACTIVE":
                raise TxnRejected(422, "account_not_active", account_no=account_no, account_status=acct["status"])
            delta = amount if txn_type == "CASH_DEPOSIT" else -amount
            if acct["balance_inr"] + delta < 0:
                raise TxnRejected(422, "insufficient_funds", account_no=account_no, balance_inr=str(acct["balance_inr"]))
            cur.execute("UPDATE branch.accounts SET balance_inr = balance_inr + %s WHERE account_no = %s RETURNING balance_inr::text AS balance_inr",
                        (delta, account_no))
            balance = cur.fetchone()["balance_inr"]
            cur.execute("INSERT INTO branch.transactions (account_no, txn_type, amount_inr, channel, created_at, balance_after_inr) "
                        "VALUES (%s, %s, %s, 'teller', now(), %s) RETURNING txn_id, created_at::text AS created_at",
                        (account_no, txn_type, amount, balance))
            txn = cur.fetchone()
        return {"status": "posted", "txn_id": txn["txn_id"], "created_at": txn["created_at"], "account_no": account_no,
                "holder": acct["holder"], "txn_type": txn_type, "amount_inr": str(amount), "balance_inr": balance}
    finally:
        conn.close()


# =============================== ATMs ======================================
ATM_LOW_PCT = float(os.environ.get("ATM_LOW_PCT", "20"))  # a cassette below this % = LOW
ATM_EMPTY_INR = 2000                                       # less cash than this = EMPTY
HOT_WORDS = ("Railway", "Metro", "Airport", "Mall")        # busy locations drain faster
AMOUNTS = [1000, 2000, 2500, 3000, 5000, 10000, 20000]
AMOUNT_WEIGHTS = [16, 22, 10, 14, 20, 13, 5]


def atm_overview():
    rows = query("SELECT atm_id, location, denomination, notes_loaded, notes_capacity FROM branch.atm_cassettes ORDER BY atm_id, denomination DESC")
    atms = {}
    for r in rows:
        a = atms.setdefault(r["atm_id"], {"atm_id": r["atm_id"], "location": r["location"], "cassettes": [], "cash_inr": 0})
        pct = round(100.0 * r["notes_loaded"] / r["notes_capacity"], 1)
        a["cassettes"].append({"denomination": r["denomination"], "notes": r["notes_loaded"], "capacity": r["notes_capacity"], "fill_pct": pct})
        a["cash_inr"] += r["denomination"] * r["notes_loaded"]
    for a in atms.values():
        low = min(c["fill_pct"] for c in a["cassettes"])
        a["min_fill_pct"] = low
        a["status"] = "EMPTY" if a["cash_inr"] < ATM_EMPTY_INR else "LOW" if low < ATM_LOW_PCT else "OK"
    return list(atms.values())


def get_settings() -> dict:
    s = {r["key"]: r["value"] for r in query("SELECT key, value FROM branch.settings")}
    return {"traffic_enabled": s.get("atm_traffic_enabled", "false") == "true",
            "per_minute": int(s.get("atm_traffic_per_minute", "60")),
            "auto_refill": s.get("atm_auto_refill", "false") == "true"}


def set_settings(req: dict) -> dict:
    updates = {}
    if "traffic_enabled" in req:
        updates["atm_traffic_enabled"] = "true" if req["traffic_enabled"] else "false"
    if "auto_refill" in req:
        updates["atm_auto_refill"] = "true" if req["auto_refill"] else "false"
    if "per_minute" in req:
        pm = int(req["per_minute"])
        if not 1 <= pm <= 600:
            raise TxnRejected(400, "per_minute_out_of_range", min=1, max=600)
        updates["atm_traffic_per_minute"] = str(pm)
    conn = db_connect()
    try:
        with conn, conn.cursor() as cur:
            for k, v in updates.items():
                cur.execute("INSERT INTO branch.settings VALUES (%s, %s) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value", (k, v))
    finally:
        conn.close()
    return get_settings()


def atm_withdraw(atm_id: str, amount: int, account_no: str | None = None, source: str = "customer") -> dict:
    """Dispense largest notes first. Declines are recorded as events, not errors."""
    if amount % 100 or not 100 <= amount <= 20000:
        raise TxnRejected(400, "invalid_amount", rule="multiple of 100, 100 to 20000")
    conn = db_connect()
    try:
        with conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute("SELECT denomination, notes_loaded FROM branch.atm_cassettes WHERE atm_id = %s ORDER BY denomination DESC FOR UPDATE", (atm_id,))
            cassettes = cur.fetchall()
            if not cassettes:
                raise TxnRejected(404, "atm_not_found", atm_id=atm_id)

            def decline(reason, acct=None):
                cur.execute("INSERT INTO branch.atm_events (atm_id, event_type, amount_inr, account_no, reason, source) "
                            "VALUES (%s, 'DECLINED', %s, %s, %s, %s)", (atm_id, amount, acct, reason, source))
                return {"result": "DECLINED", "atm_id": atm_id, "amount_inr": amount, "reason": reason, "account_no": acct}

            plan, remaining = {}, amount
            for c in cassettes:
                take = min(c["notes_loaded"], remaining // c["denomination"])
                if take:
                    plan[c["denomination"]] = take
                    remaining -= take * c["denomination"]
            if remaining:
                return decline("cannot_dispense")

            if account_no:
                cur.execute("SELECT account_no, holder, balance_inr, status FROM branch.accounts WHERE account_no = %s FOR UPDATE", (account_no,))
            else:  # simulated customer: any active account that can afford it
                cur.execute("SELECT account_no, holder, balance_inr, status FROM branch.accounts WHERE status = 'ACTIVE' AND balance_inr >= %s "
                            "ORDER BY random() LIMIT 1 FOR UPDATE SKIP LOCKED", (amount,))
            acct = cur.fetchone()
            if not acct:
                return decline("account_not_found" if account_no else "no_eligible_account", account_no)
            if acct["status"] != "ACTIVE":
                return decline("account_not_active", acct["account_no"])
            if acct["balance_inr"] < amount:
                return decline("insufficient_funds", acct["account_no"])

            for denom, n in plan.items():
                cur.execute("UPDATE branch.atm_cassettes SET notes_loaded = notes_loaded - %s WHERE atm_id = %s AND denomination = %s", (n, atm_id, denom))
            cur.execute("UPDATE branch.accounts SET balance_inr = balance_inr - %s WHERE account_no = %s RETURNING balance_inr::text AS b", (amount, acct["account_no"]))
            balance = cur.fetchone()["b"]
            cur.execute("INSERT INTO branch.transactions (account_no, txn_type, amount_inr, channel, created_at, balance_after_inr, atm_id) "
                        "VALUES (%s, 'ATM_WITHDRAWAL', %s, 'atm', now(), %s, %s) RETURNING txn_id", (acct["account_no"], amount, balance, atm_id))
            txn_id = cur.fetchone()["txn_id"]
            notes = {str(k): v for k, v in plan.items()}
            cur.execute("INSERT INTO branch.atm_events (atm_id, event_type, amount_inr, notes, account_no, source) VALUES (%s, 'WITHDRAWAL', %s, %s, %s, %s)",
                        (atm_id, amount, json.dumps(notes), acct["account_no"], source))
        return {"result": "DISPENSED", "atm_id": atm_id, "amount_inr": amount, "notes": notes, "account_no": acct["account_no"],
                "holder": acct["holder"], "balance_inr": balance, "txn_id": txn_id}
    finally:
        conn.close()


def atm_refill(atm_id: str | None = None, all_low: bool = False, source: str = "operator") -> list:
    """Fill cassettes to capacity. all_low=True refills every LOW or EMPTY ATM."""
    conn = db_connect()
    refilled = []
    try:
        with conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            if all_low:
                cur.execute("SELECT atm_id FROM branch.atm_cassettes GROUP BY atm_id "
                            "HAVING min(100.0 * notes_loaded / notes_capacity) < %s OR sum(denomination * notes_loaded) < %s "
                            "ORDER BY atm_id", (ATM_LOW_PCT, ATM_EMPTY_INR))
                targets = [r["atm_id"] for r in cur.fetchall()]
            else:
                targets = [atm_id]
            for t in targets:
                cur.execute("SELECT denomination, notes_loaded, notes_capacity FROM branch.atm_cassettes WHERE atm_id = %s FOR UPDATE", (t,))
                rows = cur.fetchall()
                if not rows:
                    raise TxnRejected(404, "atm_not_found", atm_id=t)
                added = {str(r["denomination"]): r["notes_capacity"] - r["notes_loaded"] for r in rows}
                value = sum(int(d) * n for d, n in added.items())
                cur.execute("UPDATE branch.atm_cassettes SET notes_loaded = notes_capacity WHERE atm_id = %s", (t,))
                cur.execute("INSERT INTO branch.atm_events (atm_id, event_type, amount_inr, notes, source) VALUES (%s, 'REFILL', %s, %s, %s)",
                            (t, value, json.dumps(added), source))
                refilled.append({"atm_id": t, "cash_loaded_inr": value, "notes_added": added})
    finally:
        conn.close()
    for r in refilled:
        log.info("atm refilled", extra={"fields": {"atm_id": r["atm_id"], "cash_loaded_inr": r["cash_loaded_inr"], "source": source}})
    return refilled


def atm_traffic_loop():
    """Simulated customers. Settings are re-read every cycle, so the UI controls them live."""
    rnd = random.Random()
    last_error = 0.0
    while True:
        try:
            s = get_settings()
            if s["auto_refill"]:
                for a in atm_overview():
                    if a["status"] == "EMPTY":
                        atm_refill(a["atm_id"], source="cash-van")
            if not s["traffic_enabled"]:
                time.sleep(5)
                continue
            atms = [(r["atm_id"], r["location"]) for r in query("SELECT DISTINCT atm_id, location FROM branch.atm_cassettes")]
            weights = [5 if any(w in loc for w in HOT_WORDS) else 1 for _, loc in atms]
            atm_id = rnd.choices([a for a, _ in atms], weights=weights)[0]
            amount = rnd.choices(AMOUNTS, weights=AMOUNT_WEIGHTS)[0]
            res = atm_withdraw(atm_id, amount, source="simulated")
            lvl = logging.INFO if res["result"] == "DISPENSED" else logging.WARNING
            log.log(lvl, "atm withdrawal", extra={"fields": {k: res.get(k) for k in ("atm_id", "amount_inr", "result", "reason", "account_no")} | {"source": "simulated"}})
            time.sleep(60.0 / max(1, s["per_minute"]))
        except Exception as exc:  # DB down (Drill 3) etc.: keep trying quietly
            if time.time() - last_error > 60:
                log.warning("atm traffic paused", extra={"fields": {"error": type(exc).__name__}})
                last_error = time.time()
            time.sleep(5)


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

    def do_POST(self):
        self.request_id = self.headers.get("X-Request-ID") or f"req-{uuid.uuid4().hex[:16]}"
        started = time.perf_counter()
        path = self.path.split("?", 1)[0]
        error, detail = None, {}
        routes = ("/api/transactions", "/api/atm/withdraw", "/api/atm/refill", "/api/atm/settings")
        if path not in routes:
            status = self._send(404, {"error": "not_found"})
        else:
            try:
                length = min(int(self.headers.get("Content-Length") or 0), 10000)
                req = json.loads(self.rfile.read(length) or b"{}")
                if path == "/api/transactions":
                    result = post_transaction(req)
                    detail = {k: result[k] for k in ("txn_id", "account_no", "txn_type", "amount_inr")}
                    status = self._send(201, {**result, "request_id": self.request_id})
                elif path == "/api/atm/withdraw":
                    result = atm_withdraw(str(req.get("atm_id", "")), int(req.get("amount_inr", 0)), req.get("account_no") or None, source="customer")
                    detail = {k: result.get(k) for k in ("atm_id", "amount_inr", "result", "reason", "account_no")}
                    error = result.get("reason")
                    status = self._send(201 if result["result"] == "DISPENSED" else 422, {**result, "request_id": self.request_id})
                elif path == "/api/atm/refill":
                    result = atm_refill(req.get("atm_id"), all_low=bool(req.get("all_low")), source="operator")
                    detail = {"refilled": [r["atm_id"] for r in result]}
                    status = self._send(201, {"refilled": result, "request_id": self.request_id})
                else:
                    result = set_settings(req)
                    detail = result
                    status = self._send(200, {"settings": result, "request_id": self.request_id})
            except TxnRejected as rej:
                error = rej.error
                status = self._send(rej.status, {"status": "rejected", "error": rej.error, **rej.detail, "request_id": self.request_id})
            except (ValueError, TypeError, json.JSONDecodeError):
                error = "invalid_json"
                status = self._send(400, {"status": "rejected", "error": "invalid_json"})
            except psycopg2.Error as exc:
                error = type(exc).__name__
                status = self._send(503, {"status": "unavailable", "error": "database_unreachable", "request_id": self.request_id})
        level = logging.ERROR if status >= 500 else logging.WARNING if status >= 400 else logging.INFO
        message = {"/api/transactions": "teller transaction", "/api/atm/withdraw": "atm withdrawal", "/api/atm/refill": "atm refill",
                   "/api/atm/settings": "atm settings changed"}.get(path, "request completed")
        log.log(level, message, extra={"fields": {
            "request_id": self.request_id, "method": "POST", "path": path, "status": status, "error": error,
            "latency_ms": round((time.perf_counter() - started) * 1000, 1), **detail}})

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
            elif path == "/api/atms":
                try:
                    atms = atm_overview()
                    events = query("SELECT event_id, atm_id, event_type, amount_inr::text AS amount_inr, notes, account_no, reason, source, "
                                   "created_at::text AS created_at FROM branch.atm_events ORDER BY event_id DESC LIMIT 15")
                    hour = query("SELECT count(*) FILTER (WHERE event_type = 'WITHDRAWAL')::int AS withdrawals, "
                                 "count(*) FILTER (WHERE event_type = 'DECLINED')::int AS declines, "
                                 "count(*) FILTER (WHERE event_type = 'REFILL')::int AS refills, "
                                 "coalesce(sum(amount_inr) FILTER (WHERE event_type = 'WITHDRAWAL'), 0)::text AS dispensed_inr "
                                 "FROM branch.atm_events WHERE created_at > now() - interval '1 hour'")[0]
                    status = self._send(200, {"status": "ok", "low_threshold_pct": ATM_LOW_PCT, "settings": get_settings(), "atms": atms,
                                              "counts": {k: sum(1 for a in atms if a["status"] == k) for k in ("OK", "LOW", "EMPTY")},
                                              "cash_total_inr": sum(a["cash_inr"] for a in atms), "last_hour": hour, "events": events})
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
    if os.environ.get("ATM_TRAFFIC", "on") != "off":
        threading.Thread(target=atm_traffic_loop, name="atm-traffic", daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    log.info("branch monolith starting", extra={"fields": {"port": PORT, "pid": os.getpid()}})
    server.serve_forever()


if __name__ == "__main__":
    main()
