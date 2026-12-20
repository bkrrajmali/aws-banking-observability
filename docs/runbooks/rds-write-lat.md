# RDS writes are slow

**Alarm:** `banking-obs-rds-write-lat`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `WriteLatency` above 20 ms in 3 of the last 5 minutes.  
**Impact:** Every commit waits longer: card issuance and payments slow down.

## 1. Confirm (first 2 minutes)

I/O graphs:

Dashboard banking-obs-rds → I/O latency, IOPS and disk queue depth; WriteThroughput near the gp3 limit (125 MiB/s)

## 2. Find the cause

Who is writing?

```bash
scripts/rds-sql.sh "SELECT application_name, state, count(*) FROM pg_stat_activity WHERE datname = 'bankdb' GROUP BY 1, 2 ORDER BY 3 DESC"
kubectl -n banking get jobs,pods
```

| Likely cause | How you recognise it |
|---|---|
| A bulk load | one application with many `INSERT` sessions |
| Checkpoints too frequent | RDS log: `checkpoints are occurring too frequently` |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-write-lat</code>) does. Open it only after you have looked.</summary>

A `bulk-import` Job writes incompressible rows from 12 sessions as fast as it can.

</details>

Stop the import, end its sessions and remove its data:

```bash
kubectl -n banking delete job bulk-import
scripts/rds-sql.sh "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'bulk-import'"
scripts/rds-sql.sh "DROP TABLE IF EXISTS chaos.bulk_import"
```

## 4. Verify

Write latency drops at once; the alarm returns to OK within a few minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Throttle and batch bulk loads, run them off-peak, use `COPY`.

---
Practice: `scripts/chaos.sh break rds-write-lat` · All runbooks: [README](README.md)
