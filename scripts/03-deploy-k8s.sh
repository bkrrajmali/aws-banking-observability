#!/usr/bin/env bash
# Render and apply the Kubernetes manifests, run the DB bootstrap Job, start the canary.
. "$(dirname "$0")/lib.sh"
need kubectl aws jq envsubst
load_env
kube_ctx
IMAGE="${IMAGE:-$(cat "$BUILD/image.txt" 2>/dev/null || echo "$(tf_out ecr_repository_url):latest")}"
export IMAGE
DB_HOST="$(tf_out rds_endpoint)"; DB_NAME="$(tf_out rds_db_name)"; RDS_SECRET_ARN="$(tf_out rds_master_secret_arn)"
export DB_HOST DB_NAME RDS_SECRET_ARN
export METRIC_NAMESPACE="$METRIC_NS"
OUT="$BUILD/k8s"; rm -rf "$OUT"; mkdir -p "$OUT"
VARS='${AWS_REGION} ${DB_HOST} ${DB_NAME} ${IMAGE} ${RDS_SECRET_ARN} ${METRIC_NAMESPACE}'

info "Waiting for the CloudWatch Observability add-on (Application Signals operator must exist before pods start)"
aws eks wait addon-active --cluster-name "$CLUSTER" --addon-name amazon-cloudwatch-observability
kubectl -n amazon-cloudwatch rollout status deploy/amazon-cloudwatch-observability-controller-manager --timeout=300s \
  || warn "controller deployment not found under the expected name; check: kubectl -n amazon-cloudwatch get deploy"

for f in 00-namespace 01-serviceaccounts 02-configmap 10-db-bootstrap-job 30-checkout-canary-cronjob; do
  envsubst "$VARS" < "$ROOT/k8s/$f.yaml" > "$OUT/$f.yaml"
done
#            svc        db_user        tier       replicas
while read -r SVC DB_USER TIER REPLICAS; do
  export SVC DB_USER TIER REPLICAS
  envsubst "$VARS \${SVC} \${DB_USER} \${TIER} \${REPLICAS}" < "$ROOT/k8s/templates/service.yaml.tpl" > "$OUT/20-$SVC.yaml"
done <<'TABLE'
gateway    none           edge  2
orders     svc_orders     core  2
customers  svc_customers  data  2
catalog    svc_catalog    data  2
inventory  svc_inventory  data  2
TABLE

kubectl apply -f "$OUT/00-namespace.yaml" -f "$OUT/01-serviceaccounts.yaml" -f "$OUT/02-configmap.yaml"

info "Running idempotent DB bootstrap Job"
kubectl -n "$NS" delete job db-bootstrap --ignore-not-found
kubectl apply -f "$OUT/10-db-bootstrap-job.yaml"
if ! kubectl -n "$NS" wait --for=condition=complete job/db-bootstrap --timeout=600s; then
  kubectl -n "$NS" logs job/db-bootstrap --tail=50 || true
  die "db-bootstrap did not complete"
fi
kubectl -n "$NS" logs job/db-bootstrap --tail=3

info "Deploying the five services"
for s in customers catalog inventory orders gateway; do kubectl apply -f "$OUT/20-$s.yaml"; done
for s in customers catalog inventory orders gateway; do kubectl -n "$NS" rollout status "deploy/$s" --timeout=300s; done

kubectl apply -f "$OUT/30-checkout-canary-cronjob.yaml"
info "Done. Open the banking app:  scripts/05-open-apps.sh   |  Validate: scripts/04-validate.sh"
