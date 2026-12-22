#!/usr/bin/env bash
# Runs redis-server and redis-sentinel in one container.
#   1. Renders the config templates into /data/conf on first start only.
#   2. Rejoins as a replica if a failover happened while this node was away.
#   3. Starts both processes, forwards signals, and exits if either one dies,
#      so that Docker's restart policy can recover the node.
set -Eeuo pipefail

TEMPLATE_DIR=/etc/redis-lab/templates
CONF_DIR=/data/conf
REDIS_CONF=$CONF_DIR/redis.conf
SENTINEL_CONF=$CONF_DIR/sentinel.conf

log() { printf '[entrypoint] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

: "${NODE_IP:?NODE_IP is required}"
: "${INITIAL_PRIMARY_IP:?INITIAL_PRIMARY_IP is required}"
: "${REDIS_PASSWORD:?REDIS_PASSWORD is required}"
: "${MASTER_NAME:=mymaster}"
: "${SENTINEL_PEERS:=}"
export NODE_IP INITIAL_PRIMARY_IP REDIS_PASSWORD MASTER_NAME

case $REDIS_PASSWORD in
  *[[:space:]\"\\]*) die "REDIS_PASSWORD must not contain spaces, double quotes or backslashes" ;;
esac

# render <template> <target>: write to a temp file, then move it into place, so
# an interrupted start never leaves a half-written config behind.
render() {
  # shellcheck disable=SC2016  # envsubst needs the literal variable names
  envsubst '${NODE_IP} ${INITIAL_PRIMARY_IP} ${REDIS_PASSWORD} ${MASTER_NAME}' <"$1" >"$2.tmp"
  if [[ ${3:-} ]]; then printf '%s\n' "$3" >>"$2.tmp"; fi
  mv "$2.tmp" "$2"
}

umask 077
mkdir -p "$CONF_DIR" /data/redis /data/sentinel

if [[ ! -s $REDIS_CONF ]]; then
  role_line=
  if [[ $NODE_IP != "$INITIAL_PRIMARY_IP" ]]; then
    role_line="replicaof $INITIAL_PRIMARY_IP 6379"
  fi
  render "$TEMPLATE_DIR/redis.conf" "$REDIS_CONF" "$role_line"
  log "rendered $REDIS_CONF (${role_line:-initial primary})"
else
  log "keeping existing $REDIS_CONF"
fi

if [[ ! -s $SENTINEL_CONF ]]; then
  render "$TEMPLATE_DIR/sentinel.conf" "$SENTINEL_CONF"
  log "rendered $SENTINEL_CONF"
else
  log "keeping existing $SENTINEL_CONF"
fi

# If a peer Sentinel has seen a newer failover than this node has, start as a
# replica of the primary it reports. Without this, a returning old primary would
# act as a second primary until Sentinel demotes it. Comparing epochs means that
# a peer with older information is ignored.
follow_newer_primary() {
  local best_epoch best_ip='' peer ip epoch
  best_epoch=$(awk -v m="$MASTER_NAME" \
    '$1=="sentinel" && $2=="config-epoch" && $3==m {e=$4} END {print e+0}' "$SENTINEL_CONF")

  for peer in $SENTINEL_PEERS; do
    read -r ip epoch < <(
      timeout 2 redis-cli -h "$peer" -p 26379 --raw sentinel master "$MASTER_NAME" 2>/dev/null |
        awk 'NR%2 {k=$0; next} {v[k]=$0} END {print v["ip"], v["config-epoch"]}'
    ) || true
    if [[ $ip =~ ^[0-9.]+$ && $epoch =~ ^[0-9]+$ ]] && ((epoch > best_epoch)); then
      best_epoch=$epoch
      best_ip=$ip
    fi
  done

  if [[ -n $best_ip && $best_ip != "$NODE_IP" ]]; then
    log "failover epoch $best_epoch is newer than ours: starting as a replica of $best_ip"
    sed '/^replicaof /d' "$REDIS_CONF" >"$REDIS_CONF.tmp"
    printf 'replicaof %s 6379\n' "$best_ip" >>"$REDIS_CONF.tmp"
    mv "$REDIS_CONF.tmp" "$REDIS_CONF"
  fi
}
follow_newer_primary

redis_pid=
sentinel_pid=

# Stop Sentinel first so it does not react to the local Redis going away.
# Redis then gets SIGTERM, saves its data and exits.
stop_all() {
  trap '' TERM INT
  if [[ $sentinel_pid ]]; then
    kill -TERM "$sentinel_pid" 2>/dev/null || true
    wait "$sentinel_pid" 2>/dev/null || true
  fi
  if [[ $redis_pid ]]; then
    kill -TERM "$redis_pid" 2>/dev/null || true
    wait "$redis_pid" 2>/dev/null || true
  fi
}
on_signal() {
  log "stop signal received, shutting down"
  stop_all
  log "shutdown complete"
  exit 0
}
trap on_signal TERM INT

log "starting redis-server on $NODE_IP:6379"
redis-server "$REDIS_CONF" &
redis_pid=$!

log "starting redis-sentinel on $NODE_IP:26379"
redis-sentinel "$SENTINEL_CONF" &
sentinel_pid=$!

status=0
wait -n "$redis_pid" "$sentinel_pid" || status=$?
log "a process exited unexpectedly (status $status), stopping the container"
stop_all
exit 1
