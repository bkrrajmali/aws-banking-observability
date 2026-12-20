#!/usr/bin/env bash
# Drill 2 — 2.5 s delay in the Inventory SQL query. Checkout still 200; latency alarm fires.
# Usage: drill-2-inventory-latency.sh start|verify|recover
. "$(dirname "$0")/../lib.sh"
load_env; kube_ctx
A_LAT="$PREFIX-eks-checkout-latency"; A_AVAIL="$PREFIX-eks-checkout-availability"
case "${1:-}" in
start)
  info "Injecting fault: INVENTORY_SQL_DELAY_SECONDS=2.5 (query becomes ... CROSS JOIN pg_sleep(2.5))"
  kubectl -n "$NS" set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS=2.5
  kubectl -n "$NS" rollout status deploy/inventory --timeout=180s
  info "Next: $0 verify" ;;
verify)
  out=$(checkout ORD-1001 "drill2-$(date +%s)"); line=$(head -1 <<<"$out"); echo "$line"
  code=${line%% *}; ms=${line##* }
  [ "$code" = 200 ] && pass "checkout still HTTP 200" || fail "checkout returned $code"
  [ "$ms" -ge 2500 ] && pass "end-to-end latency ${ms} ms (>= 2500)" || fail "latency only ${ms} ms"
  sed -n '2p' <<<"$out" | jq -c '.timings_ms'
  info "Troubleshooting evidence"
  kubectl -n "$NS" logs deploy/inventory --since=3m | grep -m2 'fault injection' || true
  kubectl -n "$NS" logs deploy/orders --since=3m | grep '"dependency": "inventory"' | tail -2 || true
  wait_alarm "$A_LAT" ALARM 420 && pass "$A_LAT in ALARM" || fail "$A_LAT did not alarm"
  [ "$(alarm_state "$A_AVAIL")" = OK ] && pass "availability alarm stays OK (slow, not down)" || fail "availability alarm is $(alarm_state "$A_AVAIL")"
  info "Database view: slow statement logged by RDS (log_min_duration_statement=1000)"
  aws logs filter-log-events --log-group-name "/aws/rds/instance/$RDS_ID/postgresql" --filter-pattern '"pg_sleep"' \
    --start-time $(( ($(date +%s) - 600) * 1000 )) --max-items 2 --query 'events[].message' --output text | cut -c1-220 || true
  summary ;;
recover)
  kubectl -n "$NS" set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS-
  kubectl -n "$NS" rollout status deploy/inventory --timeout=180s
  line=$(checkout ORD-1001 drill2-after | head -1); echo "$line"
  [ "${line##* }" -lt 1000 ] && pass "latency back under 1 s" || fail "still slow: $line"
  wait_alarm "$A_LAT" OK 420 && pass "$A_LAT back to OK" || fail "$A_LAT not OK"
  summary ;;
*) die "usage: $0 start|verify|recover" ;;
esac
