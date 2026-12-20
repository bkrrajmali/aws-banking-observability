# RDS sessions piling up

**Alarm:** `banking-obs-rds-db-load`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `DBLoad` (average active sessions) above 2 (the instance's vCPUs) in 3 of the last 5 minutes.  
**Impact:** More work is waiting than the database can run: queries queue up and slow down.

## 1. Confirm (first 2 minutes)

What are they waiting for?

Database Insights → Database load, sliced by waits (look for Lock:relation)

```bash
scripts/rds-sql.sh "SELECT pid, application_name, state, wait_event_type, wait_event, now() - query_start AS runtime, left(query, 60) AS query FROM pg_stat_activity WHERE datname = 'bankdb' AND pid <> pg_backend_pid() ORDER BY runtime DESC NULLS LAST"
```

## 2. Find the cause

Who is blocking whom?

```bash
scripts/rds-sql.sh "SELECT pid, application_name, state, pg_blocking_pids(pid) AS blocked_by, left(query, 50) AS query FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0 OR pid IN (SELECT unnest(pg_blocking_pids(pid)) FROM pg_stat_activity)"
```

The RDS log says it too (log_lock_waits is on)

Logs Insights on /aws/rds/instance/banking-obs-pg/postgresql: filter @message like /still waiting for/

| Likely cause | How you recognise it |
|---|---|
| A lock held by an open transaction | waits on `Lock:relation`; the blocker is `idle in transaction` |
| CPU-bound queries | waits on CPU → see `rds-cpu` |
| I/O-bound queries | waits on `IO:*` → see the latency runbooks |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-db-load</code>) does. Open it only after you have looked.</summary>

A `schema-migration` took an `ACCESS EXCLUSIVE` lock on `orders.payments` and left its transaction open. Eight `statement-export` sessions queue behind it (and card issuance would too).

</details>

Terminate the blocker; the queue drains on its own:

```bash
scripts/rds-sql.sh "SELECT pid, pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'schema-migration'"
```

Remove the job so it doesn't come back:

```bash
kubectl -n banking delete job schema-migration
```

## 4. Verify

DBLoad falls below 1 within a minute; the alarm returns to OK within a few minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Run migrations with `SET lock_timeout = '5s'`, keep transactions short, set `idle_in_transaction_session_timeout`.

---
Practice: `scripts/chaos.sh break rds-db-load` · All runbooks: [README](README.md)
