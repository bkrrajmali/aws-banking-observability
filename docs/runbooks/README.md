# Runbooks

One runbook per alarm. Every alarm email links straight to its runbook (the alarm description ends with `Runbook: …/docs/runbooks/<alarm>.md`).

## When an alert arrives

1. **Acknowledge.** Note the time and the alarm name from the email subject.
2. **Open the runbook** linked at the end of the email.
3. **Confirm** it is real (section 1), then **find the cause** (section 2). Write down what you see.
4. **Fix** (section 3), then **verify** (section 4): wait for the OK email.
5. **Write it up:** what broke, how you found it, how long it took, and what would prevent it (section 5).

Tools the runbooks use: `kubectl`, `scripts/rds-sql.sh "<SQL>"` (SQL on the private RDS instance), `scripts/ec2-shell.sh "<cmd>"` (shell on the branch server via Session Manager; `--node` for an EKS node), the CloudWatch dashboards and Logs Insights saved queries.

## Practise

```bash
scripts/chaos.sh list                 # every alarm and how long it takes to fire
scripts/chaos.sh break ec2-pg-deadlocks   # break one thing on purpose
scripts/chaos.sh random               # game day: something breaks, you're not told what
scripts/chaos.sh check                # after your fix: time to detect and time to resolve
scripts/chaos.sh undo                 # emergency auto-fix if you get stuck
```

## EKS: card checkout

| Alarm | What it means |
|---|---|
| [eks-checkout-availability](eks-checkout-availability.md) | Checkout is failing |
| [eks-checkout-latency](eks-checkout-latency.md) | Checkout is slow |
| [eks-gateway-no-running-pods](eks-gateway-no-running-pods.md) | gateway has no running pods |
| [eks-orders-no-running-pods](eks-orders-no-running-pods.md) | orders has no running pods |
| [eks-customers-no-running-pods](eks-customers-no-running-pods.md) | customers has no running pods |
| [eks-catalog-no-running-pods](eks-catalog-no-running-pods.md) | catalog has no running pods |
| [eks-inventory-no-running-pods](eks-inventory-no-running-pods.md) | inventory has no running pods |
| [eks-failed-nodes](eks-failed-nodes.md) | A worker node has failed |
| [eks-node-cpu-high](eks-node-cpu-high.md) | Cluster CPU is saturated |
| [eks-checkout-impact](eks-checkout-impact.md) | Composite: checkout is down AND a service has no pods |

## EC2: branch server and its PostgreSQL

| Alarm | What it means |
|---|---|
| [ec2-stock-availability](ec2-stock-availability.md) | Branch app can't serve data |
| [ec2-postgres-not-ready](ec2-postgres-not-ready.md) | Local PostgreSQL is down |
| [ec2-status-check-failed](ec2-status-check-failed.md) | The server failed its status check |
| [ec2-cpu-high](ec2-cpu-high.md) | Server CPU is pinned |
| [ec2-memory-high](ec2-memory-high.md) | Server memory nearly full |
| [ec2-disk-high](ec2-disk-high.md) | Root disk filling up |
| [ec2-pg-connections](ec2-pg-connections.md) | PostgreSQL connections nearly exhausted |
| [ec2-pg-long-query](ec2-pg-long-query.md) | A query has been running for minutes |
| [ec2-pg-cache-hit](ec2-pg-cache-hit.md) | PostgreSQL reading from disk instead of memory |
| [ec2-pg-deadlocks](ec2-pg-deadlocks.md) | Transactions deadlocking |
| [ec2-atm-cash-low](ec2-atm-cash-low.md) | An ATM is running low on cash |
| [ec2-atm-out-of-cash](ec2-atm-out-of-cash.md) | An ATM is out of cash |
| [ec2-atm-declines-high](ec2-atm-declines-high.md) | ATMs are turning customers away |

## RDS: database for EKS

| Alarm | What it means |
|---|---|
| [rds-cpu](rds-cpu.md) | RDS CPU saturated |
| [rds-connections](rds-connections.md) | Too many connections to RDS |
| [rds-storage](rds-storage.md) | RDS disk almost full |
| [rds-read-lat](rds-read-lat.md) | RDS reads are slow |
| [rds-write-lat](rds-write-lat.md) | RDS writes are slow |
| [rds-memory](rds-memory.md) | RDS running out of memory |
| [rds-queue-depth](rds-queue-depth.md) | RDS I/O queue piling up |
| [rds-db-load](rds-db-load.md) | RDS sessions piling up |
| [rds-impacting-eks-checkout](rds-impacting-eks-checkout.md) | Composite: an RDS problem is hurting checkout |
