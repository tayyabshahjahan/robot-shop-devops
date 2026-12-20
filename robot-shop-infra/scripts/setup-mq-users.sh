#!/usr/bin/env bash
# Creates the per-service RabbitMQ users on Amazon MQ and stores their
# credentials in Secrets Manager (robot-shop/mq-*-credentials), where External
# Secrets picks them up for payment and dispatch.
#
# WHY A SCRIPT: Terraform's aws_mq_broker can only create full-access users;
# RabbitMQ's per-vhost permission regexes need the management API. The broker
# is private, so the API is called from a short-lived pod inside the cluster
# (the broker security group allows 443 from the EKS nodes only).
#
# Permissions on vhost "/" (configure / write / read), tested against the code:
#   payment   ^(robot-shop|orders)$  ^(robot-shop|orders)$  ^robot-shop$
#   dispatch  ^(robot-shop|orders)$  ^orders$               ^(robot-shop|orders)$
#   keda      ^$                     ^$                     ^$
#             plus the "monitoring" tag: reads queue depth over the HTTP API.
#             The empty-match permissions are still needed - without any entry
#             for the vhost the API answers 401 "not authorised to access
#             virtual host" - but match no exchange or queue, so keda can
#             neither consume, publish, nor declare anything.
#
# Idempotent: existing passwords are reused, and the API calls are PUTs.
source "$(dirname "$0")/lib.sh"
require_cluster
ensure_namespace

MQ_HOST="$(tf_out mq_host)"
ADMIN_USER="$(tf_out mq_admin_username)"
ADMIN_PASS="$(tf_out mq_admin_password)"
CURL_IMAGE="curlimages/curl:8.24.0"
JOB=mq-setup

declare -A PASS SECRET
for u in payment dispatch keda; do
  SECRET[$u]="$(tf_json mq_secret_names "v['mq-$u-credentials']")"
  PASS[$u]="$(sm_get "${SECRET[$u]}" password)"
  [ -n "${PASS[$u]}" ] || PASS[$u]="$(gen_password)"
done

log "creating users on $MQ_HOST via an in-cluster job"
k8s_secret mq-setup-input \
  ADMIN_USER "$ADMIN_USER" ADMIN_PASS "$ADMIN_PASS" \
  PAYMENT_PASS "${PASS[payment]}" DISPATCH_PASS "${PASS[dispatch]}" KEDA_PASS "${PASS[keda]}"

kubectl -n "$NAMESPACE" delete job "$JOB" --ignore-not-found >/dev/null
kubectl -n "$NAMESPACE" apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB
spec:
  backoffLimit: 2
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels: { app.kubernetes.io/component: setup-job, app.kubernetes.io/name: $JOB }
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
$(restricted_pod 100)
$(job_placement)
      containers:
        - name: curl
          image: $CURL_IMAGE
$(restricted_container)
          envFrom:
            - secretRef: { name: mq-setup-input }
          env:
            - { name: API, value: "https://$MQ_HOST/api" }
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              call() {  # method path json
                code=\$(curl -sS -o /tmp/out -w '%{http_code}' -u "\$ADMIN_USER:\$ADMIN_PASS" \\
                       -H 'content-type: application/json' -X "\$1" "\$API\$2" -d "\$3")
                case "\$code" in 2??) echo "\$1 \$2 -> \$code" ;;
                  *) echo "\$1 \$2 -> \$code: \$(cat /tmp/out)"; exit 1 ;; esac
              }
              call PUT /users/payment  "{\"password\":\"\$PAYMENT_PASS\",\"tags\":\"\"}"
              call PUT /users/dispatch "{\"password\":\"\$DISPATCH_PASS\",\"tags\":\"\"}"
              call PUT /users/keda     "{\"password\":\"\$KEDA_PASS\",\"tags\":\"monitoring\"}"
              call PUT /permissions/%2F/payment  '{"configure":"^(robot-shop|orders)\$","write":"^(robot-shop|orders)\$","read":"^robot-shop\$"}'
              call PUT /permissions/%2F/dispatch '{"configure":"^(robot-shop|orders)\$","write":"^orders\$","read":"^(robot-shop|orders)\$"}'
              call PUT /permissions/%2F/keda     '{"configure":"^\$","write":"^\$","read":"^\$"}'
              echo "users and permissions in place"
          volumeMounts: [{ name: tmp, mountPath: /tmp }]
      volumes: [{ name: tmp, emptyDir: {} }]
YAML

trap 'kubectl -n "$NAMESPACE" delete secret mq-setup-input --ignore-not-found >/dev/null' EXIT
run_job "$JOB" 300

log "storing credentials in Secrets Manager"
for u in payment dispatch keda; do
  sm_put_json "${SECRET[$u]}" "$(json_obj username "$u" password "${PASS[$u]}")"
  echo "${SECRET[$u]}"
done
log "done"
