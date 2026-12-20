# Too many connections to RDS

**Alarm:** `banking-obs-rds-connections`  
**Emails from:** SNS topic `banking-obs-rds-alarms`  
**Fires when:** `DatabaseConnections` above 100 in 3 of the last 5 minutes.  
**Impact:** Each connection uses memory; at `max_connections` new connections fail, including the services' IAM-auth connections.

## 1. Confirm (first 2 minutes)

Connections by application:

```bash
scripts/rds-sql.sh "SELECT application_name, state, count(*) FROM pg_stat_activity WHERE datname = 'bankdb' GROUP BY 1, 2 ORDER BY 3 DESC"
```

## 2. Find the cause

Where are they from?

```bash
kubectl -n banking get jobs,pods
```

| Likely cause | How you recognise it |
|---|---|
| A connection leak | one `application_name` with 100+ `idle` sessions |
| Scaled-out services, each with a pool | many `svc_*` sessions after a scale-up |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break rds-connections</code>) does. Open it only after you have looked.</summary>

A `statement-mailer` Job opened 130 connections and never closed them.

</details>

Stop the leaking job (its connections close)

```bash
kubectl -n banking delete job statement-mailer
```

Check:

```bash
scripts/rds-sql.sh "SELECT application_name, state, count(*) FROM pg_stat_activity WHERE datname = 'bankdb' GROUP BY 1, 2 ORDER BY 3 DESC"
```

## 4. Verify

Connections drop at once; the alarm returns to OK within a few minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

RDS Proxy or PgBouncer; a connection limit per role (`ALTER ROLE ... CONNECTION LIMIT`).

---
Practice: `scripts/chaos.sh break rds-connections` · All runbooks: [README](README.md)
