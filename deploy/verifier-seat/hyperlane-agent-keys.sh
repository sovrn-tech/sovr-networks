#!/usr/bin/env bash
# hyperlane-agent-keys.sh — generate, describe, and seal the signing keys for
# the SOVR bridge's Hyperlane agents. A verifier seat needs only generate /
# addresses / destroy (tools: cast, jq, python3).
#
# One key per role, every key a fresh secp256k1 private key (0x + 64 hex):
#   validator-sovr-<N>.hex   SOVR-origin verifier seat N: signs SOVR checkpoints + its SOVR announce tx
#   validator-evm-<N>.hex    EVM-origin  verifier seat N: signs EVM checkpoints  + its EVM announce tx
#   relayer-sovr.hex         relayer's SOVR signer (MsgProcessMessage gas)
#   relayer-evm.hex          relayer's EVM signer (mailbox.process gas)
# An operator's SOVR-origin and EVM-origin keys are always different keys;
# testnet keys are throwaways — never reuse any of them on mainnet.
#
# Usage:
#   hyperlane-agent-keys.sh generate  <keydir> [--sovr-seats N] [--evm-seats N] [--no-relayer]
#   hyperlane-agent-keys.sh addresses <keydir>
#   hyperlane-agent-keys.sh seal      <keydir> --context <kube-context> --namespace <ns> --out <dir>
#                                     [--storage-env <KEY=VALUE file>] [--gcs-sa <service-account.json>]
#   hyperlane-agent-keys.sh destroy   <keydir>
#
# <keydir> should be a RAM-backed directory you destroy afterwards
#   Linux:  d=$(mktemp -d) && sudo mount -t tmpfs -o size=1m,mode=0700,uid="$(id -u)",gid="$(id -g)" none "$d"
#           with swap off (sudo swapoff -a): generate refuses while a swap other
#           than zram is on, as tmpfs pages can be swapped out; set
#           KEYDIR_SWAP_ENCRYPTED=1 only if that swap is encrypted
#   macOS:  diskutil erasevolume APFS keys "$(hdiutil attach -nomount ram://20480 | tr -d '[:space:]')" \
#             && d=/Volumes/keys && chmod 700 "$d"     (a new RAM volume is mode 0775)
#           (hdiutil pads its output with spaces and a tab; untrimmed, diskutil fails with "Unable to find disk")
# The script never prints a private key. `addresses` writes addresses.json
# (public data) into <keydir>; copy it out (it goes to Sovren operations and
# into the ISM proposals) before destroying the directory.
#
# Each key file holds exactly 0x + 64 hex, no newline: `kubectl create secret
# --from-file` copies a file byte for byte, and the agent rejects a key with a
# trailing newline. generate also keeps the address cast reported for each
# key (<name>.address); addresses refuses to go on if its own derivation
# disagrees with it.
#
# Tools: cast (foundry) + jq for generate; python3 (standard library only) +
# jq for addresses, which reads each key from its file so that no private key
# ever appears in a process's arguments (other local users can read those);
# kubectl + kubeseal for seal.
set -euo pipefail

die() { echo "hyperlane-agent-keys: $*" >&2; exit 1; }
need() { for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "$t is required on PATH"; done; }

cmd="${1:-}"; shift || true
case "$cmd" in generate|addresses|seal|destroy) ;; *) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 1 ;; esac
keydir="${1:-}"; shift || true
[ -n "$keydir" ] || die "<keydir> is required"

normalize_key() { # file -> 0x + 64 lowercase hex, or die
  local k; k="$(tr -d '[:space:]' < "$1" | tr 'A-F' 'a-f')"
  case "$k" in 0x*) ;; *) k="0x$k" ;; esac
  [[ "$k" =~ ^0x[0-9a-f]{64}$ ]] || die "$1 is not 32 bytes of hex"
  printf '%s' "$k"
}

list_keys() { # prints role files present, in a stable order
  # shellcheck disable=SC2012  # the names are the script's own fixed patterns
  ( cd "$keydir" && ls validator-sovr-*.hex validator-evm-*.hex relayer-sovr.hex relayer-evm.hex 2>/dev/null | sort -V ) || true
}

case "$cmd" in
generate)
  need cast jq
  sovr_seats=3; evm_seats=3; relayer=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --sovr-seats) sovr_seats="$2"; shift 2 ;;
      --evm-seats)  evm_seats="$2";  shift 2 ;;
      --no-relayer) relayer=0; shift ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  mkdir -p "$keydir"
  # Ignore dot-entries: a freshly mounted macOS volume already carries
  # .fseventsd (and sometimes .Spotlight-V100 / .Trashes); the script's own
  # outputs are never dotfiles, so only visible entries mean an existing set.
  [ -z "$(find "$keydir" -mindepth 1 -maxdepth 1 -not -name '.*' -print -quit)" ] \
    || die "$keydir is not empty — refusing to mix key sets"
  # Another user who can create entries in <keydir> could plant a symlink
  # where a key is about to be written (a tmpfs mounted without mode= is
  # world-writable, mode 1777). Refuse such a directory.
  [ -z "$(find "$keydir" -maxdepth 0 -perm -0020 -print)$(find "$keydir" -maxdepth 0 -perm -0002 -print)" ] \
    || die "$keydir is writable by other users; mount it with mode=0700, or chmod 700 it (see the usage above)"
  # On Linux, refuse a key directory that is not in RAM: if the tmpfs mount
  # failed, the directory mktemp made is on disk. (KEYDIR_ALLOW_DISK=1 is for
  # this script's tests only.)
  if [ "$(uname -s)" = Linux ] && [ "${KEYDIR_ALLOW_DISK:-0}" != 1 ]; then
    fstype=$(stat -f -c %T "$keydir" 2>/dev/null || echo unknown)
    case "$fstype" in
      tmpfs|ramfs) ;;
      *) die "$keydir is on $fstype, not in RAM; mount a tmpfs on it first (see the usage above)" ;;
    esac
  fi
  # tmpfs pages can be swapped out, so on Linux refuse while a swap other than
  # zram (compressed RAM) is on, unless the operator confirms it is encrypted.
  # macOS always encrypts its swap. (KEYS_PROC_SWAPS is for this script's tests.)
  if [ "$(uname -s)" = Linux ] && [ "${KEYDIR_SWAP_ENCRYPTED:-0}" != 1 ]; then
    swaps_file=${KEYS_PROC_SWAPS:-/proc/swaps}
    [ -r "$swaps_file" ] || die "cannot read $swaps_file to check for swap"
    swaps=$(awk 'NR > 1 && $1 !~ /^\/dev\/zram/ { printf "%s ", $1 }' "$swaps_file")
    [ -z "$swaps" ] || die "swap is on (${swaps% }): tmpfs pages can be written to it, so a key could reach the disk. Turn it off for the ceremony (sudo swapoff -a, and sudo swapon -a afterwards), or set KEYDIR_SWAP_ENCRYPTED=1 if that swap is encrypted"
  fi
  umask 077
  # cast up to 1.7 prints [{address, private_key}]; cast 1.11 wraps every
  # --json output as {schema_version, success, data: [...]}. Accept both,
  # and check each field's format before anything uses it. cast's output
  # goes to a file in <keydir> (the RAM disk), never through a variable or a
  # here-string, which bash may back with a temporary file on disk.
  unwrap='(if type == "object" then (if .success == true then .data else error("cast reported failure") end) else . end) | .[0]'
  newkey() {
    local raw name="${1%.hex}"
    # mktemp creates a new file (O_EXCL), so a name planted in advance is
    # never followed
    raw=$(mktemp "$keydir/.cast-new.XXXXXX") || die "cannot create a file in $keydir"
    if ! { cast wallet new --json > "$raw" \
        && jq -ej "$unwrap | .private_key | strings | select(test(\"^0x[0-9a-fA-F]{64}$\"))" "$raw" > "$keydir/$1" \
        && jq -ej "$unwrap | .address | strings | select(test(\"^0x[0-9a-fA-F]{40}$\"))" "$raw" > "$keydir/$name.address"; }; then
      rm -f "$raw" "$keydir/$1" "$keydir/$name.address"
      die "cast wallet new failed, or printed JSON this script doesn't know (cast --version: $(cast --version 2>/dev/null | head -1))"
    fi
    rm -f "$raw"
  }
  for ((i=0; i<sovr_seats; i++)); do newkey "validator-sovr-$i.hex"; done
  for ((i=0; i<evm_seats; i++));  do newkey "validator-evm-$i.hex";  done
  if [ "$relayer" -eq 1 ]; then newkey relayer-sovr.hex; newkey relayer-evm.hex; fi
  echo "generated $(list_keys | wc -l | tr -d ' ') keys in $keydir (sovr seats: $sovr_seats, evm seats: $evm_seats, relayer: $relayer)"
  echo "next: $0 addresses $keydir"
  ;;

addresses)
  need python3 jq
  keys=$(list_keys)
  [ -n "$keys" ] || die "no key files in $keydir"
  paths=(); for f in $keys; do normalize_key "$keydir/$f" >/dev/null; paths+=("$keydir/$f"); done
  # One line per key: file, EVM address (EIP-55), SOVR address (standard
  # cosmos derivation: bech32 of ripemd160(sha256(compressed public key))),
  # SOVR address of the EVM address bytes (eth-style, cross-check only).
  # Checked against cast and sovrd on 25 random keys and against fixed test
  # vectors. Plain Python integer arithmetic, not constant time:
  # fine for a short run on the ceremony machine, not a signing service.
  derived=$(python3 -I - sovr "${paths[@]}" <<'PY'
import hashlib, re, sys

P = 2**256 - 2**32 - 977
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)
def ec_add(a, b):
    if a is None: return b
    if b is None: return a
    if a[0] == b[0] and (a[1] + b[1]) % P == 0: return None
    if a == b: l = 3 * a[0] * a[0] * pow(2 * a[1], -1, P) % P
    else:      l = (b[1] - a[1]) * pow(b[0] - a[0], -1, P) % P
    x = (l * l - a[0] - b[0]) % P
    return (x, (l * (a[0] - x) - a[1]) % P)

def ec_mul(k):
    r, q = None, G
    while k:
        if k & 1: r = ec_add(r, q)
        q = ec_add(q, q); k >>= 1
    return r

def keccak256(data):
    RC = [0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
          0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
          0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
          0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
          0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
          0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008]
    ROT = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61],
           [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]          # ROT[x][y]
    M = (1 << 64) - 1
    rol = lambda v, s: ((v << s) | (v >> (64 - s))) & M if s else v
    rate = 136
    msg = bytearray(data) + b'\x01'
    msg += b'\x00' * (-len(msg) % rate)
    msg[-1] |= 0x80
    A = [[0] * 5 for _ in range(5)]                             # A[x][y]
    for off in range(0, len(msg), rate):
        for i in range(rate // 8):
            A[i % 5][i // 5] ^= int.from_bytes(msg[off + 8 * i:off + 8 * i + 8], 'little')
        for rc in RC:
            C = [A[x][0] ^ A[x][1] ^ A[x][2] ^ A[x][3] ^ A[x][4] for x in range(5)]
            D = [C[(x - 1) % 5] ^ rol(C[(x + 1) % 5], 1) for x in range(5)]
            B = [[0] * 5 for _ in range(5)]
            for x in range(5):
                for y in range(5):
                    B[y][(2 * x + 3 * y) % 5] = rol(A[x][y] ^ D[x], ROT[x][y])
            A = [[B[x][y] ^ (~B[(x + 1) % 5][y] & B[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
            A[0][0] ^= rc
    return b''.join(A[i % 5][i // 5].to_bytes(8, 'little') for i in range(4))

def ripemd160(data):
    M = 0xFFFFFFFF
    rol = lambda x, n: ((x << n) | (x >> (32 - n))) & M
    def f(j, x, y, z):
        if j < 16: return x ^ y ^ z
        if j < 32: return (x & y) | (~x & M & z)
        if j < 48: return ((x | (~y & M)) ^ z)
        if j < 64: return (x & z) | (y & ~z & M)
        return x ^ (y | (~z & M))
    KL = [0x00000000, 0x5A827999, 0x6ED9EBA1, 0x8F1BBCDC, 0xA953FD4E]
    KR = [0x50A28BE6, 0x5C4DD124, 0x6D703EF3, 0x7A6D76E9, 0x00000000]
    RL = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 7, 4, 13, 1, 10, 6, 15, 3, 12, 0, 9, 5, 2, 14, 11, 8,
          3, 10, 14, 4, 9, 15, 8, 1, 2, 7, 0, 6, 13, 11, 5, 12, 1, 9, 11, 10, 0, 8, 12, 4, 13, 3, 7, 15, 14, 5, 6, 2,
          4, 0, 5, 9, 7, 12, 2, 10, 14, 1, 3, 8, 11, 6, 15, 13]
    RR = [5, 14, 7, 0, 9, 2, 11, 4, 13, 6, 15, 8, 1, 10, 3, 12, 6, 11, 3, 7, 0, 13, 5, 10, 14, 15, 8, 12, 4, 9, 1, 2,
          15, 5, 1, 3, 7, 14, 6, 9, 11, 8, 12, 2, 10, 0, 4, 13, 8, 6, 4, 1, 3, 11, 15, 0, 5, 12, 2, 13, 9, 7, 10, 14,
          12, 15, 10, 4, 1, 5, 8, 7, 6, 2, 13, 14, 0, 3, 9, 11]
    SL = [11, 14, 15, 12, 5, 8, 7, 9, 11, 13, 14, 15, 6, 7, 9, 8, 7, 6, 8, 13, 11, 9, 7, 15, 7, 12, 15, 9, 11, 7, 13, 12,
          11, 13, 6, 7, 14, 9, 13, 15, 14, 8, 13, 6, 5, 12, 7, 5, 11, 12, 14, 15, 14, 15, 9, 8, 9, 14, 5, 6, 8, 6, 5, 12,
          9, 15, 5, 11, 6, 8, 13, 12, 5, 12, 13, 14, 11, 8, 5, 6]
    SR = [8, 9, 9, 11, 13, 15, 15, 5, 7, 7, 8, 11, 14, 14, 12, 6, 9, 13, 15, 7, 12, 8, 9, 11, 7, 7, 12, 7, 6, 15, 13, 11,
          9, 7, 15, 11, 8, 6, 6, 14, 12, 13, 5, 14, 13, 13, 7, 5, 15, 5, 8, 11, 14, 14, 6, 14, 6, 9, 12, 9, 12, 5, 15, 8,
          8, 5, 12, 9, 12, 5, 14, 6, 8, 13, 6, 5, 15, 13, 11, 11]
    h = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
    msg = bytearray(data) + b'\x80'
    msg += b'\x00' * (-(len(msg) + 8) % 64)
    msg += (8 * len(data)).to_bytes(8, 'little')
    for off in range(0, len(msg), 64):
        X = [int.from_bytes(msg[off + 4 * i:off + 4 * i + 4], 'little') for i in range(16)]
        al, bl, cl, dl, el = h
        ar, br, cr, dr, er = h
        for j in range(80):
            t = (rol((al + f(j, bl, cl, dl) + X[RL[j]] + KL[j // 16]) & M, SL[j]) + el) & M
            al, el, dl, cl, bl = el, dl, rol(cl, 10), bl, t
            t = (rol((ar + f(79 - j, br, cr, dr) + X[RR[j]] + KR[j // 16]) & M, SR[j]) + er) & M
            ar, er, dr, cr, br = er, dr, rol(cr, 10), br, t
        h = [(h[1] + cl + dr) & M, (h[2] + dl + er) & M, (h[3] + el + ar) & M,
             (h[4] + al + br) & M, (h[0] + bl + cr) & M]
    return b''.join(v.to_bytes(4, 'little') for v in h)

def bech32(hrp, data):
    CH = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l'
    def polymod(values):
        gen = [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
        c = 1
        for v in values:
            b = c >> 25
            c = ((c & 0x1FFFFFF) << 5) ^ v
            for i in range(5):
                if (b >> i) & 1: c ^= gen[i]
        return c
    acc = bits = 0; five = []
    for byte in data:
        acc = (acc << 8) | byte; bits += 8
        while bits >= 5:
            bits -= 5; five.append((acc >> bits) & 31)
    if bits: five.append((acc << (5 - bits)) & 31)
    exp = [ord(x) >> 5 for x in hrp] + [0] + [ord(x) & 31 for x in hrp]
    pm = polymod(exp + five + [0] * 6) ^ 1
    return hrp + '1' + ''.join(CH[d] for d in five + [(pm >> 5 * (5 - i)) & 31 for i in range(6)])

def eip55(addr20):
    hx = addr20.hex()
    hh = keccak256(hx.encode()).hex()
    return '0x' + ''.join(c.upper() if int(hh[i], 16) >= 8 else c for i, c in enumerate(hx))

prefix = sys.argv[1]
for path in sys.argv[2:]:
    with open(path) as fh:
        k = fh.read().strip().lower()
    k = k[2:] if k.startswith('0x') else k
    if not re.fullmatch('[0-9a-f]{64}', k) or not 0 < int(k, 16) < N:
        sys.exit(f'{path}: not a secp256k1 private key (0x + 64 hex)')
    x, y = ec_mul(int(k, 16))
    evm = keccak256(x.to_bytes(32, 'big') + y.to_bytes(32, 'big'))[12:]
    compressed = bytes([2 + (y & 1)]) + x.to_bytes(32, 'big')
    std = ripemd160(hashlib.sha256(compressed).digest())
    print(f'{path.rsplit("/", 1)[-1]}\t{eip55(evm)}\t{bech32(prefix, std)}\t{bech32(prefix, evm)}')
PY
  ) || die "could not derive the addresses"
  rows=()
  echo
  echo '| key file | role | EVM address (ISM validators entry; fund with ETH where it signs on the EVM chain) | SOVR address, standard derivation (fund with usovr — cosmosKey signer) | SOVR address, eth-style (cross-check only) |'
  echo "|---|---|---|---|---|"
  while IFS=$'\t' read -r f eth cosmos ethstyle; do
    if [ -f "$keydir/${f%.hex}.address" ]; then
      [ "$(tr 'A-F' 'a-f' < "$keydir/${f%.hex}.address")" = "$(printf '%s' "$eth" | tr 'A-F' 'a-f')" ] \
        || die "$f: the derived EVM address differs from the one cast reported at generation; do not use these addresses"
    fi
    role="$f"
    case "$f" in
      validator-sovr-*) role="SOVR-origin seat ${f#validator-sovr-}"; role="${role%.hex}" ;;
      validator-evm-*)  role="EVM-origin seat ${f#validator-evm-}";  role="${role%.hex}" ;;
      relayer-sovr.hex) role="relayer SOVR signer" ;;
      relayer-evm.hex)  role="relayer EVM signer" ;;
    esac
    case "$f" in validator-sovr-*|relayer-sovr.hex) ;; *) cosmos="—"; ethstyle="—" ;; esac
    echo "| $f | $role | $eth | $cosmos | $ethstyle |"
    rows+=("$(jq -cn --arg f "$f" --arg r "$role" --arg e "$eth" --arg c "$cosmos" --arg s "$ethstyle" '{file:$f, role:$r, evm_address:$e, sovr_address:$c, sovr_address_eth_style:$s}')")
  done <<< "$derived"
  printf '%s\n' "${rows[@]}" | jq -s '.' > "$keydir/addresses.json"
  echo
  echo "wrote $keydir/addresses.json (public data — copy it out for Sovren operations and the ISM proposals)."
  echo "Funding: EVM addresses of EVM-origin seats + the relayer EVM signer need gas on the EVM chain; the"
  echo "standard SOVR addresses of SOVR-origin seats + the relayer SOVR signer need usovr. The agent's first"
  echo "log lines name the signer it uses; it must be the same address."
  echo "ISM validators lists: SOVR-side multisig ISM = the EVM addresses of the EVM-origin seats; Base-side"
  echo "multisig ISM = the EVM addresses of the SOVR-origin seats (each ISM verifies the OTHER chain's origin)."
  ;;

seal)
  need kubectl kubeseal
  ctx=""; ns=""; out=""; storage_env=""; gcs_sa=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --context) ctx="$2"; shift 2 ;;
      --namespace) ns="$2"; shift 2 ;;
      --out) out="$2"; shift 2 ;;
      --storage-env) storage_env="$2"; shift 2 ;;
      --gcs-sa) gcs_sa="$2"; shift 2 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  if [ -z "$ctx" ] || [ -z "$ns" ] || [ -z "$out" ]; then die "seal needs --context, --namespace and --out"; fi
  [ -d "$out" ] || die "--out $out is not a directory"
  seal() { # name, then kubectl --from-* args
    local name="$1"; shift
    kubectl create secret generic "$name" --namespace "$ns" "$@" --dry-run=client -o yaml \
      | kubeseal --context="$ctx" --controller-namespace=kube-system --controller-name=sealed-secrets-controller --format=yaml \
      > "$out/$name.sealed.yaml"
    echo "sealed $out/$name.sealed.yaml (cluster context $ctx, namespace $ns)"
  }
  args=(); for f in $(list_keys | grep '^validator-sovr-' || true); do n="${f#validator-sovr-}"; args+=(--from-file="validator-$n=$keydir/$f"); done
  [ ${#args[@]} -eq 0 ] || seal hyperlane-validator-sovr-keys "${args[@]}"
  args=(); for f in $(list_keys | grep '^validator-evm-' || true);  do n="${f#validator-evm-}";  args+=(--from-file="validator-$n=$keydir/$f"); done
  [ ${#args[@]} -eq 0 ] || seal hyperlane-validator-evm-keys "${args[@]}"
  if [ -f "$keydir/relayer-sovr.hex" ] && [ -f "$keydir/relayer-evm.hex" ]; then
    seal hyperlane-relayer-keys --from-file="sovr.hex=$keydir/relayer-sovr.hex" --from-file="evm.hex=$keydir/relayer-evm.hex"
  fi
  if [ -n "$storage_env" ]; then
    if ! grep -q '^AWS_ACCESS_KEY_ID=' "$storage_env" || ! grep -q '^AWS_SECRET_ACCESS_KEY=' "$storage_env"; then
      die "$storage_env must define AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY"
    fi
    seal hyperlane-checkpoint-storage --from-env-file="$storage_env"
  elif [ -n "$gcs_sa" ]; then
    seal hyperlane-checkpoint-storage --from-file="gcs-service-account.json=$gcs_sa"
  else
    echo "NOTE: no --storage-env / --gcs-sa given — hyperlane-checkpoint-storage not sealed (validators cannot start without it)."
  fi
  echo "next: add the sealed files to your kustomization.yaml, commit, then: $0 destroy $keydir"
  ;;

destroy)
  [ -d "$keydir" ] || die "$keydir does not exist"
  if command -v shred >/dev/null 2>&1; then wipe() { shred -u "$1"; }
  elif command -v gshred >/dev/null 2>&1; then wipe() { gshred -u "$1"; }
  else wipe() { rm -P "$1" 2>/dev/null || rm -f "$1"; }; fi
  find "$keydir" -type f | while IFS= read -r f; do wipe "$f"; done
  # A RAM disk's keydir is a mount point: rm -rf fails with "Resource busy"
  # after the files are already wiped. Leave the empty mount for the caller
  # to eject (README) and only remove ordinary directories.
  if [ "$(df "$keydir" | awk 'NR==2 {print $NF}')" = "$(cd "$keydir" && pwd -P)" ]; then
    echo "hyperlane-agent-keys: $keydir is a mount point — files wiped; eject the volume to finish"
  else
    rm -rf "$keydir"
  fi
  echo "destroyed $keydir (a RAM-backed directory is the real guarantee; unmount/eject it too)"
  ;;
esac
