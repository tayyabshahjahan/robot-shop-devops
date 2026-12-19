#!/bin/sh
set -eu
. /scripts/redis-common.sh

master="$(current_master)"

# Config in a file on the pod's emptyDir rather than on the command line, so
# the password never shows up in the process list.
conf=/tmp/valkey.conf
umask 077
cat > "$conf" <<CONF
port 6379
bind * -::*
protected-mode no
dir /data
appendonly yes
requirepass $REDIS_PASSWORD
masterauth $REDIS_PASSWORD
replica-announce-ip $ME
CONF

if [ "$master" != "$ME" ]; then
  echo "starting as replica of $master"
  echo "replicaof $master 6379" >> "$conf"
else
  echo "starting as master"
fi

exec valkey-server "$conf"
