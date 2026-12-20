# RDS reads are slow

**Alarm:** `banking-obs-rds-read-lat`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `ReadLatency` above 20 ms in 3 of the last 5 minutes.  
**Impact:** Queries that miss the cache wait on disk; checkout latency rises.

## 1. Confirm (first 2 minutes)

I/O graphs:

Dashboard banking-obs-rds → I/O latency, IOPS and disk queue depth

Database Insights → waits: IO:DataFileRead

## 2. Find the cause

Who is reading?

```bash
scripts/rds-sql.sh "SELECT pid, application_name, state, wait_event_type, wait_event, now() - query_start AS runtime, left(query, 60) AS query FROM pg_stat_activity WHERE datname = 'bankdb' AND pid <> pg_backend_pid() ORDER BY runtime DESC NULLS LAST"
kubectl -n banking get jobs,pods
```

| Likely cause | How you recognise it |
|---|---|
| Random reads over a table larger than RAM | `IO:DataFileRead` dominates the waits |
| Storage limit reached | ReadIOPS flat at the gp3 baseline (3,000) |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-read-lat</code>) does. Open it only after you have looked.</summary>

A `fraud-scoring` Job built an 8 GiB table (`chaos.customer_events`, bigger than the instance's memory) and does random lookups on it from 24 sessions.

</details>

Stop it, end its sessions and drop its table:

```bash
kubectl -n banking delete job fraud-scoring
scripts/rds-sql.sh "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'fraud-scoring'"
scripts/rds-sql.sh "DROP TABLE IF EXISTS chaos.customer_events"
```

## 4. Verify

Read latency is back to single-digit ms; the alarm returns to OK within a few minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Run analytics on a replica; add indexes; provision more IOPS (gp3) if real traffic needs it.

---
Practice: `scripts/chaos.sh break rds-read-lat` · All runbooks: [README](README.md)
