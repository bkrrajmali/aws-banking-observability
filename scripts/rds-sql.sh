#!/usr/bin/env bash
# Run SQL on the RDS instance as the master user, from inside the cluster (RDS is private).
#   scripts/rds-sql.sh "SELECT pid, application_name, state, wait_event FROM pg_stat_activity"
. "$(dirname "$0")/lib.sh"
need kubectl jq aws
[ -n "${1:-}" ] || die 'usage: scripts/rds-sql.sh "<SQL>"'
load_env; kube_ctx
rds_sql "$1"
