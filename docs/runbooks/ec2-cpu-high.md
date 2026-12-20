# Server CPU is pinned

**Alarm:** `banking-obs-ec2-cpu-high`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `AWS/EC2 CPUUtilization` above 80 % for three 5-minute periods (about 15–20 minutes to fire).  
**Impact:** The branch app and PostgreSQL slow down; on a t3 instance sustained CPU also costs extra (unlimited credits).

## 1. Confirm (first 2 minutes)

Top processes:

```bash
scripts/ec2-shell.sh "uptime; top -b -n1 -o %CPU | head -15"
```

## 2. Find the cause

Which service started those processes?

```bash
scripts/ec2-shell.sh "ps -eo pid,pcpu,unit,cmd --sort=-pcpu | head -6; systemctl list-units --type=service --state=running --no-pager | grep -v -e systemd -e getty"
```

| Likely cause | How you recognise it |
|---|---|
| A batch job at the wrong time | a non-app service near the top of `top` |
| A slow query burning CPU | `postgres` processes on top → check `ec2-pg-long-query` |
| Real load | the branch-monolith process on top |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-cpu-high</code>) does. Open it only after you have looked.</summary>

A `report-builder` service (Python, one process per core) was started at lunchtime.

</details>

Stop it:

```bash
scripts/ec2-shell.sh "systemctl stop report-builder; systemctl status report-builder --no-pager | head -3"
```

## 4. Verify

`top` is quiet straight away; OK arrives after three good 5-minute periods.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Schedule batch work off-peak with `nice`/CPU quotas (`CPUQuota=` in systemd), or move it off the app server.

---
Practice: `scripts/chaos.sh break ec2-cpu-high` · All runbooks: [README](README.md)
