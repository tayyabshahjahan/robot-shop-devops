#!/usr/bin/env bash
# Installs the cluster platform layer that Robot Shop depends on:
#
#   gp3 StorageClass       default storage for PVCs (EBS CSI addon is in Terraform)
#   metrics-server         resource metrics for HPA and `kubectl top`
#   external-secrets       Secrets Manager -> Kubernetes Secrets, via IRSA
#   cert-manager           Let's Encrypt certificates (issuers only if ACME_EMAIL set)
#   nginx-ingress (F5)     the single public entry point, behind an NLB
#   argo-cd                GitOps: deploys robot-shop from Git (pull, not push)
#
# Idempotent: every step is `helm upgrade --install` or `kubectl apply`, so it
# is safe to re-run after a failure or to roll out a version bump.
#
# Usage (from anywhere, with kubectl pointed at the cluster):
#   ACME_EMAIL=you@example.com ./install.sh
#
# Versions are pinned here, not "latest": a platform upgrade should be a
# reviewed diff, never a side effect of re-running a script.
set -euo pipefail

CERT_MANAGER_VERSION="v1.21.3"
EXTERNAL_SECRETS_VERSION="2.15.0"
METRICS_SERVER_VERSION="3.14.0"
NGINX_INGRESS_VERSION="2.9.2"     # F5 NGINX Ingress Controller 5.8.2
ARGO_CD_VERSION="10.20.12"        # Argo CD v3.6.6

# What Argo CD deploys from. Public repository: no credentials needed.
GIT_REPO_URL="${GIT_REPO_URL:-https://github.com/tayyabshahjahan/robot-shop-devops.git}"
GIT_BRANCH="${GIT_BRANCH:-main}"

here="$(cd "$(dirname "$0")" && pwd)"
tf_dir="${TF_DIR:-$here/../infra}"

# python3 on Windows can be the Microsoft Store stub; find one that runs.
PY=""
for c in python3 python; do
  if "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "python 3 is required (used to parse JSON)" >&2; exit 1; }

tf_out() { terraform -chdir="$tf_dir" output -raw "$1"; }
log()    { printf '\n==> %s\n' "$*"; }

log "reading Terraform outputs from $tf_dir"
AWS_REGION="$(tf_out aws_region)"
ESO_ROLE_ARN="$(terraform -chdir="$tf_dir" output -json irsa_role_arns | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["external-secrets"])')"
CLUSTER="$(tf_out eks_cluster_name)"
export AWS_REGION
echo "cluster=$CLUSTER region=$AWS_REGION"

# Refuse to run against the wrong cluster: the current kube context must be the
# one Terraform just built.
ctx_cluster="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}')"
case "$ctx_cluster" in
  *"cluster/$CLUSTER") ;;
  *) echo "kubectl context points at '$ctx_cluster', not cluster/$CLUSTER." >&2
     echo "Run: aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER" >&2
     exit 1 ;;
esac

log "helm repositories"
helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
helm repo add external-secrets https://charts.external-secrets.io --force-update >/dev/null
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server --force-update >/dev/null
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
helm repo update >/dev/null

log "StorageClass gp3 (default)"
kubectl apply -f "$here/manifests/storageclass-gp3.yaml"
# EKS may mark gp2 as default; two defaults make PVC binding ambiguous.
if kubectl get storageclass gp2 >/dev/null 2>&1; then
  kubectl annotate storageclass gp2 storageclass.kubernetes.io/is-default-class=false --overwrite
fi

log "metrics-server $METRICS_SERVER_VERSION"
helm upgrade --install metrics-server metrics-server/metrics-server \
  --version "$METRICS_SERVER_VERSION" -n kube-system \
  -f "$here/values/metrics-server.yaml" --wait

log "external-secrets $EXTERNAL_SECRETS_VERSION"
helm upgrade --install external-secrets external-secrets/external-secrets \
  --version "$EXTERNAL_SECRETS_VERSION" -n external-secrets --create-namespace \
  -f "$here/values/external-secrets.yaml" \
  --set-string "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=$ESO_ROLE_ARN" \
  --wait
envsubst '${AWS_REGION}' < "$here/manifests/cluster-secret-store.yaml" | kubectl apply -f -

log "cert-manager $CERT_MANAGER_VERSION"
helm upgrade --install cert-manager jetstack/cert-manager \
  --version "$CERT_MANAGER_VERSION" -n cert-manager --create-namespace \
  -f "$here/values/cert-manager.yaml" --wait
if [ -n "${ACME_EMAIL:-}" ]; then
  export ACME_EMAIL
  envsubst '${ACME_EMAIL}' < "$here/manifests/cluster-issuers.yaml" | kubectl apply -f -
else
  echo "ACME_EMAIL not set: skipping Let's Encrypt ClusterIssuers (fine until a domain exists)"
fi

log "nginx-ingress $NGINX_INGRESS_VERSION"
helm upgrade --install nginx-ingress oci://ghcr.io/nginx/charts/nginx-ingress \
  --version "$NGINX_INGRESS_VERSION" -n nginx-ingress --create-namespace \
  -f "$here/values/nginx-ingress.yaml" --wait

log "waiting for the NLB hostname"
for _ in $(seq 1 60); do
  lb="$(kubectl -n nginx-ingress get svc nginx-ingress-controller \
        -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [ -n "$lb" ] && break
  sleep 5
done
echo "public entry point: http://${lb:-<not ready yet: kubectl -n nginx-ingress get svc>}"
echo "(NLB DNS can take a few minutes to resolve after creation)"

log "argo-cd $ARGO_CD_VERSION"
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd --create-namespace \
  --version "$ARGO_CD_VERSION" \
  -f "$here/values/argo-cd.yaml" \
  --wait --timeout 10m

log "robot-shop Application ($GIT_REPO_URL @ $GIT_BRANCH)"
# The robot-shop namespace (with its Pod Security labels) must exist first:
# the Application does not create it.
# Same definition as ensure_namespace in scripts/lib.sh.
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: robot-shop
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
YAML
export GIT_REPO_URL GIT_BRANCH
envsubst '${GIT_REPO_URL} ${GIT_BRANCH}' < "$here/manifests/argocd-robot-shop.yaml" | kubectl apply -f -

log "platform ready"
kubectl get storageclass
kubectl get clustersecretstore
kubectl -n argocd get applications
echo
echo "Argo CD UI:  kubectl -n argocd port-forward svc/argocd-server 8443:443  ->  https://localhost:8443"
echo "admin password:  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
