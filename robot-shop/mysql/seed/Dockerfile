# One-shot seed image for Amazon RDS (MySQL 8.0). Run as a Kubernetes Job —
# see robot-shop-infra/scripts/seed-rds.sh. Not used by local compose, where
# the mysql image's own init scripts do the same job.
#
# Build from the mysql/ directory so the existing dump is reused, not copied:
#   docker build -f mysql/seed/Dockerfile -t robot-shop/db-seed mysql
#
# mysql:8.0 rather than a slim MariaDB client: it is the exact client of the
# server version on RDS, so auth plugins and TLS behave identically.
FROM mysql:8.0

# The job only runs the mysql client. Remove what it never uses and that brings
# its own CVEs - gosu (the server entrypoint's privilege helper, built with an
# old Go) and MySQL Shell (bundles a Python runtime) - then apply OS fixes.
RUN microdnf remove -y mysql-shell \
 && rm -f /usr/local/bin/gosu \
 && microdnf update -y \
 && microdnf clean all

# RDS CA bundle, so the admin connection verifies the server certificate
# (--ssl-mode=VERIFY_IDENTITY) instead of trusting whatever answers.
ADD --chmod=644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /etc/ssl/certs/rds-global-bundle.pem

COPY scripts/10-dump.sql.gz /seed/cities.sql.gz
COPY --chmod=644 seed/schema.sql /seed/schema.sql
COPY --chmod=755 seed/seed.sh /seed/seed.sh

# Same non-root user the mysql image already defines; the job only needs to
# read /seed and talk to the network.
USER mysql
ENTRYPOINT ["/seed/seed.sh"]
