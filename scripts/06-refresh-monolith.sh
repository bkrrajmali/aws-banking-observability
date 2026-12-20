#!/usr/bin/env bash
# Load the latest monolith code and dummy data onto the running EC2 instance
# through SSM, without recreating or restarting the instance.
#   1. scripts/01-deploy-infra.sh   (uploads changed files in apps/monolith to S3)
#   2. scripts/06-refresh-monolith.sh
. "$(dirname "$0")/lib.sh"
need aws jq
load_env
BUCKET="$(tf_out artifacts_bucket)"
info "Refreshing $INSTANCE_ID from s3://$BUCKET/monolith/"
out=$(ssm_run "set -e
aws s3 cp s3://$BUCKET/monolith/ /opt/branch-monolith/ --recursive --region $AWS_REGION --only-show-errors
chmod 0755 /opt/branch-monolith/branch-healthcheck.sh
sudo -u branchapp psql -v ON_ERROR_STOP=1 -q -d branchbank -f /opt/branch-monolith/seed.sql
systemctl restart branch-monolith
sleep 2
echo accounts=\$(sudo -u branchapp psql -tA -d branchbank -c 'select count(*) from branch.accounts')
echo transactions=\$(sudo -u branchapp psql -tA -d branchbank -c 'select count(*) from branch.transactions')
echo atms=\$(sudo -u branchapp psql -tA -d branchbank -c 'select count(distinct atm_id) from branch.atm_cassettes')
echo atm_status=\$(curl -s localhost:8080/api/atms | jq -c '{counts, settings}')
echo stock=\$(curl -s -o /dev/null -w %{http_code} localhost:8080/stock)")
echo "$out"
[[ "$out" == *"stock=200"* ]] && info "Monolith refreshed. Open it with: scripts/05-open-apps.sh ec2" || die "refresh did not finish cleanly (see output above)"
