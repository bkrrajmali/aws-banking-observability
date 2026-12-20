# Server memory nearly full

**Alarm:** `banking-obs-ec2-memory-high`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** CloudWatch Agent `mem_used_percent` above 85 % in 3 of the last 5 minutes.  
**Impact:** Close to the kernel OOM killer: it may kill PostgreSQL or the app. Page cache shrinks, so disk reads rise.

## 1. Confirm (first 2 minutes)

Memory and the biggest processes:

```bash
scripts/ec2-shell.sh "free -m; ps -eo pid,rss,unit,cmd --sort=-rss | head -6"
```

## 2. Find the cause

Has the OOM killer acted already?

```bash
scripts/ec2-shell.sh "journalctl -k --since '-30 min' --no-pager | grep -i -m5 oom"
```

| Likely cause | How you recognise it |
|---|---|
| A leaking or oversized process | one process with a huge RSS |
| Too many PostgreSQL connections | many `postgres` processes → `ec2-pg-connections` |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-memory-high</code>) does. Open it only after you have looked.</summary>

A `cache-warmer` service loads data into RAM until about 93 % of memory is used.

</details>

Stop it:

```bash
scripts/ec2-shell.sh "systemctl stop cache-warmer; free -m"
```

If PostgreSQL or the app was OOM-killed, start them:

```bash
scripts/ec2-shell.sh "systemctl start postgresql branch-monolith"
```

## 4. Verify

`free -m` shows plenty available; the alarm returns to OK within about 5 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Cap batch services with `MemoryMax=`; protect PostgreSQL with `OOMScoreAdjust=-900`; size the instance for the database.

---
Practice: `scripts/chaos.sh break ec2-memory-high` · All runbooks: [README](README.md)
