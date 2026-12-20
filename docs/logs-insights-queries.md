# CloudWatch Logs Insights queries

All of these are also created by Terraform as **saved queries** (Logs Insights → Saved queries → `banking-obs/…`).

Container Insights' Fluent Bit parses each JSON app line into `log_processed.*`, and Kubernetes metadata into `kubernetes.*`. If your add-on version doesn't merge JSON, use `parse @message` or `fields @message` and filter with `like`.

## EKS application (`/aws/containerinsights/banking-obs-eks/application`)

**1. Follow one checkout across all services** (paste the request ID from the web app, the canary log or an error response)
```
fields @timestamp, log_processed.service as service, log_processed.message as msg,
       log_processed.status as status, log_processed.latency_ms as ms,
       log_processed.dependency as dependency, log_processed.trace_id as trace
| filter log_processed.request_id = "canary-3f9a1c2b7d10"
| sort @timestamp asc
```

**2. Errors by service and failing dependency, per minute** (Drill 1)
```
filter kubernetes.namespace_name = "banking" and (log_processed.level = "ERROR" or log_processed.status >= 500)
| stats count(*) as errors by log_processed.service as service, log_processed.dependency as dependency, bin(1m)
| sort errors desc
```

**3. Latency percentiles per service** (Drill 2)
```
filter kubernetes.namespace_name = "banking" and log_processed.message = "request completed"
       and log_processed.path not like /healthz/
| stats count(*) as requests, avg(log_processed.latency_ms) as avg_ms,
        pct(log_processed.latency_ms, 95) as p95_ms, pct(log_processed.latency_ms, 99) as p99_ms
  by log_processed.service as service
| sort p99_ms desc
```

**4. Canary history**
```
filter kubernetes.container_name = "checkout-canary"
| fields @timestamp, log_processed.result as result, log_processed.http_status as http,
         log_processed.latency_ms as ms, log_processed.reason as reason, log_processed.request_id as request_id
| sort @timestamp desc | limit 60
```

**5. Canary PASS/FAIL counts per 5 minutes** (cross-check against the `Availability` metric)
```
filter kubernetes.container_name = "checkout-canary"
| stats count(*) as runs by log_processed.result as result, bin(5m)
```

**6. Fault-injection audit (who turned on the delay, and when)**
```
filter log_processed.message like /fault injection/
| stats count(*) as hits, max(log_processed.delay_seconds) as delay_s by kubernetes.pod_name, bin(1m)
```

**7. Slowest downstream calls made by orders**
```
filter log_processed.service = "orders" and log_processed.message like /dependency call/
| stats avg(log_processed.latency_ms) as avg_ms, max(log_processed.latency_ms) as max_ms, count(*) as calls by log_processed.dependency
| sort avg_ms desc
```

**8. Get the X-Ray trace ID for one request ID** (paste it into CloudWatch → Traces)
```
filter log_processed.request_id = "validate-1797680000" and ispresent(log_processed.trace_id)
| fields log_processed.service, log_processed.trace_id | limit 5
```

## RDS PostgreSQL (`/aws/rds/instance/banking-obs-pg/postgresql`)

**9. Slow statements by DB role** (Drill 2)
```
filter @message like /duration:/
| parse @message /duration: (?<duration_ms>[0-9.]+) ms/
| parse @message /(?<db_user>svc_[a-z]+)@/
| fields @timestamp, db_user, duration_ms, @message
| sort duration_ms desc | limit 50
```

**10. Connections per service role** (proves IAM-auth logins per service)
```
filter @message like /connection authorized/
| parse @message /user=(?<db_user>[a-z_]+)/
| stats count(*) as connections by db_user, bin(5m)
```

**11. Authentication failures** (expired or wrong IAM token, missing `rds_iam` grant)
```
filter @message like /FATAL/ and (@message like /authentication/ or @message like /PAM/)
| fields @timestamp, @message | sort @timestamp desc
```

## EC2 monolith (`/banking-obs/ec2/branch-monolith/*`)

**12. Monolith + timer failures** (Drill 3, select the `app` and `healthcheck` groups)
```
fields @timestamp, @log, level, path, status, message, stock_http, pg_ready
| filter level = "ERROR" or status >= 500 or stock_http != 200 or pg_ready = 0
| sort @timestamp desc | limit 50
```

**13. Local PostgreSQL lifecycle** (`postgresql` group)
```
fields @timestamp, @message
| filter @message like /FATAL|ERROR|shutdown|ready to accept|duration:/
| sort @timestamp desc | limit 50
```

**14. Branch /stock latency trend from the timer log** (`healthcheck` group)
```
filter message = "synthetic stock check"
| stats avg(latency_ms) as avg_ms, min(stock_ok) as worst_stock, min(pg_ready) as worst_pg by bin(5m)
```

## ATM activity (EC2 monolith app log)

Saved as `banking-obs/ec2/atm-activity`: every withdrawal, decline, refill and settings change.

```
filter message like /atm/
| fields @timestamp, message, atm_id, result, reason, amount_inr, source, cash_loaded_inr
| sort @timestamp desc
| limit 100
```

Saved as `banking-obs/ec2/atm-declines-by-atm`: which ATMs are turning customers away, and why.

```
filter message = "atm withdrawal" and result = "DECLINED"
| stats count(*) as declines by atm_id, reason
| sort declines desc
```
