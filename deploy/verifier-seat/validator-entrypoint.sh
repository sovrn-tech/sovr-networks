#!/bin/bash
# Entrypoint for one validator container of a verifier seat. Runs inside the
# official agent image (bash + coreutils are present; curl/jq are not — that is
# why the network checks live in gate.sh and reach this process as a marker).
#
# 1. Wait until the gate marker exists, records a passing check made AFTER
#    this container started (its fourth line, the pass time, in a later second
#    than the start: a pass from before the start, however recent, does not
#    count — so every start gets a fresh check and nothing starts while the
#    gate is down or failing; the file's mtime is not enough, as a failed
#    pass rewrites the file) and in THIS boot (host boot id), then take a PRIVATE copy of the
#    config snapshot the gate published and check that its sha256 is the one
#    the marker names. The validator runs that private copy and nothing else:
#    it never reads the operator's agent-config.json, so it cannot run bytes
#    the gate did not validate. Docker's restart policy restarts this
#    container directly after a crash or reboot, bypassing depends_on, so this
#    happens on EVERY start; the boot id makes a pre-reboot marker worthless.
# 2. Derive the announce-signer env var from the origin name, so .env holds
#    one key per origin and nothing else.
# 3. Start the validator as a child and WATCH the marker while it runs. The
#    marker must keep naming the hash of the config THIS process loaded: if the
#    gate removes it (an endpoint stopped checking out), it goes stale, or the
#    gate has validated a DIFFERENT config since, stop the validator and exit
#    non-zero. Docker restarts the container, which waits at step 1 and loads
#    the newly validated snapshot.
set -euo pipefail
: "${ORIGIN:?origin chain name}" "${HYP_VALIDATOR_KEY:?}" \
  "${CHECKPOINT_BUCKET:?}" "${CHECKPOINT_REGION:?}" "${CHECKPOINT_FOLDER:?}" "${SIGNER_TYPE:?cosmosKey|hexKey}"
MARK=${GATE_MARKER:-/gate/ok}
PUB=${GATE_CONFIG:-/gate/agent-config.json}        # snapshot published by the gate
RUN_CFG=${RUN_CONFIG:-/tmp/agent-config.validated.json}   # this container's private copy
MAX_AGE=${GATE_MAX_AGE:-900}          # 3 gate intervals: one missed pass is tolerated, two are not
WATCH=${GATE_WATCH_INTERVAL:-60}
KILL_GRACE=${GATE_KILL_GRACE:-10}        # seconds between SIGTERM and SIGKILL on gate loss
# Compose gives each validator its own network namespace, so both use 9090.
# In a Kubernetes pod the two validators share one, so k8s/seat.yaml sets 9091
# for the Base-origin one.
METRICS_PORT=${METRICS_PORT:-9090}
case "$METRICS_PORT" in ''|*[!0-9]*) echo "validator[$ORIGIN]: METRICS_PORT must be a number"; exit 2 ;; esac
# A key with a trailing newline (a key file from an older key script, copied
# byte for byte by `kubectl create secret --from-file`) is refused here by
# name, before the agent fails on it less clearly. The key is never printed.
[[ "$HYP_VALIDATOR_KEY" =~ ^0x[0-9a-fA-F]{64}$ ]] || {
  echo "validator[$ORIGIN]: HYP_VALIDATOR_KEY is not exactly 0x + 64 hex (${#HYP_VALIDATOR_KEY} characters; a trailing newline?)"; exit 2; }
START=$(date +%s)                     # a marker's pass time must postdate this to allow the start

boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown; }

# read_marker: open the marker once and take every field and its mtime from
# that one open file. The gate replaces the marker by rename, so an open file
# is one generation: a pass in between cannot pair one marker's hash with
# another's pass time. Sets M_SUM, M_BOOT, M_PASSED and M_TIME.
read_marker() {
  [ -r "$MARK" ] || return 1
  exec 3< "$MARK" || return 1
  M_TIME=$(stat -L -c %Y /dev/fd/3 2>/dev/null) || M_TIME=
  M_SUM=; M_BOOT=; M_RSUM=; M_PASSED=
  {
    IFS= read -r M_SUM || true
    IFS= read -r M_BOOT || true
    IFS= read -r M_RSUM || true
    IFS= read -r M_PASSED || true
  } <&3
  exec 3<&-
  case "$M_TIME" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

# marker_ok <sha256>: 0 when the marker is present, fresh, from this boot and
# names <sha256> (the config this process loaded). Leaves the snapshot in M_*.
marker_ok() {
  read_marker || { REASON="no marker — see the gate container's log"; return 1; }
  local sum=$M_SUM boot=$M_BOOT age
  age=$(( $(date +%s) - M_TIME ))
  [ "$boot" = "$(boot_id)" ] || { REASON="marker predates this boot"; return 1; }
  [ "$age" -lt "$MAX_AGE" ] || { REASON="marker is ${age}s old (max ${MAX_AGE}s)"; return 1; }
  [ "$sum" = "$1" ] || { REASON="the gate has validated a different config (${sum:0:12}…) than the one loaded (${1:0:12}…)"; return 1; }
  return 0
}

# load_validated: copy the published snapshot privately and accept it only if
# its hash and pass time are from the same valid marker generation. Sets RUN_SUM.
load_validated() {
  [ -r "$MARK" ] && [ -r "$PUB" ] || { REASON="no marker — see the gate container's log"; return 1; }
  cp "$PUB" "$RUN_CFG.tmp" && mv "$RUN_CFG.tmp" "$RUN_CFG" || { REASON="cannot copy the published config"; return 1; }
  RUN_SUM=$(sha256sum "$RUN_CFG" | cut -c1-64)
  marker_ok "$RUN_SUM" || return 1
  # strictly later: both times have whole-second precision, so a pass from
  # the same second as the start may predate it. M_PASSED is from the same
  # open file whose hash marker_ok just checked.
  case "$M_PASSED" in ''|*[!0-9]*) REASON="the marker has no pass time; waiting for the gate's next pass"; return 1 ;; esac
  [ "$M_PASSED" -gt "$START" ] || { REASON="the gate's last passing check predates this start; waiting for its next pass"; return 1; }
}

until load_validated; do
  echo "validator[$ORIGIN]: waiting for the gate ($REASON)"
  sleep 10
done
export CONFIG_FILES="$RUN_CFG"

upper=$(printf '%s' "$ORIGIN" | tr '[:lower:]-' '[:upper:]_')
export "HYP_CHAINS_${upper}_SIGNER_KEY=${HYP_VALIDATOR_KEY}"
export HYP_VALIDATOR_TYPE=hexKey

set -- /app/validator \
  --originChainName "$ORIGIN" \
  --db /data/validator-db \
  --checkpointSyncer.type s3 \
  --checkpointSyncer.bucket "$CHECKPOINT_BUCKET" \
  --checkpointSyncer.region "$CHECKPOINT_REGION" \
  --checkpointSyncer.folder "$CHECKPOINT_FOLDER" \
  --chains."$ORIGIN".signer.type "$SIGNER_TYPE" \
  --metrics-port "$METRICS_PORT"
if [ -n "${SIGNER_PREFIX:-}" ]; then set -- "$@" --chains."$ORIGIN".signer.prefix "$SIGNER_PREFIX"; fi

echo "validator[$ORIGIN]: gate ok; starting with validated config ${RUN_SUM:0:12}…"
"$@" &
pid=$!
trap 'echo "validator[$ORIGIN]: stop requested"; kill -TERM "$pid" 2>/dev/null; wait "$pid"; exit 0' TERM INT

while kill -0 "$pid" 2>/dev/null; do
  sleep "$WATCH" &
  wait $! || true
  kill -0 "$pid" 2>/dev/null || break
  if ! marker_ok "$RUN_SUM"; then
    echo "validator[$ORIGIN]: GATE LOST ($REASON) — stopping the validator; it restarts only when the gate passes again"
    kill -TERM "$pid" 2>/dev/null
    # A validator that ignores SIGTERM or hangs in shutdown must not keep
    # signing on a revoked config: SIGKILL after the grace period.
    waited=0
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$KILL_GRACE" ]; do sleep 1; waited=$((waited + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      echo "validator[$ORIGIN]: still running after ${KILL_GRACE}s — SIGKILL"
      kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" || true
    exit 1
  fi
done
wait "$pid"
