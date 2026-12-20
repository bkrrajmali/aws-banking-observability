#!/usr/bin/env bash
# Drill 4: ATMs run out of cash on the EC2 monolith. Rush-hour customers drain the cassettes,
# the low-cash and out-of-cash alarms email you, you refill, and the alarms clear.
# Usage: drill-4-atm-cash-out.sh start|verify|recover
. "$(dirname "$0")/../lib.sh"
load_env
A_LOW="$PREFIX-ec2-atm-cash-low"; A_EMPTY="$PREFIX-ec2-atm-out-of-cash"; A_STOCK="$PREFIX-ec2-stock-availability"
api() { echo "curl -s -X POST -H 'Content-Type: application/json' -d '$2' localhost:8080$1; echo"; }
status='curl -s localhost:8080/api/atms | jq -c "{counts, cash_total_inr, last_hour, settings}"'
case "${1:-}" in
start)
  info "Baseline"; ssm_run "$status"
  info "Rush hour: 480 simulated withdrawals a minute, cash van off (you refill by hand)"
  ssm_run "$(api /api/atm/settings '{"traffic_enabled":true,"per_minute":480,"auto_refill":false}')"
  info "Speed things up: empty ATM-AW-12 (Railway station) and leave ATM-AW-10 (Metro) at 5%"
  ssm_run "runuser -u postgres -- psql -d branchbank -qc \"UPDATE branch.atm_cassettes SET notes_loaded = 0 WHERE atm_id = 'ATM-AW-12'; UPDATE branch.atm_cassettes SET notes_loaded = 125 WHERE atm_id = 'ATM-AW-10'\""
  ssm_run "$status"
  info "Watch it live on http://localhost:8081 (scripts/05-open-apps.sh). Next: $0 verify" ;;
verify)
  ssm_run "$status"
  wait_alarm "$A_LOW" ALARM 420 && pass "$A_LOW in ALARM (email sent)" || fail "$A_LOW did not alarm"
  wait_alarm "$A_EMPTY" ALARM 420 && pass "$A_EMPTY in ALARM (email sent)" || fail "$A_EMPTY did not alarm"
  info "Evidence: declines by ATM in the app log"
  ssm_run "grep '\"atm withdrawal\"' /var/log/branch-monolith/app.log | grep -c DECLINED; tail -n 3 /var/log/branch-healthcheck/healthcheck.log | jq -c .atm"
  [ "$(alarm_state "$A_STOCK")" = OK ] && pass "$A_STOCK still OK: the app is up, only cash is short" || fail "$A_STOCK is $(alarm_state "$A_STOCK")"
  summary ;;
recover)
  info "Refill every LOW or EMPTY ATM, back to normal traffic"
  ssm_run "$(api /api/atm/refill '{"all_low":true}') | jq -c '[.refilled[] | {atm_id, cash_loaded_inr}]'"
  ssm_run "$(api /api/atm/settings '{"per_minute":60}')"
  wait_alarm "$A_EMPTY" OK 420 && pass "$A_EMPTY back to OK" || fail "$A_EMPTY not OK"
  wait_alarm "$A_LOW" OK 420 && pass "$A_LOW back to OK" || fail "$A_LOW not OK (traffic may have drained another ATM: refill it from the UI)"
  summary ;;
*) die "usage: $0 start|verify|recover" ;;
esac
