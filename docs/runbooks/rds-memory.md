# RDS running out of memory

**Alarm:** `banking-obs-rds-memory`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `FreeableMemory` below 256 MiB in 3 of the last 5 minutes.  
**Impact:** The instance may swap or the OOM killer may kill a backend, which makes PostgreSQL restart: a short outage for every service.

## 1. Confirm (first 2 minutes)

Memory graphs:

Dashboard banking-obs-rds → Free storage and freeable memory; Enhanced Monitoring → memory and swap

## 2. Find the cause

Who is using it?

```bash
scripts/rds-sql.sh "SELECT pid, application_name, state, wait_event_type, wait_event, now() - query_start AS runtime, left(query, 60) AS query FROM pg_stat_activity WHERE datname = 'bankdb' AND pid <> pg_backend_pid() ORDER BY runtime DESC NULLS LAST"
```

| Likely cause | How you recognise it |
|---|---|
| Big sorts or hashes with a large `work_mem` | many sessions running `ORDER BY`/hash joins at the same time |
| Too many connections | `rds-connections` firing too |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-memory</code>) does. Open it only after you have looked.</summary>

A `risk-model` Job raised `work_mem` to 256 MB and runs big sorts from 10 sessions at once.

</details>

Stop it and end its sessions:

```bash
kubectl -n banking delete job risk-model
scripts/rds-sql.sh "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'risk-model'"
```

## 4. Verify

FreeableMemory recovers within a minute; the alarm returns to OK within a few minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Never raise `work_mem` per session without doing the maths (sessions × work_mem × sort nodes); use a bigger instance class for heavy analytics.

---
Practice: `scripts/chaos.sh break rds-memory` · All runbooks: [README](README.md)
