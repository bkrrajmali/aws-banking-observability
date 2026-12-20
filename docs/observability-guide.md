# Observability guide: what each component monitors and how to verify it

Load the environment first: `source scripts/lib.sh && load_env && kube_ctx`. That sets `$CLUSTER`, `$PREFIX`, `$INSTANCE_ID`, `$RDS_ID`, `$METRIC_NS` and `$AWS_REGION`.

---

## A. EKS card-checkout application

### A1. Service `/healthz` probes (liveness + readiness)
- **Monitors:** that the Python process and HTTP server in each pod respond. Nothing more, by design.
- **Verify:**
  ```bash
  kubectl -n banking get pods -o wide
  kubectl -n banking describe deploy inventory | grep -A3 -E 'Liveness|Readiness'
  kubectl -n banking exec deploy/gateway -- python -c "import urllib.request;print(urllib.request.urlopen('http://inventory/healthz').read())"
  ```

### A2. Checkout canary CronJob (end-to-end SLI)
- **Monitors:** whether a real card order can be checked out. It validates HTTP 200, `order_id`, `customer_id`/`full_name`/`kyc_status`, `sku`/`name`/`annual_fee`, `available_units`/`in_stock`, and `checkout_status=CONFIRMED`. It then publishes `Availability` and `Latency` (ms) to `BankingObs/Synthetics` with `Application=eks-banking-checkout, Check=checkout`.
- **Verify:**
  ```bash
  kubectl -n banking get cronjob checkout-canary
  kubectl -n banking get jobs -l app=checkout-canary --sort-by=.metadata.creationTimestamp | tail -3
  kubectl -n banking logs -l app=checkout-canary --tail=1            # {"result":"PASS", "latency_ms":…}
  aws cloudwatch get-metric-statistics --namespace "$METRIC_NS" --metric-name Availability \
    --dimensions Name=Application,Value=eks-banking-checkout Name=Check,Value=checkout \
    --start-time "$(date -u -d '-10 min' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 60 --statistics Average
  ```
- **Manual run:** `kubectl -n banking create job --from=cronjob/checkout-canary canary-manual-$(date +%s)`

### A3. Container Insights (enhanced observability)
- **Monitors:** cluster, node, pod, container and service metrics (CPU, memory, network, restarts, running pods per Service, failed nodes) in the `ContainerInsights` namespace. Fluent Bit ships container stdout to `/aws/containerinsights/<cluster>/application`, plus `dataplane`, `host` and `performance` logs.
- **Verify:**
  ```bash
  aws eks describe-addon --cluster-name "$CLUSTER" --addon-name amazon-cloudwatch-observability --query 'addon.status'
  kubectl -n amazon-cloudwatch get ds,deploy
  aws cloudwatch list-metrics --namespace ContainerInsights --metric-name service_number_of_running_pods \
    --dimensions Name=ClusterName,Value="$CLUSTER" Name=Namespace,Value=banking --query 'Metrics[].Dimensions[?Name==`Service`].Value' --output text
  ```
  Console: CloudWatch → Container Insights → select the `banking-obs-eks` cluster.
- **Note:** newer add-on versions also offer "OTel Container Insights" with OpenTelemetry metric names. This lab's alarms use the classic enhanced metric names (`service_number_of_running_pods`, `node_cpu_utilization`), which the add-on publishes by default.

### A4. Application Signals
- **Monitors:** RED metrics per service and operation (`Latency`, `Error` (4xx), `Fault` (5xx) in the `ApplicationSignals` namespace), plus a service map and SLO support. Coverage comes from the `instrumentation.opentelemetry.io/inject-python: "true"` annotation, which injects ADOT Python auto-instrumentation (Flask, requests, psycopg2) with no code changes.
- **Verify:**
  ```bash
  kubectl -n banking get pod -l app=orders -o jsonpath='{.items[0].spec.initContainers[*].name}'   # opentelemetry-auto-instrumentation-python
  kubectl -n banking get pod -l app=orders -o jsonpath='{.items[0].spec.containers[0].env[*].name}' | tr ' ' '\n' | grep OTEL | head
  aws application-signals list-services --start-time $(date -d '-30 min' +%s) --end-time $(date +%s) \
    --query 'ServiceSummaries[].KeyAttributes.Name'
  ```
  Console: CloudWatch → Application Signals → Services / Service Map. You should see gateway → orders → customers, catalog, inventory → the PostgreSQL remote dependency.
- **If pods aren't instrumented:** the add-on became active after the pods started. Run `kubectl -n banking rollout restart deploy`.

### A5. X-Ray traces (sampled)
- **Monitors:** end-to-end spans per request, including downstream HTTP calls and SQL. Sampling rule `banking-obs-checkout`: reservoir 1 req/s + 10% for `GET /checkout*`; `banking-obs-other`: 5%.
- **Verify:**
  ```bash
  aws xray get-sampling-rules --query 'SamplingRuleRecords[].SamplingRule.[RuleName,FixedRate,ReservoirSize]' --output table
  aws xray get-trace-summaries --start-time $(date -d '-15 min' +%s) --end-time $(date +%s) \
    --filter-expression 'service("gateway") AND responsetime > 2' --query 'TraceSummaries[].Id'
  ```
  Take a `trace_id` from any JSON log line and open it in CloudWatch → Traces. If your account uses Transaction Search, spans are also stored in the `aws/spans` log group.

### A6. Structured logs + request ID
- **Monitors:** one JSON line per request per service (`service, request_id, trace_id, path, status, latency_ms`). Downstream calls add `dependency, via, url`. Fault injection logs a WARN line.
- **Verify:**
  ```bash
  RID=trace-me-$(date +%s)
  kubectl -n banking exec deploy/gateway -- python -c "import urllib.request as u;r=u.Request('http://localhost:8080/checkout',headers={'X-Request-ID':'$RID'});print(u.urlopen(r).status)"
  kubectl -n banking logs -l app.kubernetes.io/part-of=banking-checkout --since=2m --prefix --max-log-requests=20 | grep "$RID"
  ```
  Then run the saved Logs Insights query `banking-obs/eks/follow-one-request` with that ID.

---

## B. Shared RDS PostgreSQL

### B1. Per-service identity (Pod Identity + IAM DB auth)
- **Monitors / enforces:** each data service can connect only as its own DB role, and each role can read only its own schema. There are no database passwords in pods.
- **Verify:**
  ```bash
  aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --namespace banking --query 'associations[].[serviceAccount,associationArn]' --output table
  aws iam get-role-policy --role-name banking-obs-pod-inventory --policy-name rds-iam-connect-svc_inventory --query 'PolicyDocument.Statement[0].Resource'
  kubectl -n banking logs deploy/inventory | grep -m1 'db connection opened'     # "auth": "iam"
  ```
  The local test proves the isolation (`svc_catalog` gets `permission denied` on the `customers` schema).

### B2. CloudWatch RDS metrics
- **Monitors:** `CPUUtilization`, `DatabaseConnections`, `FreeStorageSpace`, `ReadLatency`/`WriteLatency`, and `DBLoad`/`DBLoadCPU`/`DBLoadNonCPU` (published because Performance Insights is on).
- **Verify:** `aws cloudwatch list-metrics --namespace AWS/RDS --dimensions Name=DBInstanceIdentifier,Value="$RDS_ID" --query 'Metrics[].MetricName' --output text`

### B3. Enhanced Monitoring
- **Monitors:** OS-level metrics every 60 s (per-process CPU, memory, file system, disk I/O), written to the `RDSOSMetrics` log group.
- **Verify:** `aws rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0].[MonitoringInterval,MonitoringRoleArn]'`, then open RDS console → instance → Monitoring → "OS process list".

### B4. Database Insights (Performance Insights)
- **Monitors:** database load as average active sessions, broken down by **wait event**, SQL, user (`svc_inventory`…) and host. This is where Drill 2 shows `Timeout:PgSleep` waits from `svc_inventory`.
- **Verify:** `aws rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0].[PerformanceInsightsEnabled,DatabaseInsightsMode]'`. Console: CloudWatch → Insights → Database Insights → choose the instance → *Top SQL* / *Waits*.
  ```bash
  aws pi get-resource-metrics --service-type RDS --identifier "$(terraform -chdir=terraform output -raw rds_resource_id)" \
    --metric-queries '[{"Metric":"db.load.avg","GroupBy":{"Group":"db.wait_event","Limit":5}}]' \
    --start-time $(date -d '-15 min' +%s) --end-time $(date +%s) --period-in-seconds 60 \
    --query 'MetricList[].Key.Dimensions'
  ```

### B5. PostgreSQL log export
- **Monitors:** connections and disconnections (by user), slow statements (`log_min_duration_statement=1000`), lock waits and errors. Logs go to `/aws/rds/instance/banking-obs-pg/postgresql`.
- **Verify:** `aws logs tail /aws/rds/instance/$RDS_ID/postgresql --since 10m | grep -E 'authorized|duration'`

---

## C. EC2 branch monolith

### C1. systemd services + SSM
- **Monitors:** `postgresql`, `branch-monolith` (Restart=always) and `branch-healthcheck.timer` state. Administration happens only through Session Manager; the security group has no inbound rules.
- **Verify:**
  ```bash
  aws ssm describe-instance-information --filters Key=InstanceIds,Values="$INSTANCE_ID" --query 'InstanceInformationList[0].PingStatus'
  aws ssm start-session --target "$INSTANCE_ID"
  #   sudo systemctl status branch-monolith postgresql --no-pager
  #   systemctl list-timers branch-healthcheck.timer
  #   journalctl -u branch-healthcheck -n 5 --no-pager
  ```

### C2. `/healthz` vs `/stock` + timer check
- **Monitors:** `/healthz` covers the process only. `/stock` covers DB-backed ATM cassettes and card stock (200 or 503). Every minute, the timer publishes `Availability` for `Check=stock` and `Check=postgres-ready` and `Latency` for `Check=stock`, all with `Application=ec2-branch-monolith`. This is a separate dimension from EKS, so the two apps' availability never mixes.
- **Verify:** `scripts/04-validate.sh` section 7, or manually:
  ```bash
  source scripts/lib.sh; load_env
  ssm_run 'curl -s localhost:8080/healthz; echo; curl -s -o /dev/null -w "%{http_code}\n" localhost:8080/stock; tail -1 /var/log/branch-healthcheck/healthcheck.log'
  ```

### C3. CloudWatch Agent (host metrics + logs)
- **Monitors:** `CWAgent` namespace: `mem_used_percent`, `disk_used_percent` (/), `cpu_usage_active`/`iowait`, `swap_used_percent`, and procstat for `branch_monolith.py` and `postgres` (pid_count, CPU, RSS). Logs: `app.log` → `/banking-obs/ec2/branch-monolith/app`; `postgresql-*.log` → `…/postgresql`; `healthcheck.log` → `…/healthcheck`. Instance status checks come from native `AWS/EC2 StatusCheckFailed`.
- **Verify:**
  ```bash
  ssm_run '/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a status'
  aws cloudwatch list-metrics --namespace CWAgent --dimensions Name=InstanceId,Value="$INSTANCE_ID" --query 'Metrics[].MetricName' --output text
  aws logs tail /banking-obs/ec2/branch-monolith/postgresql --since 30m
  ```
  The `procstat pid_count` for `postgres` drops to 0 in Drill 3, which is a useful extra signal.

### C4. Self-managed PostgreSQL internals (IaaS database)
On EC2, AWS can't see inside your database. There is no RDS Performance Insights, Enhanced Monitoring or `DatabaseConnections` metric. So the timer measures the database the way RDS would for you, from `pg_stat_activity` and `pg_stat_database`, and publishes it under `Application=ec2-branch-monolith, Component=postgresql`.
- **Monitors:** `Connections`, `ConnectionsUsedPct` (vs `max_connections`), `LongestActiveQuerySeconds`, `CacheHitRatio`, `DeadlocksPerMinute` (delta of the cumulative counter) and `DatabaseSizeBytes`. The same values appear live in the branch app at `/api/dbstats` and its "Self-managed PostgreSQL" panel. Alarms: connections > 80%, query > 30 s, cache hit < 90%, any deadlock.
- **Verify:**
  ```bash
  ssm_run 'tail -1 /var/log/branch-healthcheck/healthcheck.log | jq .postgres; curl -s localhost:8080/api/dbstats'
  aws cloudwatch list-metrics --namespace "$METRIC_NS" --dimensions Name=Component,Value=postgresql --query 'Metrics[].MetricName' --output text
  ```
- **Try it:** hold a long query open and watch `ec2-pg-long-query` fire after about 3 minutes:
  `ssm_run 'sudo -u branchapp psql -d branchbank -c "select pg_sleep(240)" >/dev/null 2>&1 &'`
- **Compare with RDS (section B):** the managed database gives you these signals natively. On IaaS you own the collection, the agent, the log shipping, backups and patching, which is exactly what this scope teaches.

---

## D. Dashboard, alarms, notifications

- **Dashboards, one per scope:**
  - `banking-obs-eks`: checkout SLI, running pods, App Signals latency and faults, pod restarts, pod CPU and memory, nodes, error logs.
  - `banking-obs-rds`: DB load (CPU vs waits), CPU, connections, I/O latency, IOPS and queue depth, storage and memory, slow statements per `svc_*` role, Enhanced Monitoring OS metrics.
  - `banking-obs-ec2`: app SLI, the self-managed PostgreSQL internals, host CPU/memory/disk, procstat, status checks, logs.
  - `banking-obs-overview`: the three alarm panels side by side, with links to each dashboard.

  List them with `terraform -chdir=terraform output dashboard_urls`.
- **Alarms:** `aws cloudwatch describe-alarms --alarm-name-prefix banking-obs- --query 'MetricAlarms[].[AlarmName,StateValue]' --output table`
- **SNS:** there are three topics (`banking-obs-eks-alarms`, `-ec2-alarms`, `-rds-alarms`), so different owners can subscribe to just their scope. Confirm each email subscription, then test the whole path without breaking anything:
  ```bash
  aws cloudwatch set-alarm-state --alarm-name banking-obs-ec2-disk-high --state-value ALARM --state-reason "notification test"
  # email arrives; the alarm returns to OK at the next evaluation → recovery email
  ```
