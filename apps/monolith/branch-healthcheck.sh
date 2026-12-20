#!/usr/bin/env bash
# Run once per minute by branch-healthcheck.timer.
# Checks the DB-backed /stock endpoint and local PostgreSQL readiness, then publishes:
#   <ns> Availability {Application=ec2-branch-monolith, Check=stock}           1|0
#   <ns> Latency      {Application=ec2-branch-monolith, Check=stock}           ms (only when OK)
#   <ns> Availability {Application=ec2-branch-monolith, Check=postgres-ready}  1|0
# and, while PostgreSQL is up, self-managed DB internals (IaaS: no RDS to do it for us):
#   <ns> Connections | ConnectionsUsedPct | LongestActiveQuerySeconds | CacheHitRatio
#        DeadlocksPerMinute | DatabaseSizeBytes   {Application=ec2-branch-monolith, Component=postgresql}
# and ATM cash levels (Component=atm):
#   MinCassetteFillPct | AtmsLow | AtmsOutOfCash | AtmCashTotalInr | AtmWithdrawals | AtmDeclines | AtmRefills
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
    coalesce(sum(blks_hit), 0)::bigint || ':' || coalesce(sum(blks_read), 0)::bigint,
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
    # Buffer cache hit ratio over the last minute (a lifetime ratio hides a new problem).
    hits=${hit%%:*}; reads=${hit##*:}
    prev_blk=$(cat "$state_dir/blocks" 2>/dev/null || echo "$hit")
    echo "$hit" > "$state_dir/blocks" 2>/dev/null
    dh=$(( hits - ${prev_blk%%:*} )); dr=$(( reads - ${prev_blk##*:} ))
    if [ "$dh" -lt 0 ] || [ "$dr" -lt 0 ] || [ $((dh + dr)) -eq 0 ]; then hit=100; else hit=$(awk -v h="$dh" -v r="$dr" 'BEGIN{printf "%.2f", 100*h/(h+r)}'); fi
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

# ---- ATM cash levels ----
atm_metrics=""
atm_json='{}'
if [ "$pg_ok" = 1 ]; then
  LOW="${ATM_LOW_PCT:-20}"
  ASQL="WITH c AS (SELECT atm_id, denomination * notes_loaded AS v, 100.0 * notes_loaded / notes_capacity AS pct FROM branch.atm_cassettes),
    a AS (SELECT atm_id, sum(v) AS v, min(pct) AS mp FROM c GROUP BY atm_id)
    SELECT round(min(mp)::numeric, 1), count(*) FILTER (WHERE mp < $LOW), count(*) FILTER (WHERE v < 2000), sum(v)::bigint,
      (SELECT count(*) FROM branch.atm_events WHERE event_type = 'WITHDRAWAL' AND created_at > now() - interval '1 minute'),
      (SELECT count(*) FROM branch.atm_events WHERE event_type = 'DECLINED' AND created_at > now() - interval '1 minute'),
      (SELECT count(*) FROM branch.atm_events WHERE event_type = 'REFILL' AND created_at > now() - interval '1 minute')
    FROM a"
  if [ "$(id -u)" = 0 ] && [[ "${PGHOST:-/run/postgresql}" == /* ]] && id "${PG_ADMIN_USER:-postgres}" >/dev/null 2>&1; then
    arow=$(runuser -u "${PG_ADMIN_USER:-postgres}" -- psql -h "${PGHOST:-/run/postgresql}" -d "${PGDATABASE:-branchbank}" -XAtq -F' ' -c "$ASQL" 2>/dev/null)
  else
    arow=$(psql -U "${PG_ADMIN_USER:-postgres}" -d "${PGDATABASE:-branchbank}" -XAtq -F' ' -c "$ASQL" 2>/dev/null)
  fi
  if read -r minfill atms_low atms_empty cash wds decl refills <<<"$arow" && [ -n "${refills:-}" ]; then
    dims_atm="[{\"Name\":\"Application\",\"Value\":\"$APP\"},{\"Name\":\"Component\",\"Value\":\"atm\"}]"
    atm_metrics=",{\"MetricName\":\"MinCassetteFillPct\",\"Dimensions\":$dims_atm,\"Value\":$minfill,\"Unit\":\"Percent\"}
      ,{\"MetricName\":\"AtmsLow\",\"Dimensions\":$dims_atm,\"Value\":$atms_low,\"Unit\":\"Count\"}
      ,{\"MetricName\":\"AtmsOutOfCash\",\"Dimensions\":$dims_atm,\"Value\":$atms_empty,\"Unit\":\"Count\"}
      ,{\"MetricName\":\"AtmCashTotalInr\",\"Dimensions\":$dims_atm,\"Value\":$cash,\"Unit\":\"None\"}
      ,{\"MetricName\":\"AtmWithdrawals\",\"Dimensions\":$dims_atm,\"Value\":$wds,\"Unit\":\"Count\"}
      ,{\"MetricName\":\"AtmDeclines\",\"Dimensions\":$dims_atm,\"Value\":$decl,\"Unit\":\"Count\"}
      ,{\"MetricName\":\"AtmRefills\",\"Dimensions\":$dims_atm,\"Value\":$refills,\"Unit\":\"Count\"}"
    atm_json=$(jq -cn --argjson f "$minfill" --argjson l "$atms_low" --argjson e "$atms_empty" --argjson c "$cash" --argjson w "$wds" --argjson d "$decl" --argjson r "$refills" \
      '{min_cassette_fill_pct:$f, atms_low:$l, atms_out_of_cash:$e, cash_total_inr:$c, withdrawals_1m:$w, declines_1m:$d, refills_1m:$r}')
  fi
fi

dims_stock="[{\"Name\":\"Application\",\"Value\":\"$APP\"},{\"Name\":\"Check\",\"Value\":\"stock\"}]"
dims_pg="[{\"Name\":\"Application\",\"Value\":\"$APP\"},{\"Name\":\"Check\",\"Value\":\"postgres-ready\"}]"
data="[{\"MetricName\":\"Availability\",\"Dimensions\":$dims_stock,\"Value\":$stock_ok,\"Unit\":\"Count\"},
       {\"MetricName\":\"Availability\",\"Dimensions\":$dims_pg,\"Value\":$pg_ok,\"Unit\":\"Count\"}"
[ "$stock_ok" = 1 ] && data="$data,{\"MetricName\":\"Latency\",\"Dimensions\":$dims_stock,\"Value\":$elapsed,\"Unit\":\"Milliseconds\"}"
data="$data$db_metrics$atm_metrics]"

publish=ok
echo "$data" | jq -e . >/dev/null || { echo "invalid metric payload" >&2; publish=invalid; }
if [ "${METRICS_DRY_RUN:-0}" != "1" ] && [ "$publish" = ok ]; then
  aws cloudwatch put-metric-data --region "$REGION" --namespace "$NS" --metric-data "$data" || publish=failed
fi

line=$(jq -cn --arg ts "$(date -u +%FT%T.%3NZ)" --argjson http "${http:-0}" --argjson ms "$elapsed" \
  --argjson stock "$stock_ok" --argjson pg "$pg_ok" --arg publish "$publish" --argjson db "$db_json" --argjson atm "$atm_json" \
  '{timestamp:$ts, service:"branch-healthcheck", level:(if $stock==1 and $pg==1 then "INFO" else "ERROR" end),
    message:"synthetic stock check", stock_http:$http, latency_ms:$ms, stock_ok:$stock, pg_ready:$pg, metric_publish:$publish, postgres:$db, atm:$atm}')
echo "$line"
mkdir -p "$(dirname "$LOG")" 2>/dev/null && echo "$line" >> "$LOG" 2>/dev/null
exit 0
