#!/usr/bin/env bash
# On-call practice: break something real, get paged, investigate, fix, get scored.
#
#   scripts/chaos.sh list                 every alarm you can trigger, and how long it takes to fire
#   scripts/chaos.sh break <alarm>        break the thing behind one alarm (e.g. ec2-pg-deadlocks)
#   scripts/chaos.sh random [--all]       game day: break something at random and don't say what
#   scripts/chaos.sh status               which banking-obs alarms are in ALARM right now
#   scripts/chaos.sh check                after you fix it: was it fixed? time to detect and to fix
#   scripts/chaos.sh reveal               what was broken (give up)
#   scripts/chaos.sh undo                 emergency auto-fix of the current fault
#
# You fix it yourself, using the runbook linked in the alarm email (docs/runbooks/<alarm>.md).
# Helpers you will need: scripts/rds-sql.sh "<SQL>" (RDS) and scripts/ec2-shell.sh "<cmd>" (EC2).
. "$(dirname "$0")/lib.sh"
need aws kubectl jq
load_env
STATE_DIR="$BUILD/chaos"; STATE="$STATE_DIR/current.json"; mkdir -p "$STATE_DIR"
export CHAOS_MINUTES="${CHAOS_MINUTES:-40}"

# alarm | minutes until it usually fires | quick (y = in the random pool) | what you will see
CATALOG='
eks-checkout-availability|3|y|customers cannot check out
eks-checkout-latency|3|y|checkout works but is slow
eks-gateway-no-running-pods|3|y|gateway has no pods
eks-orders-no-running-pods|3|y|orders has no pods behind its Service
eks-customers-no-running-pods|3|y|customers pods are not running
eks-catalog-no-running-pods|3|y|catalog pods are not running
eks-inventory-no-running-pods|3|y|inventory pods keep dying
eks-failed-nodes|5|y|a worker node is unhealthy
eks-node-cpu-high|20|n|cluster CPU is saturated
eks-checkout-impact|3|y|composite: checkout down and a service has no pods
ec2-stock-availability|3|y|branch app cannot read its data
ec2-postgres-not-ready|3|y|local PostgreSQL is down
ec2-status-check-failed|5|n|the server stopped responding
ec2-cpu-high|20|n|server CPU pinned
ec2-memory-high|5|y|server memory nearly full
ec2-disk-high|3|y|root disk filling up
ec2-pg-connections|4|y|PostgreSQL connections nearly exhausted
ec2-pg-long-query|5|y|a query has been running for minutes
ec2-pg-cache-hit|6|y|PostgreSQL reading from disk instead of memory
ec2-pg-deadlocks|5|y|transactions deadlocking
ec2-atm-cash-low|8|y|an ATM cassette is running low
ec2-atm-out-of-cash|3|y|an ATM is out of cash
ec2-atm-declines-high|4|y|ATMs are turning customers away
rds-cpu|6|y|RDS CPU saturated
rds-connections|5|y|too many connections to RDS
rds-storage|30|n|RDS disk almost full
rds-read-lat|15|n|RDS reads are slow
rds-write-lat|8|y|RDS writes are slow
rds-memory|8|y|RDS running out of memory
rds-queue-depth|8|y|RDS I/O queue piling up
rds-db-load|5|y|RDS sessions piling up
rds-impacting-eks-checkout|5|y|composite: RDS problem hurting checkout
'
catalog() { grep -v '^$' <<<"$CATALOG"; }
known() { catalog | cut -d'|' -f1 | grep -qx "$1"; }

# ------------------------------------------------------------------ helpers
k() { kubectl -n "$NS" "$@"; }
pg() { echo "runuser -u postgres -- psql -d branchbank -XAtqc \"$1\""; }      # local PostgreSQL as superuser
unit() {  # unit <name> <user|-> <args...>: run chaos_ec2.py as a transient systemd service
  local name="$1" user="$2"; shift 2
  echo "systemctl reset-failed $name 2>/dev/null; systemd-run --unit=$name --description='$name' --property=RuntimeMaxSec=$((CHAOS_MINUTES * 60 + 300)) $( [ "$user" != - ] && echo "--uid=$user" ) --setenv=CHAOS_MINUTES=$CHAOS_MINUTES --property=OOMScoreAdjust=1000 /usr/bin/python3 /opt/branch-monolith/chaos_ec2.py $*"
}
atm_api() { echo "curl -s -X POST -H 'Content-Type: application/json' -d '$2' localhost:8080$1"; }
first_node() { kubectl get nodes -o jsonpath='{.items[0].metadata.name} {.items[0].spec.providerID}'; }
bad_deploy() {  # bad_deploy <svc> <strategic-merge template patch JSON>
  k patch deploy "$1" --type strategic -p "{\"spec\":{\"strategy\":{\"type\":\"Recreate\",\"rollingUpdate\":null},\"template\":$2}}" >/dev/null
}
good_deploy() { k rollout undo deploy/"$1" >/dev/null; k patch deploy "$1" --type strategic -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxUnavailable":0,"maxSurge":1}}}}' >/dev/null; }
rerun_bootstrap() { k delete job db-bootstrap --ignore-not-found >/dev/null; kubectl apply -f "$BUILD/k8s/10-db-bootstrap-job.yaml" >/dev/null; k wait --for=condition=complete job/db-bootstrap --timeout=300s; }
kill_app_sessions() { rds_sql "SELECT pg_terminate_backend(pid), application_name FROM pg_stat_activity WHERE application_name IN ($1)"; }
rds_free_gib() {
  aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name FreeStorageSpace --dimensions "Name=DBInstanceIdentifier,Value=$RDS_ID" \
    --start-time "$(date -u -d '-6 min' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 60 --statistics Minimum \
    --query 'sort_by(Datapoints,&Timestamp)[-1].Minimum' --output text | awk '{printf "%.2f", $1/1073741824}'
}

# "Network maintenance" script that takes the primary interface down: the instance stops answering.
read -r -d '' NIC_DOWN <<'SH' || true
cat > /usr/local/sbin/nic-maintenance.sh <<'X'
#!/bin/bash
sleep 5
ip link set "$(ip -o route get 1.1.1.1 | awk '{print $5}')" down
X
chmod 0755 /usr/local/sbin/nic-maintenance.sh
systemd-run --unit=nic-maintenance /usr/local/sbin/nic-maintenance.sh
SH

# ------------------------------------------------------------------ break
do_break() {
  case "$1" in
  eks-checkout-availability) db_job iam-cleanup-script revoke-stock ;;
  eks-checkout-latency)      k set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS=2.5 >/dev/null ;;
  eks-gateway-no-running-pods) k scale deploy/gateway --replicas=0 >/dev/null ;;
  eks-orders-no-running-pods)  k patch svc orders -p '{"spec":{"selector":{"app":"order"}}}' >/dev/null ;;
  eks-customers-no-running-pods) bad_deploy customers '{"spec":{"nodeSelector":{"workload":"batch"}}}' ;;
  eks-catalog-no-running-pods)   bad_deploy catalog "{\"spec\":{\"containers\":[{\"name\":\"catalog\",\"image\":\"$(tf_out ecr_repository_url):v2.3.1-hotfix\"}]}}" ;;
  eks-inventory-no-running-pods) bad_deploy inventory '{"spec":{"containers":[{"name":"inventory","resources":{"limits":{"memory":"24Mi"},"requests":{"memory":"24Mi"}}}]}}' ;;
  eks-failed-nodes)
    read -r node pid <<<"$(first_node)"; iid="${pid##*/}"
    ssm_run_on "$iid" "systemctl stop kubelet; echo kubelet stopped on \$(hostname)" >/dev/null
    jq -n --arg n "$node" --arg i "$iid" '{node:$n, instance:$i}' > "$STATE_DIR/extra.json" ;;
  eks-node-cpu-high)
    jq -n --arg img "$(app_image)" '{apiVersion:"apps/v1",kind:"Deployment",metadata:{name:"report-generator",namespace:"banking",labels:{app:"report-generator"}},
      spec:{replicas:2,selector:{matchLabels:{app:"report-generator"}},template:{metadata:{labels:{app:"report-generator"}},spec:{
        securityContext:{runAsNonRoot:true,runAsUser:10001,seccompProfile:{type:"RuntimeDefault"}},
        affinity:{podAntiAffinity:{requiredDuringSchedulingIgnoredDuringExecution:[{topologyKey:"kubernetes.io/hostname",labelSelector:{matchLabels:{app:"report-generator"}}}]}},
        containers:[{name:"report-generator",image:$img,command:["python","-c","import multiprocessing as m\ndef b(_):\n  x=0\n  while True: x=(x*31+7)%1000003\nm.Pool(2).map(b,range(2))"],
          resources:{requests:{cpu:"50m",memory:"64Mi"}},securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}}}]}}}}' | kubectl apply -f - >/dev/null ;;
  eks-checkout-impact) k scale deploy/inventory --replicas=0 >/dev/null ;;

  ec2-stock-availability) ssm_run "$(pg "REVOKE ALL ON ALL TABLES IN SCHEMA branch FROM branchapp")" >/dev/null ;;
  ec2-postgres-not-ready)
    ssm_run 'f=$(runuser -u postgres -- psql -XAtqc "SHOW config_file"); cp -n "$f" "$f.bak-chaos"; printf "\n# tuned by perf-script %s\nshared_buffers = 512XB\n" "$(date +%F)" >> "$f"; systemctl restart postgresql || true' >/dev/null ;;
  ec2-status-check-failed) ssm_run "$NIC_DOWN" >/dev/null ;;
  ec2-cpu-high)    ssm_run "$(unit report-builder - cpu)" >/dev/null ;;
  ec2-memory-high) ssm_run "$(unit cache-warmer - memory)" >/dev/null ;;
  ec2-disk-high)
    ssm_run 'read -r size used <<<"$(df --output=size,used -B1 / | tail -1)"; n=$(( size * 88 / 100 - used )); d=/var/lib/pgsql/backups; mkdir -p $d; [ $n -gt 0 ] && fallocate -l $n $d/branchbank_full_$(date +%F).dump; chown -R postgres:postgres $d; df -h /' >/dev/null ;;
  ec2-pg-connections) ssm_run "$(unit batch-sync branchapp connections)" >/dev/null ;;
  ec2-pg-long-query)
    ssm_run "systemctl reset-failed monthly-report 2>/dev/null; systemd-run --unit=monthly-report --uid=branchapp --setenv=PGAPPNAME=monthly-report --property=RuntimeMaxSec=$((CHAOS_MINUTES * 60 + 300)) /usr/bin/psql -h /run/postgresql -d branchbank -c 'SELECT count(*) FROM branch.transactions a, branch.transactions b, branch.transactions c WHERE a.amount_inr > b.amount_inr'" >/dev/null ;;
  ec2-pg-cache-hit)   ssm_run "$(unit analytics-export branchapp cache)" >/dev/null ;;
  ec2-pg-deadlocks)   ssm_run "$(unit interest-posting branchapp deadlocks)" >/dev/null ;;
  ec2-atm-cash-low)
    ssm_run "$(pg "UPDATE branch.atm_cassettes SET notes_loaded = 560 WHERE atm_id = 'ATM-AW-12'"); $(atm_api /api/atm/settings '{"traffic_enabled":true,"per_minute":300,"auto_refill":false}')" >/dev/null ;;
  ec2-atm-out-of-cash)
    ssm_run "$(pg "UPDATE branch.atm_cassettes SET notes_loaded = 0 WHERE atm_id = 'ATM-AW-12'"); $(atm_api /api/atm/settings '{"traffic_enabled":true,"auto_refill":false}')" >/dev/null ;;
  ec2-atm-declines-high)
    ssm_run "$(pg "UPDATE branch.atm_cassettes SET notes_loaded = 0 WHERE atm_id IN ('ATM-AW-10','ATM-AW-11','ATM-AW-12','ATM-AW-17')"); $(atm_api /api/atm/settings '{"traffic_enabled":true,"per_minute":480,"auto_refill":false}')" >/dev/null ;;

  rds-cpu)          db_job month-end-report cpu 3 ;;
  rds-connections)  db_job statement-mailer connections 130 ;;
  rds-write-lat)    db_job bulk-import write-load 12 ;;
  rds-queue-depth)  db_job bulk-import write-load 24 ;;
  rds-memory)       db_job risk-model memory 10 256MB ;;
  rds-read-lat)     db_job fraud-scoring read-load 8 24 ;;
  rds-db-load)      db_job schema-migration lock-payments ;;
  rds-impacting-eks-checkout) db_job schema-migration lock-stock ;;
  rds-storage)
    info "Filling RDS storage in steps (about 30 minutes; it checks FreeStorageSpace between steps so it never fills the disk)"
    for step in $(seq 1 10); do
      free=$(rds_free_gib); info "step $step: free storage ${free} GiB"
      awk -v f="$free" 'BEGIN{exit !(f < 1.9)}' && break
      gib=$(awk -v f="$free" 'BEGIN{g=(f-1.5)/2; if (g < 0.25) g=0.25; printf "%.2f", g}')
      db_job "archive-import" fill "$gib"
      k wait --for=condition=complete job/archive-import --timeout=1800s >/dev/null || warn "archive-import did not complete"
      sleep 180
    done ;;
  *) die "unknown alarm: $1 (see: scripts/chaos.sh list)" ;;
  esac
}

# ------------------------------------------------------------------ undo (emergency auto-fix)
do_undo() {
  case "$1" in
  eks-checkout-availability) rerun_bootstrap ;;
  eks-checkout-latency)      k set env deploy/inventory INVENTORY_SQL_DELAY_SECONDS- >/dev/null ;;
  eks-gateway-no-running-pods) k scale deploy/gateway --replicas=2 ;;
  eks-orders-no-running-pods)  k patch svc orders -p '{"spec":{"selector":{"app":"orders"}}}' ;;
  eks-customers-no-running-pods) good_deploy customers ;;
  eks-catalog-no-running-pods)   good_deploy catalog ;;
  eks-inventory-no-running-pods) good_deploy inventory ;;
  eks-failed-nodes) ssm_run_on "$(jq -r .instance "$STATE_DIR/extra.json")" "systemctl start kubelet; systemctl is-active kubelet" ;;
  eks-node-cpu-high) k delete deploy report-generator --ignore-not-found ;;
  eks-checkout-impact) k scale deploy/inventory --replicas=2 ;;
  ec2-stock-availability) ssm_run "$(pg "GRANT ALL ON ALL TABLES IN SCHEMA branch TO branchapp")" ;;
  ec2-postgres-not-ready) ssm_run 'f=$(ls /var/lib/pgsql/*/postgresql.conf /var/lib/pgsql/*/data/postgresql.conf 2>/dev/null | head -1); sed -i "/tuned by perf-script/d; /shared_buffers = 512XB/d" "$f"; systemctl start postgresql; systemctl is-active postgresql' ;;
  ec2-status-check-failed) aws ec2 reboot-instances --instance-ids "$INSTANCE_ID"; info "rebooting $INSTANCE_ID" ;;
  ec2-cpu-high)    ssm_run "systemctl stop report-builder" ;;
  ec2-memory-high) ssm_run "systemctl stop cache-warmer" ;;
  ec2-disk-high)   ssm_run 'rm -f /var/lib/pgsql/backups/branchbank_full_*.dump; df -h /' ;;
  ec2-pg-connections) ssm_run "systemctl stop batch-sync" ;;
  ec2-pg-long-query)  ssm_run "$(pg "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'monthly-report'"); systemctl stop monthly-report" ;;
  ec2-pg-cache-hit)   ssm_run "systemctl stop analytics-export; $(pg "DROP TABLE IF EXISTS branch.analytics_events")" ;;
  ec2-pg-deadlocks)   ssm_run "systemctl stop interest-posting" ;;
  ec2-atm-*)          ssm_run "$(atm_api /api/atm/refill '{"all_low":true}'); $(atm_api /api/atm/settings '{"per_minute":60}')" ;;
  rds-cpu)          k delete job month-end-report --ignore-not-found; kill_app_sessions "'month-end-report'" ;;
  rds-connections)  k delete job statement-mailer --ignore-not-found ;;
  rds-write-lat|rds-queue-depth) k delete job bulk-import --ignore-not-found; kill_app_sessions "'bulk-import'"; rds_sql "DROP TABLE IF EXISTS chaos.bulk_import" ;;
  rds-memory)       k delete job risk-model --ignore-not-found; kill_app_sessions "'risk-model'" ;;
  rds-read-lat)     k delete job fraud-scoring --ignore-not-found; kill_app_sessions "'fraud-scoring'"; rds_sql "DROP TABLE IF EXISTS chaos.customer_events" ;;
  rds-db-load|rds-impacting-eks-checkout) k delete job schema-migration --ignore-not-found; kill_app_sessions "'schema-migration'" ;;
  rds-storage)      k delete job archive-import --ignore-not-found; rds_sql "DROP TABLE IF EXISTS chaos.archive_2019" ;;
  esac
}

# ------------------------------------------------------------------ commands
start_fault() {  # start_fault <alarm> <secret:0|1>
  local a="$1" secret="$2"
  [ -s "$STATE" ] && [ "$(jq -r .fixed "$STATE")" = false ] && die "a fault is still open ($( [ "$(jq -r .secret "$STATE")" = 1 ] && echo hidden || jq -r .alarm "$STATE")). Fix it and run 'scripts/chaos.sh check', or 'scripts/chaos.sh undo'."
  case "$a" in eks-*) kube_ctx ;; rds-*) kube_ctx ;; esac
  info "$( [ "$secret" = 1 ] && echo "Breaking something…" || echo "Breaking: $a")"
  do_break "$a"
  jq -n --arg a "$a" --argjson s "$secret" --arg t "$(date -u +%FT%TZ)" '{alarm:$a, secret:$s, started:$t, fixed:false}' > "$STATE"
  mins=$(catalog | grep "^$a|" | cut -d'|' -f2)
  echo
  if [ "$secret" = 1 ]; then
    info "Done at $(date +%H:%M). Something in the lab is now broken."
  else
    info "Done at $(date +%H:%M). Expect the email for '$PREFIX-$a' in about $mins minutes."
  fi
  cat <<EOF
  1. Wait for the alarm email (or watch: scripts/chaos.sh status).
  2. Open the runbook linked in the email: docs/runbooks/<alarm>.md
  3. Investigate and fix it yourself.
  4. Run: scripts/chaos.sh check      (scores you once the alarm is back to OK)
EOF
}

history_time() {  # history_time <alarm> <STATE> <since-ISO>: first time the alarm entered STATE after since
  aws cloudwatch describe-alarm-history --alarm-name "$1" --history-item-type StateUpdate --start-date "$3" --max-items 50 --output json \
    | jq -r --arg s "$2" '[.AlarmHistoryItems[] | select(.HistorySummary | test("to " + $s + "$"))] | sort_by(.Timestamp) | .[0].Timestamp // empty'
}
secs() { date -u -d "$1" +%s; }
fmt_dur() { printf '%dm %02ds' $(( $1 / 60 )) $(( $1 % 60 )); }

case "${1:-}" in
list)
  printf '%-30s %-9s %-7s %s\n' ALARM "FIRES IN" RANDOM "WHAT YOU WILL SEE"
  catalog | while IFS='|' read -r a m q d; do printf '%-30s ~%-8s %-7s %s\n' "$a" "${m}m" "$( [ "$q" = y ] && echo yes || echo no)" "$d"; done
  echo; echo "Break one: scripts/chaos.sh break <alarm>    Game day: scripts/chaos.sh random" ;;
break)
  [ -n "${2:-}" ] || die "usage: scripts/chaos.sh break <alarm>   (see: scripts/chaos.sh list)"
  known "$2" || die "unknown alarm: $2 (see: scripts/chaos.sh list)"
  start_fault "$2" 0 ;;
random)
  pool=$(catalog | { [ "${2:-}" = --all ] && cat || grep '|y|'; } | cut -d'|' -f1)
  pick=$(shuf -n1 <<<"$pool" 2>/dev/null || awk -v r="$RANDOM" '{a[NR]=$0} END{print a[r % NR + 1]}' <<<"$pool")
  start_fault "$pick" 1 ;;
status)
  aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" --state-value ALARM --alarm-types MetricAlarm CompositeAlarm \
    --query '[MetricAlarms[].[AlarmName,StateUpdatedTimestamp], CompositeAlarms[].[AlarmName,StateUpdatedTimestamp]][]' --output text \
    | sed 's/^/  ALARM  /' | grep . || info "No banking-obs alarm is in ALARM." ;;
reveal)
  [ -s "$STATE" ] || die "nothing has been broken"
  info "It was: $(jq -r .alarm "$STATE")  (started $(jq -r .started "$STATE"))"
  info "Runbook: docs/runbooks/$(jq -r .alarm "$STATE").md" ;;
undo)
  [ -s "$STATE" ] || die "nothing has been broken"
  a=$(jq -r .alarm "$STATE"); case "$a" in eks-*|rds-*) kube_ctx ;; esac
  info "Auto-fixing $a"; do_undo "$a"
  jq '.fixed=true | .auto=true' "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
  info "Fixed. The alarm returns to OK in a few minutes." ;;
check)
  [ -s "$STATE" ] || die "nothing has been broken"
  a=$(jq -r .alarm "$STATE"); since=$(jq -r .started "$STATE"); name="$PREFIX-$a"
  st=$(alarm_state "$name")
  fired=$(history_time "$name" ALARM "$since"); ok=$( [ -n "$fired" ] && history_time "$name" OK "$fired" || true)
  if [ -z "$fired" ]; then
    warn "The alarm has not fired yet (state: $st). Give it time: scripts/chaos.sh status"; exit 1
  fi
  if [ "$st" != OK ] || [ -z "$ok" ]; then
    info "Alarm $( [ "$(jq -r .secret "$STATE")" = 1 ] && echo "(hidden)" || echo "$name") fired at $fired and is still $st."
    info "Not fixed yet, or not back to OK yet (most alarms need 2-5 healthy minutes). Run check again shortly."; exit 1
  fi
  detect=$(( $(secs "$fired") - $(secs "$since") )); fix=$(( $(secs "$ok") - $(secs "$fired") ))
  jq '.fixed=true' "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
  echo; info "Resolved: $name"
  printf '  time to detect (break -> alarm): %s\n  time to resolve (alarm -> OK):   %s\n' "$(fmt_dur "$detect")" "$(fmt_dur "$fix")"
  [ "$(jq -r '.auto // false' "$STATE")" = true ] && warn "auto-fixed with 'undo': no score"
  echo "$(date -u +%FT%TZ) $a detect=${detect}s resolve=${fix}s" >> "$STATE_DIR/scores.log"
  info "Score history: $STATE_DIR/scores.log" ;;
*) sed -n '2,13p' "$0"; exit 2 ;;
esac
