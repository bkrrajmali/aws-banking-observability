# PostgreSQL reading from disk instead of memory

**Alarm:** `banking-obs-ec2-pg-cache-hit`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** Buffer cache hit ratio **over the last minute** below 90 % in 3 of the last 5 minutes.  
**Impact:** Queries go to disk instead of RAM: everything gets slower and disk I/O rises.

## 1. Confirm (first 2 minutes)

Which tables are being read from disk?

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT relname, heap_blks_read, heap_blks_hit, pg_size_pretty(pg_total_relation_size(relid)) AS size FROM pg_statio_user_tables ORDER BY heap_blks_read DESC LIMIT 5\""
```

## 2. Find the cause

Who is scanning?

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT pid, application_name, state, now() - query_start AS runtime, left(query, 60) AS query FROM pg_stat_activity WHERE backend_type = 'client backend' ORDER BY runtime DESC NULLS LAST\""
```

And the service behind it:

```bash
scripts/ec2-shell.sh "systemctl status analytics-export --no-pager | head -5"
```

| Likely cause | How you recognise it |
|---|---|
| Full scans of a table bigger than `shared_buffers` | one big table with huge `heap_blks_read` |
| Memory pressure | `ec2-memory-high` firing; the OS cache is squeezed |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-pg-cache-hit</code>) does. Open it only after you have looked.</summary>

An `analytics-export` service built an ~800 MB table (`branch.analytics_events`, bigger than `shared_buffers`) and scans it over and over.

</details>

Stop the export and remove its table:

```bash
scripts/ec2-shell.sh "systemctl stop analytics-export"
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"DROP TABLE IF EXISTS branch.analytics_events\""
```

## 4. Verify

The per-minute ratio is back near 100 %; the alarm returns to OK within about 5 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Index the queries that scan; run analytics on a replica or a warehouse; size `shared_buffers` (about 25 % of RAM).

---
Practice: `scripts/chaos.sh break ec2-pg-cache-hit` · All runbooks: [README](README.md)
