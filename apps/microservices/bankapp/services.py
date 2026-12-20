"""The five Kestrel Bank card-checkout services.

gateway   GET /checkout?order_id=ORD-1001   (edge; also serves the web app at /)
orders    GET /orders/<id>/summary          (orders schema; fans out to the three below)
customers GET /customers/<id>               (customers schema)
catalog   GET /products/<sku>               (catalog schema)
inventory GET /stock/<sku>                  (inventory schema; fault-injectable delay)
"""
from __future__ import annotations

import os
import time
from decimal import Decimal

from flask import Flask, g, jsonify, request, send_from_directory

from .common import Database, call_service, log, log_fields

TIMEOUT = float(os.environ.get("DOWNSTREAM_TIMEOUT_SECONDS", "5"))
GST_RATE = Decimal("0.18")


def _url(name: str) -> str:
    return os.environ.get(f"{name.upper()}_URL", f"http://{name}")


# --------------------------------------------------------------------------- gateway
def register_gateway(app: Flask) -> None:
    orders_url = _url("orders")
    gateway_timeout = float(os.environ.get("GATEWAY_TIMEOUT_SECONDS", "8"))

    @app.get("/")
    def index():
        return send_from_directory(app.static_folder, "index.html")

    @app.get("/api/orders")
    def list_orders():
        # Recent orders for the web app's order picker (and quick dummy-data checks).
        limit = min(max(int(request.args.get("limit", "12")), 1), 100)
        body, _ = call_service("orders", f"{orders_url}/orders?limit={limit}", gateway_timeout)
        return jsonify(body)

    @app.get("/checkout")
    def checkout():
        order_id = request.args.get("order_id", "ORD-1001")
        started = time.perf_counter()
        summary, orders_ms = call_service("orders", f"{orders_url}/orders/{order_id}/summary", gateway_timeout)
        total_ms = round((time.perf_counter() - started) * 1000, 1)
        status = "CONFIRMED" if summary["inventory"]["in_stock"] else "WAITLISTED"
        log.info("checkout completed", extra=log_fields(order_id=order_id, checkout_status=status, latency_ms=total_ms))
        return jsonify(
            request_id=g.request_id,
            checkout_status=status,
            order=summary["order"],
            customer=summary["customer"],
            product=summary["product"],
            inventory=summary["inventory"],
            pricing=summary["pricing"],
            timings_ms={"gateway_total": total_ms, "orders": round(orders_ms, 1), **summary["timings_ms"]},
        )


# --------------------------------------------------------------------------- orders
def register_orders(app: Flask, db: Database) -> None:
    customers_url, catalog_url, inventory_url = _url("customers"), _url("catalog"), _url("inventory")

    @app.get("/orders")
    def recent_orders():
        limit = min(max(int(request.args.get("limit", "12")), 1), 100)
        rows, _ = db.query_all(
            "SELECT order_id, customer_id, sku, quantity, channel, created_at::text AS created_at FROM orders.card_orders "
            "ORDER BY (order_id = 'ORD-1001') DESC, created_at DESC LIMIT %s",
            (limit,),
        )
        total, _ = db.query_one("SELECT count(*)::int AS n FROM orders.card_orders", ())
        return jsonify(orders=rows, total=total["n"])

    @app.get("/orders/<order_id>/summary")
    def order_summary(order_id: str):
        order, db_ms = db.query_one(
            "SELECT order_id, customer_id, sku, quantity, channel, status, created_at::text AS created_at "
            "FROM orders.card_orders WHERE order_id = %s",
            (order_id,),
        )
        if not order:
            return jsonify(error="order_not_found", order_id=order_id), 404

        customer, c_ms = call_service("customers", f"{customers_url}/customers/{order['customer_id']}", TIMEOUT)
        product, p_ms = call_service("catalog", f"{catalog_url}/products/{order['sku']}", TIMEOUT)
        stock, s_ms = call_service("inventory", f"{inventory_url}/stock/{order['sku']}", TIMEOUT)

        fee = Decimal(str(product["annual_fee"])) * order["quantity"]
        gst = (fee * GST_RATE).quantize(Decimal("0.01"))
        return jsonify(
            order=order,
            customer=customer,
            product=product,
            inventory=stock,
            pricing={"currency": product["currency"], "annual_fee": str(fee), "gst_18pct": str(gst), "total_due": str(fee + gst)},
            timings_ms={"orders_db": round(db_ms, 1), "customers": round(c_ms, 1), "catalog": round(p_ms, 1), "inventory": round(s_ms, 1)},
        )


# --------------------------------------------------------------------------- customers
def register_customers(app: Flask, db: Database) -> None:
    @app.get("/customers/<customer_id>")
    def get_customer(customer_id: str):
        row, ms = db.query_one(
            "SELECT customer_id, full_name, email, segment, kyc_status, city, relationship_since::text AS relationship_since, credit_score "
            "FROM customers.account_holders WHERE customer_id = %s",
            (customer_id,),
        )
        if not row:
            return jsonify(error="customer_not_found"), 404
        row["db_ms"] = round(ms, 1)
        return jsonify(row)


# --------------------------------------------------------------------------- catalog
def register_catalog(app: Flask, db: Database) -> None:
    @app.get("/products/<sku>")
    def get_product(sku: str):
        row, ms = db.query_one(
            "SELECT sku, name, network, tier, annual_fee::text AS annual_fee, currency, reward_rate, features "
            "FROM catalog.card_products WHERE sku = %s",
            (sku,),
        )
        if not row:
            return jsonify(error="product_not_found"), 404
        row["reward_rate"] = str(row["reward_rate"])
        row["db_ms"] = round(ms, 1)
        return jsonify(row)


# --------------------------------------------------------------------------- inventory
def register_inventory(app: Flask, db: Database) -> None:
    @app.get("/stock/<sku>")
    def get_stock(sku: str):
        # Fault injection for Drill 2. Read on every request; set with
        # `kubectl set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS=2.5`.
        delay = float(os.environ.get("INVENTORY_SQL_DELAY_SECONDS", "0") or 0)
        if delay > 0:
            log.warning("fault injection active: SQL delay", extra=log_fields(delay_seconds=delay, sku=sku))
        row, ms = db.query_one(
            "SELECT s.sku, s.issuance_center, s.available_units, s.reserved_units, "
            "(s.available_units - s.reserved_units) > 0 AS in_stock, s.updated_at::text AS updated_at "
            "FROM inventory.card_stock s CROSS JOIN pg_sleep(%s) WHERE s.sku = %s",
            (delay, sku),
        )
        if not row:
            return jsonify(error="sku_not_stocked"), 404
        row["db_ms"] = round(ms, 1)
        return jsonify(row)


SERVICES = {
    "gateway": (None, register_gateway),
    "orders": ("orders", register_orders),
    "customers": ("customers", register_customers),
    "catalog": ("catalog", register_catalog),
    "inventory": ("inventory", register_inventory),
}
