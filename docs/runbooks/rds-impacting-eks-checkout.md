# Composite: an RDS problem is hurting checkout

**Alarm:** `banking-obs-rds-impacting-eks-checkout` (composite)  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `(ALARM(eks-checkout-availability) OR ALARM(eks-checkout-latency)) AND (ALARM(any rds-* alarm))`.  
**Impact:** **Customers are affected, and the database is the likely cause.** Start with the database, not the services.

## 1. Confirm (first 2 minutes)

Which RDS alarm is in it?

```bash
scripts/chaos.sh status
```

## 2. Find the cause

Follow that RDS alarm's runbook; for a lock problem:

```bash
scripts/rds-sql.sh "SELECT pid, application_name, state, pg_blocking_pids(pid) AS blocked_by, left(query, 50) AS query FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0 OR pid IN (SELECT unnest(pg_blocking_pids(pid)) FROM pg_stat_activity)"
```

| Likely cause | How you recognise it |
|---|---|
| Any RDS cause that reaches the checkout path | see the RDS alarm that fired |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-impacting-eks-checkout</code>) does. Open it only after you have looked.</summary>

A `schema-migration` locked `inventory.card_stock`, which every checkout reads. Checkouts hang and time out (availability ALARM), and blocked sessions pile up (DB load ALARM).

</details>

Terminate the blocker:

```bash
scripts/rds-sql.sh "SELECT pid, pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'schema-migration'"
```

Remove the job:

```bash
kubectl -n banking delete job schema-migration
```

## 4. Verify

Checkout works again straight away; the child alarms and then the composite return to OK.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Run migrations with `lock_timeout`, and outside peak hours.

---
Practice: `scripts/chaos.sh break rds-impacting-eks-checkout` · All runbooks: [README](README.md)
