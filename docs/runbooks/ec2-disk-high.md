# Root disk filling up

**Alarm:** `banking-obs-ec2-disk-high`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** CloudWatch Agent `disk_used_percent` on `/` above 80 % (5-minute maximum).  
**Impact:** At 100 % PostgreSQL stops writing (`No space left on device`) and the app fails. Act before it gets there.

## 1. Confirm (first 2 minutes)

Disk usage:

```bash
scripts/ec2-shell.sh "df -h /"
```

## 2. Find the cause

Biggest directories and files:

```bash
scripts/ec2-shell.sh "du -xh /var /opt /home /tmp 2>/dev/null | sort -h | tail -8; find / -xdev -size +500M -exec ls -lh {} + 2>/dev/null"
```

| Likely cause | How you recognise it |
|---|---|
| Forgotten backups or dumps | large `.dump`/`.sql` files |
| Logs growing | `/var/log` or the PostgreSQL `log/` directory is large |
| Database growth | `/var/lib/pgsql/data/base` is large |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-disk-high</code>) does. Open it only after you have looked.</summary>

A full database backup `branchbank_full_<date>.dump` was left in `/var/lib/pgsql/backups/`.

</details>

Delete it (or move it off the box first if you need it)

```bash
scripts/ec2-shell.sh "ls -lh /var/lib/pgsql/backups/; rm -f /var/lib/pgsql/backups/branchbank_full_*.dump; df -h /"
```

## 4. Verify

`df -h /` is back to normal; the alarm returns to OK within about 5 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Send backups straight to S3; rotate logs (`logrotate`); alarm at 80 % *and* page at 90 %; grow the volume with `aws ec2 modify-volume` if the data really grew.

---
Practice: `scripts/chaos.sh break ec2-disk-high` · All runbooks: [README](README.md)
