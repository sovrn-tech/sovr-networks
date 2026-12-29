# Running a SOVR bridge verifier seat

This is the operator's guide to one **verifier seat** of the SOVR ↔ Base
bridge: what the role is, what you are responsible for, and how to bring a
seat from an empty host to signing. It is written for the person who will
administer the seat, inside or outside Sovren.

New to this? Start with [`GETTING-STARTED.md`](GETTING-STARTED.md), a
step-by-step walk-through from an empty VM or Kubernetes cluster to a working
seat. This page is the reference it points into.

Files in this directory:

| File | Purpose |
|---|---|
| `GETTING-STARTED.md` | Step-by-step bring-up for a first-time operator: Docker Compose on a VM, or Kubernetes |
| `FULL-NODE.md` | The SOVR full node a seat reads from, using the public validator method without its staking steps |
| `docker-compose.yml` | The seat: two validator containers + the chain-identity gate |
| `k8s/seat.yaml` | The same seat as one Kubernetes pod (gate + two validators), same scripts and pinned images |
| `gate.sh` | The gate: every 5 min validates an immutable snapshot of `agent-config.json` (endpoints, chain and domain ids, the pinned addresses, finality) and publishes that snapshot plus a marker (its hash + host boot id) |
| `pins.sh` | The values every seat must sign for, per network: both mailboxes, merkle tree hooks and validator announces, and `reorgPeriod`. The gate refuses a config that differs |
| `readback.sh` | Read-back you run yourself: checks `pins.sh` and your `agent-config.json` against Hyperlane's registry, Base and your own SOVR node (§5.5) |
| `Dockerfile.gate` | The gate's image: curl, jq and grpcurl copied from their publishers' images by digest; nothing is installed from a package repository |
| `hyperlane-agent-keys.sh` | Key ceremony script (self-contained, so a seat needs no other repository) |
| `VERSIONS` | The pinned agent image and the Hyperlane registry commit the read-back checks against |
| `validator-entrypoint.sh` | Runs inside each validator container: waits for a valid marker, loads a private copy of the published snapshot, starts the validator, and stops it if the marker is lost or names a different config |
| `.env.example` | Every operator input; copy to `.env` (git-ignored by `.gitignore` here) |
| `full-node.override.yml` | Compose override that turns the public validator compose into the seat's SOVR full node (`FULL-NODE.md`) |
| `agent-config.json` | Chain metadata handed out by Sovren operations (git-ignored; not in the repo) |

## 1. What a seat is

Every bridge transfer is a Hyperlane message. Before Base mints wrapped SOVR,
or SOVR releases escrowed SOVR, a **threshold of verifier keys** must have
signed the checkpoint containing that message. The verifiers are the bridge's
trust root. The chain-side policy module bounds what a valid message may do;
only the verifiers decide whether a message is real.

One seat is **two copies of the official Hyperlane validator agent**, the
published image, nothing built by Sovren:

| Agent | Watches | Signs | Needs |
|---|---|---|---|
| SOVR-origin | the SOVR mailbox, through a SOVR node's RPC + gRPC | SOVR → Base checkpoints | its own key; a SOVR node you trust |
| Base-origin | the Base mailbox, through a Base RPC | Base → SOVR checkpoints | its own key; a Base RPC that serves the `finalized` tag |

Each agent publishes its signatures to **its own folder of your S3 bucket**.
Sovren's relayer collects them. After the one-time announce transaction per
key you never submit anything on chain.

A seat is **not** a SOVR chain validator: no staking, no block production, no
consensus key, no gas after the announce.

## 2. Your responsibilities

| Duty | In practice | How often |
|---|---|---|
| Keep both agents running | Two containers, about 50 MiB of memory together, negligible CPU, 2 GiB of disk | Continuous |
| Keep the keys where the agents run | Each key exists only on the host that signs with it. Never copy it, share it, or back it up elsewhere | Always |
| Run on infrastructure only you administer | Your own cloud account or machine, your own credentials, your own bucket. Nobody who administers another seat administers yours | Always |
| Watch your seat's alerts | §6. Respond within one business day | As they fire |
| Stop attesting on the §7 triggers | Declared pause, unapproved upgrade, divergence, reconciliation failure, limit breach, critical alert, suspected compromise. Restart on the all-clear | Rare |
| Apply agent upgrades | Pinned image bumps announced by Sovren operations (`VERSIONS`), one seat at a time, on the announced day | A few times a year |
| Take part in drills | Rotation and failover exercises run by Sovren operations | Quarterly |
| Hand over cleanly | A seat changes hands only through a key rotation (§8), never by passing the key | On role change |

**Uptime.** The launch set is 4 of 6 seats, so two can be down with no effect on users. Below
quorum, transfers *wait* and are never lost. So the requirement is
coordination, not high availability: announce planned downtime so no more than
one seat is down at a time, and come back promptly when alerted.

## 3. Independence rules (why "distribute the keys" is not enough)

The agent signs automatically with a key loaded into the running process.
Whoever administers the host controls the key, whatever name is on it. The
seat is independent only if its **administrative domain** is: one cloud
account or physical environment, with its own administrator credentials,
administered by one person who holds no administrator rights in any other
seat's domain.

- At most two seats per domain; at most two seats in Sovren's production
  Kubernetes cluster.
- Never on a host that also runs a SOVR chain validator.
- Keys are generated **on the seat host**, in a RAM-backed directory, by the
  domain's administrator, and never leave it. Two keys per seat, one per
  origin, never reused for anything else.
- **Kubernetes exception:** a cluster has no shell for the ceremony, so on
  Kubernetes the keys are generated off the cluster and loaded into a
  Secret. Where and how you do that is up to you, as the domain's
  administrator; GETTING-STARTED §3B.2 shows one way.
- Own bucket folder per agent (the relayer requires a distinct path per
  validator key); own monitoring.
- A backup person sits in the same domain and never receives a key copy.

## 4. Prerequisites

Host: Linux x86_64 (the agent image is published for amd64 and arm64), Docker
with Compose v2, 1 vCPU, 1 GiB RAM, 10 GiB disk, outbound internet, a stable
host clock (NTP). No inbound ports are required; the metrics ports bind to
localhost.

Accounts and endpoints:

- An **S3 bucket** you own: public read and list, writes only by a credential
  you keep on the seat host. This recipe is S3-only. The agent also supports
  GCS (`checkpointSyncer.type gcs` with a service-account file), but the
  compose file and `.env.example` here do not wire it; ask Sovren operations
  before using it.
- A **SOVR node RPC (26657), gRPC (9090) and REST (1317)** in your own
  domain: your own sentry or full node ([`FULL-NODE.md`](FULL-NODE.md)). For
  a seat inside Sovren's cluster, the in-cluster nodes. Not Sovren's public gateway
  (`rpc`/`api`/`grpc.sovrchain.net`; the gate warns when it sees one), and
  never a validator's own RPC. These URLs go into `agent-config.json`, not
  into `.env`.
- **Two Base mainnet RPC providers** that support the `finalized` block tag,
  with `"rpcConsensusType": "quorum"` so they must agree (the gate warns on
  fewer than two, or on another mode). Also in `agent-config.json`. List every
  provider under `rpcUrls`; the gate refuses `customRpcUrls` overrides, because
  they would send the agent to an endpoint it never checked. The gate also
  refuses a provider that does not answer `eth_getBlockByNumber("finalized")`
  with a block at most `GATE_BASE_FINALIZED_MAX_AGE` seconds old (default
  3600; on 2026-12-03 Base's finalized block trailed the clock by 14 to 20
  minutes, Base Sepolia's by 18 to 25), or that errors or rate-limits
  `eth_getLogs` on the merkle tree hook (the public `mainnet.base.org` does:
  `-32011 request limit reached`). The gate and `readback.sh` name a provider
  by host and port only, never its path, query or credentials.
- **Independent data sources (required).** A validator signs what its
  endpoints tell it. If four seats read from one compromised node or
  provider, that source alone can make them sign a forged message. So: your
  SOVR node is in your own domain; no SOVR node, and no Base provider account,
  serves more than two seats; and you record your providers (host names, never
  a URL with a key in it) in your seat record with Sovren operations.
  `readback.sh` prints them for you. The gate cannot see who runs an
  endpoint, so this rule is yours to keep.
- `cast` (Foundry) on the host for key generation and funding checks,
  `python3` (standard library only) for the key script's address derivation,
  and `docker`.

Chain-side input you receive from Sovren operations once the on-chain
instances exist: `agent-config.json` with the SOVR and
Base mailbox, merkle-tree hook and validator-announce addresses, the index
start heights and the chain names, into which you put your own RPC URLs.
Until you have that file the agents have nothing to point at; do not start
them with a guessed one.

**Do not trust the addresses in that file because of where it came from.** A
checkpoint signs the address of the origin's merkle tree hook, and the agent
signs whatever that contract emits. One wrong address in a file every seat
copies would make every seat sign forged messages, with every chain id and
endpoint genuine. So the gate holds the file to
`pins.sh`: the mailbox, merkle tree hook and validator announce of both
chains, and `blocks.reorgPeriod` (SOVR `1`, Base `"finalized"`, as set by
governance; the image's own default for Base is 10 blocks, so the value must
be in the file).
Any other value, an omitted one, or a second spelling of the same key, and the
validators do not start. `pins.sh` comes from the repository commit you
checked out, so you also run the read-back (§5.5), which checks those
constants against Hyperlane's registry and the chains themselves.

## 5. Bring-up

The order matters: the env file is prepared **before** the key ceremony, so
the ceremony's keys are written into it once and nothing later overwrites
them.

### 5.1 Prepare the env file

```sh
cd sovr-networks/deploy/verifier-seat         # in your clone of the public repository
cp -n .env.example .env && chmod 600 .env     # -n: never overwrite an existing .env
```

Fill in the chain names (they must equal the keys under `chains` in the
`agent-config.json` you will receive), the bucket name and region. Leave the
two key lines as zeros for now.

### 5.2 Key ceremony (on the seat host)

```sh
# one command: if the RAM-backed mount fails, nothing is generated
# Linux: generate refuses while swap is on (a key could be swapped to disk):
# run `sudo swapoff -a` first and `sudo swapon -a` after the ceremony.
d=$(mktemp -d) && sudo mount -t tmpfs -o size=1m,mode=0700,uid="$(id -u)",gid="$(id -g)" none "$d" \
  && ./hyperlane-agent-keys.sh generate  "$d" --sovr-seats 1 --evm-seats 1 --no-relayer \
  && ./hyperlane-agent-keys.sh addresses "$d"   # prints public addresses, writes addresses.json
```

Edit `.env` in place and set `SOVR_ORIGIN_KEY` to the contents of
`validator-sovr-0.hex` and `BASE_ORIGIN_KEY` to `validator-evm-0.hex`. Check
both lines are no longer zeros (`grep -c 0x0000 .env` must print `0`). Only
if that check passes, destroy the directory (`./hyperlane-agent-keys.sh destroy "$d"`). `.env` is now
the only copy of the keys; it is git-ignored. Send the **public** addresses
(`addresses.json`) to Sovren operations; the EVM-style addresses go into the
two multisig ISMs. The script never prints a private key; neither should you.

Fund the announce transactions:

- SOVR-origin key: with `signer.type cosmosKey` the agent signs from the
  **standard** Cosmos secp256k1 address of the key (the `sovr1…` address in
  the `addresses` table), **not** an ETH-style derivation (tested on
  testnet). Fund that address with about
  1 SOVR. The agent prints the address it will sign from as
  `chain_signer_string` in its first log lines; if it differs from what you
  funded, fund the logged one.
- Base-origin key: fund its `0x` address with about 0.002 ETH on Base.

### 5.3 Bucket

Create the bucket, allow anonymous `GetObject` on all objects and anonymous
`ListBucket` on the bucket (GETTING-STARTED §2.2 says why), and create an
access key that can write to it. Put the credential in `.env`. The agents
write `checkpoint_<index>.json` files and a `checkpoint_latest_index.json`
marker under `sovr/` and `base/`; nothing else lives there.

### 5.4 Config, gate, start

```sh
cp /path/from/ops/agent-config.json ./agent-config.json   # then edit in your own RPC/gRPC/REST URLs
# the read-back (§5.5) first; the seat starts only if it exits 0 ("read-back:
# every value matches"). On MISMATCH it exits non-zero and nothing starts.
docker compose run --rm \
  -e SOVR_REST_URL=http://<your node>:1317 \
  -e BASE_RPC_URLS="https://<provider A> https://<provider B>" readback \
  && docker compose up -d \
  && docker compose logs -f gate
```

Run the read-back before the first start: the gate holds the file to
`pins.sh`, and only the read-back checks `pins.sh` itself against sources
Sovren doesn't control. A validator started on a wrong pin would publish
checkpoints before anyone noticed.

The **gate** container loops every 5 minutes. It copies `agent-config.json`
to an immutable snapshot and checks it the way the agent will read it (the
agent ignores the case of keys and any `_`, `-` or space in them, so the gate
does too and refuses two spellings of one key):

- the file holds only `chains`; for both chains the protocol, domain id
  (1397708370, 8453), chain id, mailbox, merkle tree hook, validator announce
  and `blocks.reorgPeriod` equal `pins.sh`;
- the *effective* endpoints the agents will use, every `rpcUrls`, `grpcUrls`
  and `restUrls` entry of both chains: each SOVR RPC, gRPC and REST endpoint
  serves `sovr-1` (testnet shares the Hyperlane domain and the instance ids,
  so the network is checked on all three); each SOVR REST shows the pinned
  mailbox with the SOVR domain and the pinned merkle tree hook as its required
  hook; each Base RPC serves 8453 and, on it, the pinned merkle tree hook and
  validator announce both belong to the pinned mailbox;
- the validator's Base data path, on every Base RPC: a `finalized` block no
  older than an hour, and `eth_getLogs` on the merkle tree hook over the
  range the agent indexes with, the last `index.chunk` + 1 finalized blocks.
  Set `chains.base.index.chunk` explicitly (1 to 100000) to a range every
  one of your Base RPCs accepts. A free-tier key can pass every other check
  and still fail here: Alchemy's free tier caps `eth_getLogs` at 10 blocks;
- a `customRpcUrls` override on either chain fails the check.

It logs a `WARN` line, without failing, for a public Sovren gateway endpoint,
a single SOVR RPC host, fewer than two Base RPCs, or Base not in `quorum`
mode (§4). The gate's tools
are baked into its image by digest (`Dockerfile.gate`); the first
`docker compose up -d` builds it locally.
On success it publishes the snapshot it validated, plus a marker holding that
snapshot's hash, the host's boot id and the time of the pass. A failed pass
logs why (`FAILED: 1 of 3 …`). The gate removes the marker only after
`GATE_FAIL_THRESHOLD` failed passes in a row (default 3; set in `.env`, or
in the gate container's env in `k8s/seat.yaml`), so
a public RPC that answers wrongly once does not stop the seat; until then it
keeps the last passing marker. `GATE_FAIL_THRESHOLD=1` stops the seat on the
first failed pass.

The validators never read your `agent-config.json`. Each one takes a private
copy of the snapshot the gate published and runs that, so a validator can only
ever run bytes the gate checked. **On every start** it requires a marker
from a *passing* gate check made after that start, from this boot, naming the
hash of the copy it loaded. A pass from before the start does not count,
however recent, so each start waits for the gate's next pass (up to 5
minutes) and nothing starts while the gate is down or failing. Docker's automatic restarts bypass `depends_on`, which
is why the check lives in the entrypoint. **While it runs** the marker must
stay fresh (under 15 minutes): the entrypoint re-checks the marker every minute and stops the
validator if the gate has removed it, it has gone stale, or the gate has since
validated a different config. The container then restarts, waits at the gate,
and loads the newly validated snapshot.

**How long a failing seat keeps signing.** A running validator stops within a
minute of the gate removing the marker. With the default threshold that is
about **11 minutes after the first failed pass**: two more 5-minute passes,
then the watch interval. If you know the seat is signing on something wrong
(a wrong config, a compromised provider), don't wait for the gate: run
`docker compose stop validator-sovr validator-base`.
The gate holds no key and no bucket credential; each validator holds only its
own origin key.

### 5.5 Verify

- `docker compose logs gate` ends with `GATE … ok … marker refreshed for config <hash>`,
  and shows no `WARN` line.
- **Read-back** (before the first start, §5.4, and after every new
  `agent-config.json` or `pins.sh`): with your own endpoints,

  ```sh
  docker compose run --rm \
    -e SOVR_REST_URL=http://<your node>:1317 \
    -e BASE_RPC_URLS="https://<provider A> https://<provider B>" readback
  ```

  It reads the Base addresses from Hyperlane's registry on GitHub (at the
  commit pinned in `VERSIONS`, and at `main`), from Base
  through each of your providers, and the SOVR instances from your node, and
  compares each with `pins.sh` and with your `agent-config.json`. It must end
  with `read-back: every value matches`. Send its output, with the provider
  list it prints, to Sovren operations for your seat record. A `MISMATCH` line means: do not start the
  seat, and tell the bridge operations channel. The same script runs on any
  host with `curl` and `jq` (`sh readback.sh`; the header lists its inputs).
- Validator logs: `gate ok; starting with validated config <hash>`, then the announce on first start
  (`MsgAnnounceValidator` on SOVR; the `ValidatorAnnounce` contract on Base),
  then the checkpoints it signs. "Insufficient funds" at announce means §5.2
  funding.
- Bucket: `checkpoint_latest_index.json` appears under each folder and its
  index advances whenever the origin mailbox dispatches a message.
- Metrics: `curl -s localhost:9190/metrics | grep hyperlane_latest_checkpoint`
  (SOVR-origin) and the same on `:9191` (Base-origin). Compose publishes them
  on those host ports (not 9090, which a SOVR node on the same VM uses for
  gRPC); on Kubernetes, `kubectl port-forward <pod> 9190:9090 9191:9091`. The `validator_processed`
  series should equal `validator_observed` once caught up.
- Sovren operations confirms your two announcements are visible on both
  chains and that the relayer fetches your signatures.

## 6. Monitoring

Scrape both metrics ports with your own Prometheus, or let Sovren's scrape
them if you expose them privately. The alert rules Sovren runs for its own
seats are `HyperlaneAgentDown`, `HyperlaneCriticalError`,
`HyperlaneContractSyncStale`, `HyperlaneValidatorSigningLag` and
`HyperlaneValidatorNotConsistent`; ask Sovren operations for the rule file and
reuse it.

At minimum, alert on three things. First, a validator container restarting
or the gate marker missing for more than ten minutes. Second, **persistent
signing lag**: `hyperlane_latest_checkpoint{phase="validator_observed"}`
minus `{phase="validator_processed"}` greater than zero for more than fifteen
minutes once the two were equal. Checkpoint indices advance only when the
origin mailbox dispatches a message, so "the index is not moving" is normal
during quiet periods and is not an alert. Third, **stalled indexing**: the
agent's contract-sync cursor not advancing while the origin chain produces
blocks (`HyperlaneContractSyncStale` is that rule).

## 7. Stop attesting

The agents guarantee message-level safety on their own, but the **decision to
stop signing** is yours: stock agents keep attesting through every condition
below except finality. Stop both agents (`docker compose stop
validator-sovr validator-base`) and tell the bridge operations channel when
any of these holds:

| # | Trigger | How you learn of it |
|---|---|---|
| 1 | Sovren declares a bridge pause or an incident and asks verifiers to stop | The bridge operations channel (you are added to it when your seat is confirmed) |
| 2 | A route or the bridge is **paused** by governance or the emergency group | Same channel, and on chain: `GET <your SOVR REST>/sovr/evmbridge/v1/pause_status/8453` shows any scope paused. Poll it from your monitoring every minute and alert on a change |
| 3 | A SOVR chain upgrade is in progress that governance has not approved, or your SOVR node runs a binary you did not expect | Sovren announces every approved upgrade in advance; an unannounced halt or binary change is the trigger |
| 4 | **Data-source disagreement**: two SOVR nodes return different block hashes for the same committed height, or two Base providers return different block hashes for the same finalized block number | Your own monitoring, comparing at a **common height**: SOVR `GET /block?height=<H>` → `.result.block_id.hash` on both nodes for the same `H` (a few blocks behind the lower of the two heads); Base `eth_getBlockByNumber("finalized")` hash from each provider for the same number. A height difference alone is lag, not disagreement; alert on sustained lag separately |
| 5 | **Collateral reconciliation fails**: escrow, collateral and liability no longer agree | The reconciler's alert in the operations channel; on chain: `GET <your SOVR REST>/sovr/evmbridge/v1/collateral/8453` with `solvent: false` |
| 6 | **Volume beyond the configured limits** is being attempted repeatedly, or limits were changed without an announced proposal | The operations channel; configured values: `GET <your SOVR REST>/sovr/evmbridge/v1/routes/8453` (per-transfer bounds, windows, cap — poll and alert on any change); current usage: `GET …/limits/8453` |
| 7a | **The gate fails** (an endpoint or the config stopped checking out) | Automatic after 3 failed gate passes in a row (`GATE_FAIL_THRESHOLD`): the gate removes its marker and the entrypoint stops both validators within a minute, about 11 minutes after the first failed pass (§5.4). `docker compose logs gate` shows each failed pass (`FAILED: 1 of 3 …`) and which check failed. To stop sooner, `docker compose stop validator-sovr validator-base`. Fix the config or the endpoint; the validators restart on their own when the gate passes. Tell the channel if it was not your doing |
| 7b | An **active critical security alert** for the bridge, Hyperlane or the chain | The operations channel; Sovren's security contact |
| 8 | You suspect your key or host is compromised | Say so immediately. The emergency pause group can contain the bridge within minutes; your seat is then rotated out (§8) |

Until Sovren publishes the public bridge status page, the operations channel
is the authoritative source for triggers 1, 5, 6 and 7b; the on-chain queries
above let you confirm 2, 5 and 6 from your own node without waiting for a
message, and 7a needs no message at all. Restart only on the all-clear. A paused seat costs nothing: the
threshold absorbs up to two missing seats, and a returning seat signs the
latest checkpoints without catching up.

## 8. Maintenance

- **Agent upgrades.** Sovren announces a new pinned digest. Update the image
  line, `docker compose up -d` (the gate re-validates before each validator
  restarts), confirm checkpoints advance. Never run an image that is not the
  announced digest.
- **Host maintenance.** Announce it a day ahead so another seat is not down at
  the same time. Reboots are fine; the gate re-validates and the agents resume
  from their local DB.
- **Changing `agent-config.json`** (new RPC provider, index height): edit the
  file, run the read-back (§5.5), and restart the gate (`docker compose restart gate`). Nothing changes
  for the running validators until the gate has validated the new file. Then
  they notice within a minute that the marker names a different config than
  the one they loaded, stop, and restart on the new snapshot. If the new file
  fails the gate, the validators stop within a minute and stay stopped until
  it is fixed: a restarted gate starts with no marker, so the failure
  threshold does not apply.
- **Key rotation / leaving the role.** The replacement operator generates
  **new** keys in their own domain and announces; Sovren governance re-points
  the SOVR side (two proposals, 48 h each) and the Router Safe re-points the
  Base side through its timelock. Only after both have executed do you stop
  your agents and destroy your keys. Never transfer a key file.
- **Compromise.** See §7 item 8; then the same rotation at normal speed.

## 9. Never

- Run the agents with a key that was not generated on this host (Kubernetes
  excepted, §3).
- Share the bucket folder or the key between two seats or two origins.
- Point the SOVR-origin agent at Sovren's public gateway (`rpc`/`api`/`grpc.sovrchain.net`).
- Start an agent image that is not the announced digest.
- Bypass the gate (start `/app/validator` directly) to get past a failing check.
- Edit `pins.sh` to get past a failing check. A pin changes only through a
  reviewed change to the repository, and you run the read-back on it.
- Keep signing through a declared pause because "it is probably fine".
