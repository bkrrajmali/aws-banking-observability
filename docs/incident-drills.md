# Incident drills

Each drill has a script with `start | verify | recover` steps. The script prints evidence, waits for alarm transitions, and reports PASS/FAIL. The manual commands are shown too, so you can practise without the script.

Before each drill, check you are in steady state:
```bash
scripts/04-validate.sh                              # all PASS, no alarms in ALARM
source scripts/lib.sh && load_env && kube_ctx       # loads helpers for the manual commands below
```
Keep the dashboard and both apps (`scripts/05-open-apps.sh`) open while you run the drills.

---

## Drill 1 — Inventory scaled to zero {#drill-1}

**Hypothesis:** losing one microservice breaks the customer journey (checkout), yet no pod is "unhealthy", and the EC2 branch app is not affected.

### Steps
```bash
scripts/drills/drill-1-inventory-down.sh start      # kubectl -n banking scale deploy/inventory --replicas=0
scripts/drills/drill-1-inventory-down.sh verify
```

### Expected signals
| Signal | Expected | When |
|---|---|---|
| `GET /checkout` | **HTTP 503** `{"error":"upstream_unavailable","dependency":"inventory","via":"orders"}` | immediately |
| Canary job | `"result":"FAIL"`, `reason: "HTTP 503; dependency=inventory"`, job status Failed | next minute |
| `Availability` (eks) | 0; no `Latency` datapoint | next minute |
| `banking-obs-eks-checkout-availability` | **ALARM** → SNS email | ~2–3 min |
| `banking-obs-eks-inventory-no-running-pods` | **ALARM** | ~2–3 min |
| `banking-obs-eks-checkout-impact` (composite) | **ALARM** (symptom + likely cause together) | ~3 min |
| Application Signals | `Fault` rises on gateway and orders; the orders → inventory edge shows errors | 1–3 min |
| Pods | gateway, orders, customers and catalog all **Running/Ready** (healthz still OK) | — |
| EC2 monolith | `/healthz` 200, `/stock` 200, `ec2-stock-availability` **OK** | — |
| Web app | Red banner: "Checkout unavailable — inventory is not responding" | immediately |

### Troubleshooting commands (how an on-call engineer gets from symptom to cause)
```bash
kubectl -n banking get deploy                                   # inventory 0/0
kubectl -n banking get endpoints inventory                      # <none>  ← the real cause
kubectl -n banking logs deploy/orders --since=5m | grep '"dependency": "inventory"' | tail -3   # ConnectionError
kubectl -n banking logs -l app=checkout-canary --tail=1
kubectl -n banking get events --sort-by=.lastTimestamp | grep -i inventory | tail
```
Logs Insights: run `banking-obs/eks/checkout-errors-by-service`. It shows errors on gateway and orders with `dependency = inventory`.

### Recovery
```bash
scripts/drills/drill-1-inventory-down.sh recover    # scale to 2, rollout status, checkout 200, wait for OK
```
**Recovery checks:** checkout returns 200 with `in_stock: true`. The availability alarm, the inventory pods alarm and the composite alarm all return to **OK**, and SNS sends OK notifications. The canary job shows Complete.

**Lesson:** the readiness probe did its job (no traffic to missing pods), but only the end-to-end check turned "zero pods" into "customers can't get cards". The composite alarm puts the symptom and the cause in one page.

---

## Drill 2 — 2.5 s delay in the Inventory SQL query {#drill-2}

**Hypothesis:** a slow dependency degrades the experience without failing it. Availability stays green, the latency SLI catches it, and the database tools explain it.

The inventory query is:
```sql
SELECT … FROM inventory.card_stock s CROSS JOIN pg_sleep(%s) WHERE s.sku = %s
```
`%s` comes from `INVENTORY_SQL_DELAY_SECONDS` (default `0`, from the ConfigMap). The delay runs **inside PostgreSQL**, so it appears as database time, not application time. All timeouts are set above the delay: role `statement_timeout` 5 s, orders → inventory 5 s, gateway → orders 8 s, canary 10 s. That way the request succeeds, slowly.

### Steps
```bash
scripts/drills/drill-2-inventory-latency.sh start   # kubectl -n banking set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS=2.5
scripts/drills/drill-2-inventory-latency.sh verify
```

### Expected signals
| Signal | Expected | When |
|---|---|---|
| `GET /checkout` | **HTTP 200**, `checkout_status: CONFIRMED`, ~2.5–2.6 s; `timings_ms.inventory` ≈ 2510 | immediately |
| Canary | `"result":"PASS"`, `latency_ms` ≈ 2550 | next minute |
| `Latency` (eks) | ≈ 2550 ms (threshold 2000) | next minute |
| `banking-obs-eks-checkout-latency` | **ALARM** → SNS | ~2–3 min |
| `banking-obs-eks-checkout-availability` | stays **OK** | — |
| Application Signals | p99 latency rises on inventory, orders and gateway; inventory's PostgreSQL dependency shows ~2.5 s | 1–3 min |
| X-Ray | trace waterfall with a ~2.5 s SQL span under inventory | sampled |
| Database Insights | DB load from user `svc_inventory`, wait event **`Timeout:PgSleep`**, top SQL = the `pg_sleep` query | 1–5 min |
| RDS postgresql log | `duration: 25xx ms statement: SELECT … pg_sleep` (`log_min_duration_statement=1000`) | 1–2 min |
| Web app | "Degraded · slow" status, orange inventory bar in the waterfall | immediately |

### Troubleshooting commands
```bash
kubectl -n banking exec deploy/gateway -- python -c "import urllib.request,json;print(json.load(urllib.request.urlopen('http://localhost:8080/checkout'))['timings_ms'])"
kubectl -n banking logs deploy/inventory --since=5m | grep 'fault injection' | tail -2
kubectl -n banking get deploy inventory -o jsonpath='{.spec.template.spec.containers[0].env}'   # the injected env var
aws logs tail /aws/rds/instance/$RDS_ID/postgresql --since 10m --filter-pattern '"duration"'
```
Logs Insights: `banking-obs/eks/latency-percentiles-by-service` puts inventory at the top, and `banking-obs/rds/slow-statements` shows `svc_inventory` with ~2500 ms.

### Recovery
```bash
scripts/drills/drill-2-inventory-latency.sh recover # set env INVENTORY_SQL_DELAY_SECONDS- (falls back to ConfigMap 0)
```
**Recovery checks:** checkout returns in under 1 s, the latency alarm returns to **OK** (SNS recovery), and DB load returns to near zero.

**Lesson:** availability SLIs alone would have missed this incident. Latency must be measured on **successful** requests, and database-side tooling (waits, top SQL, slow log) separates "slow query" from "slow app".

---

## Drill 3 — Stop local PostgreSQL on the EC2 monolith {#drill-3}

**Hypothesis:** process health and service health diverge. The app stays up, but data-backed pages fail. The EKS application is fully isolated from this.

### Steps
```bash
scripts/drills/drill-3-ec2-postgres-stop.sh start   # via SSM: systemctl stop postgresql
scripts/drills/drill-3-ec2-postgres-stop.sh verify
```
Manual alternative: `aws ssm start-session --target "$INSTANCE_ID"`, then `sudo systemctl stop postgresql`.

### Expected signals
| Signal | Expected | When |
|---|---|---|
| `/healthz` | **HTTP 200** (process alive; `branch-monolith.service` stays active because it uses `Wants=`, not `Requires=`) | immediately |
| `/stock` | **HTTP 503** `{"status":"unavailable","error":"database_unreachable",…}` | immediately |
| Timer log | `"stock_ok":0,"pg_ready":0,"stock_http":503` | next minute |
| `Availability` stock / postgres-ready | 0 / 0 | next minute |
| `banking-obs-ec2-stock-availability` | **ALARM** → SNS | ~2–3 min |
| `banking-obs-ec2-postgres-not-ready` | **ALARM** → SNS | ~2–3 min |
| `CWAgent procstat_lookup_pid_count` (postgres) | 0 | next minute |
| Self-managed PostgreSQL internals (`Component=postgresql`) | Stop arriving (missing data); those alarms stay OK because `pg_isready` is the signal for "down" | next minute |
| RDS + EKS dashboards | Unchanged: a different scope | — |
| PostgreSQL log group | `received fast shutdown request` … `database system is shut down` | ~1 min |
| App log group | `"status": 503` lines with `"error": "OperationalError"` | immediately |
| EKS checkout | **HTTP 200**, `eks-checkout-availability` **OK** | — |
| Branch web app | "Degraded · database down" banner, data panels dimmed, health tiles split (green process, red DB) | immediately |

### Troubleshooting commands (through SSM)
```bash
ssm_run 'systemctl status postgresql --no-pager | head -5; systemctl is-active branch-monolith'
ssm_run 'pg_isready -h /run/postgresql; journalctl -u postgresql -n 10 --no-pager'
ssm_run 'tail -n 3 /var/log/branch-healthcheck/healthcheck.log; tail -n 3 /var/log/branch-monolith/app.log'
ssm_run 'ls -la /var/lib/pgsql/data/log/ && tail -n 5 /var/lib/pgsql/data/log/postgresql-*.log'
```
Logs Insights: `banking-obs/ec2/monolith-errors` and `banking-obs/ec2/postgres-log`.

### Recovery
```bash
scripts/drills/drill-3-ec2-postgres-stop.sh recover # systemctl start postgresql
```
**Recovery checks:** `pg_isready` reports "accepting connections", `/stock` returns 200, both EC2 alarms return to **OK** (SNS recovery), the procstat postgres pid_count is above 0, and the branch UI turns green again.

**Lesson:** `/healthz` should stay cheap and dependency-free so systemd and load balancers don't kill a healthy process. The business check (`/stock` + `pg_isready`) is what pages you. Separate metric dimensions mean an EC2 incident never moves the EKS SLI, and the reverse is also true.

---

## Drill 4: ATMs run out of cash on the EC2 monolith {#drill-4}

**Story:** Friday evening rush hour. Customers drain the railway and metro ATMs and the bank must refill them before customers are turned away.

| Step | Command | What to watch |
|---|---|---|
| Inject | `make drill4 STEP=start` | rush hour (480/min), cash van off, ATM-AW-12 emptied, ATM-AW-10 at 5% |
| Observe | http://localhost:8081 | the amber **Low** then red **Out of cash** banner, declines in the activity feed |
| Verify | `make drill4 STEP=verify` | `ec2-atm-cash-low` and `ec2-atm-out-of-cash` go to ALARM and email you; `ec2-stock-availability` stays OK |
| Recover | **Refill all low ATMs** or `make drill4 STEP=recover` | `REFILL` events, alarms back to OK, OK email |

**Signals:**
- Dashboard `banking-obs-ec2`, row *ATMs*: the lowest-cassette line drops under the 20% annotation; out-of-cash steps to 1; declines rise; refills spike when you act.
- Logs Insights `banking-obs/ec2/atm-declines-by-atm` shows which ATMs turn customers away, and why.

**Lesson:** this is a *business* alarm, not an infrastructure one. CPU, memory, `/healthz` and `/stock` are all green while customers are turned away. Alarm on the business resource, here cash in the cassettes, and alert on **low** before **empty** so there is time to act. Leave the cash van on Manual during the drill, or it hides the problem; in real life that is the trade-off between automation and visibility.

---

## Drill scorecard (fill in during training)

| Drill | Time to first signal | Time to alarm | Root cause found via | Recovery verified |
|---|---|---|---|---|
| 1 Inventory → 0 | | | | ☐ |
| 2 SQL +2.5 s | | | | ☐ |
| 3 EC2 PostgreSQL stopped | | | | ☐ |
| 4 ATMs out of cash | | | | ☐ |
