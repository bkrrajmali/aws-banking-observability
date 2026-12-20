# PostgreSQL connections nearly exhausted

**Alarm:** `banking-obs-ec2-pg-connections`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `ConnectionsUsedPct` (client connections ÷ `max_connections`) above 80 % in 3 of the last 5 minutes.  
**Impact:** When it reaches 100 %, every new connection gets `FATAL: sorry, too many clients already`, including the app and the health check.

## 1. Confirm (first 2 minutes)

Connections by application:

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT application_name, state, count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2 ORDER BY 3 DESC\""
```

## 2. Find the cause

Where do they come from?

```bash
scripts/ec2-shell.sh "systemctl list-units --type=service --state=running --no-pager | grep -v -e systemd -e getty"
```

| Likely cause | How you recognise it |
|---|---|
| A connection leak | one `application_name` with dozens of `idle` sessions |
| A traffic spike | many `branch-monolith` sessions |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-pg-connections</code>) does. Open it only after you have looked.</summary>

A `batch-sync` service opens a connection per batch and never closes them (about 88 % of `max_connections`, all `idle`).

</details>

Stop the leaking service (its connections close)

```bash
scripts/ec2-shell.sh "systemctl stop batch-sync"
```

If they don't close, terminate them:

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = 'batch-sync'\""
```

## 4. Verify

Connections drop back to a handful; the alarm returns to OK within about 5 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Use a pooler (PgBouncer), close connections in code, and cap each role: `ALTER ROLE batch CONNECTION LIMIT 10`.

---
Practice: `scripts/chaos.sh break ec2-pg-connections` · All runbooks: [README](README.md)
