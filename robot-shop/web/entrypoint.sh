#!/bin/sh
#
# web container entrypoint: render the nginx config from the template, set up
# the optional Instana EUM snippet, then run nginx in the foreground.
#
# POSIX sh (the image is Alpine, which has no bash) and runs as the unprivileged
# nginx user. The only directory written on every start is conf.d, which is an
# emptyDir in Kubernetes so the root filesystem can be read-only.

set -eu

BASE_DIR=/usr/share/nginx/html

# Allow `docker run <image> <cmd>` to run something else, e.g. a shell.
if [ "$#" -gt 0 ]; then
    exec "$@"
fi

# Instana EUM (browser monitoring): opt-in via INSTANA_EUM_KEY + INSTANA_EUM_REPORTING_URL.
# Enabling it rewrites eum.html in the web root, so it needs a writable root
# filesystem. Off (the default), the empty eum.html baked into the image is used.
if [ -n "${INSTANA_EUM_KEY:-}" ] && [ -n "${INSTANA_EUM_REPORTING_URL:-}" ]; then
    echo "Enabling Instana EUM"
    case "$INSTANA_EUM_REPORTING_URL" in
        */) ;;
        *) INSTANA_EUM_REPORTING_URL="${INSTANA_EUM_REPORTING_URL}/" ;;
    esac
    sed -e "s|INSTANA_EUM_KEY|$INSTANA_EUM_KEY|" \
        -e "s|INSTANA_EUM_REPORTING_URL|$INSTANA_EUM_REPORTING_URL|" \
        "$BASE_DIR/eum-tmpl.html" > "$BASE_DIR/eum.html"
else
    echo "EUM not enabled"
fi

# Substitute only the backend host variables. Listing them explicitly matters:
# a bare envsubst would also replace nginx's own $uri, $1, etc. with blanks.
envsubst '${CATALOGUE_HOST} ${USER_HOST} ${CART_HOST} ${SHIPPING_HOST} ${PAYMENT_HOST} ${RATINGS_HOST}' \
    < /etc/nginx/templates/default.conf.template \
    > /etc/nginx/conf.d/default.conf

exec nginx -g 'daemon off;'
