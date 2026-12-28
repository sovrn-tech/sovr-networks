# shellcheck shell=sh
# shellcheck disable=SC2034  # sourced: gate.sh and readback.sh (and the maintainers' tests) read these
# Expected values the verifier gate (gate.sh) and the read-back (readback.sh)
# hold the agent configuration to, per network. Sourced, never executed; POSIX
# sh, because the gate image has no bash. Selected by SOVR_CHAIN_ID: the gate
# refuses any other chain id.
#
# Why these are constants and not "whatever agent-config.json says": a
# message-id checkpoint binds the origin's merkle tree hook ADDRESS, and the
# SOVR-side multisig ISM takes that address from the relayer's metadata. A
# validator signs whatever its configured hook emits. So a config that points
# every seat at an attacker's hook makes every seat sign forged messages, with
# every chain id and endpoint genuine. Every seat therefore checks the
# addresses against this file, not against the file ops sent.
#
# Where the values come from, so you can check them yourself (all lowercase
# here; the gate compares case-insensitively). readback.sh does these checks
# for you:
#   SOVR ids        the singletons SOVR governance created (sovr-1 proposals
#                   19-21); the same ids on both networks. Your own node shows
#                   them: GET <REST>/hyperlane/v1/mailboxes/<id> (and its
#                   required_hook), /hyperlane/v1/merkle_tree_hooks/<id> and
#                   /hyperlane/v1/tokens/<id>.
#   Base, Base Sepolia mailbox / merkleTreeHook / validatorAnnounce:
#                   Hyperlane's registry (github.com/hyperlane-xyz/
#                   hyperlane-registry, chains/<chain>/addresses.yaml) at the
#                   HYPERLANE_REGISTRY_COMMIT in VERSIONS. On chain, the merkle
#                   tree hook's and the validator announce's mailbox() return
#                   the mailbox, and the mailbox's localDomain() is the chain id.
#   Router          the SOVR bridge's HypERC20 router on Base (Base Sepolia for
#                   test-sovr-1); used by the relayer whitelist only.
#   reorgPeriod     set by governance: SOVR 1, Base "finalized". The agent
#                   image's built-in default for base is 10, so an omitted
#                   value is not the governance value.
#
# A change here is a change to what every seat will sign for: review it like
# a change to the verifier set.

PIN_SOVR_DOMAIN=1397708370
PIN_SOVR_MAILBOX=0x68797065726c616e650000000000000000000000000000000000000000000000
PIN_SOVR_MERKLE=0x726f757465725f706f73745f6469737061746368000000030000000000000001
# cosmosnative: the validator announce lives in the mailbox, so its id is the mailbox id
PIN_SOVR_VA=$PIN_SOVR_MAILBOX
PIN_SOVR_TOKEN=0x726f757465725f61707000000000000000000000000000010000000000000000
PIN_SOVR_REORG=1
PIN_EVM_REORG=finalized

# pins_select: set the EVM-side pins for $SOVR_CHAIN_ID; non-zero if unknown
pins_select() {
  case "${SOVR_CHAIN_ID:-}" in
    sovr-1)
      PIN_EVM_NAME=base
      PIN_EVM_CHAIN_ID=8453
      PIN_EVM_CHAIN_ID_HEX=0x2105
      PIN_EVM_DOMAIN=8453
      PIN_EVM_MAILBOX=0xea87ae93fa0019a82a727bfd3ebd1cfca8f64f1d
      PIN_EVM_MERKLE=0x19dc38aeae620380430c200a6e990d5af5480117
      PIN_EVM_VA=0x182e8d7c5f1b06201b102123fc7df0eaeb445a7b
      PIN_EVM_ROUTER=0x3c2e214b739d3e608864df7021761755ee890e92
      ;;
    test-sovr-1)
      PIN_EVM_NAME=basesepolia
      PIN_EVM_CHAIN_ID=84532
      PIN_EVM_CHAIN_ID_HEX=0x14a34
      PIN_EVM_DOMAIN=84532
      PIN_EVM_MAILBOX=0x6966b0e55883d49bfb24539356a2f8a673e02039
      PIN_EVM_MERKLE=0x86fb9f1c124fb20ff130c41a79a432f770f67afd
      PIN_EVM_VA=0x20c44b1e3beada1e9826cfd48beedabee9871ce9
      PIN_EVM_ROUTER=0x1b99703a50273774a5222df65da4889d671deb75
      ;;
    *) return 1 ;;
  esac
}
