#!/usr/bin/env bash
# Run once per minute by branch-healthcheck.timer.
# Checks the DB-backed /stock endpoint and local PostgreSQL readiness, then publishes:
#   <ns> Availability {Application=ec2-branch-monolith, Check=stock}           1|0
#   <ns> Latency      {Application=ec2-branch-monolith, Check=stock}           ms (only when OK)
#   <ns> Availability {Application=ec2-branch-monolith, Check=postgres-ready}  1|0
# and, while PostgreSQL is up, self-managed DB internals (IaaS: no RDS to do it for us):
#   <ns> Connections | ConnectionsUsedPct | LongestActiveQuerySeconds | CacheHitRatio
#        DeadlocksPerMinute | DatabaseSizeBytes   {Application=ec2-branch-monolith, Component=postgresql}
set -uo pipefail
[ -f /etc/branch-monolith/env ] && . /etc/branch-monolith/env

NS="${METRIC_NAMESPACE:-BankingObs/Synthetics}"
APP="${APP_NAME:-ec2-branch-monolith}"
REGION="${AWS_REGION:-ap-south-1}"
URL="http://127.0.0.1:${PORT:-8080}/stock"
LOG=/var/log/branch-healthcheck/healthcheck.log
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

start=$(date +%s%3N)
http=$(curl -s -o "$TMP" -w '%{http_code}' --max-time 5 -H "X-Request-ID: timer-$(date +%s)" "$URL") || true
elapsed=$(( $(date +%s%3N) - start ))
http=$((10#${http:-0}))  # "000" -> 0 so it is valid JSON

stock_ok=0
if [ "$http" = "200" ] && jq -e '.status == "ok" and (.atm_cassettes | length > 0) and (.card_stock | length > 0)' "$TMP" >/dev/null 2>&1; then
  stock_ok=1
fi

pg_ok=0
pg_isready -h "${PGHOST:-/run/postgresql}" -d "${PGDATABASE:-branchbank}" -t 3 >/dev/null 2>&1 && pg_ok=1

# ---- PostgreSQL internals from pg_stat_activity / pg_stat_database ----
db_metrics=""
db_json='{}'
if [ "$pg_ok" = 1 ]; then
  PGADMIN="${PG_ADMIN_USER:-postgres}"
  SQL="SELECT (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'),
    round(100.0 * (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend') / current_setting('max_connections')::int, 2),
    round(coalesce((SELECT max(extract(epoch FROM now() - query_start)) FROM pg_stat_activity
                    WHERE state = 'active' AND backend_type = 'client backend' AND pid <> pg_backend_pid()), 0)::numeric, 1),
    round(coalesce(100.0 * sum(blks_hit) / nullif(sum(blks_hit) + sum(blks_read), 0), 100)::numeric, 2),
    coalesce(sum(deadlocks), 0),
    pg_database_size('${PGDATABASE:-branchbank}')
  FROM pg_stat_database"
  # On EC2 the timer runs as root: use peer auth as the postgres OS user over the socket.
  if [ "$(id -u)" = 0 ] && [[ "${PGHOST:-/run/postgresql}" == /* ]] && id "$PGADMIN" >/dev/null 2>&1; then
    row=$(runuser -u "$PGADMIN" -- psql -h "${PGHOST:-/run/postgresql}" -d "${PGDATABASE:-branchbank}" -XAtq -F' ' -c "$SQL" 2>/dev/null)
  else
    row=$(psql -U "$PGADMIN" -d "${PGDATABASE:-branchbank}" -XAtq -F' ' -c "$SQL" 2>/dev/null)
  fi
  if read -r conns conn_pct longest hit deadlocks size <<<"$row" && [ -n "${size:-}" ]; then
    state_dir="${HC_STATE_DIR:-/var/lib/branch-healthcheck}"; mkdir -p "$state_dir" 2>/dev/null
    prev=$(cat "$state_dir/deadlocks" 2>/dev/null || echo "$deadlocks")
    echo "$deadlocks" > "$state_dir/deadlocks" 2>/dev/null
    dl_delta=$(( deadlocks >= prev ? deadlocks - prev : 0 ))   # counter resets on restart
    dims_db="[{\"Name\":\"Application\",\"Value\":\"$APP\"},{\"Name\":\"Component\",\"Value\":\"postgresql\"}]"
    db_metrics=",{\"MetricName\":\"Connections\",\"Dimensions\":$dims_db,\"Value\":$conns,\"Unit\":\"Count\"}
      ,{\"MetricName\":\"ConnectionsUsedPct\",\"Dimensions\":$dims_db,\"Value\":$conn_pct,\"Unit\":\"Percent\"}
      ,{\"MetricName\":\"LongestActiveQuerySeconds\",\"Dimensions\":$dims_db,\"Value\":$longest,\"Unit\":\"Seconds\"}
      ,{\"MetricName\":\"CacheHitRatio\",\"Dimensions\":$dims_db,\"Value\":$hit,\"Unit\":\"Percent\"}
      ,{\"MetricName\":\"DeadlocksPerMinute\",\"Dimensions\":$dims_db,\"Value\":$dl_delta,\"Unit\":\"Count\"}
      ,{\"MetricName\":\"DatabaseSizeBytes\",\"Dimensions\":$dims_db,\"Value\":$size,\"Unit\":\"Bytes\"}"
    db_json=$(jq -cn --argjson c "$conns" --argjson p "$conn_pct" --argjson l "$longest" --argjson h "$hit" --argjson d "$dl_delta" --argjson s "$size" \
      '{connections:$c, connections_used_pct:$p, longest_query_s:$l, cache_hit_pct:$h, deadlocks_per_min:$d, db_size_bytes:$s}')
  fi
fi

dims_stock="[{\"Name\":\"Application\",\"Value\":\"$APP\"},{\"Name\":\"Check\",\"Value\":\"stock\"}]"
dims_pg="[{\"Name\":\"Application\",\"Value\":\"$APP\"},{\"Name\":\"Check\",\"Value\":\"postgres-ready\"}]"
data="[{\"MetricName\":\"Availability\",\"Dimensions\":$dims_stock,\"Value\":$stock_ok,\"Unit\":\"Count\"},
       {\"MetricName\":\"Availability\",\"Dimensions\":$dims_pg,\"Value\":$pg_ok,\"Unit\":\"Count\"}"
[ "$stock_ok" = 1 ] && data="$data,{\"MetricName\":\"Latency\",\"Dimensions\":$dims_stock,\"Value\":$elapsed,\"Unit\":\"Milliseconds\"}"
data="$data$db_metrics]"

publish=ok
echo "$data" | jq -e . >/dev/null || { echo "invalid metric payload" >&2; publish=invalid; }
if [ "${METRICS_DRY_RUN:-0}" != "1" ] && [ "$publish" = ok ]; then
  aws cloudwatch put-metric-data --region "$REGION" --namespace "$NS" --metric-data "$data" || publish=failed
fi

line=$(jq -cn --arg ts "$(date -u +%FT%T.%3NZ)" --argjson http "${http:-0}" --argjson ms "$elapsed" \
  --argjson stock "$stock_ok" --argjson pg "$pg_ok" --arg publish "$publish" --argjson db "$db_json" \
  '{timestamp:$ts, service:"branch-healthcheck", level:(if $stock==1 and $pg==1 then "INFO" else "ERROR" end),
    message:"synthetic stock check", stock_http:$http, latency_ms:$ms, stock_ok:$stock, pg_ready:$pg, metric_publish:$publish, postgres:$db}')
echo "$line"
mkdir -p "$(dirname "$LOG")" 2>/dev/null && echo "$line" >> "$LOG" 2>/dev/null
exit 0
