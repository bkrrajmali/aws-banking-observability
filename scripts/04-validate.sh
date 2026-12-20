#!/usr/bin/env bash
# End-to-end validation of both applications and every observability component.
# Usage: scripts/04-validate.sh            (expects a healthy, steady state)
. "$(dirname "$0")/lib.sh"
need kubectl aws jq
set +e  # collect all results instead of stopping at the first failure
load_env; kube_ctx
SINCE=$(date -u -d '-20 min' +%s 2>/dev/null || date -u -v-20M +%s)
NOW=$(date -u +%s)

echo; info "1. EKS workloads"
for d in gateway orders customers catalog inventory; do
  r=$(kubectl -n "$NS" get deploy "$d" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)
  [ -n "$r" ] && [ "${r%/*}" = "${r#*/}" ] && pass "deployment/$d ready $r" || fail "deployment/$d not ready ($r)"
done
[ "$(kubectl -n "$NS" get job db-bootstrap -o jsonpath='{.status.succeeded}' 2>/dev/null)" = "1" ] \
  && pass "db-bootstrap Job succeeded" || warn "db-bootstrap Job not found (TTL may have removed it) — re-run scripts/03-deploy-k8s.sh to re-bootstrap"
kubectl -n "$NS" get cronjob checkout-canary >/dev/null 2>&1 && pass "checkout-canary CronJob present" || fail "checkout-canary CronJob missing"
inj=$(kubectl -n "$NS" get pod -l app=orders -o jsonpath='{.items[0].spec.initContainers[*].name}' 2>/dev/null)
[[ "$inj" == *opentelemetry* ]] && pass "ADOT auto-instrumentation injected ($inj)" || fail "no OpenTelemetry init container on orders pods (restart deployments after the add-on is active)"

echo; info "2. End-to-end checkout through the private gateway"
RID="validate-$(date +%s)"
out=$(checkout ORD-1001 "$RID"); code=$(head -1 <<<"$out" | cut -d' ' -f1); ms=$(head -1 <<<"$out" | cut -d' ' -f2); body=$(sed -n '2p' <<<"$out")
[ "$code" = "200" ] && pass "GET /checkout -> 200 in ${ms} ms" || fail "GET /checkout -> $code: $body"
if jq -e '.order.order_id=="ORD-1001" and .customer.customer_id=="CUST-001" and .product.sku=="CARD-PLAT-RWD" and (.inventory.available_units|type=="number") and .inventory.in_stock==true' <<<"$body" >/dev/null 2>&1; then
  pass "payload has order, customer, product and inventory fields"
  jq -c '{status:.checkout_status, total:.pricing.total_due, timings_ms}' <<<"$body"
else fail "payload validation failed"; fi

echo; info "3. Request ID $RID propagated across services (pod stdout)"
sleep 2
seen=$(kubectl -n "$NS" logs -l app.kubernetes.io/part-of=banking-checkout --since=5m --prefix --tail=-1 --max-log-requests=20 2>/dev/null | grep "$RID" | sed -E 's#^\[pod/([a-z]+)-.*#\1#' | sort -u | tr '\n' ' ')
for s in gateway orders customers catalog inventory; do
  [[ " $seen " == *" $s "* ]] && pass "request_id seen in $s logs" || fail "request_id not found in $s logs"
done

echo; info "4. Container Insights + structured logs in CloudWatch"
kubectl -n amazon-cloudwatch get ds cloudwatch-agent fluent-bit >/dev/null 2>&1 && pass "cloudwatch-agent and fluent-bit DaemonSets present" || fail "CloudWatch agent / Fluent Bit DaemonSets missing"
LG="/aws/containerinsights/$CLUSTER/application"
qid=$(aws logs start-query --log-group-name "$LG" --start-time "$SINCE" --end-time "$NOW" \
  --query-string "filter log_processed.request_id = '$RID' | stats count(*) as n by log_processed.service" --query queryId --output text 2>/dev/null)
sleep 8
n=$(aws logs get-query-results --query-id "$qid" --query 'length(results)' --output text 2>/dev/null)
[ "${n:-0}" -ge 1 ] && pass "Logs Insights finds $RID in $n service(s) (ingestion lag can hide the newest lines)" || warn "Logs Insights has no rows for $RID yet; re-run in 1-2 minutes"
v=$(aws cloudwatch get-metric-statistics --namespace ContainerInsights --metric-name node_cpu_utilization --dimensions Name=ClusterName,Value="$CLUSTER" \
  --start-time "$(date -u -d @"$SINCE" +%FT%TZ 2>/dev/null || date -u -r "$SINCE" +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 300 --statistics Average --query 'length(Datapoints)' --output text)
[ "${v:-0}" -ge 1 ] && pass "Container Insights node metrics present" || fail "no Container Insights node metrics"

echo; info "5. Application Signals + X-Ray"
svcs=$(aws application-signals list-services --start-time "$SINCE" --end-time "$NOW" --query 'length(ServiceSummaries)' --output text 2>/dev/null)
[ "${svcs:-0}" -ge 5 ] && pass "Application Signals lists $svcs services" || warn "Application Signals lists ${svcs:-0} services (needs ~5-10 min of traffic, and discovery enabled)"
tr=$(aws xray get-trace-summaries --start-time "$SINCE" --end-time "$NOW" --filter-expression 'service("gateway")' --query 'length(TraceSummaries)' --output text 2>/dev/null)
[ "${tr:-0}" -ge 1 ] && pass "X-Ray has $tr sampled gateway traces" || warn "no X-Ray traces yet (if Transaction Search is enabled, check CloudWatch > Traces instead)"

echo; info "6. Synthetic metrics (custom namespace $METRIC_NS)"
a=$(metric_latest Availability eks-banking-checkout checkout); l=$(metric_latest Latency eks-banking-checkout checkout)
[ "$a" = "1.0" ] && pass "EKS checkout Availability=1 latest, Latency=${l} ms" || fail "EKS checkout Availability latest=$a"
a=$(metric_latest Availability ec2-branch-monolith stock); p=$(metric_latest Availability ec2-branch-monolith postgres-ready)
[ "$a" = "1.0" ] && pass "EC2 stock Availability=1 latest" || fail "EC2 stock Availability latest=$a"
[ "$p" = "1.0" ] && pass "EC2 postgres-ready=1 latest" || fail "EC2 postgres-ready latest=$p"

echo; info "7. EC2 monolith via SSM"
ping=$(aws ssm describe-instance-information --filters Key=InstanceIds,Values="$INSTANCE_ID" --query 'InstanceInformationList[0].PingStatus' --output text)
[ "$ping" = "Online" ] && pass "SSM agent Online" || fail "SSM PingStatus=$ping"
res=$(ssm_run 'echo healthz=$(curl -s -o /dev/null -w %{http_code} localhost:8080/healthz) stock=$(curl -s -o /dev/null -w %{http_code} localhost:8080/stock) pg=$(systemctl is-active postgresql) app=$(systemctl is-active branch-monolith) timer=$(systemctl is-active branch-healthcheck.timer) cwagent=$(systemctl is-active amazon-cloudwatch-agent)')
echo "    $res"
for kv in healthz=200 stock=200 pg=active app=active timer=active cwagent=active; do
  [[ "$res" == *"$kv"* ]] && pass "monolith $kv" || fail "monolith expected $kv"
done
m=$(aws cloudwatch get-metric-statistics --namespace CWAgent --metric-name mem_used_percent --dimensions Name=InstanceId,Value="$INSTANCE_ID" \
  --start-time "$(date -u -d '-15 min' +%FT%TZ 2>/dev/null || date -u -v-15M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 300 --statistics Average --query 'length(Datapoints)' --output text)
[ "${m:-0}" -ge 1 ] && pass "CloudWatch Agent memory metric present" || fail "no CWAgent mem_used_percent"
for lg in app postgresql healthcheck; do
  last=$(aws logs describe-log-streams --log-group-name "/$PREFIX/ec2/branch-monolith/$lg" --order-by LastEventTime --descending --max-items 1 --query 'logStreams[0].lastEventTimestamp' --output text 2>/dev/null)
  [ "$last" != "None" ] && [ -n "$last" ] && pass "log group $lg receiving events" || fail "log group /$PREFIX/ec2/branch-monolith/$lg empty"
done

for m in Connections ConnectionsUsedPct LongestActiveQuerySeconds CacheHitRatio DatabaseSizeBytes; do
  v=$(aws cloudwatch get-metric-statistics --namespace "$METRIC_NS" --metric-name "$m" \
    --dimensions Name=Application,Value=ec2-branch-monolith Name=Component,Value=postgresql \
    --start-time "$(date -u -d '-10 min' +%FT%TZ 2>/dev/null || date -u -v-10M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
    --period 60 --statistics Maximum --query 'sort_by(Datapoints,&Timestamp)[-1].Maximum' --output text)
  [ -n "$v" ] && [ "$v" != "None" ] && pass "self-managed PostgreSQL metric $m = $v" || fail "no datapoints for EC2 PostgreSQL $m"
done

echo; info "8. RDS monitoring configuration"
db=$(aws rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0]' --output json)
jq -e '.IAMDatabaseAuthenticationEnabled' <<<"$db" >/dev/null && pass "IAM database authentication enabled" || fail "IAM DB auth disabled"
jq -e '.MonitoringInterval == 60' <<<"$db" >/dev/null && pass "Enhanced Monitoring 60s" || fail "Enhanced Monitoring not 60s"
jq -e '.PerformanceInsightsEnabled' <<<"$db" >/dev/null && pass "Performance Insights on, Database Insights mode=$(jq -r '.DatabaseInsightsMode // "n/a"' <<<"$db")" || fail "Performance Insights off"
jq -e '.EnabledCloudwatchLogsExports | index("postgresql")' <<<"$db" >/dev/null && pass "postgresql log export enabled" || fail "postgresql log export missing"
jq -e '.PubliclyAccessible == false' <<<"$db" >/dev/null && pass "RDS not publicly accessible" || fail "RDS is public"

echo; info "9. Alarms and notifications"
bad=$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" --state-value ALARM --query 'MetricAlarms[].AlarmName' --output text)
[ -z "$bad" ] && pass "no alarms in ALARM" || fail "alarms firing: $bad"
cnt=$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" --query 'length(MetricAlarms)' --output text)
pass "$cnt metric alarms defined"
for scope in eks ec2 rds; do
  arn=$(jq -r --arg s "$scope" '.sns_topic_arns.value[$s]' "$BUILD/outputs.json")
  sub=$(aws sns list-subscriptions-by-topic --topic-arn "$arn" --query 'Subscriptions[0].SubscriptionArn' --output text 2>/dev/null)
  case "$sub" in arn:*) pass "SNS $scope topic: subscription confirmed";; PendingConfirmation) warn "SNS $scope topic: email pending confirmation (one email per topic)";; *) warn "SNS $scope topic: no subscription (set alarm_email)";; esac
done
for d in eks ec2 rds overview; do
  aws cloudwatch get-dashboard --dashboard-name "$PREFIX-$d" >/dev/null 2>&1 && pass "dashboard $PREFIX-$d exists" || fail "dashboard $PREFIX-$d missing"
done

summary
