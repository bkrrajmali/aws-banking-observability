#!/usr/bin/env bash
# Remove everything this lab created.
. "$(dirname "$0")/lib.sh"
need terraform aws kubectl jq
if load_env 2>/dev/null; then
  info "Deleting Kubernetes namespace (pods, CronJob) so nothing writes metrics/logs during destroy"
  kube_ctx 2>/dev/null && kubectl delete namespace "$NS" --ignore-not-found --wait=true --timeout=180s || warn "namespace delete skipped"
fi
info "terraform destroy"
terraform -chdir="$TF_DIR" destroy "$@"
info "Cleaning log groups created at runtime by agents (not managed by Terraform)"
for prefix in "/aws/containerinsights/${CLUSTER:-banking-obs-eks}" "/aws/eks/${CLUSTER:-banking-obs-eks}"; do
  for lg in $(aws logs describe-log-groups --log-group-name-prefix "$prefix" --query 'logGroups[].logGroupName' --output text 2>/dev/null); do
    aws logs delete-log-group --log-group-name "$lg" && echo "  deleted $lg"
  done
done
warn "Left in place on purpose (account-wide, may be shared): /aws/application-signals/data, RDSOSMetrics, Application Signals discovery."
warn "If this is a dedicated sandbox, remove them with:"
echo "  aws logs delete-log-group --log-group-name /aws/application-signals/data"
echo "  aws logs delete-log-group --log-group-name RDSOSMetrics"
rm -rf "$BUILD"
info "Teardown complete. Verify nothing billable remains:"
echo "  aws resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=banking-obs --query 'ResourceTagMappingList[].ResourceARN'"
