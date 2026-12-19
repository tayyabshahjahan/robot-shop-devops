#!/usr/bin/env bash
# Fills the non-RabbitMQ secret containers Terraform created empty:
#
#   robot-shop/redis-auth   {"password": "..."}       generated here
#   robot-shop/mongodb-uri  {"catalogue": "...", "user": "..."}  from Atlas
#
# Atlas: create two database users in the Atlas console (least privilege), then
# pass their connection strings:
#   catalogue  role "read" on database catalogue
#   user       role "readWrite" on database users
#   CATALOGUE_MONGO_URI='mongodb+srv://catalogue:...@cluster0.x.mongodb.net/catalogue?retryWrites=true&w=majority' \
#   USER_MONGO_URI='mongodb+srv://user:...@cluster0.x.mongodb.net/users?retryWrites=true&w=majority' \
#   ./setup-app-secrets.sh
# The database name in the path matters: each service uses the URI's database.
# Atlas must also allow the NAT gateway IP: terraform output nat_gateway_public_ips
#
# Idempotent: an existing Redis password is kept (rotating it means restarting
# Redis and its clients together), and Atlas URIs are only replaced when given.
source "$(dirname "$0")/lib.sh"

REDIS_SECRET="$(tf_json app_secret_names 'v["redis-auth"]')"
MONGO_SECRET="$(tf_json app_secret_names 'v["mongodb-uri"]')"

log "redis-auth"
if [ -n "$(sm_get "$REDIS_SECRET" password)" ]; then
  echo "already set; keeping it"
else
  sm_put_json "$REDIS_SECRET" "$(json_obj password "$(gen_password)")"
  echo "generated"
fi

log "mongodb-uri"
cur_cat="$(sm_get "$MONGO_SECRET" catalogue)"
cur_usr="$(sm_get "$MONGO_SECRET" user)"
cat_uri="${CATALOGUE_MONGO_URI:-$cur_cat}"
usr_uri="${USER_MONGO_URI:-$cur_usr}"
if [ -z "$cat_uri" ] || [ -z "$usr_uri" ]; then
  die "set CATALOGUE_MONGO_URI and USER_MONGO_URI (see the header of this script)"
fi
case "$cat_uri$usr_uri" in *"<"*|*">"*) die "a Mongo URI still contains a <placeholder>";; esac
if [ "$cat_uri" = "$cur_cat" ] && [ "$usr_uri" = "$cur_usr" ]; then
  echo "unchanged"
else
  sm_put_json "$MONGO_SECRET" "$(json_obj catalogue "$cat_uri" user "$usr_uri")"
  echo "stored"
fi

log "done — External Secrets picks these up within its refresh interval"
echo "to force it now: kubectl -n $NAMESPACE annotate externalsecret --all force-sync=\$(date +%s) --overwrite"
