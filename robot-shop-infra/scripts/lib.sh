#!/usr/bin/env bash
# Shared helpers for the scripts in this directory. Sourced, not run.
#
# Every value that Terraform knows (region, endpoints, ARNs) is read from
# `terraform output`, never typed: a hand-copied ARN is how an IRSA trust
# policy and a ServiceAccount drift apart.

set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${TF_DIR:-$SCRIPTS_DIR/../infra}"
APP_DIR="${APP_DIR:-$SCRIPTS_DIR/../../robot-shop}"
NAMESPACE="${NAMESPACE:-robot-shop}"

log()  { printf '\n==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# python3 on Windows can be the Microsoft Store stub; find one that runs.
PY=""
for c in python3 python; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || die "python 3 is required (used to parse JSON)"

# Path as the native tools see it: on Windows (Git Bash) aws.exe and kubectl.exe
# cannot open /tmp/..., so translate; elsewhere it is unchanged.
native_path() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }

tf_out()  { terraform -chdir="$INFRA_DIR" output -raw "$1"; }
# tf_json <output> <python expression on `v`>, e.g. tf_json irsa_role_arns 'v["shipping"]'
tf_json() { terraform -chdir="$INFRA_DIR" output -json "$1" | "$PY" -c "import json,sys; v=json.load(sys.stdin); print($2)"; }

AWS_REGION="${AWS_REGION:-$(tf_out aws_region)}"
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

# Refuse to act on the wrong cluster: the kube context must be the one
# Terraform built.
require_cluster() {
  local cluster ctx
  cluster="$(tf_out eks_cluster_name)"
  ctx="$(kubectl config view --minify -o jsonpath='{.contexts[0].context.cluster}' 2>/dev/null || true)"
  case "$ctx" in
    *"cluster/$cluster") ;;
    *) die "kubectl context is '$ctx', not cluster/$cluster. Run: aws eks update-kubeconfig --region $AWS_REGION --name $cluster" ;;
  esac
}

# Namespace with the Pod Security "restricted" profile enforced: the API server
# itself rejects any pod that runs as root, keeps capabilities, allows
# privilege escalation or lacks a seccomp profile.
ensure_namespace() {
  kubectl apply -f - <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NAMESPACE
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
YAML
}

# Read one JSON property of a Secrets Manager secret; empty if the secret has
# no value yet (Terraform creates them empty) or lacks the property.
sm_get() {
  local id="$1" prop="$2"
  aws secretsmanager get-secret-value --secret-id "$id" --query SecretString --output text 2>/dev/null \
    | "$PY" -c "import json,sys
try: print(json.load(sys.stdin).get('$prop',''))
except Exception: print('')" || true
}

# Write a JSON object to a Secrets Manager secret. The JSON is passed through a
# private temp file, not the command line, so it never shows in a process list.
sm_put_json() {
  local id="$1" json="$2" f
  f="$(mktemp)"; chmod 600 "$f"
  printf '%s' "$json" > "$f"
  aws secretsmanager put-secret-value --secret-id "$id" --secret-string "file://$(native_path "$f")" >/dev/null
  rm -f "$f"
}

# 32 random alphanumerics: safe in URLs, env vars and every broker's rules.
gen_password() { "$PY" -c 'import secrets,string; a=string.ascii_letters+string.digits; print("".join(secrets.choice(a) for _ in range(32)))'; }

# JSON-encode key/value pairs: json_obj k1 v1 k2 v2 ...
json_obj() { "$PY" -c 'import json,sys; a=sys.argv[1:]; print(json.dumps(dict(zip(a[::2],a[1::2]))))' "$@"; }

# Create a Secret from key=value pairs without putting values on the kubectl
# command line. Usage: k8s_secret <name> KEY1 VALUE1 KEY2 VALUE2 ...
k8s_secret() {
  local name="$1"; shift
  local d; d="$(mktemp -d)"; chmod 700 "$d"
  local args=()
  while [ "$#" -gt 1 ]; do printf '%s' "$2" > "$d/$1"; args+=("--from-file=$1=$(native_path "$d/$1")"); shift 2; done
  kubectl -n "$NAMESPACE" create secret generic "$name" "${args[@]}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  rm -rf "$d"
}

# Run a Job to completion, print its logs, and fail if it failed.
run_job() {
  local name="$1" timeout="${2:-600}"
  if ! kubectl -n "$NAMESPACE" wait --for=condition=complete "job/$name" --timeout="${timeout}s" 2>/dev/null; then
    kubectl -n "$NAMESPACE" logs "job/$name" --all-containers --tail=-1 || true
    die "job $name did not complete (kubectl -n $NAMESPACE describe job/$name)"
  fi
  kubectl -n "$NAMESPACE" logs "job/$name" --all-containers --tail=-1
}

# Pod/container security settings every setup Job uses, to pass the
# namespace's restricted Pod Security profile. $1 = uid.
restricted_pod() {
  cat <<YAML
      securityContext:
        runAsNonRoot: true
        runAsUser: $1
        runAsGroup: $1
        seccompProfile: { type: RuntimeDefault }
YAML
}
restricted_container() {
  cat <<'YAML'
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: [ALL] }
YAML
}
# Setup Jobs land on the Spot pool, labelled so the chart's NetworkPolicy
# "setup-jobs" lets them out to RDS, the broker API and Atlas only.
job_placement() {
  cat <<'YAML'
      nodeSelector: { workload-tier: general }
      tolerations:
        - { key: capacity-type, operator: Equal, value: spot, effect: NoSchedule }
YAML
}
