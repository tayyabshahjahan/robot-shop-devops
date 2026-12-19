#!/bin/sh
set -eu
. /scripts/redis-common.sh

master="$(current_master)"

# Sentinel refuses to start if the master's hostname does not resolve, and a
# brand-new pod 0 may not be in DNS for a few seconds. Wait for it to answer.
echo "waiting for master $master"
i=0
until [ "$(timeout 3 valkey-cli -h "$master" -p 6379 ping 2>/dev/null)" = "PONG" ]; do
  i=$((i + 1))
  if [ "$i" -ge 60 ]; then echo "master $master not reachable after 120s" >&2; exit 1; fi
  sleep 2
  master="$(current_master)"
done

# Sentinel rewrites its own config file (it records failovers there), so it
# must be writable: /tmp is the pod's emptyDir.
conf=/tmp/sentinel.conf
umask 077
cat > "$conf" <<CONF
port 26379
bind * -::*
protected-mode no
sentinel resolve-hostnames yes
sentinel announce-hostnames yes
sentinel announce-ip $ME
sentinel monitor $MASTER_NAME $master 6379 ${QUORUM:-2}
sentinel auth-pass $MASTER_NAME $REDIS_PASSWORD
sentinel down-after-milliseconds $MASTER_NAME ${DOWN_AFTER_MS:-5000}
sentinel failover-timeout $MASTER_NAME 60000
sentinel parallel-syncs $MASTER_NAME 1
requirepass $REDIS_PASSWORD
sentinel sentinel-pass $REDIS_PASSWORD
CONF

echo "sentinel monitoring $master"
exec valkey-sentinel "$conf"
