"""End-to-end synthetic checkout, run by a Kubernetes CronJob every minute.

1. GET the private gateway /checkout (ClusterIP, never exposed publicly)
2. Validate HTTP 200 and the order, customer, product and inventory fields
3. Publish to CloudWatch (namespace METRIC_NAMESPACE):
     Availability = 1|0   dims Application=eks-banking-checkout, Check=checkout
     Latency (ms)         same dims, successful checks only
Exit code 1 on failure so `kubectl get jobs` shows red as well.
"""
from __future__ import annotations

import json
import os
import sys
import time
import uuid

import requests

URL = os.environ.get("CHECKOUT_URL", "http://gateway.banking.svc.cluster.local/checkout?order_id=ORD-1001")
TIMEOUT = float(os.environ.get("CANARY_TIMEOUT_SECONDS", "10"))
NAMESPACE = os.environ.get("METRIC_NAMESPACE", "BankingObs/Synthetics")
DIMENSIONS = [
    {"Name": "Application", "Value": os.environ.get("CANARY_APPLICATION", "eks-banking-checkout")},
    {"Name": "Check", "Value": "checkout"},
]
EXPECT = {
    "order_id": os.environ.get("EXPECTED_ORDER_ID", "ORD-1001"),
    "customer_id": os.environ.get("EXPECTED_CUSTOMER_ID", "CUST-001"),
    "sku": os.environ.get("EXPECTED_SKU", "CARD-PLAT-RWD"),
}


def validate(body: dict) -> list[str]:
    problems = []
    order, customer, product, stock = (body.get(k) or {} for k in ("order", "customer", "product", "inventory"))
    if order.get("order_id") != EXPECT["order_id"]:
        problems.append(f"order.order_id={order.get('order_id')!r}")
    if customer.get("customer_id") != EXPECT["customer_id"] or not customer.get("full_name"):
        problems.append("customer fields missing or wrong")
    if customer.get("kyc_status") != "VERIFIED":
        problems.append("customer.kyc_status not VERIFIED")
    if product.get("sku") != EXPECT["sku"] or not product.get("name"):
        problems.append("product fields missing or wrong")
    try:
        if float(product.get("annual_fee", "nan")) <= 0:
            problems.append("product.annual_fee not positive")
    except ValueError:
        problems.append("product.annual_fee not numeric")
    if stock.get("sku") != EXPECT["sku"] or not isinstance(stock.get("available_units"), int):
        problems.append("inventory fields missing or wrong")
    if stock.get("in_stock") is not True:
        problems.append("inventory.in_stock is not true")
    if body.get("checkout_status") != "CONFIRMED":
        problems.append(f"checkout_status={body.get('checkout_status')!r}")
    return problems


def publish(available: int, latency_ms: float | None) -> None:
    data = [{"MetricName": "Availability", "Dimensions": DIMENSIONS, "Value": available, "Unit": "Count"}]
    if latency_ms is not None:
        data.append({"MetricName": "Latency", "Dimensions": DIMENSIONS, "Value": latency_ms, "Unit": "Milliseconds"})
    if os.environ.get("METRICS_DRY_RUN") == "1":
        print(json.dumps({"service": "checkout-canary", "message": "dry-run metrics", "metrics": data}), flush=True)
        return
    import boto3

    boto3.client("cloudwatch", region_name=os.environ.get("AWS_REGION", "ap-south-1")).put_metric_data(Namespace=NAMESPACE, MetricData=data)


def main() -> int:
    request_id = f"canary-{uuid.uuid4().hex[:12]}"
    started = time.perf_counter()
    http_status, reason, body = None, "", {}
    try:
        resp = requests.get(URL, timeout=TIMEOUT, headers={"X-Request-ID": request_id, "User-Agent": "kestrel-checkout-canary/1.0"})
        http_status = resp.status_code
        body = resp.json() if resp.headers.get("content-type", "").startswith("application/json") else {}
        problems = [] if http_status == 200 else [f"HTTP {http_status}", f"dependency={body.get('dependency')}"]
        if http_status == 200:
            problems = validate(body)
        reason = "; ".join(problems)
    except requests.RequestException as exc:
        reason = type(exc).__name__
    latency_ms = round((time.perf_counter() - started) * 1000, 1)
    ok = not reason

    publish(1 if ok else 0, latency_ms if ok else None)
    print(
        json.dumps(
            {
                "service": "checkout-canary",
                "message": "synthetic checkout",
                "result": "PASS" if ok else "FAIL",
                "http_status": http_status,
                "latency_ms": latency_ms,
                "reason": reason or None,
                "request_id": request_id,
                "server_timings_ms": body.get("timings_ms"),
            }
        ),
        flush=True,
    )
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
