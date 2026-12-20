# RDS I/O queue piling up

**Alarm:** `banking-obs-rds-queue-depth`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `DiskQueueDepth` above 10 in 3 of the last 5 minutes.  
**Impact:** I/O requests wait in line: read and write latency rise for everyone.

## 1. Confirm (first 2 minutes)

I/O graphs:

Dashboard banking-obs-rds → IOPS and disk queue depth

## 2. Find the cause

Who is doing the I/O?

```bash
scripts/rds-sql.sh "SELECT application_name, state, count(*) FROM pg_stat_activity WHERE datname = 'bankdb' GROUP BY 1, 2 ORDER BY 3 DESC"
kubectl -n banking get jobs,pods
```

| Likely cause | How you recognise it |
|---|---|
| Bulk writes or big scans | one application dominates; IOPS or throughput flat at the gp3 limit |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-queue-depth</code>) does. Open it only after you have looked.</summary>

A `bulk-import` Job writes from 24 sessions at once.

</details>

Stop it, end its sessions and remove its data:

```bash
kubectl -n banking delete job bulk-import
scripts/rds-sql.sh "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'bulk-import'"
scripts/rds-sql.sh "DROP TABLE IF EXISTS chaos.bulk_import"
```

## 4. Verify

Queue depth falls to about 0; the alarm returns to OK within a few minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Throttle batch I/O; provision IOPS/throughput for real needs.

---
Practice: `scripts/chaos.sh break rds-queue-depth` · All runbooks: [README](README.md)
