#!/bin/sh
# Shared by the valkey-server and sentinel containers of every Redis pod.
#
# Pod names are <statefulset>-<ordinal> and resolve through the headless
# Service, so every member can be addressed by a stable hostname even though
# its IP changes when the pod is rescheduled. Sentinel is configured to use and
# announce hostnames for that reason.
#
# Env: REDIS_PASSWORD, REPLICAS, MASTER_NAME, STATEFULSET, HEADLESS_DOMAIN
#      (empty HEADLESS_DOMAIN = bare hostnames, used by the local compose test)

# HOSTNAME is set by the container runtime (the pod name), not by POSIX sh.
# shellcheck disable=SC3028
: "${HOSTNAME:?HOSTNAME must be set}"
export REDISCLI_AUTH="$REDIS_PASSWORD"   # read by valkey-cli; keeps it out of ps

fqdn() {
  if [ -n "${HEADLESS_DOMAIN:-}" ]; then echo "$1.$HEADLESS_DOMAIN"; else echo "$1"; fi
}

ME="$(fqdn "$HOSTNAME")"

# Ask every Sentinel that answers which pod is the current master.
# Empty output means no Sentinel is up yet: a fresh cluster, or every pod
# restarting at once.
find_master() {
  i=0
  while [ "$i" -lt "$REPLICAS" ]; do
    peer="$(fqdn "$STATEFULSET-$i")"
    if [ "$peer" != "$ME" ]; then
      addr="$(timeout 3 valkey-cli -h "$peer" -p 26379 --raw \
              SENTINEL get-master-addr-by-name "$MASTER_NAME" 2>/dev/null | head -n1)"
      if [ -n "$addr" ]; then echo "$addr"; return 0; fi
    fi
    i=$((i + 1))
  done
  return 0
}

# Current master by Sentinel consensus, or ordinal 0 when nobody knows yet.
#
# Known trade-off: if EVERY pod restarts at once, Sentinel's memory of a
# failover is gone and pod 0 becomes master again even if another pod held
# newer writes. Pods are spread across nodes and zones, and a PDB stops
# voluntary disruptions taking more than one at a time, so this needs a
# simultaneous loss of all three. The data is carts and anonymous counters.
current_master() {
  m="$(find_master)"
  if [ -z "$m" ]; then m="$(fqdn "$STATEFULSET-0")"; fi
  echo "$m"
}
