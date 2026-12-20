# Checkout is slow

**Alarm:** `banking-obs-eks-checkout-latency`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Average latency of **successful** canary checkouts is above 2,000 ms in 2 of the last 3 minutes.  
**Impact:** Checkout still works, but customers wait 2–3 seconds or more and some give up. Availability stays OK, which is exactly why this separate alarm exists.

## 1. Confirm (first 2 minutes)

Time a checkout yourself:

```bash
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' 'http://localhost:8080/checkout?order_id=ORD-1001'
```

## 2. Find the cause

Which service is slow?

Logs Insights → banking-obs/eks/latency-percentiles-by-service   (p99 at the top)

Where the time goes inside one request:

CloudWatch → X-Ray traces → filter `http.url CONTAINS "/checkout"` → open a slow trace

Is the SQL slow?

Logs Insights → banking-obs/rds/slow-statements

Recent config changes to the slow service:

```bash
kubectl -n banking rollout history deploy/inventory
kubectl -n banking get deploy inventory -o jsonpath='{.spec.template.spec.containers[0].env}' | jq
```

| Likely cause | How you recognise it |
|---|---|
| A slow query | `slow-statements` shows long durations for one `svc_*` user |
| RDS is saturated | `rds-cpu`, `rds-db-load` or latency alarms firing |
| Nodes are CPU-starved | `eks-node-cpu-high` firing; `kubectl top pods` shows a noisy neighbour |
| A bad config change | a new env var or revision on the slow service |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-checkout-latency</code>) does. Open it only after you have looked.</summary>

A config change set `INVENTORY_SQL_DELAY_SECONDS=2.5` on the inventory Deployment. Every stock query now takes 2.5 s. The trace shows a long inventory span, the slow-statements query shows `pg_sleep`, and the inventory log says `fault injection`.

</details>

Remove the bad setting (this rolls out new pods)

```bash
kubectl -n banking set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS-
kubectl -n banking rollout status deploy/inventory
```

## 4. Verify

A checkout takes well under 1 s again. The alarm returns to OK about 3 minutes after the rollout finishes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Review config changes like code changes; roll out gradually and watch latency SLOs during the rollout (Application Signals SLOs can do this).

---
Practice: `scripts/chaos.sh break eks-checkout-latency` · All runbooks: [README](README.md)
