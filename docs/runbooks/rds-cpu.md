# RDS CPU saturated

**Alarm:** `banking-obs-rds-cpu`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `AWS/RDS CPUUtilization` above 80 % in 3 of the last 5 minutes.  
**Impact:** Every query on the instance slows down; checkout latency rises; `rds-db-load` usually fires too.

## 1. Confirm (first 2 minutes)

Database Insights:

RDS console → banking-obs-pg → Monitoring → Database Insights → Top SQL (sort by load)

Or from SQL:

```bash
scripts/rds-sql.sh "SELECT pid, application_name, state, wait_event_type, wait_event, now() - query_start AS runtime, left(query, 60) AS query FROM pg_stat_activity WHERE datname = 'bankdb' AND pid <> pg_backend_pid() ORDER BY runtime DESC NULLS LAST"
```

## 2. Find the cause

Where do those sessions come from?

```bash
kubectl -n banking get jobs,pods
```

| Likely cause | How you recognise it |
|---|---|
| An expensive query | one statement dominates Top SQL with CPU wait |
| Too much traffic | many app queries; requests up in Application Signals |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-cpu</code>) does. Open it only after you have looked.</summary>

A `month-end-report` Job runs three CPU-heavy aggregate queries.

</details>

Stop the source first (no new queries)

```bash
kubectl -n banking delete job month-end-report
```

Then end the queries: they keep running on the server after the client is gone:

```bash
scripts/rds-sql.sh "SELECT pid, pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'month-end-report'"
```

## 4. Verify

CPU drops within a minute; the alarm returns to OK after a few good minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Run reports on a read replica; set `statement_timeout` for reporting roles; review Top SQL weekly.

---
Practice: `scripts/chaos.sh break rds-cpu` · All runbooks: [README](README.md)
