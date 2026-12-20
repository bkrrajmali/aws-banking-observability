#!/usr/bin/env bash
# Terraform: VPC, EKS (+ Pod Identity, CloudWatch Observability add-on), RDS, EC2 monolith,
# ECR, SNS, alarms, dashboard, X-Ray sampling rules, saved Logs Insights queries.
. "$(dirname "$0")/lib.sh"
need terraform aws jq
[ -f "$TF_DIR/terraform.tfvars" ] || die "terraform/terraform.tfvars not found: every setting lives there"
grep -Eq '^[[:space:]]*alarm_email[[:space:]]*=[[:space:]]*""' "$TF_DIR/terraform.tfvars" && warn "observability.alarm_email is empty in terraform.tfvars: alarms will not email anyone"
grep -Eq 'public_access_cidrs[[:space:]]*=[[:space:]]*\["0\.0\.0\.0/0"\]' "$TF_DIR/terraform.tfvars" && warn "eks.public_access_cidrs is 0.0.0.0/0 in terraform.tfvars: restrict it to your IP"
terraform -chdir="$TF_DIR" init -upgrade
terraform -chdir="$TF_DIR" apply "$@"
rm -f "$BUILD/outputs.json"
load_env
info "Infrastructure ready. Cluster=$CLUSTER  RDS=$RDS_ID  Monolith=$INSTANCE_ID"
info "Dashboards (one per monitoring scope):"
jq -r '.dashboard_urls.value | to_entries[] | "    \(.key): \(.value)"' "$BUILD/outputs.json"
info "Confirm the 3 SNS subscription emails (eks, ec2, rds) if alarm_email is set."
info "Turning on Application Signals service discovery (one-time per account/region)"
aws application-signals start-discovery --region "$AWS_REGION" 2>/dev/null \
  && info "Application Signals discovery enabled" \
  || warn "Could not call application-signals start-discovery (older AWS CLI?). Enable it once in the console: CloudWatch > Application Signals > Services > Enable."
