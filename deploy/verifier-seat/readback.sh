#!/bin/sh
# Independent read-back of the addresses a verifier seat signs for. Run it
# once at bring-up, after every agent-config.json you receive and after every
# change to pins.sh, and send its output to Sovren operations for your seat
# record.
#
# The gate (gate.sh) holds agent-config.json to the constants in pins.sh. This
# script checks those constants, and your agent-config.json, against sources
# that neither Sovren operations nor that file control:
#
#   - Hyperlane's public registry (github.com/hyperlane-xyz/hyperlane-registry)
#     at the commit pinned in VERSIONS (next to this script), and at `main`: the Base
#     mailbox, merkle tree hook and validator announce;
#   - Base itself, through the RPC(s) YOU name: the mailbox's local domain,
#     that the merkle tree hook and the validator announce both belong to that
#     mailbox, and that the bridge router uses it;
#   - the SOVR chain, through the REST endpoint of YOUR node: the canonical
#     usovr collateral token governance owns (exactly one, over every page of
#     the token listing), the mailbox it lives on, that
#     mailbox's required hook (the merkle tree hook), and who owns each.
#
# Every line says what was read, from where, and whether it matches. Exit 0
# only when everything matches. Read-only: it sends no transaction, needs no
# key, and uses only curl and jq (both in the gate image).
#
# From the seat directory:
#   docker compose run --rm \
#     -e SOVR_REST_URL=http://<your node>:1317 \
#     -e BASE_RPC_URLS="https://<provider A> https://<provider B>" readback
# or on any host with curl and jq:
#   SOVR_CHAIN_ID=sovr-1 SOVR_REST_URL=... BASE_RPC_URLS=... \
#     CONFIG_FILE=./agent-config.json SOVR_CHAIN_NAME=sovr BASE_CHAIN_NAME=base sh readback.sh
#
# Inputs: SOVR_CHAIN_ID (sovr-1 | test-sovr-1), SOVR_REST_URL, BASE_RPC_URLS
# (one or more, space separated: use two different providers), optionally
# CONFIG_FILE + SOVR_CHAIN_NAME + BASE_CHAIN_NAME (the file to compare as
# well), REGISTRY_COMMIT (default: the one in VERSIONS), SKIP_REGISTRY=1
# (no GitHub access; say so in your seat record).
set -euf
SEAT_DIR=${SEAT_DIR:-$(dirname "$0")}
# shellcheck source-path=SCRIPTDIR source=pins.sh
. "$SEAT_DIR/pins.sh"
: "${SOVR_CHAIN_ID:?sovr-1 or test-sovr-1}" "${SOVR_REST_URL:?the REST endpoint of your own SOVR node}" "${BASE_RPC_URLS:?one or more Base RPC URLs, space separated}"
pins_select || { echo "no pinned values for SOVR_CHAIN_ID='$SOVR_CHAIN_ID'" >&2; exit 2; }
for t in curl jq; do command -v "$t" >/dev/null || { echo "$t is required" >&2; exit 2; }; done
if [ -z "${REGISTRY_COMMIT:-}" ]; then
  if [ -r "$SEAT_DIR/VERSIONS" ]; then
    REGISTRY_COMMIT=$(sed -n 's/^HYPERLANE_REGISTRY_COMMIT=//p' "$SEAT_DIR/VERSIONS")
  fi
fi

BAD=0
lc() { printf '%s' "$1" | tr 'A-F' 'a-f'; }
# row <what> <source> <read> <expected>
row() {
  if [ "$(lc "$3")" = "$(lc "$4")" ]; then printf 'ok        %-44s %-30s %s\n' "$1" "$2" "$3"
  else printf 'MISMATCH  %-44s %-30s read %s, expected %s\n' "$1" "$2" "${3:-<nothing>}" "$4"; BAD=1; fi
}
note() { printf '          %s\n' "$*"; }
rest() { curl -fsS -m 20 "$SOVR_REST_URL$1" 2>/dev/null || true; }
rpc() {  # rpc <url> <method> <params json>
  curl -fsS -m 20 -X POST -H 'content-type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" "$1" 2>/dev/null | jq -r '.result // empty' 2>/dev/null || true
}
call() { rpc "$1" eth_call "[{\"to\":\"$2\",\"data\":\"$3\"},\"latest\"]" | tr 'A-F' 'a-f'; }
word_addr() { w=${1#0x}; if [ ${#w} -eq 64 ]; then printf '0x%s' "${w#????????????????????????}"; fi; }
# ep <url>: host[:port] only. Drops the scheme, userinfo, path, query and
# fragment, so a provider key never reaches the output (or your seat record);
# anything that is then not a plain host[:port] prints as <redacted>.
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
word_num() { w=${1#0x}; if [ -n "$w" ]; then printf '%d' "0x$(printf '%s' "$w" | sed 's/^0*//; s/^$/0/')"; fi; }

echo "SOVR bridge seat read-back, $SOVR_CHAIN_ID / chain $PIN_EVM_CHAIN_ID ($PIN_EVM_NAME), $(date -u +%FT%TZ)"
echo "pins.sh: SOVR mailbox $PIN_SOVR_MAILBOX, merkle tree hook $PIN_SOVR_MERKLE"
echo "         Base mailbox $PIN_EVM_MAILBOX, merkle tree hook $PIN_EVM_MERKLE, validator announce $PIN_EVM_VA"
echo

# --- 1. Hyperlane's registry ---
if [ "${SKIP_REGISTRY:-0}" = 1 ]; then
  note "SKIP_REGISTRY=1: the registry was not read; say so in your seat record"
else
  [ -n "${REGISTRY_COMMIT:-}" ] || { echo "REGISTRY_COMMIT unknown: set it, or run from the seat directory (it reads VERSIONS there)" >&2; exit 2; }
  for ref in "$REGISTRY_COMMIT" main; do
    y=$(curl -fsS -m 30 "https://raw.githubusercontent.com/hyperlane-xyz/hyperlane-registry/$ref/chains/$PIN_EVM_NAME/addresses.yaml" 2>/dev/null || true)
    [ -n "$y" ] || { row "registry chains/$PIN_EVM_NAME/addresses.yaml" "registry@$ref" "" "readable"; continue; }
    reg() { printf '%s\n' "$y" | sed -n "s/^$1: *\"\{0,1\}\(0x[0-9a-fA-F]*\)\"\{0,1\}.*/\1/p"; }
    src="registry@$(printf '%s' "$ref" | cut -c1-12)"
    row "Base mailbox"            "$src" "$(reg mailbox)"           "$PIN_EVM_MAILBOX"
    row "Base merkle tree hook"   "$src" "$(reg merkleTreeHook)"    "$PIN_EVM_MERKLE"
    row "Base validator announce" "$src" "$(reg validatorAnnounce)" "$PIN_EVM_VA"
  done
fi

# --- 2. Base, through each RPC named ---
for u in $BASE_RPC_URLS; do
  src="rpc $(ep "$u")"   # host[:port] only: never print a key
  row "chain id"                           "$src" "$(rpc "$u" eth_chainId '[]' | tr 'A-F' 'a-f')" "$PIN_EVM_CHAIN_ID_HEX"
  row "mailbox localDomain()"              "$src" "$(word_num "$(call "$u" "$PIN_EVM_MAILBOX" 0x8d3638f4)")" "$PIN_EVM_DOMAIN"
  row "merkle tree hook mailbox()"         "$src" "$(word_addr "$(call "$u" "$PIN_EVM_MERKLE" 0xd5438eae)")" "$PIN_EVM_MAILBOX"
  row "merkle tree hook hookType() (3)"    "$src" "$(word_num "$(call "$u" "$PIN_EVM_MERKLE" 0xe445e7dd)")" 3
  row "validator announce mailbox()"       "$src" "$(word_addr "$(call "$u" "$PIN_EVM_VA" 0xd5438eae)")" "$PIN_EVM_MAILBOX"
  row "validator announce localDomain()"   "$src" "$(word_num "$(call "$u" "$PIN_EVM_VA" 0x8d3638f4)")" "$PIN_EVM_DOMAIN"
  row "bridge router mailbox()"            "$src" "$(word_addr "$(call "$u" "$PIN_EVM_ROUTER" 0xd5438eae)")" "$PIN_EVM_MAILBOX"
done

# --- 3. SOVR, through your node ---
src="rest $(ep "$SOVR_REST_URL")"
row "SOVR network" "$src" "$(rest /cosmos/base/tendermint/v1beta1/node_info | jq -r '.default_node_info.network // empty')" "$SOVR_CHAIN_ID"
gov=$(rest /cosmos/auth/v1beta1/module_accounts/gov | jq -r '.account.base_account.address // empty')
note "gov authority (module account): ${gov:-<unreadable>}"
# The canonical token: the usovr collateral token governance owns. Exactly one,
# counted over EVERY page of the listing: anyone can create a usovr collateral
# token, so a full first page must not hide a second one governance owns.
# gov_tokens: their ids, one page at a time, following pagination.next_key to
# the end; non-zero if a page is unreadable or the listing does not end.
gov_tokens() {
  gt_key=; gt_pages=0; gt_ids=
  while :; do
    gt_pages=$((gt_pages + 1)); [ "$gt_pages" -le 1000 ] || return 1
    gt_page=$(rest "/hyperlane/v1/tokens?pagination.limit=500${gt_key:+&pagination.key=$gt_key}")
    printf '%s' "$gt_page" | jq -e '.tokens | type == "array"' >/dev/null 2>&1 || return 1
    gt_ids="$gt_ids $(printf '%s' "$gt_page" | jq -r --arg g "$gov" '[.tokens[] | select(.origin_denom == "usovr" and .owner == $g) | .id] | join(" ")')"
    gt_next=$(printf '%s' "$gt_page" | jq -r '.pagination.next_key // empty | @uri')
    [ -n "$gt_next" ] || break
    [ "$gt_next" != "$gt_key" ] || return 1
    gt_key=$gt_next
  done
  # shellcheck disable=SC2086  # word-split the ids; globbing is off (set -f)
  set -- $gt_ids; printf '%s' "$*"
}
if toks=$(gov_tokens); then
  note "token listing: every page read (pagination.next_key followed to the end)"
else
  toks=; row "token listing" "$src" "" "every page readable"
fi
row "gov-owned usovr tokens (count 1)" "$src" "$(printf '%s' "$toks" | wc -w | tr -d ' ')" 1
row "the collateral token"             "$src" "$toks" "$PIN_SOVR_TOKEN"
tmb=$(rest "/hyperlane/v1/tokens/$PIN_SOVR_TOKEN" | jq -r '.token.origin_mailbox // empty')
row "its mailbox"                      "$src" "$tmb" "$PIN_SOVR_MAILBOX"
m=$(rest "/hyperlane/v1/mailboxes/$PIN_SOVR_MAILBOX")
row "mailbox local_domain"             "$src" "$(printf '%s' "$m" | jq -r '.mailbox.local_domain // empty')" "$PIN_SOVR_DOMAIN"
row "mailbox owner (gov)"              "$src" "$(printf '%s' "$m" | jq -r '.mailbox.owner // empty')" "$gov"
row "mailbox required_hook"            "$src" "$(printf '%s' "$m" | jq -r '.mailbox.required_hook // empty')" "$PIN_SOVR_MERKLE"
h=$(rest "/hyperlane/v1/merkle_tree_hooks/$PIN_SOVR_MERKLE")
row "merkle tree hook mailbox_id"      "$src" "$(printf '%s' "$h" | jq -r '.merkle_tree_hook.mailbox_id // empty')" "$PIN_SOVR_MAILBOX"
row "merkle tree hook owner (gov)"     "$src" "$(printf '%s' "$h" | jq -r '.merkle_tree_hook.owner // empty')" "$gov"

# --- 4. your agent-config.json, if given ---
if [ -n "${CONFIG_FILE:-}" ]; then
  : "${SOVR_CHAIN_NAME:?}" "${BASE_CHAIN_NAME:?}"
  # The agent flat-cases keys with Unicode rules, this script with
  # ascii_downcase; a non-ASCII key (e.g. KELVIN SIGN for "k") could hide a
  # second value for a pinned key. Refuse any key outside [A-Za-z0-9_ -].
  nonascii=$(jq -r '[.. | objects | keys_unsorted[] | select(test("^[A-Za-z0-9_ -]+$") | not)] | unique | map(@json) | join(", ")' "$CONFIG_FILE")
  if [ -n "$nonascii" ]; then
    printf 'MISMATCH  %-44s %-30s keys with characters outside [A-Za-z0-9_ -]: %s\n' "config keys" "file $(basename "$CONFIG_FILE")" "$nonascii"; BAD=1
  fi
  # read it the way the agent does: keys flat-cased
  F=$(jq 'def flat: ascii_downcase | gsub("[-_ ]"; ""); def n: if type == "object" then with_entries(.key |= flat | .value |= n) elif type == "array" then map(n) else . end; n' "$CONFIG_FILE")
  cf() { printf '%s' "$F" | jq -r ".chains[\"$1\"].$2 // empty | tostring"; }
  src="file $(basename "$CONFIG_FILE")"
  row "$SOVR_CHAIN_NAME.mailbox"              "$src" "$(cf "$SOVR_CHAIN_NAME" mailbox)"           "$PIN_SOVR_MAILBOX"
  row "$SOVR_CHAIN_NAME.merkleTreeHook"       "$src" "$(cf "$SOVR_CHAIN_NAME" merkletreehook)"    "$PIN_SOVR_MERKLE"
  row "$SOVR_CHAIN_NAME.validatorAnnounce"    "$src" "$(cf "$SOVR_CHAIN_NAME" validatorannounce)" "$PIN_SOVR_VA"
  row "$SOVR_CHAIN_NAME.blocks.reorgPeriod"   "$src" "$(cf "$SOVR_CHAIN_NAME" blocks.reorgperiod)" "$PIN_SOVR_REORG"
  row "$BASE_CHAIN_NAME.mailbox"              "$src" "$(cf "$BASE_CHAIN_NAME" mailbox)"           "$PIN_EVM_MAILBOX"
  row "$BASE_CHAIN_NAME.merkleTreeHook"       "$src" "$(cf "$BASE_CHAIN_NAME" merkletreehook)"    "$PIN_EVM_MERKLE"
  row "$BASE_CHAIN_NAME.validatorAnnounce"    "$src" "$(cf "$BASE_CHAIN_NAME" validatorannounce)" "$PIN_EVM_VA"
  row "$BASE_CHAIN_NAME.blocks.reorgPeriod"   "$src" "$(cf "$BASE_CHAIN_NAME" blocks.reorgperiod)" "$PIN_EVM_REORG"
  note "providers in the file (send these for your seat record, without keys):"
  printf '%s' "$F" | jq -r --arg s "$SOVR_CHAIN_NAME" --arg b "$BASE_CHAIN_NAME" \
    '.chains[$s, $b] | (.rpcurls, .grpcurls, .resturls) // [] | .[]?.http' \
    | while IFS= read -r u; do ep "$u"; echo; done | sort -u | sed 's/^/            /'
fi

echo
if [ "$BAD" = 0 ]; then echo "read-back: every value matches"; else echo "read-back: MISMATCH — do not start the seat; tell the bridge operations channel"; exit 1; fi
