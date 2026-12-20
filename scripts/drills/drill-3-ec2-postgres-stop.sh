#!/usr/bin/env bash
# Drill 3 — stop local PostgreSQL on the EC2 monolith. /healthz 200, /stock 503, EKS unaffected.
# Usage: drill-3-ec2-postgres-stop.sh start|verify|recover
. "$(dirname "$0")/../lib.sh"
load_env; kube_ctx
A_STOCK="$PREFIX-ec2-stock-availability"; A_PG="$PREFIX-ec2-postgres-not-ready"; A_EKS="$PREFIX-eks-checkout-availability"
probe='echo "healthz=$(curl -s -o /dev/null -w %{http_code} localhost:8080/healthz) stock=$(curl -s -o /dev/null -w %{http_code} localhost:8080/stock) pg=$(systemctl is-active postgresql) app=$(systemctl is-active branch-monolith)"; pg_isready -h /run/postgresql'
case "${1:-}" in
start)
  info "Baseline"; ssm_run "$probe"
  info "Injecting failure: sudo systemctl stop postgresql"
  ssm_run 'systemctl stop postgresql && systemctl is-active postgresql || true'
  info "Next: $0 verify" ;;
verify)
  res=$(ssm_run "$probe"); echo "$res"
  [[ "$res" == *healthz=200* ]] && pass "/healthz still 200 (process alive)" || fail "/healthz not 200"
  [[ "$res" == *stock=503* ]] && pass "/stock returns 503" || fail "/stock not 503"
  [[ "$res" == *app=active* ]] && pass "branch-monolith.service still active (Wants=, not Requires=)" || fail "app stopped too"
  info "Troubleshooting evidence (journal + healthcheck log)"
  ssm_run 'journalctl -u postgresql -n 5 --no-pager; tail -n 2 /var/log/branch-healthcheck/healthcheck.log; tail -n 2 /var/log/branch-monolith/app.log'
  wait_alarm "$A_STOCK" ALARM 420 && pass "$A_STOCK in ALARM" || fail "$A_STOCK did not alarm"
  wait_alarm "$A_PG" ALARM 240 && pass "$A_PG in ALARM" || fail "$A_PG did not alarm"
  info "Isolation: EKS checkout must be unaffected"
  line=$(checkout ORD-1001 drill3-eks | head -1); echo "$line"
  [[ "$line" == 200* ]] && pass "EKS checkout still 200" || fail "EKS checkout $line"
  [ "$(alarm_state "$A_EKS")" = OK ] && pass "$A_EKS still OK" || fail "$A_EKS is $(alarm_state "$A_EKS")"
  summary ;;
recover)
  ssm_run 'systemctl start postgresql; sleep 2; pg_isready -h /run/postgresql; curl -s -o /dev/null -w "stock=%{http_code}\n" localhost:8080/stock'
  wait_alarm "$A_STOCK" OK 420 && pass "$A_STOCK back to OK" || fail "$A_STOCK not OK"
  wait_alarm "$A_PG" OK 240 && pass "$A_PG back to OK" || fail "$A_PG not OK"
  summary ;;
*) die "usage: $0 start|verify|recover" ;;
esac
