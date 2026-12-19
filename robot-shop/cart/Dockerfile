#
# cart — Node.js
#
# node:14 (EOL since 2023, ~1.4 GB, root) -> node:24-alpine (current LTS),
# installed from package-lock.json with npm ci for reproducible builds, and run
# as the image's unprivileged "node" user (uid 1000).
#
FROM node:24-alpine

# Apply Alpine security fixes published since the base image was built. The
# image tag stays pinned; this only pulls patch releases of the same packages.
RUN apk upgrade --no-cache

ENV NODE_ENV=production \
    INSTANA_AUTO_PROFILE=true

WORKDIR /opt/server

# Dependencies first so code-only changes reuse this layer.
# --omit=dev: production deps only. Optional native addons of the Instana
# collector are skipped (no compiler in the image); it works without them.
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-fund --no-audit \
 && npm cache clean --force \
 # npm, npx, corepack and yarn are build tools: the service only runs `node`.
 # Removing them drops their bundled dependencies (tar, etc.) and the CVEs
 # those carry, and leaves no package manager in the running container.
 && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
           /opt/yarn-* /usr/local/bin/yarn /usr/local/bin/yarnpkg

COPY server.js redis.js ./

USER node

EXPOSE 8080

CMD ["node", "server.js"]
