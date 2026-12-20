# RDS disk almost full

**Alarm:** `banking-obs-rds-storage`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `FreeStorageSpace` below 2 GiB in 3 of the last 5 minutes.  
**Impact:** At 0 the instance goes into `storage-full` and can't write. Storage autoscaling (enabled up to 50 GiB) may add space, but storage can never be shrunk again.

## 1. Confirm (first 2 minutes)

Free space and allocated size:

```bash
aws rds describe-db-instances --db-instance-identifier banking-obs-pg --query 'DBInstances[0].[AllocatedStorage,MaxAllocatedStorage]'
# Dashboard banking-obs-rds → Free storage
```

## 2. Find the cause

Biggest tables:

```bash
scripts/rds-sql.sh "SELECT schemaname || '.' || relname AS table_name, pg_size_pretty(pg_total_relation_size(relid)) AS size FROM pg_statio_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 5"
```

| Likely cause | How you recognise it |
|---|---|
| An unexpected big table | one table of many GiB |
| WAL or temp files | big `temp_bytes` in `pg_stat_database`, or replication slots holding WAL |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-storage</code>) does. Open it only after you have looked.</summary>

An `archive-import` Job loaded an unsized 2019 archive into `chaos.archive_2019`.

</details>

Drop the table (space is freed straight away)

```bash
scripts/rds-sql.sh "DROP TABLE chaos.archive_2019"
```

## 4. Verify

Free storage jumps back up; the alarm returns to OK within a few minutes. Check whether autoscaling changed `AllocatedStorage`; that is permanent.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Alert earlier (e.g. 20 % free), size imports, keep storage autoscaling on with a sensible maximum.

---
Practice: `scripts/chaos.sh break rds-storage` · All runbooks: [README](README.md)
