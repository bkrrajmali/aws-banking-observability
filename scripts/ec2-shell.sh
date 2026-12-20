#!/usr/bin/env bash
# Run a shell command on the EC2 branch server through SSM (no SSH, no open ports) and print the output.
#   scripts/ec2-shell.sh "systemctl --failed; df -h /"
#   scripts/ec2-shell.sh --node "systemctl status kubelet"     # on an EKS worker node (first one, or NODE=<name>)
. "$(dirname "$0")/lib.sh"
need aws jq
load_env
if [ "${1:-}" = --node ]; then
  need kubectl; kube_ctx; shift
  pid=$(kubectl get node "${NODE:-$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')}" -o jsonpath='{.spec.providerID}')
  target="${pid##*/}"
else
  target="$INSTANCE_ID"
fi
[ -n "${1:-}" ] || die 'usage: scripts/ec2-shell.sh [--node] "<command>"'
ssm_run_on "$target" "$1"
