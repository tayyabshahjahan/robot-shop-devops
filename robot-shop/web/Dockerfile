#
# web — nginx: serves the static UI and proxies an allowlist of API routes.
#
# nginx:1.21.6 (2022, Debian, root) -> nginx:1.30-alpine (current stable),
# running as the unprivileged nginx user (uid 101).
#
# The Instana nginx tracing build stage was removed: it downloaded a module
# built for exactly nginx 1.21.6, which pinned nginx to that version, and it
# only ran when an Instana agent key was supplied. Browser-side Instana EUM is
# still available via INSTANA_EUM_KEY (see entrypoint.sh).
#
FROM nginx:1.30-alpine

# Apply Alpine security fixes published since the base image was built. The
# image tag stays pinned; this only pulls patch releases of the same packages.
RUN apk upgrade --no-cache

ENV CATALOGUE_HOST=catalogue \
    USER_HOST=user \
    CART_HOST=cart \
    SHIPPING_HOST=shipping \
    PAYMENT_HOST=payment \
    RATINGS_HOST=ratings

# Run as non-root:
#  - drop the `user` directive (only meaningful when started as root);
#  - move the pid file somewhere the nginx user can write;
#  - give that user the two places it writes at runtime: the cache/temp dir
#    and conf.d, where the config is rendered.
# The stock default.conf (a second server on port 80) is removed.
#
# Read-only root filesystem (Kubernetes): only /var/cache/nginx, conf.d and
# /tmp need to be writable, and they hold nothing shipped in the image, so each
# can be an emptyDir. That is why the template lives in /etc/nginx/templates
# and not in conf.d (an emptyDir there would hide it), and why eum.html is
# created here at build time rather than by the entrypoint.
RUN sed -i -e '/^user /d' -e 's#^pid .*#pid /tmp/nginx.pid;#' /etc/nginx/nginx.conf \
 && grep -q '^pid /tmp/nginx.pid;' /etc/nginx/nginx.conf \
 && rm -f /etc/nginx/conf.d/default.conf \
 && mkdir -p /etc/nginx/templates \
 && chown -R nginx:nginx /var/cache/nginx /etc/nginx/conf.d

COPY --chmod=755 entrypoint.sh /entrypoint.sh
COPY default.conf.template /etc/nginx/templates/default.conf.template
COPY static /usr/share/nginx/html
# Cache-busting: stamp a hash of the UI files into every asset and template URL
# (?v=<hash>). A changed file gets a new URL, so browsers can never combine a
# new page with a stylesheet or script cached from an older release.
# pipefail: a failure anywhere in the hashing pipe must fail the build, not
# silently stamp the hash of empty input (busybox ash supports it).
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
WORKDIR /usr/share/nginx/html
RUN v="$(find . -type f \( -name '*.html' -o -name '*.css' -o -name '*.js' \) | sort | xargs cat | md5sum | cut -c1-12)" \
 && sed -i "s/__BUILD__/$v/g" index.html js/controller.js \
 && ! grep -q __BUILD__ index.html js/controller.js \
 && cp empty.html eum.html \
 && chown nginx:nginx eum.html
WORKDIR /

USER nginx

# 8080: public site (the only port the Service/Ingress exposes)
# 8081: internal nginx_status for a metrics exporter
EXPOSE 8080 8081

ENTRYPOINT ["/entrypoint.sh"]
