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

from .common import Database, call_service, log, log_fields, send_json

TIMEOUT = float(os.environ.get("DOWNSTREAM_TIMEOUT_SECONDS", "5"))
CANARY_ORDER_ID = os.environ.get("CANARY_ORDER_ID", "ORD-1001")  # never issued: the synthetic check reads it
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

    @app.post("/checkout")
    def issue_card():
        # The write path: actually issue the card (reserve stock, take payment).
        order_id = (request.get_json(silent=True) or {}).get("order_id") or request.args.get("order_id", "")
        if not order_id:
            return jsonify(error="order_id_required"), 400
        status, body, ms = send_json("orders", "POST", f"{orders_url}/orders/{order_id}/issue", gateway_timeout)
        log.info("card issuance", extra=log_fields(order_id=order_id, status=status, result=body.get("error") or "issued", latency_ms=round(ms, 1)))
        return jsonify(request_id=g.request_id, **body), status

    @app.get("/api/payments")
    def list_payments():
        limit = min(max(int(request.args.get("limit", "8")), 1), 100)
        body, _ = call_service("orders", f"{orders_url}/payments?limit={limit}", gateway_timeout)
        return jsonify(body)

    @app.get("/checkout")
    def checkout():
        order_id = request.args.get("order_id", "ORD-1001")
        started = time.perf_counter()
        summary, orders_ms = call_service("orders", f"{orders_url}/orders/{order_id}/summary", gateway_timeout)
        total_ms = round((time.perf_counter() - started) * 1000, 1)
        if summary["order"].get("status") == "ISSUED":
            status = "ISSUED"
        else:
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

    @app.post("/orders/<order_id>/issue")
    def issue(order_id: str):
        if order_id == CANARY_ORDER_ID:
            return jsonify(error="reserved_for_monitoring", detail=f"{order_id} is read by the checkout canary and is never issued"), 403
        order, _ = db.query_one("SELECT order_id, customer_id, sku, quantity, status FROM orders.card_orders WHERE order_id = %s", (order_id,))
        if not order:
            return jsonify(error="order_not_found", order_id=order_id), 404
        if order["status"] == "ISSUED":
            paid, _ = db.query_one("SELECT payment_id, total_due::text AS total_due, created_at::text AS created_at FROM orders.payments WHERE order_id = %s", (order_id,))
            return jsonify(error="already_issued", order_id=order_id, payment=paid), 409

        customer, _ = call_service("customers", f"{customers_url}/customers/{order['customer_id']}", TIMEOUT)
        if customer.get("kyc_status") != "VERIFIED":
            return jsonify(error="kyc_not_verified", order_id=order_id, kyc_status=customer.get("kyc_status")), 422
        product, _ = call_service("catalog", f"{catalog_url}/products/{order['sku']}", TIMEOUT)

        # 1. reserve the card (inventory owns the stock)
        status, reservation, _ = send_json("inventory", "POST", f"{inventory_url}/stock/{order['sku']}/reserve", TIMEOUT,
                                          {"order_id": order_id, "quantity": order["quantity"]})
        if status == 409:
            return jsonify(error="out_of_stock", order_id=order_id, inventory=reservation), 409

        # 2. take payment and mark the order issued, atomically
        fee = Decimal(str(product["annual_fee"])) * order["quantity"]
        gst = (fee * GST_RATE).quantize(Decimal("0.01"))

        def work(cur):
            cur.execute("UPDATE orders.card_orders SET status = 'ISSUED', issued_at = now() "
                        "WHERE order_id = %s AND status = 'AWAITING_CHECKOUT' RETURNING issued_at::text AS issued_at", (order_id,))
            updated = cur.fetchone()
            if not updated:
                raise RuntimeError("order changed during issuance")
            cur.execute("INSERT INTO orders.payments (order_id, customer_id, sku, annual_fee, gst, total_due, request_id) "
                        "VALUES (%s, %s, %s, %s, %s, %s, %s) RETURNING payment_id, total_due::text AS total_due, created_at::text AS created_at",
                        (order_id, order["customer_id"], order["sku"], fee, gst, fee + gst, g.request_id))
            return updated, cur.fetchone()

        try:
            updated, payment = db.transaction(work)
        except Exception as exc:
            # 3. compensate: give the card back so stock never leaks
            log.error("issuance failed, releasing reservation", extra=log_fields(order_id=order_id, error=type(exc).__name__))
            send_json("inventory", "POST", f"{inventory_url}/stock/{order['sku']}/release", TIMEOUT, {"order_id": order_id})
            if isinstance(exc, RuntimeError):
                return jsonify(error="already_issued", order_id=order_id), 409
            raise

        log.info("card issued", extra=log_fields(order_id=order_id, sku=order["sku"], payment_id=payment["payment_id"], total_due=payment["total_due"]))
        return jsonify(
            result="ISSUED",
            order={**order, "status": "ISSUED", "issued_at": updated["issued_at"]},
            payment={**payment, "currency": product["currency"], "annual_fee": str(fee), "gst_18pct": str(gst)},
            customer={"customer_id": customer["customer_id"], "full_name": customer["full_name"]},
            product={"sku": product["sku"], "name": product["name"]},
            inventory=reservation,
        ), 201

    @app.get("/payments")
    def recent_payments():
        limit = min(max(int(request.args.get("limit", "8")), 1), 100)
        rows, _ = db.query_all(
            "SELECT payment_id, order_id, customer_id, sku, total_due::text AS total_due, created_at::text AS created_at "
            "FROM orders.payments ORDER BY payment_id DESC LIMIT %s", (limit,))
        totals, _ = db.query_one("SELECT count(*)::int AS payment_count, coalesce(sum(total_due), 0)::text AS collected FROM orders.payments", ())
        return jsonify(payments=rows, **totals)

    @app.get("/orders")
    def recent_orders():
        limit = min(max(int(request.args.get("limit", "12")), 1), 100)
        rows, _ = db.query_all(
            "SELECT order_id, customer_id, sku, quantity, channel, status, created_at::text AS created_at FROM orders.card_orders "
            "ORDER BY (order_id = 'ORD-1001') DESC, created_at DESC LIMIT %s",
            (limit,),
        )
        total, _ = db.query_one("SELECT count(*)::int AS n FROM orders.card_orders", ())
        return jsonify(orders=rows, total=total["n"])

    @app.get("/orders/<order_id>/summary")
    def order_summary(order_id: str):
        order, db_ms = db.query_one(
            "SELECT order_id, customer_id, sku, quantity, channel, status, created_at::text AS created_at, issued_at::text AS issued_at "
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
    @app.post("/stock/<sku>/reserve")
    def reserve(sku: str):
        req = request.get_json(silent=True) or {}
        order_id, qty = req.get("order_id"), int(req.get("quantity", 1))
        if not order_id or qty < 1:
            return jsonify(error="order_id_and_quantity_required"), 400

        def work(cur):
            cur.execute("SELECT order_id, quantity FROM inventory.reservations WHERE order_id = %s", (order_id,))
            if cur.fetchone():
                return 200, "already_reserved"  # idempotent retry
            cur.execute("SELECT available_units, reserved_units FROM inventory.card_stock WHERE sku = %s FOR UPDATE", (sku,))
            row = cur.fetchone()
            if not row:
                return 404, "sku_not_stocked"
            if row["available_units"] - row["reserved_units"] < qty:
                return 409, "out_of_stock"
            cur.execute("UPDATE inventory.card_stock SET reserved_units = reserved_units + %s, updated_at = now() WHERE sku = %s", (qty, sku))
            cur.execute("INSERT INTO inventory.reservations (order_id, sku, quantity) VALUES (%s, %s, %s)", (order_id, sku, qty))
            return 201, "reserved"

        status, result = db.transaction(work)
        stock, _ = db.query_one("SELECT sku, issuance_center, available_units, reserved_units, "
                                "(available_units - reserved_units) AS free_units FROM inventory.card_stock WHERE sku = %s", (sku,))
        log.info("stock reservation", extra=log_fields(sku=sku, order_id=order_id, quantity=qty, result=result))
        return jsonify(result=result, order_id=order_id, quantity=qty, stock=stock), status

    @app.post("/stock/<sku>/release")
    def release(sku: str):
        order_id = (request.get_json(silent=True) or {}).get("order_id")

        def work(cur):
            cur.execute("DELETE FROM inventory.reservations WHERE order_id = %s AND sku = %s RETURNING quantity", (order_id, sku))
            row = cur.fetchone()
            if row:
                cur.execute("UPDATE inventory.card_stock SET reserved_units = reserved_units - %s, updated_at = now() WHERE sku = %s", (row["quantity"], sku))
            return bool(row)

        released = db.transaction(work)
        log.warning("stock reservation released", extra=log_fields(sku=sku, order_id=order_id, released=released))
        return jsonify(result="released" if released else "nothing_to_release", order_id=order_id)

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
