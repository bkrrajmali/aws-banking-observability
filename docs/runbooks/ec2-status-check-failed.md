# The server failed its status check

**Alarm:** `banking-obs-ec2-status-check-failed`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `AWS/EC2 StatusCheckFailed` is 1 for 2 minutes.  
**Impact:** The instance doesn't answer the network: the branch app is unreachable, Session Manager can't connect, and the timer's metrics stop (the EC2 availability alarms fire as *missing data*).

## 1. Confirm (first 2 minutes)

Which check failed? (instance = your OS; system = AWS hardware)

```bash
aws ec2 describe-instance-status --include-all-instances --instance-ids $(terraform -chdir=terraform output -raw monolith_instance_id) --query 'InstanceStatuses[0].[InstanceStatus.Details,SystemStatus.Details]'
```

## 2. Find the cause

Look at the console output (no network needed)

```bash
aws ec2 get-console-output --latest --instance-id $(terraform -chdir=terraform output -raw monolith_instance_id) --output text | tail -20
# or EC2 console → instance → Actions → Monitor and troubleshoot → Get instance screenshot
```

| Likely cause | How you recognise it |
|---|---|
| Instance check: OS problem | network misconfigured, kernel panic, out of memory, full root disk |
| System check: AWS host problem | only the system check fails → stop/start moves the instance to new hardware |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-status-check-failed</code>) does. Open it only after you have looked.</summary>

A *network maintenance* script took the primary network interface down. The OS is running, but nothing can reach it, so the reachability check fails.

</details>

Reboot (the interface comes back up; the apps and PostgreSQL start automatically)

```bash
aws ec2 reboot-instances --instance-ids $(terraform -chdir=terraform output -raw monolith_instance_id)
```

If a reboot doesn't help (system check): stop and start:

```bash
aws ec2 stop-instances --instance-ids <id>; aws ec2 wait instance-stopped --instance-ids <id>; aws ec2 start-instances --instance-ids <id>
```

After it is back: find what did it:

```bash
scripts/ec2-shell.sh "journalctl -b -1 -u nic-maintenance --no-pager | tail"
```

## 4. Verify

Status checks show 2/2; `scripts/ec2-shell.sh uptime` works; `/healthz` and `/stock` are 200; the alarms return to OK.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Add an EC2 auto-recovery alarm action for system-check failures, and run network changes with a scheduled automatic rollback.

---
Practice: `scripts/chaos.sh break ec2-status-check-failed` · All runbooks: [README](README.md)
