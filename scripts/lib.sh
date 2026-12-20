#!/usr/bin/env bash
# Shared helpers. Source from other scripts: . "$(dirname "$0")/lib.sh"
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Git Bash / MSYS2 on Windows: native tools (terraform.exe, docker, kubectl) don't
# understand /c/... paths inside options like -chdir=, so use C:/... form.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*)
    if command -v cygpath >/dev/null 2>&1; then
      ROOT="$(cygpath -m "$ROOT")"
    else
      # /j/some/dir -> J:/some/dir
      ROOT="$(printf '%s' "$ROOT" | sed -E 's#^/([a-zA-Z])/#\U\1:/#')"
    fi
    ;;
esac
TF_DIR="$ROOT/terraform"
BUILD="$ROOT/build"
NS=banking
mkdir -p "$BUILD"

c_red=$'\e[31m'; c_grn=$'\e[32m'; c_ylw=$'\e[33m'; c_blu=$'\e[36m'; c_off=$'\e[0m'
info() { printf '%s==>%s %s\n' "$c_blu" "$c_off" "$*"; }
warn() { printf '%sWARN%s %s\n' "$c_ylw" "$c_off" "$*" >&2; }
die()  { printf '%sERROR%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }

PASS=0; FAIL=0; RESULTS=()
pass() { PASS=$((PASS+1)); RESULTS+=("${c_grn}PASS${c_off} $*"); printf '  %sPASS%s %s\n' "$c_grn" "$c_off" "$*"; }
fail() { FAIL=$((FAIL+1)); RESULTS+=("${c_red}FAIL${c_off} $*"); printf '  %sFAIL%s %s\n' "$c_red" "$c_off" "$*"; }
summary() {
  echo; info "Summary: $PASS passed, $FAIL failed"
  for r in "${RESULTS[@]}"; do printf '  %s\n' "$r"; done
  [ "$FAIL" -eq 0 ]
}

need() { for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"; done; }

# Terraform outputs cached in build/outputs.json (refresh with: rm build/outputs.json)
tf_out() {
  local f="$BUILD/outputs.json"
  [ -s "$f" ] || terraform -chdir="$TF_DIR" output -json > "$f"
  jq -er --arg k "$1" '.[$k].value' "$f"
}

load_env() {
  AWS_REGION="$(tf_out region)"
  export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"
  CLUSTER="$(tf_out cluster_name)"
  PREFIX="$(tf_out alarm_prefix)"
  METRIC_NS="$(tf_out metric_namespace)"
  INSTANCE_ID="$(tf_out monolith_instance_id)"
  RDS_ID="$(tf_out rds_identifier)"
  export CLUSTER PREFIX METRIC_NS INSTANCE_ID RDS_ID
}

kube_ctx() {
  aws eks update-kubeconfig --name "$CLUSTER" --region "$AWS_REGION" --alias "$CLUSTER" >/dev/null
}

# Run an HTTP GET from inside the cluster (from a gateway pod; no extra images needed).
# Prints "<http_status> <latency_ms>" on line 1 and the body on line 2.
incluster_get() {
  local url="$1" rid="${2:-drill-$(date +%s)}"
  kubectl -n "$NS" exec -i deploy/gateway -c gateway -- python - "$url" "$rid" <<'PY'
import sys, time, urllib.request, urllib.error
url, rid = sys.argv[1], sys.argv[2]
t = time.perf_counter()
req = urllib.request.Request(url, headers={"X-Request-ID": rid})
try:
    with urllib.request.urlopen(req, timeout=15) as r:
        code, body = r.status, r.read().decode()
except urllib.error.HTTPError as e:
    code, body = e.code, e.read().decode()
except Exception as e:
    code, body = 0, repr(e)
print(code, round((time.perf_counter() - t) * 1000))
print(body)
PY
}

checkout() { incluster_get "http://gateway.$NS.svc.cluster.local/checkout?order_id=${1:-ORD-1001}" "${2:-drill-$(date +%s)}"; }

# Run a shell command on the EC2 monolith through SSM Run Command and print stdout.
ssm_run() {
  local cmd="$1" cid status
  cid=$(aws ssm send-command --instance-ids "$INSTANCE_ID" --document-name AWS-RunShellScript \
        --comment "banking-obs lab" --parameters "$(jq -cn --arg c "$cmd" '{commands:[$c]}')" \
        --query Command.CommandId --output text)
  for _ in $(seq 1 30); do
    sleep 2
    status=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$INSTANCE_ID" --query Status --output text 2>/dev/null || echo Pending)
    case "$status" in Success|Failed|Cancelled|TimedOut) break ;; esac
  done
  aws ssm get-command-invocation --command-id "$cid" --instance-id "$INSTANCE_ID" --query StandardOutputContent --output text
}

alarm_state() {
  aws cloudwatch describe-alarms --alarm-names "$1" --query 'MetricAlarms[0].StateValue || CompositeAlarms[0].StateValue' --output text
}

# wait_alarm <name> <STATE> [timeout_seconds]
wait_alarm() {
  local name="$1" want="$2" timeout="${3:-420}" t=0 s
  info "waiting up to ${timeout}s for $name -> $want"
  while :; do
    s=$(alarm_state "$name")
    printf '    %3ss  %s = %s\n' "$t" "$name" "$s"
    [ "$s" = "$want" ] && return 0
    [ "$t" -ge "$timeout" ] && return 1
    sleep 20; t=$((t+20))
  done
}

# latest datapoint of a synthetic metric: metric_latest <MetricName> <Application> <Check> <stat>
metric_latest() {
  aws cloudwatch get-metric-statistics --namespace "$METRIC_NS" --metric-name "$1" \
    --dimensions "Name=Application,Value=$2" "Name=Check,Value=$3" \
    --start-time "$(date -u -d '-15 min' +%FT%TZ 2>/dev/null || date -u -v-15M +%FT%TZ)" \
    --end-time "$(date -u +%FT%TZ)" --period 60 --statistics "${4:-Average}" \
    --query "sort_by(Datapoints,&Timestamp)[-1].${4:-Average}" --output text
}
