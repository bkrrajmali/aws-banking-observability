"""Entry point: `python -m bankapp.server` with APP_SERVICE=<gateway|orders|customers|catalog|inventory>."""
import os

from waitress import serve

from .common import Database, create_app, log, log_fields
from .services import SERVICES


def build_app():
    name = os.environ.get("APP_SERVICE", "")
    if name not in SERVICES:
        raise SystemExit(f"APP_SERVICE must be one of {sorted(SERVICES)}; got {name!r}")
    schema, register = SERVICES[name]
    app = create_app()
    if schema is None:
        register(app)
    else:
        register(app, Database(schema=schema))
    return app


app = build_app()

if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8080"))
    log.info("service starting", extra=log_fields(port=port))
    # waitress: threaded, no fork -> safe with OpenTelemetry auto-instrumentation
    serve(app, host="0.0.0.0", port=port, threads=int(os.environ.get("THREADS", "16")), ident=None)
