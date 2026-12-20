#!/usr/bin/env bash
# Installs the cluster platform layer that Robot Shop depends on:
#
#   gp3 StorageClass       default storage for PVCs (EBS CSI addon is in Terraform)
#   metrics-server         resource metrics for HPA and `kubectl top`
#   kube-prometheus-stack  Prometheus + Grafana (private: kubectl port-forward)
#   keda                   event-driven autoscaling (dispatch on queue depth)
#   karpenter              node autoscaling, plus its NodePools
#   external-secrets       Secrets Manager -> Kubernetes Secrets, via IRSA
#   cert-manager           Let's Encrypt certificates via DNS-01 (issuers only with a domain)
#   external-dns           Route 53 record for the domain -> the current NLB (only with a domain)
#   nginx-ingress (F5)     the single public entry point, behind an NLB
#   argo-cd                GitOps: deploys robot-shop from Git (pull, not push)
#
# Idempotent: every step is `helm upgrade --install` or `kubectl apply`, so it
# is safe to re-run after a failure or to roll out a version bump.
#
# Usage (from anywhere, with kubectl pointed at the cluster):
#   ./install.sh
#
# The domain comes from Terraform (dns_zone_name). Without one, DNS and TLS
# are skipped and the shop is served over HTTP on the NLB hostname.
#
# Versions are pinned here, not "latest": a platform upgrade should be a
# reviewed diff, never a side effect of re-running a script.
set -euo pipefail

CERT_MANAGER_VERSION="v1.21.3"
EXTERNAL_SECRETS_VERSION="2.15.0"
METRICS_SERVER_VERSION="3.14.0"
NGINX_INGRESS_VERSION="2.9.2"     # F5 NGINX Ingress Controller 5.8.2
ARGO_CD_VERSION="10.20.12"        # Argo CD v3.6.6
EXTERNAL_DNS_VERSION="1.24.0"     # ExternalDNS v0.24.0
KUBE_PROMETHEUS_STACK_VERSION="94.5.0"   # Prometheus Operator v0.95
KEDA_VERSION="2.21.1"
KARPENTER_VERSION="1.15.4"        # supports Kubernetes 1.36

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
role_arn() { terraform -chdir="$tf_dir" output -json irsa_role_arns | "$PY" -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$1"; }
DNS_ZONE_NAME="$(tf_out dns_zone_name 2>/dev/null || true)"
DNS_ZONE_ID="$(terraform -chdir="$tf_dir" output -raw dns_zone_id 2>/dev/null | grep -v null || true)"
CERT_MANAGER_ROLE_ARN="$(role_arn cert-manager)"
EXTERNAL_DNS_ROLE_ARN="$(role_arn external-dns)"
KARPENTER_NODE_ROLE="$(tf_out karpenter_node_role_name)"
KARPENTER_QUEUE="$(tf_out karpenter_interruption_queue)"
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
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ --force-update >/dev/null
helm repo add kedacore https://kedacore.github.io/charts --force-update >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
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

log "kube-prometheus-stack $KUBE_PROMETHEUS_STACK_VERSION"
# Before KEDA, Karpenter and nginx-ingress: their ServiceMonitors need the
# Prometheus Operator's CRDs.
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
# Grafana admin password: generated once, never in Git or in the chart's
# well-known default. Read it with the command printed at the end.
if ! kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  "$PY" -c 'import secrets; print(secrets.token_urlsafe(24), end="")' > "$here/.grafana-pass"
  kubectl -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin --from-file=admin-password="$here/.grafana-pass"
  rm -f "$here/.grafana-pass"
fi
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version "$KUBE_PROMETHEUS_STACK_VERSION" -n monitoring \
  -f "$here/values/kube-prometheus-stack.yaml" --wait --timeout 10m
# Dashboards from Git: Grafana's sidecar loads ConfigMaps with this label.
for d in "$here"/dashboards/*.json; do
  kubectl -n monitoring create configmap "grafana-dashboard-$(basename "$d" .json)" \
    --from-file="$d" --dry-run=client -o yaml \
    | kubectl label --local -f - grafana_dashboard=1 -o yaml \
    | kubectl apply -f -
done

log "keda $KEDA_VERSION"
helm upgrade --install keda kedacore/keda \
  --version "$KEDA_VERSION" -n keda --create-namespace \
  -f "$here/values/keda.yaml" --wait

log "karpenter $KARPENTER_VERSION"
# CRDs from their own chart: Helm never upgrades a chart's bundled CRDs, so
# installing them separately is what lets a version bump update them too.
helm upgrade --install karpenter-crd oci://public.ecr.aws/karpenter/karpenter-crd \
  --version "$KARPENTER_VERSION" -n kube-system --wait
helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version "$KARPENTER_VERSION" -n kube-system --skip-crds \
  -f "$here/values/karpenter.yaml" \
  --set "settings.clusterName=$CLUSTER" \
  --set "settings.interruptionQueue=$KARPENTER_QUEUE" \
  --wait
export CLUSTER KARPENTER_NODE_ROLE
envsubst '${CLUSTER} ${KARPENTER_NODE_ROLE}' < "$here/manifests/karpenter-nodepools.yaml" | kubectl apply -f -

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
  -f "$here/values/cert-manager.yaml" \
  --set-string "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=$CERT_MANAGER_ROLE_ARN" \
  --wait
if [ -n "$DNS_ZONE_NAME" ] && [ -n "$DNS_ZONE_ID" ]; then
  export DNS_ZONE_NAME DNS_ZONE_ID
  envsubst '${DNS_ZONE_NAME} ${DNS_ZONE_ID} ${AWS_REGION}' < "$here/manifests/cluster-issuers.yaml" | kubectl apply -f -

  log "external-dns $EXTERNAL_DNS_VERSION ($DNS_ZONE_NAME)"
  helm upgrade --install external-dns external-dns/external-dns \
    --version "$EXTERNAL_DNS_VERSION" -n external-dns --create-namespace \
    -f "$here/values/external-dns.yaml" \
    --set "domainFilters[0]=$DNS_ZONE_NAME" \
    --set-string "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=$EXTERNAL_DNS_ROLE_ARN" \
    --wait
else
  echo "no dns_zone_name in Terraform: skipping Let's Encrypt issuers and ExternalDNS"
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
kubectl get nodepools
kubectl -n argocd get applications
echo
echo "Grafana:     kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80  ->  http://localhost:3000 (user admin)"
echo "password:    kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d"
echo "Argo CD UI:  kubectl -n argocd port-forward svc/argocd-server 8443:443  ->  https://localhost:8443"
echo "admin password:  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
