# Local PostgreSQL is down

**Alarm:** `banking-obs-ec2-postgres-not-ready`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `pg_isready` (`Availability`, `Check=postgres-ready`) fails in 2 of the last 3 minutes.  
**Impact:** All branch data is unavailable (`/stock` 503); `ec2-stock-availability` fires too. The app process stays up (it uses `Wants=`, not `Requires=`).

## 1. Confirm (first 2 minutes)

Service state:

```bash
scripts/ec2-shell.sh "systemctl is-active postgresql; systemctl status postgresql --no-pager | tail -5"
```

## 2. Find the cause

Why won't it start? Read its own words.:

```bash
scripts/ec2-shell.sh "journalctl -u postgresql -n 25 --no-pager"
```

What changed in the config?

```bash
scripts/ec2-shell.sh "tail -n 5 /var/lib/pgsql/data/postgresql.conf; ls -l /var/lib/pgsql/data/postgresql.conf*"
```

| Likely cause | How you recognise it |
|---|---|
| Stopped by someone | `journalctl` shows a clean shutdown; `systemctl start` works |
| Bad configuration | `journalctl`: `invalid value for parameter ...` / `configuration file ... contains errors` |
| Disk full | `No space left on device` |
| Out of memory | `journalctl -k | grep -i oom` shows postgres killed |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-postgres-not-ready</code>) does. Open it only after you have looked.</summary>

A *perf-tuning script* appended `shared_buffers = 512XB` (not a valid unit) to `postgresql.conf` and restarted PostgreSQL. It refuses to start: **invalid value for parameter "shared_buffers"**. Just running `systemctl start` won't help.

</details>

Remove the bad line, then start PostgreSQL:

```bash
scripts/ec2-shell.sh "sed -i '/tuned by perf-script/d; /shared_buffers = 512XB/d' /var/lib/pgsql/data/postgresql.conf; systemctl start postgresql; systemctl is-active postgresql"
```

## 4. Verify

`pg_isready` says *accepting connections*; `/stock` returns 200; both EC2 availability alarms return to OK.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Validate config before restarting (`postgres -C shared_buffers -D <datadir>`), keep config in version control, and prefer `ALTER SYSTEM` + reload.

---
Practice: `scripts/chaos.sh break ec2-postgres-not-ready` · All runbooks: [README](README.md)
