# The SOVR full node for a verifier seat

A seat's SOVR-origin validator reads the SOVR chain through a node **you**
run, in your own infrastructure (README §4). This page sets one up on a VM
with Docker Compose. It uses the public validator method in
[`deploy/validator/`](https://github.com/sovrn-tech/sovr-networks/blob/main/deploy/validator/README.md) and leaves out
everything that makes a node a validator: no staking, no `create-validator`,
no consensus key to protect.

On Kubernetes, use the public `sovr-node` Helm chart
([sovrn-tech/helm-charts](https://github.com/sovrn-tech/helm-charts)) in
**snapshot (archive) mode** instead, as in that chart's README section
"Quickstart — snapshot". Don't use its default state-sync mode, which starts
without the old blocks the seat needs.

## What the node must do

- **Serve RPC (26657), gRPC (9090) and REST (1317) to the seat**, and to
  nobody else.
- **Keep every block from the `index.from` height** under the SOVR chain in
  `agent-config.json`, with each block's results. The validator reads the
  bridge's history from there. The node below starts from Sovren's signed
  **archive snapshot**, which holds the chain's full history, and keeps every
  block after it.
- **Accept transactions.** The SOVR-origin validator broadcasts its one-time
  announce through this node.
- **Stay synced** with the chain head.

It must not be a SOVR chain validator, and the seat must not run on a host
that runs one (README §3).

`full-node.override.yml` pins the settings behind these points
(`MIN_RETAIN_BLOCKS=0`, `DISCARD_ABCI_RESPONSES=false`, `MEMPOOL_TYPE=flood`,
`TX_INDEX=kv`, REST and gRPC on). Don't override them in `.env`.

## Size

4 vCPU, 8 GB RAM and 100 GB SSD (real SSD or NVMe, not a burst-credit
volume) covers the node and the seat on one VM. The archive snapshot is about
11 GB to download (December 2026) and grows with the chain.

## Steps

You already have this repository from GETTING-STARTED §2.0, at the release
commit Sovren operations gave you. The node can run on the seat's VM or on
another VM in your domain.

1. **Read the validator guide's §1–5** ([`deploy/validator/README.md`](https://github.com/sovrn-tech/sovr-networks/blob/main/deploy/validator/README.md))
   for the background. You follow its §1–3 and §5 below; skip its §4 key
   backup and all of §6–8.

2. **Configure** from the validator directory:

   ```sh
   cd ../validator          # from deploy/verifier-seat
   ./configure.sh
   ```

   - **External address:** enter this VM's **private IP** (for example
     `10.0.0.5`; see `ip -4 -br addr`). **Don't answer `none`:** it leaves
     `EXTERNAL_ADDRESS` blank, and the mainnet node image refuses to start
     without one (`mainnet requires EXTERNAL_ADDRESS`). The node needs only
     outbound connections; a private address is never dialed from the
     internet, and step 3 keeps the P2P port off the network.
   - **Moniker:** any name, for example `seat-3-node`. It isn't shown
     anywhere that matters for a non-validator.

3. **Edit `.env`** in that directory:

   ```sh
   SIGNER_MODE=disabled          # this node signs nothing; 'file' would claim it does
   NODE_PRIVATE_IP=10.0.0.5      # this VM's private IP (see `ip -4 -br addr`)
   P2P_PORT_PUBLISH=127.0.0.1:26656:26656   # outbound-only: P2P on loopback
   ```

   `configure.sh` publishes P2P (26656) on every interface once it has an
   external address; the last line takes it back to loopback.

   Leave `SNAPSHOT_RESTORE=true` and the rest as `configure.sh` wrote it.

4. **Add the override** that makes RPC, REST and gRPC reachable on the
   private IP, and **close those ports in your cloud firewall**:

   ```sh
   cp ../verifier-seat/full-node.override.yml docker-compose.override.yml
   docker compose config --quiet && echo ok    # checks the merged file (Compose v2)
   ```

   A private-IP binding is not a firewall. Some clouds (AWS, for example)
   deliver traffic for the instance's public IP to its private interface,
   and Docker publishes ports ahead of the host firewall (ufw). So, **in both
   layouts**, set your cloud firewall or security group to allow 26657, 1317
   and 9090 only from the seat:

   - seat on this VM: no inbound rule for these ports at all (the seat's
     requests never leave the VM);
   - seat on another VM: only from that VM's private IP.

   Inbound 26656 (P2P) is optional; outbound is enough.

5. **Start** and wait for the snapshot restore and catch-up (an hour or
   more):

   ```sh
   docker compose up -d && docker compose logs -f
   curl -s http://<private IP>:26657/status | jq .result.sync_info.catching_up   # must print false
   ```

   On first start the node creates `data/config/priv_validator_key.json`, as
   every CometBFT node does. It is never staked, so it signs nothing; you don't
   need to back it up. Never use this node to `create-validator`.

## Check it from where the seat runs

Replace `N` with the node's private IP:

```sh
curl -s http://N:26657/status | jq -r '.result.node_info.network, .result.sync_info.earliest_block_height'
# sovr-1, and a height at or below chains.<sovr>.index.from in agent-config.json
curl -s http://N:1317/cosmos/base/tendermint/v1beta1/node_info | jq -r .default_node_info.network   # sovr-1
# gRPC, with the same grpcurl image the gate uses (nothing to install):
docker run --rm fullstorydev/grpcurl:v1.9.3@sha256:085e183ca334eb4e81ca81ee12cbb2b2737505d1d77f5e33dabc5d066593d998 \
  -plaintext N:9090 list | head -3        # lists cosmos.* services
```

If `earliest_block_height` is above `index.from`, the node started without the
old blocks (for example from state sync): wipe its chain data and restore from
the archive snapshot again (validator guide §5). Run the first check again a
day later: `earliest_block_height` must not have moved.

Then use these URLs in `agent-config.json` (GETTING-STARTED §3A.4):

```json
"rpcUrls":  [{"http": "http://N:26657"}],
"grpcUrls": [{"http": "http://N:9090"}],
"restUrls": [{"http": "http://N:1317"}],
```

## Operations

- **Upgrades:** at a governance upgrade height the node stops and waits for
  the new release. Set **both** `SOVR_NODE_IMAGE` and `BINARY_SHA256` in
  `.env` to the values Sovren announces for that release, then
  `docker compose up -d`. The entrypoint checks the binary against
  `BINARY_SHA256` on every start, so changing only the image makes the node
  refuse to start. The seat's gate fails while the node is down, so the seat
  pauses and resumes on its own.
- **Disk and peers:** watch disk use and `n_peers`
  (`curl -s http://N:26657/net_info | jq .result.n_peers`).
- **Second node (recommended):** a second node on another host lets you detect
  a node that diverges (README §7, trigger 4). Add it as a second entry in each
  list. With a single node the gate logs one `WARN` line about it; that is
  the only `WARN` GETTING-STARTED Part 4 allows.
- **arm64 hosts:** the image pin and `BINARY_SHA256` in
  `deploy/validator/.env.example` are for amd64. On arm64, ask Sovren
  operations for the arm64 digest and binary hash.
