#!/usr/bin/env bash
# Drill 1 — Inventory scaled to zero. Checkout must fail; the EC2 monolith must stay healthy.
# Usage: drill-1-inventory-down.sh start|verify|recover
. "$(dirname "$0")/../lib.sh"
load_env; kube_ctx
A_AVAIL="$PREFIX-eks-checkout-availability"; A_PODS="$PREFIX-eks-inventory-no-running-pods"
A_EC2="$PREFIX-ec2-stock-availability"; A_COMP="$PREFIX-eks-checkout-impact"
case "${1:-}" in
start)
  info "Baseline"; kubectl -n "$NS" get deploy inventory
  checkout ORD-1001 drill1-before | head -1
  info "Injecting failure: kubectl scale deploy/inventory --replicas=0"
  kubectl -n "$NS" scale deploy/inventory --replicas=0
  kubectl -n "$NS" rollout status deploy/inventory --timeout=60s || true
  info "Next: $0 verify" ;;
verify)
  info "Expected: checkout HTTP 503 with dependency=inventory"
  out=$(checkout ORD-1001 "drill1-$(date +%s)"); echo "$out"
  [[ "$(head -1 <<<"$out")" == 503* ]] && grep -q '"dependency": *"inventory"' <<<"$out" && pass "checkout fails with dependency=inventory" || fail "unexpected checkout result"
  info "Troubleshooting evidence"
  kubectl -n "$NS" get deploy,endpoints inventory
  kubectl -n "$NS" get jobs -l app=checkout-canary --sort-by=.metadata.creationTimestamp | tail -4
  kubectl -n "$NS" logs deploy/orders --since=3m | grep -m3 '"dependency": "inventory"' || true
  wait_alarm "$A_AVAIL" ALARM 420 && pass "$A_AVAIL in ALARM" || fail "$A_AVAIL did not alarm"
  wait_alarm "$A_PODS" ALARM 300 && pass "$A_PODS in ALARM" || fail "$A_PODS did not alarm"
  [ "$(alarm_state "$A_COMP")" = ALARM ] && pass "composite $A_COMP in ALARM" || warn "composite not yet in ALARM"
  info "Isolation: EC2 monolith must be unaffected"
  ssm_run 'curl -s -o /dev/null -w "healthz=%{http_code} " localhost:8080/healthz; curl -s -o /dev/null -w "stock=%{http_code}" localhost:8080/stock'
  echo
  [ "$(alarm_state "$A_EC2")" = OK ] && pass "$A_EC2 still OK" || fail "$A_EC2 is $(alarm_state "$A_EC2")"
  summary ;;
recover)
  kubectl -n "$NS" scale deploy/inventory --replicas=2
  kubectl -n "$NS" rollout status deploy/inventory --timeout=180s
  out=$(checkout ORD-1001 drill1-after); head -1 <<<"$out"
  [[ "$(head -1 <<<"$out")" == 200* ]] && pass "checkout back to 200" || fail "checkout still failing"
  wait_alarm "$A_AVAIL" OK 420 && pass "$A_AVAIL back to OK (SNS sends recovery)" || fail "$A_AVAIL not OK"
  summary ;;
*) die "usage: $0 start|verify|recover" ;;
esac
