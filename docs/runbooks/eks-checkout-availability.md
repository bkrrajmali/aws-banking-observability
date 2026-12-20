# Checkout is failing

**Alarm:** `banking-obs-eks-checkout-availability`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** The checkout canary (a Kubernetes CronJob ordering ORD-1001 every minute) publishes `Availability = 0` in 2 of the last 3 minutes.  
**Impact:** **Customers cannot get a card.** This is the most important alarm in the EKS scope: it measures what customers experience, not a component.

## 1. Confirm (first 2 minutes)

What the canary saw in the last runs:

```bash
kubectl -n banking get pods --sort-by=.metadata.creationTimestamp | grep checkout-canary | tail -3
kubectl -n banking logs <newest checkout-canary pod>
# or Logs Insights → Saved queries → banking-obs/eks/canary-results
```

Try it yourself (with the port-forward running)

```bash
curl -s 'http://localhost:8080/checkout?order_id=ORD-1001' | jq '{checkout_status, error, dependency, via}'
```

## 2. Find the cause

Which service is failing, and what does it blame?

Logs Insights → banking-obs/eks/checkout-errors-by-service   (last 15 minutes)

Are all pods running?

```bash
kubectl -n banking get pods
```

Errors in the failing service's own log:

```bash
kubectl -n banking logs deploy/inventory --since=10m | grep -i -m5 error
```

Who changed something recently?

```bash
kubectl -n banking get jobs,deploy
kubectl -n banking get events --sort-by=.lastTimestamp | tail -20
```

| Likely cause | How you recognise it |
|---|---|
| A service has no pods | a `*-no-running-pods` alarm and the composite `eks-checkout-impact` are also firing → use that runbook |
| The database refuses the service | service log: `permission denied for table ...` or `PAM authentication failed` |
| RDS is down or overloaded | RDS alarms firing; service log: `could not connect` or timeouts |
| Bad deploy or config | `kubectl rollout history` shows a new revision around the start time |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-checkout-availability</code>) does. Open it only after you have looked.</summary>

A *least-privilege clean-up script* (the `iam-cleanup-script` Job) revoked the inventory service's privileges on `inventory.card_stock`. Every pod is healthy and `/healthz` is 200, but the inventory log says **permission denied for table card_stock**.

</details>

Put the grants back by re-running the idempotent bootstrap Job (it re-applies every schema grant)

```bash
kubectl -n banking delete job db-bootstrap
kubectl apply -f build/k8s/10-db-bootstrap-job.yaml
kubectl -n banking wait --for=condition=complete job/db-bootstrap --timeout=300s
```

Confirm the grant is there:

```bash
scripts/rds-sql.sh "SELECT grantee, privilege_type FROM information_schema.role_table_grants WHERE table_name = 'card_stock'"
```

## 4. Verify

Checkout returns `ISSUED`/`CONFIRMED` again, the next canary runs pass, and the alarm returns to OK after 2 good minutes. You get an OK email.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Grants live in code (`db_bootstrap.py`), not in someone's console session. Run privilege changes through the same pipeline, and alert on `permission denied` in service logs with a metric filter.

---
Practice: `scripts/chaos.sh break eks-checkout-availability` · All runbooks: [README](README.md)
