#!/usr/bin/env bash
# Build the single bankapp image (all five services + jobs) for linux/amd64 and push to ECR.
. "$(dirname "$0")/lib.sh"
need docker aws jq
load_env
REPO="$(tf_out ecr_repository_url)"
TAG="${IMAGE_TAG:-$(date +%Y%m%d%H%M%S)}"
aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "${REPO%%/*}"
docker buildx build --platform linux/amd64 -t "$REPO:$TAG" -t "$REPO:latest" --push "$ROOT/apps/microservices"
echo "$REPO:$TAG" > "$BUILD/image.txt"
info "Pushed $REPO:$TAG"
