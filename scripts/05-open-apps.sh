#!/usr/bin/env bash
# Open both private apps on localhost without exposing anything publicly.
#   EKS gateway  -> http://localhost:8080   (kubectl port-forward)
#   EC2 monolith -> http://localhost:8081   (SSM Session Manager port forwarding)
. "$(dirname "$0")/lib.sh"
need kubectl aws
load_env; kube_ctx
case "${1:-both}" in
  eks)  kubectl -n "$NS" port-forward svc/gateway 8080:80 ;;
  ec2)  aws ssm start-session --target "$INSTANCE_ID" --document-name AWS-StartPortForwardingSession \
          --parameters '{"portNumber":["8080"],"localPortNumber":["8081"]}' ;;
  both)
    kubectl -n "$NS" port-forward svc/gateway 8080:80 >/dev/null 2>&1 & PF=$!
    trap 'kill $PF 2>/dev/null' EXIT
    info "Card checkout app:     http://localhost:8080"
    info "Branch operations app: http://localhost:8081  (Ctrl-C to stop both)"
    aws ssm start-session --target "$INSTANCE_ID" --document-name AWS-StartPortForwardingSession \
      --parameters '{"portNumber":["8080"],"localPortNumber":["8081"]}' ;;
  *) die "usage: $0 [eks|ec2|both]" ;;
esac
