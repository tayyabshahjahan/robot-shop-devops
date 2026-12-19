#!/usr/bin/env bash
# One-time (and safely repeatable) data setup:
#
#   RDS     cities + ratings schemas, the cities data, and the IAM-authenticated
#           users shipping_svc / ratings_svc — via the db-seed image as a Job.
#   Atlas   catalogue products and demo users — via mongosh as a Job.
#
# Both run inside the cluster: RDS is private, and Atlas allow-lists the NAT
# gateway IP, so the laptop would be refused by both.
#
# Usage:
#   TAG=<image tag> MONGO_SEED_URI='mongodb+srv://seed:...@cluster0.x.mongodb.net/' ./seed-data.sh
# MONGO_SEED_URI is an Atlas user with readWrite on catalogue and users, used
# only here. Skip a part with SKIP_RDS=1 or SKIP_MONGO=1.
#
# Credentials reach the Jobs through temporary Secrets deleted on exit; the
# RDS master password never leaves Secrets Manager otherwise.
source "$(dirname "$0")/lib.sh"
require_cluster
ensure_namespace

cleanup() { kubectl -n "$NAMESPACE" delete secret db-seed-input mongo-seed-input --ignore-not-found >/dev/null 2>&1 || true; }
trap cleanup EXIT

if [ -z "${SKIP_RDS:-}" ]; then
  : "${TAG:?set TAG to the image tag that build-push.sh pushed}"
  REGISTRY="$(tf_out ecr_registry_url)"
  RDS_HOST="$(tf_out rds_address)"
  SHIPPING_USER="$(tf_json rds_iam_db_usernames 'v["shipping"]')"
  RATINGS_USER="$(tf_json rds_iam_db_usernames 'v["ratings"]')"
  master_arn="$(tf_out rds_master_user_secret_arn)"

  log "RDS seed ($RDS_HOST)"
  creds="$(aws secretsmanager get-secret-value --secret-id "$master_arn" --query SecretString --output text)"
  k8s_secret db-seed-input \
    DB_ADMIN_USER "$(printf '%s' "$creds" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["username"])')" \
    DB_ADMIN_PASSWORD "$(printf '%s' "$creds" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["password"])')"
  unset creds

  kubectl -n "$NAMESPACE" delete job db-seed --ignore-not-found >/dev/null
  kubectl -n "$NAMESPACE" apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: db-seed
spec:
  backoffLimit: 1
  ttlSecondsAfterFinished: 3600
  template:
    metadata:
      labels: { app.kubernetes.io/component: setup-job, app.kubernetes.io/name: db-seed }
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
$(restricted_pod 999)
$(job_placement)
      containers:
        - name: seed
          image: $REGISTRY/robot-shop/db-seed:$TAG
$(restricted_container)
          envFrom:
            - secretRef: { name: db-seed-input }
          env:
            - { name: DB_HOST, value: "$RDS_HOST" }
            - { name: SHIPPING_DB_USER, value: "$SHIPPING_USER" }
            - { name: RATINGS_DB_USER, value: "$RATINGS_USER" }
          resources:
            requests: { cpu: 100m, memory: 128Mi }
            limits: { memory: 256Mi }
          volumeMounts: [{ name: tmp, mountPath: /tmp }]
      volumes: [{ name: tmp, emptyDir: {} }]
YAML
  run_job db-seed 900
fi

if [ -z "${SKIP_MONGO:-}" ]; then
  : "${MONGO_SEED_URI:?set MONGO_SEED_URI (Atlas user with readWrite on catalogue and users)}"
  log "Atlas seed"
  k8s_secret mongo-seed-input MONGO_SEED_URI "$MONGO_SEED_URI"
  mongo_dir="$(native_path "$APP_DIR/mongo")"
  kubectl -n "$NAMESPACE" create configmap mongo-seed \
    --from-file=seed.js="$mongo_dir/seed.js" \
    --from-file=catalogue.js="$mongo_dir/catalogue.js" \
    --from-file=users.js="$mongo_dir/users.js" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  kubectl -n "$NAMESPACE" delete job mongo-seed --ignore-not-found >/dev/null
  kubectl -n "$NAMESPACE" apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: mongo-seed
spec:
  backoffLimit: 1
  ttlSecondsAfterFinished: 3600
  template:
    metadata:
      labels: { app.kubernetes.io/component: setup-job, app.kubernetes.io/name: mongo-seed }
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
$(restricted_pod 999)
$(job_placement)
      containers:
        - name: mongosh
          # Same major version as Atlas; only its mongosh client is used.
          image: mongo:8.0
$(restricted_container)
          envFrom:
            - secretRef: { name: mongo-seed-input }
          env:
            - { name: HOME, value: /tmp }   # mongosh writes its history/config here
          command: ["/bin/sh", "-c", 'exec mongosh "\$MONGO_SEED_URI" --quiet --file /seed/seed.js']
          resources:
            requests: { cpu: 100m, memory: 128Mi }
            limits: { memory: 512Mi }
          volumeMounts:
            - { name: seed, mountPath: /seed }
            - { name: tmp, mountPath: /tmp }
      volumes:
        - { name: seed, configMap: { name: mongo-seed } }
        - { name: tmp, emptyDir: {} }
YAML
  run_job mongo-seed 300
  kubectl -n "$NAMESPACE" delete configmap mongo-seed --ignore-not-found >/dev/null
fi

log "done"
