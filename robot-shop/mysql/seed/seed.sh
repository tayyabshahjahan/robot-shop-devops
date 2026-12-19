#!/bin/sh
# Seeds Robot Shop's MySQL data on RDS and creates the IAM-authenticated
# service users. Idempotent: every step checks before it changes anything, so
# the job can be re-run after a failure or on a fresh environment.
#
# Required env:
#   DB_HOST, DB_ADMIN_USER, DB_ADMIN_PASSWORD   master credentials (temporary
#                                               Secret, deleted after the run)
# Optional env:
#   DB_PORT            3306
#   DB_SSL_MODE        VERIFY_IDENTITY (use PREFERRED only for a local test)
#   SHIPPING_DB_USER   shipping_svc    must match rds_iam_db_users in Terraform
#   RATINGS_DB_USER    ratings_svc
#   CREATE_IAM_USERS   true            false for a local MySQL without the
#                                      AWSAuthenticationPlugin
set -eu

: "${DB_HOST:?DB_HOST is required}"
: "${DB_ADMIN_USER:?DB_ADMIN_USER is required}"
: "${DB_ADMIN_PASSWORD:?DB_ADMIN_PASSWORD is required}"
DB_PORT="${DB_PORT:-3306}"
DB_SSL_MODE="${DB_SSL_MODE:-VERIFY_IDENTITY}"
SHIPPING_DB_USER="${SHIPPING_DB_USER:-shipping_svc}"
RATINGS_DB_USER="${RATINGS_DB_USER:-ratings_svc}"
CREATE_IAM_USERS="${CREATE_IAM_USERS:-true}"

# Password via the environment variable the client reads itself, so it never
# appears in the process list (ps) the way -p<password> would.
export MYSQL_PWD="$DB_ADMIN_PASSWORD"

ssl_args="--ssl-mode=$DB_SSL_MODE"
case "$DB_SSL_MODE" in
  VERIFY_CA|VERIFY_IDENTITY) ssl_args="$ssl_args --ssl-ca=/etc/ssl/certs/rds-global-bundle.pem" ;;
esac

sql() {
  # shellcheck disable=SC2086  # ssl_args is intentionally word-split
  mysql --host="$DB_HOST" --port="$DB_PORT" --user="$DB_ADMIN_USER" $ssl_args \
        --batch --skip-column-names "$@"
}

log() { echo "[seed] $*"; }

log "waiting for $DB_HOST:$DB_PORT"
i=0
until sql -e 'SELECT 1' >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 30 ]; then
    log "cannot connect after 30 attempts; last error:"
    sql -e 'SELECT 1'   # prints the real error, then set -e exits
  fi
  sleep 5
done

log "applying schema"
sql < /seed/schema.sql

cities=$(sql -e "SELECT COUNT(*) FROM information_schema.tables
                 WHERE table_schema='cities' AND table_name='cities'")
rows=0
if [ "$cities" = "1" ]; then
  rows=$(sql -e 'SELECT COUNT(*) FROM cities.cities')
fi

if [ "$rows" -gt 0 ]; then
  log "cities already loaded ($rows rows); skipping dump"
else
  # The dump starts each table with DROP TABLE IF EXISTS, which is why it is
  # only ever run against an empty schema.
  log "loading cities dump (this takes a minute)"
  gunzip -c /seed/cities.sql.gz | sql cities
  log "loaded $(sql -e 'SELECT COUNT(*) FROM cities.cities') cities"
fi

if [ "$CREATE_IAM_USERS" = "true" ]; then
  log "ensuring IAM-authenticated users $SHIPPING_DB_USER, $RATINGS_DB_USER"
  # REQUIRE SSL: IAM tokens are bearer credentials valid for 15 minutes, so
  # they must never cross the network in clear text. RDS enforces TLS for the
  # plugin anyway; stating it makes the intent visible in SHOW GRANTS.
  sql <<SQL
CREATE USER IF NOT EXISTS '${SHIPPING_DB_USER}'@'%'
  IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL;
GRANT SELECT ON cities.* TO '${SHIPPING_DB_USER}'@'%';

CREATE USER IF NOT EXISTS '${RATINGS_DB_USER}'@'%'
  IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL;
GRANT SELECT, INSERT, UPDATE ON ratings.* TO '${RATINGS_DB_USER}'@'%';
SQL
  sql -e "SHOW GRANTS FOR '${SHIPPING_DB_USER}'@'%'; SHOW GRANTS FOR '${RATINGS_DB_USER}'@'%';"
else
  log "CREATE_IAM_USERS=false; skipping IAM users"
fi

log "done"
