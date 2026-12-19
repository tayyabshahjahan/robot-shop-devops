#!/usr/bin/env bash
# BREAK-GLASS deploy: helm upgrade from this laptop, bypassing Argo CD.
#
# The normal path is GitOps: CI commits image tags to
# robot-shop/deploy/environments/dev/values.yaml and Argo CD deploys them.
# Use this only when Argo CD itself is down. It deploys exactly what Git
# describes (the same chart and values files Argo CD uses), so Argo CD finds
# nothing to change when it comes back.
#
# Argo CD's selfHeal would revert any difference, so if you must deploy
# something that is NOT in Git, pause it first:
#   kubectl -n argocd patch application robot-shop --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
#
# Usage:  ./deploy-app.sh
#
# --rollback-on-failure: if a pod never becomes Ready, or the post-deploy smoke
# test fails, Helm restores the previous release.
source "$(dirname "$0")/lib.sh"
require_cluster

CHART="$APP_DIR/deploy/helm/robot-shop"
ENV_VALUES="$APP_DIR/deploy/environments/dev/values.yaml"

ensure_namespace

log "helm upgrade --install robot-shop (values: deploy/environments/dev/values.yaml)"
helm upgrade --install robot-shop "$(native_path "$CHART")" \
  -n "$NAMESPACE" \
  -f "$(native_path "$CHART/values.yaml")" \
  -f "$(native_path "$ENV_VALUES")" \
  --rollback-on-failure \
  --timeout 15m \
  --history-max 10

log "status"
kubectl -n "$NAMESPACE" get pods -o wide
kubectl -n "$NAMESPACE" get externalsecret

lb="$(kubectl -n nginx-ingress get svc nginx-ingress-controller -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
echo
echo "shop: http://${lb:-<nlb pending>}"
