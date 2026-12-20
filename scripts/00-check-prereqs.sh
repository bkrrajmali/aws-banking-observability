#!/usr/bin/env bash
# Verify local tools and AWS identity before deploying.
. "$(dirname "$0")/lib.sh"
info "Checking tools"
for t in aws terraform kubectl docker jq envsubst curl; do
  if command -v "$t" >/dev/null; then pass "$t: $(command -v "$t")"; else fail "$t not installed"; fi
done
command -v session-manager-plugin >/dev/null && pass "session-manager-plugin" || warn "session-manager-plugin missing (needed for interactive SSM sessions / port forwarding)"
tfv=$(terraform version -json 2>/dev/null | jq -r '.terraform_version' || echo 0)
[ "$(printf '%s\n1.11.0\n' "$tfv" | sort -V | head -1)" = "1.11.0" ] && pass "terraform $tfv >= 1.11" || fail "terraform >= 1.11 required (found $tfv): the rds module uses write-only passwords"
info "Checking terraform/terraform.tfvars"
tfvars="$TF_DIR/terraform.tfvars"
if grep -Eq '^[[:space:]]*alarm_email[[:space:]]*=[[:space:]]*""' "$tfvars"; then warn "observability.alarm_email is empty: no alarm emails will be sent"; else pass "alarm_email set"; fi
if grep -Eq 'public_access_cidrs[[:space:]]*=[[:space:]]*\["0\.0\.0\.0/0"\]' "$tfvars"; then warn "eks.public_access_cidrs is 0.0.0.0/0: restrict it to your IP (curl -s https://checkip.amazonaws.com)"; else pass "EKS API restricted by public_access_cidrs"; fi
git ls-remote --tags https://github.com/bkrrajmali/aws-terraform-modules 2>/dev/null | grep -q 'refs/tags/v1.3.0$' \
  && pass "modules tag v1.3.0 exists" || fail "tag v1.3.0 not found in bkrrajmali/aws-terraform-modules (README section 4.2a)"
docker buildx version >/dev/null 2>&1 && pass "docker buildx" || fail "docker buildx required"
info "Checking AWS identity"
if id=$(aws sts get-caller-identity --output json 2>/dev/null); then
  pass "AWS identity $(jq -r .Arn <<<"$id")"
else
  fail "aws sts get-caller-identity failed (configure credentials)"
fi
region=$(sed -nE 's/^[[:space:]]*region[[:space:]]*=[[:space:]]*"([a-z0-9-]+)".*/\1/p' "$TF_DIR/terraform.tfvars" | head -1)
region="${region:-${AWS_REGION:-ap-south-1}}"
aws ec2 describe-availability-zones --region "$region" --query 'length(AvailabilityZones)' --output text >/dev/null 2>&1 \
  && pass "region $region reachable" || fail "region $region not reachable"
summary
