# A query has been running for minutes

**Alarm:** `banking-obs-ec2-pg-long-query`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `LongestActiveQuerySeconds` above 30 s in 3 of the last 5 minutes.  
**Impact:** Long queries hold locks, burn CPU and I/O, and block vacuum. Other queries slow down or time out.

## 1. Confirm (first 2 minutes)

The longest-running queries:

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT pid, application_name, state, now() - query_start AS runtime, left(query, 60) AS query FROM pg_stat_activity WHERE backend_type = 'client backend' ORDER BY runtime DESC NULLS LAST\""
```

## 2. Find the cause

What started it?

```bash
scripts/ec2-shell.sh "systemctl status monthly-report --no-pager | head -8"
```

| Likely cause | How you recognise it |
|---|---|
| A bad query plan or missing join condition | huge row counts; `EXPLAIN` shows a nested loop over everything |
| Blocked by a lock | `wait_event_type = Lock` (see `pg_blocking_pids`) |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-pg-long-query</code>) does. Open it only after you have looked.</summary>

A `monthly-report` cross-joins `branch.transactions` with itself three times (about 15 billion rows): a report with a missing join condition.

</details>

Cancel the query:

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'monthly-report'\""
```

And stop whatever keeps starting it:

```bash
scripts/ec2-shell.sh "systemctl stop monthly-report"
```

## 4. Verify

The longest query is back to under a second; the alarm returns to OK within about 5 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Set `statement_timeout` for reporting roles (`ALTER ROLE ... SET statement_timeout = '5min'`), review report SQL with `EXPLAIN`, run reports on a replica.

---
Practice: `scripts/chaos.sh break ec2-pg-long-query` · All runbooks: [README](README.md)
