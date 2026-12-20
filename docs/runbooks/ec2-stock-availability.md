# Branch app can't serve data

**Alarm:** `banking-obs-ec2-stock-availability`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** The `branch-healthcheck` timer's `/stock` check (`Availability`, `Check=stock`) is 0 in 2 of the last 3 minutes, or the timer stopped reporting.  
**Impact:** The branch app shows errors: no ATM, card-stock or account data. `/healthz` may still be 200, because the process is alive.

## 1. Confirm (first 2 minutes)

Ask the app directly:

```bash
scripts/ec2-shell.sh "curl -s -w '\nHTTP %{http_code}\n' localhost:8080/stock | tail -c 300; curl -s -o /dev/null -w 'healthz %{http_code}\n' localhost:8080/healthz"
```

## 2. Find the cause

What does the app log say?

```bash
scripts/ec2-shell.sh "tail -n 5 /var/log/branch-monolith/app.log"
# or Logs Insights → banking-obs/ec2/monolith-errors
```

Is PostgreSQL up?

```bash
scripts/ec2-shell.sh "systemctl is-active postgresql; pg_isready -h /run/postgresql"
```

Can the app's database user read its tables?

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT table_name, privilege_type FROM information_schema.role_table_grants WHERE grantee = 'branchapp' LIMIT 5\""
```

| Likely cause | How you recognise it |
|---|---|
| PostgreSQL is down | `ec2-postgres-not-ready` is also firing → use that runbook |
| Missing privileges | app log: `permission denied for table ...` |
| Queries time out | app log: `canceling statement due to statement timeout` (locks or a slow query) |
| Disk full | `ec2-disk-high` firing; PostgreSQL log: `No space left on device` |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-stock-availability</code>) does. Open it only after you have looked.</summary>

A *permissions-hardening script* ran `REVOKE ALL ON ALL TABLES IN SCHEMA branch FROM branchapp`. PostgreSQL is up, the process is up, but every query fails with **permission denied**.

</details>

Give the app user its privileges back:

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"GRANT ALL ON ALL TABLES IN SCHEMA branch TO branchapp\""
```

## 4. Verify

`/stock` returns 200, the branch page loads, and the alarm returns to OK after 2 good minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Keep grants in the seed/migration code; review hardening scripts against the app's needs in a test environment first.

---
Practice: `scripts/chaos.sh break ec2-stock-availability` · All runbooks: [README](README.md)
