#!/bin/sh
# Chain-identity and configuration gate for one verifier seat (README §7,
# trigger 7a), run as the `gate` service: a loop that validates the
# EFFECTIVE configuration the agents will run — every rpcUrls / grpcUrls /
# restUrls entry under the two chains in agent-config.json, never a separate
# URL from .env, and every address and finality setting against the pinned
# values in pins.sh — and publishes a marker the validators require before
# they start AND keep checking while they run (validator-entrypoint.sh).
#
# Each pass copies agent-config.json to an immutable snapshot and validates
# THAT. On success the snapshot itself is published next to the marker
# ($GATE_CONFIG), and it is the only config a validator ever loads: the
# validators do not mount the operator's file at all, so a validator can never
# run bytes the gate did not check.
#
# What a pass checks (any failure removes the marker):
#   - the file is one JSON object whose only top-level key is `chains`, with
#     no duplicate keys and no two keys that the agent would read as one. The
#     agent re-cases every config key to "flat" case (lowercase, no `_`, `-`
#     or space): `merkleTreeHook`, `merkle_tree_hook` and `MERKLETREEHOOK` are
#     one key to it. The gate reads the file the same way and refuses a file
#     in which two spellings collide;
#   - both chains: protocol, domain id, chain id, mailbox, merkle tree hook and
#     validator announce equal pins.sh for this network (a checkpoint binds
#     the merkle tree hook address, so a wrong one makes the seat sign another
#     contract's messages); blocks.reorgPeriod is the governance value (SOVR 1,
#     Base "finalized"; the image's built-in Base default is 10); no
#     customRpcUrls/customGrpcUrls override;
#   - SOVR: every RPC, gRPC and REST endpoint serves $SOVR_CHAIN_ID; every
#     REST endpoint shows the pinned mailbox with the SOVR domain and the
#     pinned merkle tree hook as its required hook, and that hook on that
#     mailbox;
#   - Base: every RPC serves the pinned chain id; on each, the pinned mailbox
#     reports the Base domain, and the pinned merkle tree hook and validator
#     announce both report the pinned mailbox. A contract can lie in a view
#     call, so these reads add to the pins and never replace them. Each RPC
#     must also serve the validator's data path: eth_getBlockByNumber
#     "finalized" (the reorgPeriod above) with a finalized block no older than
#     GATE_BASE_FINALIZED_MAX_AGE seconds (default 3600; Base and Base Sepolia
#     run 15-25 min behind the head), and eth_getLogs on the pinned merkle tree
#     hook over the agent's own indexing range: the last index.chunk + 1
#     finalized blocks (the validator indexes its InsertedIntoTree logs in
#     chunks of that size; index.chunk must be set explicitly for Base, 1 to
#     100000). A provider that errors, rate-limits, caps the block range below
#     the chunk (Alchemy's free tier: 10 blocks) or lacks the tag fails the
#     gate here instead of failing the validator later;
#   - relayer mode only (RELAYER_CONFIG_FILE set; the in-cluster relayer):
#     relayer-config.json relays exactly the two chains, refuses local
#     checkpoint syncers, sets nothing under `chains` but the signer, and its
#     whitelist is exactly the bridge route in both directions (the SOVR
#     collateral token <-> the Base router, pins.sh).
# It also WARNS, without failing, when the data sources look shared: a public
# Sovren gateway among the SOVR endpoints, every SOVR RPC on
# one host, and on sovr-1 fewer than two Base RPCs or Base not in `quorum`
# mode. README §4 states the independence requirement.
#
# The marker is four lines: the sha256 of the published agent-config
# snapshot, the host's boot id (/proc/sys/kernel/random/boot_id — shared by
# every container on the host, new on every reboot, so a marker from before a
# reboot is never accepted), the sha256 of the published relayer-config
# snapshot (empty unless in relayer mode), and the time (Unix seconds) of the
# passing pass that wrote it. A starting validator requires that time, not
# the file's mtime, to be after its own start: the mtime only shows the gate
# is alive, and a failed pass rewrites the file without a new check.
#
#   marker present + fresh + this boot + for the config it is running -> validators start / keep running
#   GATE_FAIL_THRESHOLD passes in a row fail                        -> marker removed -> validators stop
#
# One failed pass does not stop the validators: a public RPC that answers
# wrongly once (a stale "finalized" block, a 429, one bad eth_call) would
# otherwise stop every agent behind the gate. While the failed passes in a row
# are fewer than GATE_FAIL_THRESHOLD (default 3; 1 = stop on the first
# failure), the marker is kept byte for byte, still naming only the last
# config that passed and the time of that pass, and rewritten so its age keeps
# proving the gate is alive (the validators stop on a stale marker). A
# validator already running keeps running; one that starts meanwhile waits,
# as the kept pass time is from before its start. Reaching the threshold
# removes the marker, and only a passing pass publishes one again. A pass
# resets the count. The cost is a longer window: a running seat keeps signing
# for up to (GATE_FAIL_THRESHOLD - 1) x GATE_INTERVAL after its first failed
# pass, plus the validators' watch interval.
#
# Re-runs every GATE_INTERVAL seconds. GATE_ONCE=1 runs one pass and exits 0
# (pass) or 1 (fail), for tests and one-off checks. Needs only the two chain
# names and the SOVR chain id; it never sees a key or a bucket credential.
# Its log names an endpoint by its list position and host[:port] only, never
# the full URL: a provider key in the path, query or userinfo stays out of it.
set -euf
SEAT_DIR=${SEAT_DIR:-$(dirname "$0")}
# shellcheck source-path=SCRIPTDIR source=pins.sh
. "$SEAT_DIR/pins.sh"
CFG=${CONFIG_FILE:-/config/agent-config.json}
MARK=${GATE_MARKER:-/gate/ok}
PUB=${GATE_CONFIG:-/gate/agent-config.json}
RCFG=${RELAYER_CONFIG_FILE:-}
RPUB=${GATE_RELAYER_CONFIG:-/gate/relayer-config.json}
INTERVAL=${GATE_INTERVAL:-300}
FIN_MAX_AGE=${GATE_BASE_FINALIZED_MAX_AGE:-3600}
FAIL_THRESHOLD=${GATE_FAIL_THRESHOLD:-3}
WORK=${GATE_WORKDIR:-/tmp}
SNAP=$WORK/agent-config.checked.json
RSNAP=$WORK/relayer-config.checked.json
NORM=$WORK/agent-config.flat.json
RNORM=$WORK/relayer-config.flat.json

: "${SOVR_CHAIN_NAME:?}" "${BASE_CHAIN_NAME:?}" "${SOVR_CHAIN_ID:?}"
pins_select || { echo "GATE: no pinned values for SOVR_CHAIN_ID='$SOVR_CHAIN_ID' (pins.sh knows sovr-1 and test-sovr-1)" >&2; exit 1; }
# The agent looks chains up by their flat-cased name; a name that is not
# already flat could be one key to the agent and another to the gate.
for n in "$SOVR_CHAIN_NAME" "$BASE_CHAIN_NAME"; do
  case "$n" in ""|*[!abcdefghijklmnopqrstuvwxyz0123456789]*) echo "GATE: chain name '$n' must be lowercase letters and digits only" >&2; exit 1 ;; esac
done
# curl, jq and grpcurl are baked into the gate image by digest (Dockerfile.gate);
# nothing is installed at run time.
for t in curl jq grpcurl; do command -v "$t" >/dev/null || { echo "GATE: $t missing — run this script in the image built from Dockerfile.gate" >&2; exit 1; }; done
case "$FIN_MAX_AGE" in ""|*[!0-9]*) echo "GATE: GATE_BASE_FINALIZED_MAX_AGE='$FIN_MAX_AGE' must be a number of seconds" >&2; exit 1 ;; esac
case "$FAIL_THRESHOLD" in ""|0*|*[!0-9]*) echo "GATE: GATE_FAIL_THRESHOLD='$FAIL_THRESHOLD' must be a whole number from 1 (1 = stop on the first failed pass)" >&2; exit 1 ;; esac

log() { echo "GATE $(date -u +%FT%TZ) $*"; }
boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown; }
lc() { printf '%s' "$1" | tr 'A-F' 'a-f'; }
# ep <url>: host[:port] only, for the log. Drops the scheme, userinfo, path,
# query and fragment; anything that is then not a plain host[:port] prints as
# <redacted>, so a key in an unusual spot never reaches the log.
ep() {
  ep_r=${1#*://}; ep_h=${ep_r%%[/?#]*}
  case "$ep_h" in
    *@*) ep_h=${ep_h##*@} ;;
    *) case "$ep_r" in *@*) ep_h= ;; esac ;;   # an '@' past the host: userinfo with a '/' in it, or a query; print neither
  esac
  case "$ep_h" in
    ""|*[!A-Za-z0-9.:-]*|*:*:*) printf '<redacted>' ;;
    *) printf '%s' "$ep_h" ;;
  esac
}
host_of() { h=$(ep "$1"); printf '%s' "${h%:*}"; }

# The agent's key normalisation: the hyperlane-base settings loader passes
# every config file through CaseAdapter(Case::Flat).
FLAT='def flat: ascii_downcase | gsub("[-_ ]"; "");'

# well_formed <file> <label>: one JSON object, no duplicate keys, no two keys
# that collide once flat-cased.
well_formed() {
  jq -e 'type == "object"' "$1" >/dev/null 2>&1 || { log "FAIL: $2 is not a JSON object"; return 1; }
  # Duplicate keys: jq (like the agent's parser) silently keeps the last one,
  # so count the key tokens in the raw text against the keys jq parsed. A
  # string value with an escaped quote in it miscounts too; that fails closed.
  raw=$(tr -d ' \t\r\n' < "$1" | grep -o '"[^"]*":' | wc -l | tr -d ' ')
  parsed=$(jq '[paths | select(.[-1] | type == "string")] | length' "$1")
  [ "$raw" = "$parsed" ] || { log "FAIL: $2 has duplicate keys (or a quote inside a string): $raw key tokens, $parsed distinct keys"; return 1; }
  # Plain ASCII keys only. The agent flat-cases keys with Unicode rules
  # (convert_case), the gate with ascii_downcase: a key such as
  # "merkleTreeHoo\u212a" (KELVIN SIGN, which lowercases to "k") is a new key
  # to the gate but the pinned key to the agent. Refuse every key outside the
  # characters the agent's real keys use.
  bad=$(jq -r '[.. | objects | keys_unsorted[] | select(test("^[A-Za-z0-9_ -]+$") | not)] | unique | map(@json) | join(", ")' "$1")
  [ -z "$bad" ] || { log "FAIL: $2 has a key with characters outside [A-Za-z0-9_ -]: $bad"; return 1; }
  dup=$(jq -r "$FLAT"' [.. | objects | keys_unsorted | map(flat) | group_by(.) | map(select(length > 1) | .[0]) | .[]] | unique | join(", ")' "$1")
  [ -z "$dup" ] || { log "FAIL: $2 spells one key two ways (the agent reads them as one): $dup"; return 1; }
}

# flatten <in> <out>: the file as the agent reads it, every key flat-cased
flatten() {
  jq "$FLAT"' def n: if type == "object" then with_entries(.key |= flat | .value |= n) elif type == "array" then map(n) else . end; n' "$1" > "$2"
}

# g <jq expression>: evaluated on the flat-cased agent config
g() { jq -r "$1 // empty" "$NORM"; }

# pin <label> <jq path> <expected>: the config value equals the pinned one
# (hex addresses compare case-insensitively)
pin() {
  v=$(lc "$(g "$2")")
  [ "$v" = "$(lc "$3")" ] || { log "FAIL: config $1='${v:-<missing>}', expected '$3' (pins.sh, $SOVR_CHAIN_ID)"; ok=0; }
}
# pin_exact: the same, byte for byte (a Cosmos chain ID is case-sensitive)
pin_exact() {
  v=$(g "$2")
  [ "$v" = "$3" ] || { log "FAIL: config $1='${v:-<missing>}', expected '$3' exactly (pins.sh, $SOVR_CHAIN_ID)"; ok=0; }
}

# eth_call32 <rpc> <to> <selector>: the 32-byte word returned, lowercase, or nothing
eth_call32() {
  curl -fsS -m 10 -X POST -H 'content-type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"to\":\"$2\",\"data\":\"$3\"},\"latest\"]}" "$1" 2>/dev/null \
    | jq -r '.result // empty' 2>/dev/null | tr 'A-F' 'a-f'
}
word_addr() { w=${1#0x}; [ ${#w} -eq 64 ] && printf '0x%s' "${w#????????????????????????}"; }   # the low 20 bytes
word_uint() { printf '0x%064x' "$1"; }
# rpc <url> <method> <params json>: the raw JSON-RPC response, or nothing
rpc() {
  curl -fsS -m 10 -X POST -H 'content-type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1" 2>/dev/null || true
}
# hexq <value>: 0 when it is a 0x-prefixed quantity of at most 15 hex digits
# (safe to hand to $(( )))
hexq() { case "$1" in 0x|0x*[!0-9a-fA-F]*) return 1 ;; 0x*) [ ${#1} -le 17 ] ;; *) return 1 ;; esac; }

check() {   # validates $SNAP (and $RSNAP), never $CFG
  ok=1
  well_formed "$SNAP" agent-config.json || return 1
  flatten "$SNAP" "$NORM" || { log "FAIL: agent-config.json could not be read"; return 1; }
  S=".chains[\"$SOVR_CHAIN_NAME\"]"
  B=".chains[\"$BASE_CHAIN_NAME\"]"

  extra=$(jq -r '[keys[] | select(. != "chains")] | join(", ")' "$NORM")
  [ -z "$extra" ] || { log "FAIL: agent-config.json may hold only \"chains\"; it also sets: $extra"; ok=0; }

  # --- no provider overrides: customRpcUrls replaces rpcUrls inside the agent,
  #     so an override would send it to an endpoint this gate never probed ---
  for c in "$SOVR_CHAIN_NAME" "$BASE_CHAIN_NAME"; do
    jq -e ".chains[\"$c\"] | type == \"object\"" "$NORM" >/dev/null 2>&1 || { log "FAIL: config has no chains.$c"; ok=0; continue; }
    if jq -e ".chains[\"$c\"] | has(\"customrpcurls\") or has(\"customgrpcurls\")" "$NORM" >/dev/null 2>&1; then
      log "FAIL: config chains.$c sets customRpcUrls/customGrpcUrls; list providers under rpcUrls so the gate checks them"; ok=0
    fi
    jq -e ".chains[\"$c\"] | all((.rpcurls, .grpcurls, .resturls) // [] | if type == \"array\" then .[] else {} end; (.http | type) == \"string\")" "$NORM" >/dev/null 2>&1 \
      || { log "FAIL: config chains.$c: rpcUrls/grpcUrls/restUrls must be lists of {\"http\": \"<url>\"}"; ok=0; }
  done

  # --- identities and the pinned addresses (pins.sh) ---
  pin "chains.$SOVR_CHAIN_NAME.protocol"          "$S.protocol"          cosmosnative
  pin "chains.$SOVR_CHAIN_NAME.domainId"          "$S.domainid"          "$PIN_SOVR_DOMAIN"
  pin_exact "chains.$SOVR_CHAIN_NAME.chainId"     "$S.chainid"           "$SOVR_CHAIN_ID"
  pin "chains.$SOVR_CHAIN_NAME.mailbox"           "$S.mailbox"           "$PIN_SOVR_MAILBOX"
  pin "chains.$SOVR_CHAIN_NAME.merkleTreeHook"    "$S.merkletreehook"    "$PIN_SOVR_MERKLE"
  pin "chains.$SOVR_CHAIN_NAME.validatorAnnounce" "$S.validatorannounce" "$PIN_SOVR_VA"
  pin "chains.$BASE_CHAIN_NAME.protocol"          "$B.protocol"          ethereum
  pin "chains.$BASE_CHAIN_NAME.domainId"          "$B.domainid"          "$PIN_EVM_DOMAIN"
  pin "chains.$BASE_CHAIN_NAME.chainId"           "$B.chainid"           "$PIN_EVM_CHAIN_ID"
  pin "chains.$BASE_CHAIN_NAME.mailbox"           "$B.mailbox"           "$PIN_EVM_MAILBOX"
  pin "chains.$BASE_CHAIN_NAME.merkleTreeHook"    "$B.merkletreehook"    "$PIN_EVM_MERKLE"
  pin "chains.$BASE_CHAIN_NAME.validatorAnnounce" "$B.validatorannounce" "$PIN_EVM_VA"

  # --- finality (set by governance). Explicit values only: an omitted reorgPeriod falls
  #     back to the image's built-in one (10 blocks for base) ---
  r=$(jq -r "$S.blocks.reorgperiod | tostring" "$NORM" 2>/dev/null || true)
  [ "$r" = "$PIN_SOVR_REORG" ] || { log "FAIL: config chains.$SOVR_CHAIN_NAME.blocks.reorgPeriod='$r', expected $PIN_SOVR_REORG (set by governance)"; ok=0; }
  jq -e "$B.blocks.reorgperiod == \"$PIN_EVM_REORG\"" "$NORM" >/dev/null 2>&1 \
    || { log "FAIL: config chains.$BASE_CHAIN_NAME.blocks.reorgPeriod=$(jq -c "$B.blocks.reorgperiod" "$NORM" 2>/dev/null), expected \"$PIN_EVM_REORG\" (set by governance; the image default for base is 10)"; ok=0; }

  # --- SOVR origin: every RPC, gRPC and REST endpoint ---
  mb=$PIN_SOVR_MAILBOX
  n=0; sovr_hosts=
  sovr_rpc_hosts=
  for u in $(g "[$S.rpcurls[]?.http] | .[]"); do
    n=$((n+1)); sovr_hosts="$sovr_hosts $(host_of "$u")"; sovr_rpc_hosts="$sovr_rpc_hosts $(host_of "$u")"
    net=$(curl -fsS -m 10 "$u/status" 2>/dev/null | jq -r '.result.node_info.network // empty' 2>/dev/null)
    [ "$net" = "$SOVR_CHAIN_ID" ] || { log "FAIL: SOVR RPC $n ($(ep "$u")) serves '$net', expected '$SOVR_CHAIN_ID'"; ok=0; }
  done
  [ "$n" -gt 0 ] || { log "FAIL: no rpcUrls for $SOVR_CHAIN_NAME"; ok=0; }
  n=0
  for u in $(g "[$S.grpcurls[]?.http] | .[]"); do
    n=$((n+1)); sovr_hosts="$sovr_hosts $(host_of "$u")"
    hp=${u#*://}; hp=${hp%/}
    case "$u" in http://*) plain=-plaintext ;; *) plain= ;; esac
    # shellcheck disable=SC2086  # $plain is one flag or nothing
    net=$(grpcurl $plain -max-time 10 "$hp" cosmos.base.tendermint.v1beta1.Service/GetNodeInfo 2>/dev/null | jq -r '.defaultNodeInfo.network // empty' 2>/dev/null)
    [ "$net" = "$SOVR_CHAIN_ID" ] || { log "FAIL: SOVR gRPC $n ($(ep "$u")) serves '$net', expected '$SOVR_CHAIN_ID'"; ok=0; }
  done
  [ "$n" -gt 0 ] || { log "FAIL: no grpcUrls for $SOVR_CHAIN_NAME"; ok=0; }
  n=0
  for u in $(g "[$S.resturls[]?.http] | .[]"); do
    n=$((n+1)); sovr_hosts="$sovr_hosts $(host_of "$u")"
    # the network first: testnet uses the same Hyperlane domain and the same
    # instance ids, so the mailbox alone does not prove this REST endpoint
    # serves $SOVR_CHAIN_ID
    net=$(curl -fsS -m 10 "$u/cosmos/base/tendermint/v1beta1/node_info" 2>/dev/null | jq -r '.default_node_info.network // empty' 2>/dev/null)
    [ "$net" = "$SOVR_CHAIN_ID" ] || { log "FAIL: SOVR REST $n ($(ep "$u")) serves '$net', expected '$SOVR_CHAIN_ID'"; ok=0; }
    curl -fsS -m 10 "$u/hyperlane/v1/mailboxes/$mb" 2>/dev/null \
      | jq -e --arg h "$PIN_SOVR_MERKLE" ".mailbox.local_domain == $PIN_SOVR_DOMAIN and (.mailbox.required_hook | ascii_downcase) == \$h" >/dev/null 2>&1 \
      || { log "FAIL: SOVR REST $n ($(ep "$u")): mailbox $mb missing, not domain $PIN_SOVR_DOMAIN, or its required hook is not $PIN_SOVR_MERKLE"; ok=0; }
    curl -fsS -m 10 "$u/hyperlane/v1/merkle_tree_hooks/$PIN_SOVR_MERKLE" 2>/dev/null \
      | jq -e --arg m "$mb" '(.merkle_tree_hook.mailbox_id | ascii_downcase) == $m' >/dev/null 2>&1 \
      || { log "FAIL: SOVR REST $n ($(ep "$u")): merkle tree hook $PIN_SOVR_MERKLE missing or not on mailbox $mb"; ok=0; }
  done
  [ "$n" -gt 0 ] || { log "FAIL: no restUrls for $SOVR_CHAIN_NAME"; ok=0; }

  # --- Base origin: the chain id, the pinned contracts and the validator's
  #     data path (finalized blocks, logs), on every RPC ---
  # index.chunk: the eth_getLogs range the agent indexes Base with. Explicit
  # only, so the range probed below is the one the agent will request.
  chunk=$(jq -r "$B.index.chunk | if type == \"number\" and . == floor and . >= 1 and . <= 100000 and (tostring | test(\"^[0-9]+\$\")) then tostring else empty end" "$NORM" 2>/dev/null || true)
  [ -n "$chunk" ] || { log "FAIL: config chains.$BASE_CHAIN_NAME.index.chunk=$(jq -c "$B.index.chunk" "$NORM" 2>/dev/null), expected an integer from 1 to 100000 (the eth_getLogs range the agent indexes Base with; set it to what every Base RPC accepts)"; ok=0; }
  n=0
  for u in $(g "[$B.rpcurls[]?.http] | .[]"); do
    n=$((n+1)); e="Base RPC $n ($(ep "$u"))"
    c=$(rpc "$u" eth_chainId '[]' | jq -r '.result // empty' 2>/dev/null | tr 'A-F' 'a-f')
    [ "$c" = "$PIN_EVM_CHAIN_ID_HEX" ] || { log "FAIL: $e serves chain '$c', expected $PIN_EVM_CHAIN_ID_HEX ($PIN_EVM_CHAIN_ID)"; ok=0; continue; }
    [ "$(eth_call32 "$u" "$PIN_EVM_MAILBOX" 0x8d3638f4)" = "$(word_uint "$PIN_EVM_DOMAIN")" ] \
      || { log "FAIL: $e: mailbox $PIN_EVM_MAILBOX localDomain() is not $PIN_EVM_DOMAIN"; ok=0; }
    [ "$(word_addr "$(eth_call32 "$u" "$PIN_EVM_MERKLE" 0xd5438eae)")" = "$PIN_EVM_MAILBOX" ] \
      || { log "FAIL: $e: merkle tree hook $PIN_EVM_MERKLE mailbox() is not $PIN_EVM_MAILBOX"; ok=0; }
    [ "$(word_addr "$(eth_call32 "$u" "$PIN_EVM_VA" 0xd5438eae)")" = "$PIN_EVM_MAILBOX" ] \
      || { log "FAIL: $e: validator announce $PIN_EVM_VA mailbox() is not $PIN_EVM_MAILBOX"; ok=0; }
    # finalized: the validator's reorgPeriod is the "finalized" tag, so a
    # provider without it (or stuck on an old finalized block) stalls signing
    fin=$(rpc "$u" eth_getBlockByNumber '["finalized",false]' | jq -r '.result | if type == "object" then "\(.number) \(.timestamp)" else empty end' 2>/dev/null)
    fnum=${fin% *}; fts=${fin#* }
    if [ -z "$fin" ] || ! hexq "$fnum" || ! hexq "$fts"; then
      log "FAIL: $e does not answer eth_getBlockByNumber(\"finalized\"); the validator's reorgPeriod is \"finalized\""; ok=0; continue
    fi
    fnum=$(printf '%d' "$fnum"); age=$(( $(date +%s) - $(printf '%d' "$fts") ))
    if [ "$age" -gt "$FIN_MAX_AGE" ] || [ "$age" -lt -300 ]; then
      log "FAIL: $e: finalized block $fnum is ${age}s old (limit ${FIN_MAX_AGE}s, GATE_BASE_FINALIZED_MAX_AGE)"; ok=0; continue
    fi
    # eth_getLogs: the validator indexes the merkle tree hook's InsertedIntoTree
    # logs in index.chunk-sized ranges; a provider that refuses, rate-limits
    # or caps the range below the chunk cannot feed it. The range is
    # chunk + 1 blocks, so an inclusive from..from+chunk request is covered.
    [ -n "$chunk" ] || continue
    lfrom=$((fnum - chunk)); [ "$lfrom" -ge 0 ] || lfrom=0
    lres=$(rpc "$u" eth_getLogs "[{\"address\":\"$PIN_EVM_MERKLE\",\"fromBlock\":\"$(printf '0x%x' "$lfrom")\",\"toBlock\":\"$(printf '0x%x' "$fnum")\"}]")
    if ! printf '%s' "$lres" | jq -e '.result | type == "array"' >/dev/null 2>&1; then
      why=$(printf '%s' "$lres" | jq -r '.error.code // empty | "error code \(.)"' 2>/dev/null || true)
      log "FAIL: $e: eth_getLogs on merkle tree hook $PIN_EVM_MERKLE (blocks $lfrom-$fnum, the last index.chunk + 1 = $((chunk + 1)) finalized blocks) failed (${why:-no JSON-RPC result: an HTTP error such as 429, or a timeout}); the validator indexes these logs in ranges of this size"; ok=0
    fi
  done
  [ "$n" -gt 0 ] || { log "FAIL: no rpcUrls for $BASE_CHAIN_NAME"; ok=0; }

  # --- shared data sources (README §4): warn, never fail ---
  for h in $sovr_hosts; do
    case "$h" in rpc.sovrchain.net|api.sovrchain.net|grpc.sovrchain.net|*.testnet.sovrchain.net)
      log "WARN: SOVR endpoint host $h is Sovren's public gateway, which every seat can reach; use your own node (README §4)" ;;
    esac
  done
  # shellcheck disable=SC2086  # one word per host; globbing is off (set -f)
  if [ -n "$sovr_rpc_hosts" ] && [ "$(printf '%s\n' $sovr_rpc_hosts | sort -u | wc -l | tr -d ' ')" = 1 ]; then
    log "WARN: every SOVR RPC is on one host; a second, independent node is what lets you see a divergence (README §7 trigger 4)"
  fi
  if [ "$SOVR_CHAIN_ID" = sovr-1 ]; then
    [ "$(g "[$B.rpcurls[]?] | length")" -ge 2 ] \
      || log "WARN: fewer than two Base RPCs; two independent providers in quorum mode are required (README §4)"
    [ "$(g "$B.rpcconsensustype")" = quorum ] \
      || log "WARN: Base rpcConsensusType is '$(g "$B.rpcconsensustype")', not quorum; quorum is required (README §4)"
  fi

  # --- relayer mode: relayer-config.json ---
  if [ -n "$RCFG" ]; then
    if well_formed "$RSNAP" relayer-config.json && flatten "$RSNAP" "$RNORM"; then
      extra=$(jq -r '[keys[] | select(IN("relaychains", "allowlocalcheckpointsyncers", "gaspaymentenforcement", "whitelist", "chains") | not)] | join(", ")' "$RNORM")
      [ -z "$extra" ] || { log "FAIL: relayer-config.json sets keys the gate does not allow: $extra"; ok=0; }
      jq -e --arg a "$SOVR_CHAIN_NAME" --arg b "$BASE_CHAIN_NAME" '.relaychains | type == "string" and (split(",") | map(gsub(" "; "")) | sort) == ([$a, $b] | sort)' "$RNORM" >/dev/null 2>&1 \
        || { log "FAIL: relayer-config.json relayChains must be exactly $SOVR_CHAIN_NAME,$BASE_CHAIN_NAME"; ok=0; }
      jq -e '.allowlocalcheckpointsyncers == false' "$RNORM" >/dev/null 2>&1 \
        || { log "FAIL: relayer-config.json must set allowLocalCheckpointSyncers false"; ok=0; }
      # chains: the signer only. Anything else would override agent-config.json,
      # which the relayer loads first.
      bad=$(jq -r '[(.chains // {}) | to_entries[] | . as $c | ($c.value | keys[] | select(. != "signer") | "\($c.key).\(.)")] | join(", ")' "$RNORM" 2>/dev/null || echo '(chains is not a map of objects)')
      [ -z "$bad" ] || { log "FAIL: relayer-config.json may set only the signer under chains; it sets: $bad"; ok=0; }
      # the whitelist: exactly the bridge route, both directions
      tok=$(lc "$PIN_SOVR_TOKEN"); rtr=0x000000000000000000000000${PIN_EVM_ROUTER#0x}
      want=$(jq -cSn --argjson sd "$PIN_SOVR_DOMAIN" --argjson ed "$PIN_EVM_DOMAIN" --arg t "$tok" --arg r "$rtr" \
        '[{origindomain: $sd, senderaddress: $t, destinationdomain: $ed, recipientaddress: $r},
          {origindomain: $ed, senderaddress: $r, destinationdomain: $sd, recipientaddress: $t}] | sort')
      got=$(jq -cS '[.whitelist // [] | .[] | with_entries(.value |= (if type == "string" then ascii_downcase else . end))] | sort' "$RNORM" 2>/dev/null || echo '(not a list)')
      [ "$got" = "$want" ] || { log "FAIL: relayer-config.json whitelist is not exactly the bridge route ($SOVR_CHAIN_NAME token $tok <-> $BASE_CHAIN_NAME router $PIN_EVM_ROUTER, both directions): $got"; ok=0; }
    else
      ok=0
    fi
  fi

  [ "$ok" = 1 ]
}

# publish <src> <dst>: atomically replace <dst> with a copy of <src> that the
# validators can read. They run as the agent image's user, uid 1000 with gid 0
# (the image sets `User: 1000` and no group). On Compose the gate runs as
# root, and cp keeps a chmod 600 source's mode, so the copy would be readable
# by root alone: as root, give it to AGENT_UID, mode 0640. On Kubernetes
# every container runs as uid 1000 already, so the gate owns the copy.
AGENT_UID=${GATE_AGENT_UID:-1000}
publish() {
  cp "$1" "$2.tmp" && chmod 0640 "$2.tmp" \
    && { [ "$(id -u)" != 0 ] || chown "$AGENT_UID" "$2.tmp"; } \
    && mv "$2.tmp" "$2"
}

snapshot() {   # copy the operator's file(s) to the immutable snapshot(s)
  if ! { [ -r "$CFG" ] && cp "$CFG" "$SNAP" 2>/dev/null; }; then log "FAIL: $CFG missing or unreadable"; return 1; fi
  if [ -n "$RCFG" ] && ! { [ -r "$RCFG" ] && cp "$RCFG" "$RSNAP" 2>/dev/null; }; then log "FAIL: $RCFG missing or unreadable"; return 1; fi
}

mkdir -p "$(dirname "$MARK")" "$WORK"
rm -f "$MARK"   # a marker from a previous process/boot is never trusted
fails=0        # failed passes in a row
while :; do
  if snapshot && check; then
    fails=0
    sum=$(sha256sum "$SNAP" | cut -c1-64)
    rsum=
    # publish the validated bytes first, then the marker that names them
    if [ -n "$RCFG" ]; then
      rsum=$(sha256sum "$RSNAP" | cut -c1-64)
      publish "$RSNAP" "$RPUB" || { rm -f "$MARK"; log "FAIL: cannot publish the checked relayer config to $RPUB"; exit 1; }
    fi
    publish "$SNAP" "$PUB" || { rm -f "$MARK"; log "FAIL: cannot publish the checked config to $PUB"; exit 1; }
    printf '%s\n%s\n%s\n%s\n' "$sum" "$(boot_id)" "$rsum" "$(date +%s)" > "$MARK.tmp"
    chmod 0644 "$MARK.tmp" && mv "$MARK.tmp" "$MARK"
    log "ok: $SOVR_CHAIN_NAME ($SOVR_CHAIN_ID) and $BASE_CHAIN_NAME ($PIN_EVM_CHAIN_ID) on every configured endpoint; mailboxes, merkle tree hooks, validator announces and reorgPeriod as pinned; marker refreshed for config $sum"
    if ! cmp -s "$CFG" "$SNAP"; then log "note: agent-config.json changed during the check; the new file is validated on the next pass"; fi
    if [ "${GATE_ONCE:-0}" = 1 ]; then exit 0; fi
  else
    fails=$((fails + 1))
    if [ "$fails" -lt "$FAIL_THRESHOLD" ] && [ -s "$MARK" ] && cp "$MARK" "$MARK.tmp" && chmod 0644 "$MARK.tmp" && mv "$MARK.tmp" "$MARK"; then
      # same content (the last config that passed), new mtime: the gate is alive
      log "FAILED: $fails of $FAIL_THRESHOLD failed passes in a row (GATE_FAIL_THRESHOLD); marker kept for config $(sed -n 1p "$MARK" | cut -c1-24)"
    elif [ -e "$MARK" ]; then
      rm -f "$MARK" "$MARK.tmp"
      log "FAILED: $fails failed pass(es) in a row (GATE_FAIL_THRESHOLD $FAIL_THRESHOLD): marker removed; validators will not start, and running ones stop within their watch interval"
    else
      rm -f "$MARK.tmp"
      log "FAILED: no marker ($fails failed pass(es) in a row; only a passing pass publishes one); validators will not start"
    fi
    if [ "${GATE_ONCE:-0}" = 1 ]; then exit 1; fi
  fi
  sleep "$INTERVAL"
done
