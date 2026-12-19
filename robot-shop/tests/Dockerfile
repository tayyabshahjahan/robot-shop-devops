#
# smoke - tests/smoke.sh packaged for the cluster.
#
# Runs as an Argo CD PostSync hook (deploy/helm/robot-shop/templates/
# smoke-test.yaml) after every sync: a deploy is only "Synced and Healthy" once
# a real purchase has gone through it. The same script runs against docker
# compose in CI.
#
FROM alpine:3.23

# bash, curl and python3 are all the script needs. Security updates applied.
RUN apk upgrade --no-cache \
 && apk add --no-cache bash curl python3 \
 && adduser -D -u 10001 smoke

COPY --chmod=755 smoke.sh /usr/local/bin/smoke.sh

USER 10001

ENTRYPOINT ["/usr/local/bin/smoke.sh"]
