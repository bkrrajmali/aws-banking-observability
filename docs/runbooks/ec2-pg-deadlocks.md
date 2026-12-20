# Transactions deadlocking

**Alarm:** `banking-obs-ec2-pg-deadlocks`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `DeadlocksPerMinute` above 0 in 3 of the last 5 minutes.  
**Impact:** PostgreSQL aborts one transaction in each deadlock: postings fail and must be retried.

## 1. Confirm (first 2 minutes)

PostgreSQL's own explanation:

Logs Insights → banking-obs/ec2/postgres-log   (look for `deadlock detected` and the two processes)

```bash
scripts/ec2-shell.sh "grep -h -A3 'deadlock detected' /var/lib/pgsql/data/log/postgresql-*.log | tail -12"
```

## 2. Find the cause

Which job runs those updates?

```bash
scripts/ec2-shell.sh "runuser -u postgres -- psql -d branchbank -c \"SELECT application_name, state, count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2 ORDER BY 3 DESC\""
scripts/ec2-shell.sh "journalctl -u interest-posting -n 5 --no-pager"
```

| Likely cause | How you recognise it |
|---|---|
| Two code paths locking rows in opposite order | the log shows process A waiting for B and B waiting for A on `branch.accounts` |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-pg-deadlocks</code>) does. Open it only after you have looked.</summary>

An `interest-posting` service runs two workers that update the same two accounts in opposite order.

</details>

Stop the job:

```bash
scripts/ec2-shell.sh "systemctl stop interest-posting"
```

The real fix (code)

```bash
lock rows in one consistent order, e.g. SELECT ... FROM branch.accounts WHERE account_no IN (...) ORDER BY account_no FOR UPDATE
```

## 4. Verify

No new `deadlock detected` lines; the alarm returns to OK within about 5 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Always lock in a consistent order, keep transactions short, retry on `40P01` (deadlock_detected).

---
Practice: `scripts/chaos.sh break ec2-pg-deadlocks` · All runbooks: [README](README.md)
