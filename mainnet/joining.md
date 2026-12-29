# Joining Sovren Mainnet (`sovr-1`)

How to connect a node to `sovr-1`. Chain identity, versions, fees, and ports
are in [`chain-params.md`](./chain-params.md).

## 1. Node software

Node software is published on this repository's
[releases page](https://github.com/sovrn-tech/sovr-networks/releases). The current mainnet release
is [v0.28.1](https://github.com/sovrn-tech/sovr-networks/releases/tag/v0.28.1):

| Artifact | Notes |
|---|---|
| `sovrd-v0.28.1-linux-amd64-musl` | The chain daemon. linux/amd64, **statically linked** — no shared libraries and no `libwasmvm` to install; runs on glibc and musl (Alpine) hosts alike |
| `restore-snapshot.sh` | Optional helper that bootstraps a fresh node from a signed archive snapshot |
| `checksums.txt` | SHA-256 of both; verify before running |

Container image — the build every Sovren mainnet node runs, and the artifact the cosign
signature covers:

```
ghcr.io/sovrn-tech/sovrd:v0.28.1
digest:       sha256:aca2ae1b14667d566be5d804463736a4ddb700aa6bfe1a617a448e05c973839c
amd64 child:  sha256:d87a8865ffdfa0b498e68de38e3aba1dfa7f6e2e914156267316e6c34755bbfc
```

**Pin the digest, not the tag** — it is the exact image every Sovren mainnet node runs, so what you
execute is byte-identical to what the network validates with. `digest` is the multi-arch index:
pin it, and verify it with `cosign verify --key cosign.pub ghcr.io/sovrn-tech/sovrd@<digest>`
([`cosign.pub`](../cosign.pub)). The `amd64 child` line (the linux/amd64 image in the index) is for
reference only and carries no signature of its own.

**The downloadable `sovrd-v0.28.1-linux-amd64-musl` is a separate, statically linked build of the
same `v0.28.1` source tag — it is not extracted from the container image**, and the glibc `sovrd`
inside the image has a different checksum. The cosign signature above therefore says nothing about
the download. Verify it against `checksums.txt` from the same release page (sha256
`b81c58f50a0048644851a06c9f7c14e9152f4ab96a97dcf8002258ceaf39e510`) before running it, and prefer
the signed container where your setup allows. There is no glibc download for v0.28.1.

Do not run binaries or images obtained from any other source claiming to be Sovren node software —
this repository's releases page and the `ghcr.io/sovrn-tech` registry are the only official
channels.

### Wasm disable at height 3382821 (v0.28.1, no governance plan)

v0.28.1 is a **node-binary swap, not an `x/upgrade` plan**: no plan exists and cosmovisor has
nothing to switch. The binary disables all CosmWasm execution from **height 3382821**. A node on
v0.28.0 that applies block 3382821 computes a different state and **forks off `sovr-1`**.

- **Node not yet at height 3382821:** stop it, replace `sovrd` with v0.28.1, start it.
- **Node at or past height 3382821 on v0.28.0:** it holds divergent state. Stop it, install v0.28.1,
  run `sovrd rollback` (without `--hard`) until the node is at height 3382820, then start it so it
  replays 3382821 under v0.28.1. If the rollback fails, resync from a node on v0.28.1 or from a
  snapshot made after the correction.
- **Cosmovisor:** put the v0.28.1 binary in `<DAEMON_HOME>/cosmovisor/current/bin/sovrd` (or
  repoint `current`), then restart.
- **Compatibility range:** v0.28.1 replays heights 2819382–3382820 identically to v0.28.0, and is
  **required** from 3382821. Heights below 2819382 still follow the ladder below.
- **Snapshots:** a snapshot at or above 3382821 needs v0.28.1. A snapshot at or above 3382821
  made before the correction holds the divergent state and is unusable, even with v0.28.1.

### Upgrade at height 2819382 (v0.28.0, governance plan `v0.28.0-security-hardening`)

`sovr-1` halted at height 2819382 on 2026-11-09 (20:48 UTC) under gov proposal 17 and resumed on
v0.28.0 nine minutes later. Unlike the v0.27.4 fork below, this **is** a governance `x/upgrade`
plan, so the normal Cosmos SDK upgrade mechanics apply:

- **Cosmovisor switches automatically** when the v0.28.0 binary is staged at
  `<DAEMON_HOME>/cosmovisor/upgrades/v0.28.0-security-hardening/bin/sovrd` (the exact plan name).
  The plan carries no binary-download info, so `DAEMON_ALLOW_DOWNLOAD_BINARIES` does nothing —
  stage the binary yourself.
- **Manual:** a v0.27.4 node stops at 2819382 with
  `UPGRADE "v0.28.0-security-hardening" NEEDED at height: 2819382` (and writes
  `data/upgrade-info.json`). Stop it, replace the binary with v0.28.0, start it. Do **not** start
  v0.28.0 before your node has reached that height.
- **Binary ladder when catching up:** heights 2633375–2819381 need v0.27.4; 2819382–3382820 need
  v0.28.0 or v0.28.1; 3382821 and above need v0.28.1. A node syncing from an older height runs
  v0.27.4 until it halts at 2819382, then switches (cosmovisor does this for you).
- **Snapshots:** a snapshot taken at height 2819382–3382820 needs v0.28.0 or v0.28.1 from the start (v0.28.1 for 3382821 and above). A
  pre-upgrade snapshot at or above 2633375 starts under v0.27.4 and switches at the halt.
- **What changed:** see the [CHANGELOG](../CHANGELOG.md) entry of 2026-11-09 — security hardening
  across several modules and the conversion of node-license tranches T02–T09 to fixed price. No
  governance parameter changed.

#### Fork at height 2633375 (v0.27.4, not a governance upgrade)

`sovr-1` halted at height 2633375. v0.27.4 forks the chain at that height to roll back gov
proposal 16 (see [CHANGELOG](../CHANGELOG.md)).

- **This is not a governance `x/upgrade` plan.** The v0.27.4 binary schedules the
  `v0.27.4-emission-rollback` plan itself, on `sovr-1` at height 2633375 only. A v0.27.3 node does
  not get an upgrade plan or an `upgrade-info.json` file. Cosmovisor does **not** switch binaries
  automatically. Replace the binary manually.
- **Before restart:** on the node RPC, check the applied height:

  ```
  curl -s localhost:26657/abci_info | jq -r .result.response.last_block_height
  ```

  It must print `2633374`. `/status` can show 2633374 or 2633375, because the block store can
  already hold block 2633375. Then stop the node, replace the binary with v0.27.4, and start it.
- **Height 2633374 and below:** v0.27.4 replays these blocks without change.
- **Height 2633375 and above:** you must use v0.27.4. A v0.27.3 node cannot apply block 2633375.
- **Snapshots:** use a snapshot at or below height 2633374. A later snapshot is usable only if
  it records the rollback as applied. Without that record, v0.27.4 stops with an error above
  height 2633375.

## 2. Initialize the node home

```
sovrd init <your-moniker> --chain-id sovr-1
```

This creates `$HOME/.sovr/config/` (the genesis copy in the next step
overwrites the freshly generated placeholder genesis).

## 3. Genesis

Use the canonical genesis file from this directory and verify it first:

```sh
shasum -a 256 -c genesis.sha256   # must print: genesis.json: OK
cp genesis.json $HOME/.sovr/config/genesis.json
```

Expected SHA-256:
`04529695e7ccfe32fcf3bc8031c343056d27cbe4aa3b3046027e27065bb9a855`

## 4. Peers

All Sovren bootstrap peers are published as DNS names; Sovren never publishes
raw-IP peer strings.

**Seeds** (`p2p.seeds` in `config.toml`):

```
381af5e4d0d5e24af3bb4d506b06081399622d01@seed1.mainnet.sovrchain.net:32000,68d9058a5dd7062d72d917ae8f2a2e30101b5a74@seed2.mainnet.sovrchain.net:32001
```

**Persistent peers** (`p2p.persistent_peers` in `config.toml`), optional if
seeds are configured:

```
24ebffde61a15df70687df28d9d9259dcb4beb64@sentry1a.mainnet.sovrchain.net:32200,6ee852fb24a636109f49a6b7184c8533d60d71ae@sentry1b.mainnet.sovrchain.net:32201,f9f287196905f574334d87370ee28369814a01eb@sentry2a.mainnet.sovrchain.net:32220,d41608b237019c09281c9542bbe90532b03b65ea@sentry2b.mainnet.sovrchain.net:32221,b8c805f050e090edf52fcd5169e239826ffb21a5@sentry3a.mainnet.sovrchain.net:32240,a49544b198f062c893b849a37389a227a51b40d4@sentry3b.mainnet.sovrchain.net:32241
```

## 5. Gas price

Set the node's minimum gas price at or above the network floor:

```toml
# app.toml
minimum-gas-prices = "0.001usovr"
```

Clients should submit at the recommended `0.025usovr` (see
[`chain-params.md`](./chain-params.md)).

## 6. State sync

Sovren does not yet publish state-sync snapshots or trusted-height/hash
parameters. This section gains the state-sync RPC servers and trust
parameters when that service is published; until then, new nodes sync from
genesis.

## 7. Public endpoints

| Kind | URL |
|---|---|
| RPC | https://rpc.sovrchain.net |
| REST | https://api.sovrchain.net |

These endpoints carry **browser-grade per-IP rate limits**: they are sized
for wallets, explorers, and light integration use — not for production data
planes, custody-critical operations, or bulk indexing. For those workloads,
run your own node using this guide. Live endpoint health is published at
https://sovrscan.com/node-health.

---

*Source note: peers, endpoints, and checksums verified by the Sovren team
against the live network and the v0.28.0 release manifest, 2026-11-09.*
