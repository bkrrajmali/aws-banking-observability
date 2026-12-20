"""Shared plumbing for the Kestrel Bank microservices.

- JSON structured logs on stdout (shipped by Fluent Bit / Container Insights)
- X-Request-ID generated at the edge and propagated on every downstream call
- OpenTelemetry trace id (X-Ray format) added to every log line when the
  Application Signals auto-instrumentation is active
- PostgreSQL access with IAM database authentication (token per connection)
"""
from __future__ import annotations

import json
import logging
import os
import sys
import threading
import time
import uuid
from contextvars import ContextVar
from datetime import datetime, timezone

import requests
from flask import Flask, g, jsonify, request

SERVICE = os.environ.get("APP_SERVICE", "unknown")
REQUEST_ID_HEADER = "X-Request-ID"
request_id_var: ContextVar[str] = ContextVar("request_id", default="-")


# --------------------------------------------------------------------------- logging
def _current_trace():
    """Return (xray_trace_id, span_id) for the active OTel span, if any."""
    try:
        from opentelemetry import trace  # present only when auto-instrumented

        ctx = trace.get_current_span().get_span_context()
        if ctx and ctx.is_valid:
            tid = format(ctx.trace_id, "032x")
            return f"1-{tid[:8]}-{tid[8:]}", format(ctx.span_id, "016x")
    except Exception:  # pragma: no cover - instrumentation optional
        pass
    return None, None


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "timestamp": datetime.fromtimestamp(record.created, tz=timezone.utc).isoformat(timespec="milliseconds"),
            "level": record.levelname,
            "service": SERVICE,
            "request_id": request_id_var.get(),
            "message": record.getMessage(),
        }
        trace_id, span_id = _current_trace()
        if trace_id:
            payload["trace_id"] = trace_id
            payload["span_id"] = span_id
        fields = getattr(record, "fields", None)
        if fields:
            payload.update(fields)
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload, default=str)


def get_logger(name: str = SERVICE) -> logging.Logger:
    logger = logging.getLogger(name)
    if not any(isinstance(h.formatter, JsonFormatter) for h in logger.handlers):
        handler = logging.StreamHandler(sys.stdout)
        handler.setFormatter(JsonFormatter())
        logger.addHandler(handler)
        logger.setLevel(os.environ.get("LOG_LEVEL", "INFO"))
        logger.propagate = False
    return logger


log = get_logger()


def log_fields(**fields):
    return {"fields": fields}


# --------------------------------------------------------------------------- errors
class UpstreamError(Exception):
    """A dependency call failed. Carries the dependency name for logs and responses."""

    def __init__(self, dependency: str, status: int | None, detail: str, via: str | None = None):
        super().__init__(f"{dependency} failed: {detail}")
        self.dependency = dependency  # root cause (deepest failing service)
        self.status = status
        self.detail = detail
        self.via = via  # the direct dependency that reported it, when different


# --------------------------------------------------------------------------- HTTP client
_session = requests.Session()


def call_service(dependency: str, url: str, timeout: float) -> tuple[dict, float]:
    """GET a JSON document from another service, propagating X-Request-ID.

    Returns (body, elapsed_ms). Raises UpstreamError on connection failure,
    timeout, non-2xx or invalid JSON.
    """
    started = time.perf_counter()
    try:
        resp = _session.get(url, timeout=timeout, headers={REQUEST_ID_HEADER: request_id_var.get()})
    except requests.RequestException as exc:
        elapsed = (time.perf_counter() - started) * 1000
        log.error("dependency call failed", extra=log_fields(dependency=dependency, url=url, error=type(exc).__name__, latency_ms=round(elapsed, 1)))
        raise UpstreamError(dependency, None, type(exc).__name__) from exc
    elapsed = (time.perf_counter() - started) * 1000
    if resp.status_code >= 400:
        try:
            err = resp.json()
        except ValueError:
            err = {}
        root = err.get("dependency") or dependency  # keep the deepest failing service
        log.error("dependency returned error", extra=log_fields(dependency=root, via=dependency if root != dependency else None, url=url, status=resp.status_code, latency_ms=round(elapsed, 1)))
        raise UpstreamError(root, resp.status_code, err.get("detail") or err.get("error") or f"HTTP {resp.status_code}", via=dependency if root != dependency else None)
    try:
        body = resp.json()
    except ValueError as exc:
        raise UpstreamError(dependency, resp.status_code, "invalid JSON") from exc
    log.info("dependency call ok", extra=log_fields(dependency=dependency, status=resp.status_code, latency_ms=round(elapsed, 1)))
    return body, elapsed


def send_json(dependency: str, method: str, url: str, timeout: float, payload: dict | None = None,
              passthrough: tuple[int, ...] = (400, 403, 404, 409, 422)) -> tuple[int, dict, float]:
    """Call another service with any method. Business answers (2xx and the
    statuses in passthrough) come back to the caller; connection errors, timeouts
    and 5xx raise UpstreamError like call_service does."""
    started = time.perf_counter()
    try:
        resp = _session.request(method, url, json=payload, timeout=timeout, headers={REQUEST_ID_HEADER: request_id_var.get()})
    except requests.RequestException as exc:
        log.error("dependency call failed", extra=log_fields(dependency=dependency, url=url, method=method, error=type(exc).__name__))
        raise UpstreamError(dependency, None, type(exc).__name__) from exc
    elapsed = (time.perf_counter() - started) * 1000
    try:
        body = resp.json()
    except ValueError:
        body = {}
    if resp.status_code < 300 or resp.status_code in passthrough:
        log.info("dependency call ok", extra=log_fields(dependency=dependency, method=method, status=resp.status_code, latency_ms=round(elapsed, 1)))
        return resp.status_code, body, elapsed
    root = body.get("dependency") or dependency
    log.error("dependency returned error", extra=log_fields(dependency=root, method=method, url=url, status=resp.status_code, latency_ms=round(elapsed, 1)))
    raise UpstreamError(root, resp.status_code, body.get("detail") or body.get("error") or f"HTTP {resp.status_code}", via=dependency if root != dependency else None)


# --------------------------------------------------------------------------- database
class Database:
    """Thread-local PostgreSQL connections authenticated with IAM tokens.

    DB_AUTH_MODE=iam      -> boto3 generate_db_auth_token (EKS Pod Identity creds)
    DB_AUTH_MODE=password -> DB_PASSWORD (local docker-compose / laptop testing)
    """

    MAX_CONN_AGE_S = 600  # IAM tokens are valid 15 min for *new* connections; recycle well before

    def __init__(self, schema: str):
        import psycopg2  # imported lazily so the gateway image path never needs a DB

        self._psycopg2 = psycopg2
        self.schema = schema
        self.host = os.environ["DB_HOST"]
        self.port = int(os.environ.get("DB_PORT", "5432"))
        self.name = os.environ.get("DB_NAME", "bankdb")
        self.user = os.environ["DB_USER"]
        self.region = os.environ.get("AWS_REGION", "ap-south-1")
        self.mode = os.environ.get("DB_AUTH_MODE", "iam")
        self.sslmode = os.environ.get("DB_SSLMODE", "verify-full" if self.mode == "iam" else "prefer")
        self.sslrootcert = os.environ.get("DB_SSLROOTCERT")
        self._local = threading.local()
        self._rds = None

    def _password(self) -> str:
        if self.mode == "password":
            return os.environ["DB_PASSWORD"]
        if self._rds is None:
            import boto3

            self._rds = boto3.client("rds", region_name=self.region)
        return self._rds.generate_db_auth_token(DBHostname=self.host, Port=self.port, DBUsername=self.user, Region=self.region)

    def _connect(self):
        started = time.perf_counter()
        conn = self._psycopg2.connect(
            host=self.host,
            port=self.port,
            dbname=self.name,
            user=self.user,
            password=self._password(),
            sslmode=self.sslmode,
            sslrootcert=self.sslrootcert,
            connect_timeout=5,
            application_name=SERVICE,
            options=f"-c search_path={self.schema} -c client_encoding=UTF8",
        )
        conn.autocommit = True
        log.info("db connection opened", extra=log_fields(db_user=self.user, auth=self.mode, latency_ms=round((time.perf_counter() - started) * 1000, 1)))
        return conn

    def _conn(self):
        conn = getattr(self._local, "conn", None)
        born = getattr(self._local, "born", 0.0)
        if conn is None or conn.closed or time.monotonic() - born > self.MAX_CONN_AGE_S:
            if conn is not None and not conn.closed:
                conn.close()
            self._local.conn = self._connect()
            self._local.born = time.monotonic()
        return self._local.conn

    def query_one(self, sql: str, params: tuple) -> tuple[dict | None, float]:
        from psycopg2.extras import RealDictCursor

        started = time.perf_counter()
        conn = self._conn()
        try:
            with conn.cursor(cursor_factory=RealDictCursor) as cur:
                cur.execute(sql, params)
                row = cur.fetchone()
        except (self._psycopg2.OperationalError, self._psycopg2.InterfaceError):
            conn.close()  # force reconnect next time
            raise
        elapsed = (time.perf_counter() - started) * 1000
        return (dict(row) if row else None), elapsed

    def query_all(self, sql: str, params: tuple) -> tuple[list[dict], float]:
        from psycopg2.extras import RealDictCursor

        started = time.perf_counter()
        conn = self._conn()
        try:
            with conn.cursor(cursor_factory=RealDictCursor) as cur:
                cur.execute(sql, params)
                rows = [dict(r) for r in cur.fetchall()]
        except (self._psycopg2.OperationalError, self._psycopg2.InterfaceError):
            conn.close()
            raise
        return rows, (time.perf_counter() - started) * 1000

    def transaction(self, work):
        """Run work(cursor) inside BEGIN/COMMIT; ROLLBACK on any exception."""
        from psycopg2.extras import RealDictCursor

        conn = self._conn()
        try:
            with conn.cursor(cursor_factory=RealDictCursor) as cur:
                cur.execute("BEGIN")
                try:
                    result = work(cur)
                    cur.execute("COMMIT")
                    return result
                except Exception:
                    cur.execute("ROLLBACK")
                    raise
        except (self._psycopg2.OperationalError, self._psycopg2.InterfaceError):
            conn.close()
            raise

    def ping(self) -> bool:
        try:
            self.query_one("SELECT 1 AS ok", ())
            return True
        except Exception:
            return False


# --------------------------------------------------------------------------- Flask app
def create_app() -> Flask:
    app = Flask(SERVICE, static_folder=os.path.join(os.path.dirname(__file__), "static"), static_url_path="/static")
    app.json.sort_keys = False

    @app.before_request
    def _start():
        g.started = time.perf_counter()
        rid = request.headers.get(REQUEST_ID_HEADER) or f"req-{uuid.uuid4().hex[:16]}"
        g.request_id = rid
        g.rid_token = request_id_var.set(rid)

    @app.after_request
    def _finish(resp):
        elapsed = (time.perf_counter() - g.get("started", time.perf_counter())) * 1000
        resp.headers[REQUEST_ID_HEADER] = g.get("request_id", "-")
        if request.path != "/healthz" or resp.status_code >= 400:
            log.info(
                "request completed",
                extra=log_fields(method=request.method, path=request.path, status=resp.status_code, latency_ms=round(elapsed, 1), user_agent=request.headers.get("User-Agent", "")[:60]),
            )
        return resp

    @app.teardown_request
    def _reset(_exc):
        token = g.pop("rid_token", None)
        if token is not None:
            request_id_var.reset(token)

    @app.get("/healthz")
    def healthz():
        # Process health only: proves the interpreter and HTTP server are alive.
        # Deliberately does NOT touch dependencies (see docs/observability-guide.md).
        return jsonify(status="ok", service=SERVICE)

    @app.errorhandler(UpstreamError)
    def _upstream(err: UpstreamError):
        if err.status == 404:  # e.g. unknown order id: a client error, not an outage
            return jsonify(error="not_found", dependency=err.dependency, detail=err.detail, service=SERVICE, request_id=g.get("request_id")), 404
        return jsonify(error="upstream_unavailable", dependency=err.dependency, via=err.via, detail=err.detail, service=SERVICE, request_id=g.get("request_id")), 503

    @app.errorhandler(Exception)
    def _unhandled(err):
        from werkzeug.exceptions import HTTPException

        if isinstance(err, HTTPException):
            return jsonify(error=err.name, service=SERVICE), err.code
        log.exception("unhandled error", extra=log_fields(error=type(err).__name__))
        return jsonify(error="internal_error", error_type=type(err).__name__, service=SERVICE, request_id=g.get("request_id")), 500

    return app
