#!/usr/bin/env bash
# Builds every Robot Shop image (8 services + db-seed) and pushes them to ECR,
# all under ONE tag: the git commit they were built from.
#
# The tag is the commit SHA so that a running pod maps to exactly one commit,
# and a rollback is redeploying an older SHA. Building from a dirty tree is
# refused for the same reason — that image would match no commit. Override
# with TAG=... only for experiments.
#
# Usage: ./build-push.sh            (or SERVICES="cart web" ./build-push.sh)
source "$(dirname "$0")/lib.sh"

SERVICES="${SERVICES:-web catalogue user cart payment shipping ratings dispatch db-seed}"

if [ -z "${TAG:-}" ]; then
  git -C "$APP_DIR" rev-parse --git-dir >/dev/null 2>&1 || die "$APP_DIR is not a git repository; set TAG"
  if [ -n "$(git -C "$APP_DIR" status --porcelain)" ]; then
    die "uncommitted changes in $APP_DIR: commit first (or set TAG for a throwaway build)"
  fi
  TAG="$(git -C "$APP_DIR" rev-parse --short=12 HEAD)"
fi

REGISTRY="$(tf_out ecr_registry_url)"
log "logging in to $REGISTRY"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

for svc in $SERVICES; do
  image="$REGISTRY/robot-shop/$svc:$TAG"
  log "$svc -> $image"
  if [ "$svc" = db-seed ]; then
    # Reuses the dump in mysql/ rather than copying 16 MB into another folder.
    docker build --platform linux/amd64 -f "$APP_DIR/mysql/seed/Dockerfile" -t "$image" "$APP_DIR/mysql"
  else
    docker build --platform linux/amd64 -t "$image" "$APP_DIR/$svc"
  fi
  docker push "$image"
done

log "pushed tag $TAG"
echo "deploy with: TAG=$TAG ./deploy-app.sh"
