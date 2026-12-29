# Getting started: run a SOVR bridge verifier seat from scratch

This guide takes you from nothing to a working **verifier seat**. You need no
prior experience with Hyperlane, SOVR or Base. It covers two ways to run a
seat:

- **Part 3A — a plain Linux VM with Docker Compose.** The simplest choice.
  Pick this unless your team already runs Kubernetes.
- **Part 3B — a Kubernetes cluster** you or your team administers.

Parts 1, 2, 4 and 5 are the same for both.

This guide is the hands-on walk-through. The rules behind it, and what to do
once the seat runs, are in [`README.md`](README.md) in this directory.
Section numbers like "README §7" point there. When the two disagree, the
README wins; please tell the bridge operations channel.

---

## Part 0 — What you are building, in plain words

SOVR tokens can move between the SOVR chain and the Base chain over a
bridge. Before the bridge releases or mints anything, **4 of 6 verifier
seats** must sign that the transfer really happened on the chain it came
from. You run one of those seats.

A seat is three small programs:

```
         your SOVR node ──► validator-sovr ──┐
                                             ├──► your S3 bucket ──► Sovren's relayer
two Base RPC providers ──► validator-base ──┘     (signatures)
                    ▲
                  gate: re-checks the config every 5 minutes; the validators
                        run only while it passes
```

- **validator-sovr** watches the SOVR chain through *your own* SOVR node and
  signs what it sees.
- **validator-base** watches Base through *two* Base RPC providers. Both must
  agree before it signs (`quorum` mode).
- **gate** checks every 5 minutes that the configuration points at the real
  chains and the real bridge contracts. After 3 failed checks in a row it
  stops both validators, about 11 minutes after the first failure (README
  §5.4). One bad answer from a public RPC doesn't stop the seat; when you
  know something is wrong, stop it yourself (§5.2).

The validators write their signatures as small JSON files into an S3 bucket
that you own. Sovren's relayer reads them from there. After a one-time
"announce" transaction per key, your seat never sends transactions. It needs
no inbound ports, very little CPU, and about 50 MiB of memory.

**Why the rules are strict.** Signatures from 4 seats move real money. A seat
signs whatever its data sources tell it. So each seat has its own keys,
endpoints and administrator, and a single compromised provider must not be
able to fool four seats (README §3–4).

---

## Part 1 — Before you start

### 1.1 Who you are

You are the seat's **administrator**. You alone hold admin rights over the
machine or cluster the seat runs on, and you hold no admin rights over any
other seat's infrastructure. Name a **backup person** in the same team. They
help with operations but never receive a copy of a key.

### 1.2 What you receive from Sovren operations

| Item | What it is | Secret? |
|---|---|---|
| Your **seat number** (1–6) | Names your bucket, token and records | No |
| The **release commit** of this repository | The exact version of these files to use | No |
| **`agent-config.json`** | Chain settings and contract addresses for both chains. You add your own endpoint URLs to it | No (until you add URLs with keys in them) |
| Your **Base provider assignment** | Which two Base RPC providers your seat uses (§2.4) | No |
| For each assigned provider that Sovren operations supplies: its **URL with your seat's key or token**, and anything else that provider needs from you | Sent to you directly, never published | **Yes**: treat the URL like a password |
| An invite to the **bridge operations channel** | Where pauses, upgrades and incidents are announced | No |

### 1.3 What you send to Sovren operations

You send these at the steps marked **📤** below:

1. Your **outbound (egress) IP addresses** (§2.1). Send these early: a
   provider that accepts only listed addresses fails the gate until yours is
   on its list.
2. Your two **public signing addresses** (Part 3, key ceremony). Never the
   private keys.
3. Your **bucket's public URL** (§2.2).
4. The **host names** of your data sources (your SOVR node and your two Base
   providers), and the output of the read-back (Part 4). Never send a URL that
   contains a key or token.

### 1.4 Accounts and budget

| Need | Why | Rough cost |
|---|---|---|
| A cloud account or machine you administer (VM) or a Kubernetes cluster | Runs the seat **and** your SOVR node | VM: 4 vCPU, 8 GB RAM, 250 GB SSD covers both |
| An AWS account | The checkpoint bucket | Cents per month |
| A **paid plan** with a Base RPC provider, only if your assignment includes a provider that Sovren operations doesn't give you a URL for | The free tiers limit `eth_getLogs` (Alchemy Free: 10 blocks per request), and the seat needs ranges of about 2,000 | Varies; ask Sovren ops which plan |
| About 1 SOVR and 0.002 ETH on Base | The two one-time announce transactions | Small |

---

## Part 2 — Shared setup (VM and Kubernetes)

Do these on your **admin workstation**: the Linux or macOS machine you
administer the seat from.

### 2.0 Get the files and the tools

```sh
git clone https://github.com/sovrn-tech/sovr-networks.git
cd sovr-networks
git checkout <release commit from Sovren ops>
cd deploy/verifier-seat
```

Use the exact commit Sovren operations gives you, not whatever `main` is
today: `pins.sh` at that commit is what your seat will sign for.

Install:

- `jq`, `curl` and `python3`: `sudo apt-get install -y jq curl python3`
  (Debian/Ubuntu) or `brew install jq curl python3` (macOS). The key script
  uses `python3`, standard library only, to work out each key's addresses;
- **Foundry's `cast`**, used by the key ceremony to create the keys (see
  "Installing `cast`" below);
- the **AWS CLI** (https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html),
  then run `aws configure` with your AWS admin credentials;
- for Kubernetes only: `kubectl` and access to your cluster.

#### Installing `cast`

`cast` is part of Foundry. Install it with Foundry's installer on Linux or
macOS:

```sh
curl -L https://foundry.paradigm.xyz | bash      # installs only `foundryup`, into ~/.foundry/bin
export PATH="$HOME/.foundry/bin:$PATH"           # the installer doesn't change PATH for you
echo 'export PATH="$HOME/.foundry/bin:$PATH"' >> ~/.bashrc   # zsh (the macOS default): ~/.zshrc
foundryup                                        # downloads forge, cast, anvil and chisel
```

On macOS with Homebrew, `brew install foundry` works too. Ubuntu and Debian
don't package Foundry, so there is no `apt install`.

**Linux without the installer:** download one pinned release and check its
hash before extracting it:

```sh
V=1.11.0
case "$(uname -m)" in
  x86_64)  A=amd64; H=efd0d8fedb6d8d07c33a66ce3743fe146b63d5f7f673f3e5b77538a0e9088b99 ;;
  aarch64) A=arm64; H=cd35b56bfe3522b5cf2c60315ae687ae25a271abe0dcfbecd19712a3eb606c9c ;;
esac
curl -fsSLO "https://github.com/foundry-rs/foundry/releases/download/v$V/foundry_v${V}_linux_$A.tar.gz"
echo "$H  foundry_v${V}_linux_$A.tar.gz" | sha256sum -c - \
  && sudo tar -xzf "foundry_v${V}_linux_$A.tar.gz" -C /usr/local/bin cast   # extracts only after OK
```

Check it:

```sh
cast --version                                   # prints "cast Version: 1.x.y"
cast wallet new --json >/dev/null && echo ok     # makes a throwaway key and prints nothing of it
```

If `foundryup` says `command not found`, the `export PATH=…` line didn't run
in this shell: run it again, or open a new terminal.

The key script reads both `--json` output formats: the one cast 1.7.1 prints
and the wrapped one cast 1.11.0 prints. Those two versions are the tested
ones. If `generate` stops with "printed JSON this script doesn't know", install
1.11.0 as above.

### 2.1 📤 Find your egress IP and send it now

Run this from **where the seat will run**: the VM, or a pod in the cluster.

```sh
# on the VM
curl -s https://checkip.amazonaws.com
# in Kubernetes (any namespace you may use)
kubectl run egress-check --rm -i --restart=Never --image=curlimages/curl -- -s https://checkip.amazonaws.com
```

Send the address to Sovren operations with your seat number. If your cluster
has several egress addresses, send all of them.

The address must be the one your seat's requests really leave from: a
provider that accepts only listed addresses refuses the others. If it changes
(a new NAT gateway, a cluster move), send the new one **before** you switch.

### 2.2 Create the checkpoint bucket

One bucket per seat. Everyone may read and list it; only your seat may write.
Replace `N` with your seat number and pick a globally unique name:

```sh
B=myorg-sovr-verifier-seat-N        # must be globally unique
R=us-east-1
aws s3api create-bucket --bucket "$B" --region "$R" \
  $( [ "$R" = us-east-1 ] || echo --create-bucket-configuration LocationConstraint="$R" )

# allow a public bucket policy: anyone may read and list (never write)
aws s3api put-public-access-block --bucket "$B" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=false,RestrictPublicBuckets=false
aws s3api put-bucket-policy --bucket "$B" --policy "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Sid\": \"PublicRead\", \"Effect\": \"Allow\", \"Principal\": \"*\",
     \"Action\": \"s3:GetObject\", \"Resource\": \"arn:aws:s3:::$B/*\"},
    {\"Sid\": \"PublicList\", \"Effect\": \"Allow\", \"Principal\": \"*\",
     \"Action\": \"s3:ListBucket\", \"Resource\": \"arn:aws:s3:::$B\"}]}"

# a user that can only write to this bucket
aws iam create-user --user-name "$B-writer"
aws iam put-user-policy --user-name "$B-writer" --policy-name write-checkpoints --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Effect\": \"Allow\", \"Action\": [\"s3:PutObject\", \"s3:GetObject\", \"s3:DeleteObject\"], \"Resource\": \"arn:aws:s3:::$B/*\"},
    {\"Effect\": \"Allow\", \"Action\": [\"s3:ListBucket\"], \"Resource\": \"arn:aws:s3:::$B\"}]}"
aws iam create-access-key --user-name "$B-writer"   # prints AccessKeyId + SecretAccessKey: keep them for Part 3
```

**Public listing is required.** The validator reads its own bucket without
credentials, and before its first checkpoint `checkpoint_latest_index.json`
doesn't exist yet. Without public `s3:ListBucket`, S3 answers that read with
`AccessDenied` instead of "no such key", and the validator retries forever
without ever signing. Listing shows only the checkpoint file names, which are
public anyway. Check it: a missing key must give 404, not 403:

```sh
curl -s -o /dev/null -w '%{http_code}\n' "https://$B.s3.$R.amazonaws.com/base/no-such-file"   # 404
```

📤 Send Sovren operations the bucket URL: `https://$B.s3.$R.amazonaws.com/`.

Store the access key only where Part 3 tells you to. Don't put it in chat,
email or a ticket.

### 2.3 Your SOVR node

`validator-sovr` reads the SOVR chain through a node **you** run, in your own
infrastructure. Not Sovren's public gateway (`rpc`, `api` and
`grpc.sovrchain.net`): every seat can reach that, so it doesn't count as
independent (README §4).

What the node must do:

- **Serve RPC (26657), gRPC (9090) and REST (1317)** to the seat. Don't
  expose these ports to the internet; only the seat needs them.
- **Keep every block from the `index.from` height in `agent-config.json`**
  onward. The validator reads the bridge's history from that height. A
  **state-synced** node starts with no older blocks and will not work, so
  start from the **archive snapshot** instead.
- **Be synced:** `curl -s localhost:26657/status | jq .result.sync_info.catching_up`
  prints `false`.

- **Accept transactions:** the SOVR-origin validator broadcasts its one-time
  announce through this node.

How to run it:

- **VM:** follow [`FULL-NODE.md`](FULL-NODE.md), on the same VM or another
  VM in your domain. It uses the public validator compose in
  `deploy/validator/` without its staking steps, plus an override that
  publishes the three ports on the VM's private IP and pins the settings
  above. Plan about 100 GB of disk.

- **Kubernetes:** use the public `sovr-node` Helm chart
  ([sovrn-tech/helm-charts](https://github.com/sovrn-tech/helm-charts)) in
  **snapshot (archive) mode**, as in that chart's README section
  "Quickstart — snapshot". Don't use the default state-sync mode. In-cluster URLs look like
  `http://<release>-sovr-node.<namespace>.svc:26657`; check them with
  `kubectl get svc`.

Restoring and catching up can take several hours. Do the rest of Part 2 and
the key ceremony while you wait.

**Recommended, not required:** a second SOVR node, on another host and
ideally another provider. Then you can detect if one of them diverges
(README §7, trigger 4). With a single node the gate logs one `WARN` line,
"every SOVR RPC is on one host"; Part 4 allows that one.

### 2.4 Your two Base RPC providers

Sovren operations assigns each seat two Base providers. No provider (and no
provider account) serves more than two seats, so one compromised provider
can't fool four seats. Use **exactly the two you were assigned**, and use
them in `quorum` mode.

Use only providers from your assignment. Sovren operations may also give your
seat tokens for other providers, held in reserve. Switching to one of those is
a recorded change that Sovren operations approves (§5.3), never something to
do on your own during an outage. If a provider fails, your seat pauses and
the other seats carry the bridge: 4 of 6 is enough.

For a provider that Sovren operations supplies, use the URL exactly as you
received it. The key or token is part of the URL; there is no separate header
or password setting.

Check each provider from where the seat runs. Use your real URL, and don't
paste it into shared logs or chat:

```sh
U='https://<provider URL, with its key or token>'
rpc() { curl -s -m 10 -X POST -H 'content-type: application/json' --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$U"; echo; }
rpc eth_chainId '[]'                                   # -> "0x2105" (Base)
rpc eth_getBlockByNumber '["finalized",false]' | jq -r '.result.number, .result.timestamp'
F=$(rpc eth_getBlockByNumber '["finalized",false]' | jq -r .result.number)
C=$(jq -r '.chains.base.index.chunk' agent-config.json)   # the range the validator asks for (Sovren ops sets it)
rpc eth_getLogs "[{\"address\":\"0x19dc38aeae620380430C200a6E990D5Af5480117\",\"fromBlock\":\"$(printf '0x%x' $(( F - C )))\",\"toBlock\":\"$F\"}]" | jq -r '.error // "getLogs over index.chunk + 1 blocks: ok"'
```

The gate runs the same `eth_getLogs` test, over the last `index.chunk` + 1
finalized blocks, on every provider every 5 minutes.

Interpreting the results:

- **An HTTP error (401, 403, 404), or an HTML page where you expect JSON**,
  usually means the key or token in the URL is wrong, or the provider doesn't
  accept requests from your address yet (§2.1). For a provider that Sovren
  operations supplied, check the URL against what you received, then ask them.
- **A `getLogs` error about the block range** means the plan is too small for
  the `index.chunk` in your config. The Alchemy Free tier, for example,
  allows only 10 blocks per request. Don't lower `index.chunk` yourself; ask
  Sovren operations.

---

## Part 3A — Run the seat on a Linux VM with Docker Compose

### 3A.1 The VM

- **OS and size:** Ubuntu 24.04 LTS (any recent x86_64 or arm64 Linux works).
  4 vCPU, 8 GB RAM and 250 GB SSD covers the seat plus a SOVR node; the seat
  alone needs 1 vCPU, 1 GB and 10 GB.
- **Not a chain validator host:** it must not also run a SOVR chain validator
  (README §3).
- **Firewall:** allow inbound SSH from your own address only. The seat needs
  no inbound ports. A SOVR node may also open 26656 for peers; keep its
  26657, 1317 and 9090 closed in the cloud firewall (FULL-NODE.md step 4).
- **Clock:** `timedatectl` must show `System clock synchronized: yes`.

Install Docker Engine and the Compose plugin (Docker's official repository):

```sh
sudo apt-get update && sudo apt-get install -y ca-certificates curl jq git
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
sudo apt-get update && sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
sudo usermod -aG docker "$USER"     # log out and back in afterwards
docker compose version              # must print v2.x
```

Then on the VM, as in §2.0, clone this repository at the release commit,
install `jq` and `cast` ("Installing `cast`" in §2.0) and
`cd sovr-networks/deploy/verifier-seat`.

### 3A.2 The env file (before the keys)

```sh
cp -n .env.example .env && chmod 600 .env
```

Edit `.env`:

- **Chain names:** `SOVR_CHAIN_NAME` and `BASE_CHAIN_NAME` must match the two
  names under `"chains"` in `agent-config.json`. Usually `sovr` and `base`.
- **Chain id:** `SOVR_CHAIN_ID=sovr-1`.
- **Bucket:** `CHECKPOINT_BUCKET` and `CHECKPOINT_REGION` from §2.2, and the
  two `CHECKPOINT_AWS_*` lines from the access key.
- **Keys:** leave the two key lines as zeros. The next step fills them.

### 3A.3 Key ceremony (on the VM)

The keys are generated **on this VM**, in memory, and written only into `.env`:

```sh
# one command: if the RAM disk can't be mounted, nothing is generated
# Linux: generate refuses while swap is on (a key could be swapped to disk):
# run `sudo swapoff -a` first and `sudo swapon -a` after the ceremony.
d=$(mktemp -d) && sudo mount -t tmpfs -o size=1m,mode=0700,uid="$(id -u)",gid="$(id -g)" none "$d" \
  && ./hyperlane-agent-keys.sh generate  "$d" --sovr-seats 1 --evm-seats 1 --no-relayer \
  && ./hyperlane-agent-keys.sh addresses "$d"        # public addresses only
```

Copy the keys into `.env` without displaying them. Paste the whole block at
once: the keys are destroyed only if `.env` then holds both of them.

```sh
# the keys travel in environment variables, which other users on the VM can't
# read (unlike command-line arguments); the checks use the shell's own [ ], so
# no key appears in a process's arguments either
if [ -r "$d/validator-sovr-0.hex" ] && [ "$(wc -c < "$d/validator-sovr-0.hex")" -eq 66 ] \
   && [ -r "$d/validator-evm-0.hex" ] && [ "$(wc -c < "$d/validator-evm-0.hex")" -eq 66 ] \
   && ( umask 077
        SK=$(cat "$d/validator-sovr-0.hex") || exit 1
        BK=$(cat "$d/validator-evm-0.hex") || exit 1
        SK="$SK" BK="$BK" awk '
          /^SOVR_ORIGIN_KEY=/ { $0 = "SOVR_ORIGIN_KEY=" ENVIRON["SK"] }
          /^BASE_ORIGIN_KEY=/ { $0 = "BASE_ORIGIN_KEY=" ENVIRON["BK"] }
          { print }' .env > .env.new ) && mv .env.new .env \
   && [ "$(sed -n 's/^SOVR_ORIGIN_KEY=//p' .env)" = "$(cat "$d/validator-sovr-0.hex")" ] \
   && [ "$(sed -n 's/^BASE_ORIGIN_KEY=//p' .env)" = "$(cat "$d/validator-evm-0.hex")" ]
then
  cp "$d/addresses.json" ./addresses-public.json \
    && ./hyperlane-agent-keys.sh destroy "$d" && echo "keys are in .env; key directory destroyed"
else
  echo "STOP: .env was not updated with both keys. Don't fund anything."
  echo "If $d still has the key files, fix .env (each key line must appear exactly once) and run this block again."
fi
```

📤 Send `addresses-public.json` to Sovren operations. It contains only public
addresses.

**Fund the two announce transactions:**

- **SOVR-origin key:** about 1 SOVR to its `sovr1…` address in the
  "SOVR address, standard derivation" column of the `addresses` output (not
  the eth-style column). The validator's first log lines name the same
  address as `chain_signer_string` (README §5.2).
- **Base-origin key:** about 0.002 ETH on **Base** to its `0x…` address.

`.env` is now the only copy of the keys. Never copy it off the VM, back it up,
or commit it. A lost key is replaced by rotation (README §8), not restored.

### 3A.4 Your agent-config.json

```sh
cp /path/to/agent-config.json ./agent-config.json && chmod 600 agent-config.json
```

Change only the endpoint entries, keeping everything else exactly as you
received it.

- Under the **SOVR chain** (usually `"sovr"`), point all three at your own
  node:

  ```json
  "rpcUrls":  [{"http": "http://<your SOVR node>:26657"}],
  "grpcUrls": [{"http": "http://<your SOVR node>:9090"}],
  "restUrls": [{"http": "http://<your SOVR node>:1317"}],
  ```

  With a second node, list it as a second entry in each list. If the node runs
  in Docker on the same VM, use the VM's private IP, not `localhost`
  (FULL-NODE.md publishes the ports there).

- Under the **Base chain** (usually `"base"`), list your two assigned
  providers and set quorum mode:

  ```json
  "rpcUrls": [
    {"http": "https://<your first provider URL>"},
    {"http": "https://<your second provider URL>"}
  ],
  "rpcConsensusType": "quorum",
  ```

  Use each URL as you received it (§2.4). The gate's log shows only each URL's
  host, never the token or key in its path.

Leave the contract addresses, `domainId`, `chainId`, `blocks.reorgPeriod` and
`index` exactly as received. The gate compares them with the values pinned in
`pins.sh` and refuses anything else. Don't add `customRpcUrls`: the gate
refuses that too.

### 3A.5 Start

First run the read-back, Part 4 item 2 (on the VM: the `docker compose run
… readback` form). Start only if it ends with `read-back: every value
matches`: it is the one check of the pinned addresses against sources
Sovren doesn't control, and a validator started on a wrong pin would
publish checkpoints before anyone noticed. Then:

```sh
docker compose up -d          # first run builds the gate image locally (a minute)
docker compose logs -f gate   # wait for: GATE … ok … marker refreshed for config <hash>
```

The validators start only after a gate pass that happened **after** they
started, so allow up to 5 minutes. Then:

```sh
docker compose logs validator-sovr | head -20   # "gate ok; starting with validated config …", then the announce
docker compose logs validator-base | head -20
docker compose ps                                # three containers, all "Up"
```

Continue with Part 4.

**Day to day on the VM:**

| Task | Command |
|---|---|
| Stop signing (README §7) | `docker compose stop validator-sovr validator-base` |
| Resume | `docker compose start validator-sovr validator-base` |
| After editing `agent-config.json` | `docker compose restart gate` (the validators switch over once it passes) |
| Logs | `docker compose logs --since 1h <service>` |
| Upgrade the agent | Change the image digest in `docker-compose.yml` to the one Sovren announces, then `docker compose up -d` |

---

## Part 3B — Run the seat on Kubernetes

The manifest is [`k8s/seat.yaml`](k8s/seat.yaml). It runs one pod with the
same three containers as the compose file (gate, validator-sovr,
validator-base) and the same scripts and pinned images. It reads its settings
from two ConfigMaps and two Secrets that you create below.

### 3B.1 The cluster

- **Who has access:** you administer it, and nobody who administers another
  seat has admin rights in it (README §3). At most two seats run in Sovren's
  production cluster. Don't run a seat in a cluster that also runs a SOVR
  chain validator.
- **What it needs:** a default StorageClass (two 2 GiB volumes), and outbound
  internet to your SOVR node, your Base providers, AWS S3, GitHub (the pod
  fetches the `jq` binary at start and checks its sha256), `ghcr.io` and
  Docker Hub.
- **Secrets:** turn on encryption at rest for Secrets if your platform offers
  it, and restrict the namespace with RBAC so only you and your backup can
  read Secrets in it.

```sh
NS=sovr-seat
kubectl create namespace $NS
```

### 3B.2 Key ceremony (on your admin workstation, in memory)

This is the Kubernetes exception to "keys are generated on the seat host"
(README §3): a cluster has no shell for the ceremony, so the keys are made
somewhere else and loaded into a Secret. Where and how is your call. The
steps below are one way: on your workstation, in memory, straight into the
Secret, then destroyed.

```sh
# Linux (one command: if the RAM disk can't be mounted, nothing is generated):
# Linux: generate refuses while swap is on (a key could be swapped to disk):
# run `sudo swapoff -a` first and `sudo swapon -a` after the ceremony.
d=$(mktemp -d) && sudo mount -t tmpfs -o size=1m,mode=0700,uid="$(id -u)",gid="$(id -g)" none "$d" \
  && ./hyperlane-agent-keys.sh generate  "$d" --sovr-seats 1 --evm-seats 1 --no-relayer \
  && ./hyperlane-agent-keys.sh addresses "$d"
# macOS instead of that command (a new RAM volume is mode 0775, hence chmod 700):
#   diskutil erasevolume APFS keys "$(hdiutil attach -nomount ram://20480 | tr -d '[:space:]')" \
#     && d=/Volumes/keys && chmod 700 "$d" \
#     && ./hyperlane-agent-keys.sh generate  "$d" --sovr-seats 1 --evm-seats 1 --no-relayer \
#     && ./hyperlane-agent-keys.sh addresses "$d"
```

Then load the Secret. Paste the whole block at once: the keys are destroyed
only if the Secret was created.

```sh
if [ "$(wc -c < "$d/validator-sovr-0.hex")" -eq 66 ] \
   && [ "$(wc -c < "$d/validator-evm-0.hex")" -eq 66 ] \
   && kubectl -n $NS create secret generic seat-keys \
        --from-file=sovr-origin.hex="$d/validator-sovr-0.hex" \
        --from-file=base-origin.hex="$d/validator-evm-0.hex"
then
  cp "$d/addresses.json" ./addresses-public.json \
    && ./hyperlane-agent-keys.sh destroy "$d" && echo "keys are in the Secret; key directory destroyed"
  # macOS: also `diskutil eject /Volumes/keys`
else
  echo "STOP: no seat-keys Secret was created. The keys are still in $d; don't fund anything."
  echo "Fix the cause (key files must be 66 bytes: 0x + 64 hex) and run this block again."
fi
```

📤 Send `addresses-public.json` to Sovren operations, and fund both addresses
as in §3A.3.

The Secret is now the only copy of the keys. Don't export it, back it up, or
commit it.

### 3B.3 Bucket credential and settings

```sh
# The access key from §2.2. `read -s` keeps it off the screen and out of shell
# history; printf is a shell builtin, so the key reaches kubectl on stdin and
# never appears in a command line (which other local users can read). The
# prompts are printed separately because zsh's `read -p` means something else.
printf 'AWS access key id: ';     IFS= read -rs AKID; echo
printf 'AWS secret access key: '; IFS= read -rs SAK;  echo
if [ -n "$AKID" ] && [ -n "$SAK" ]; then
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: seat-bucket\ntype: Opaque\nstringData:\n  AWS_ACCESS_KEY_ID: "%s"\n  AWS_SECRET_ACCESS_KEY: "%s"\n' "$AKID" "$SAK" \
    | kubectl -n $NS create -f -
else
  echo "a value is empty; nothing created. Run these lines again."
fi
unset AKID SAK

kubectl -n $NS create configmap seat-env \
  --from-literal=SOVR_CHAIN_NAME=sovr --from-literal=BASE_CHAIN_NAME=base \
  --from-literal=SOVR_CHAIN_ID=sovr-1 \
  --from-literal=CHECKPOINT_BUCKET=<your bucket> --from-literal=CHECKPOINT_REGION=<its region>
```

The chain names must match the keys under `"chains"` in `agent-config.json`.

### 3B.4 Scripts and agent-config.json

Edit `agent-config.json` exactly as in §3A.4. For your SOVR node, use its
in-cluster service URLs if it runs in the same cluster. Then:

```sh
kubectl -n $NS create configmap seat-scripts \
  --from-file=gate.sh --from-file=pins.sh --from-file=validator-entrypoint.sh
kubectl -n $NS create secret generic seat-agent-config --from-file=agent-config.json
```

`seat-agent-config` is a Secret, not a ConfigMap, because your provider URLs
carry keys or tokens: anyone allowed to read ConfigMaps in the namespace
(Kubernetes' standard `view` role, for example) could otherwise read them.
Keep the local copy `chmod 600` and out of git: the read-back in Part 4
checks it, and so does the read-back you run after every new
`agent-config.json`.

### 3B.5 Start

First run the read-back from your workstation, Part 4 item 2, and start
only if it ends with `read-back: every value matches` (see §3A.5 for why).
Then:

```sh
kubectl -n $NS apply -f k8s/seat.yaml
kubectl -n $NS get pods -w                              # sovr-verifier-seat-0: 3/3 Running
kubectl -n $NS logs sovr-verifier-seat-0 -c gate -f     # wait for: GATE … ok … marker refreshed
kubectl -n $NS logs sovr-verifier-seat-0 -c validator-sovr | head -20
kubectl -n $NS logs sovr-verifier-seat-0 -c validator-base | head -20
```

Metrics: in the pod, SOVR-origin on port 9090 and Base-origin on 9091.
Forward them to the same local ports the VM uses:

```sh
kubectl -n $NS port-forward sovr-verifier-seat-0 9190:9090 9191:9091
```

Continue with Part 4.

**Day to day on Kubernetes:**

| Task | Command |
|---|---|
| Stop signing (README §7) | `kubectl -n $NS scale statefulset sovr-verifier-seat --replicas=0` |
| Resume | `kubectl -n $NS scale statefulset sovr-verifier-seat --replicas=1` |
| After editing `agent-config.json` | `kubectl -n $NS create secret generic seat-agent-config --from-file=agent-config.json --dry-run=client -o yaml \| kubectl -n $NS apply -f -`. The gate picks it up on its next pass (within about 6 minutes) and the validators switch over once it passes. Delete the pod to check it at once |
| After a new release commit | Recreate `seat-scripts` the same way, re-apply `k8s/seat.yaml`, then delete the pod |
| Upgrade the agent | Re-apply `k8s/seat.yaml` from the release commit Sovren announces |

Never raise `replicas` above 1: two pods would sign with the same keys.

---

## Part 4 — Check that it works

Every item below must hold before you tell Sovren operations you're ready.

1. **The gate passes, with no `WARN` lines except one:** "every SOVR RPC is
   on one host" is allowed if you run a single SOVR node (§2.3). A `WARN`
   about the public SOVR gateway, fewer than two Base providers or a mode
   other than `quorum` means your setup isn't independent enough (README §4):
   fix it before going on.
2. **The read-back matches.** You ran it before starting (§3A.5, §3B.5);
   keep its output for the report. Run it from this directory; it needs only
   `curl` and `jq`. It checks the pinned contract addresses against
   Hyperlane's public registry and against both chains, through your own
   endpoints:

   ```sh
   SOVR_CHAIN_ID=sovr-1 SOVR_CHAIN_NAME=sovr BASE_CHAIN_NAME=base \
   SOVR_REST_URL=http://<your SOVR node>:1317 \
   BASE_RPC_URLS="https://<provider A> https://<provider B>" \
   CONFIG_FILE=./agent-config.json sh readback.sh
   ```

   (On the VM you can use `docker compose run --rm -e SOVR_REST_URL=… -e BASE_RPC_URLS="…" readback` instead.)
   On Kubernetes, if your SOVR node is reachable only inside the cluster,
   forward its REST port to your workstation in a second terminal and use
   `SOVR_REST_URL=http://127.0.0.1:1317`:

   ```sh
   kubectl -n <your node's namespace> port-forward svc/<your node's service> 1317:1317
   ```

   **Base RPC access.** `readback.sh` calls `BASE_RPC_URLS` directly from the
   machine you run it on. On Kubernetes that is normally your workstation, not
   the seat's egress. If one of your providers accepts only listed addresses,
   it refuses the workstation unless the workstation's egress IP is listed
   too. Either have your workstation's egress IP added for the read-back (and
   removed afterwards), or run the read-back from a host or pod whose traffic
   leaves from the seat's egress.

   It must end with `read-back: every value matches`. On any `MISMATCH` line,
   **stop**: don't run the seat, and tell the bridge operations channel.
3. **Both validators announced themselves.** Their logs show the announce
   (`MsgAnnounceValidator` on SOVR; a `ValidatorAnnounce` transaction on Base).
   "Insufficient funds" means you need to fund the keys (§3A.3).
4. **Checkpoints appear in your bucket.** Both `sovr/checkpoint_latest_index.json`
   and `base/checkpoint_latest_index.json` exist:

   ```sh
   curl -s https://<bucket>.s3.<region>.amazonaws.com/base/checkpoint_latest_index.json
   ```

   The index advances only when a bridge message is sent, so it can stay
   still for a long time. That's normal.
5. **Metrics respond.** `curl -s localhost:9190/metrics | grep hyperlane_latest_checkpoint`
   for SOVR-origin, and the same on port 9191 for Base-origin. On the VM,
   compose publishes them on those host ports; on Kubernetes, run the
   `port-forward` from §3B.5 first.

📤 Then send Sovren operations your **seat record**:

- seat number;
- both public addresses;
- the bucket URL;
- your egress IPs;
- the **host names** of your SOVR node and two Base providers (no keys or
  tokens);
- the full read-back output.

Sovren operations confirms that your announcements are visible and that the
relayer fetches your signatures. Your seat then counts.

---

## Part 5 — Running it

### 5.1 Monitoring (minimum)

Alert on three things (README §6):

- **Something isn't running:** a validator restarting, or the gate failing,
  for more than 10 minutes.
- **Signing lag:** `hyperlane_latest_checkpoint{phase="validator_observed"}`
  above `{phase="validator_processed"}` for more than 15 minutes.
- **Indexing stalled:** the indexing cursor stuck while the chain keeps
  producing blocks.

If you run Prometheus, reuse Sovren's rules. Their names are in README §6.

### 5.2 When to stop signing

Stop both validators (the commands are in the day-to-day tables above) and
tell the channel when:

- Sovren declares a pause or an incident;
- the bridge is paused on chain;
- an unannounced chain upgrade starts;
- your two data sources disagree;
- reconciliation fails;
- limits are breached;
- there's a critical security alert;
- you suspect your key or host is compromised;
- the gate is failing and you know it's real (a wrong config, a provider you
  no longer trust). The gate stops the validators on its own only after 3
  failed passes in a row, about 11 minutes after the first
  (`GATE_FAIL_THRESHOLD`; each failed pass logs `FAILED: n of 3`).

The full table with how to check each one is README §7. A stopped seat costs
nothing: the other seats carry the bridge, and yours resumes from the latest
checkpoint.

### 5.3 Changes that need Sovren operations first

These need Sovren operations to agree first:

- **A different Base provider,** including switching to a standby during an
  outage. That keeps the "no provider in more than two seats" count true.
- **Host maintenance:** announce it a day ahead, so that no two seats are
  down at once.
- **Handing the seat to someone else:** never by passing the key. It's a key
  rotation through governance (README §8).

### 5.4 Never

These are from README §9:

- Run with a key that wasn't generated where it runs (Kubernetes excepted,
  §3B.2).
- Share a key or bucket folder between seats.
- Use Sovren's public SOVR gateway as your SOVR node.
- Run an image other than the announced digest.
- Bypass the gate.
- Edit `pins.sh` to get past a check.
- Keep signing through a declared pause.

---

## Troubleshooting

| You see | It means | Do |
|---|---|---|
| Gate: `FAIL … expected '0x…' (pins.sh, sovr-1)` | A contract address or setting in `agent-config.json` differs from the pinned value | Restore the file as you received it (only the endpoint URLs are yours to change) and run the read-back |
| Gate: `… finalized block … old` or `eth_getLogs … failed` on a Base provider | The provider lags or rate-limits, or your plan's block range is smaller than `index.chunk` + 1 | Check it with the §2.4 commands; tell Sovren operations if it persists |
| Gate: `index.chunk=…, expected an integer from 1 to 100000` | `chains.base.index.chunk` is missing or malformed | Restore the value from the file Sovren ops sent |
| HTTP 401, 403 or 404, or an HTML page, from a Base provider | The key or token in the URL is wrong, or the provider doesn't accept requests from your seat's address | Check the URL against what you received; §2.1: check the address from where the seat runs. For a provider that Sovren operations supplied, ask them |
| Gate: `SOVR … serves '<other chain>'` or a connection error | Your SOVR node is wrong, down or still restoring | `curl -s http://<node>:26657/status \| jq .result.sync_info` |
| Validator: `waiting for the gate …` for over 10 minutes | The gate isn't passing | Read the gate log; it says which check failed |
| Validator: `Insufficient funds` | The announce transaction can't pay its fee | Fund the address the log names (§3A.3) |
| Validator: `NoSuchBucket` or `AccessDenied` | Wrong bucket name or region, or wrong credentials | Check `.env` or `seat-env` and the bucket credential |
| Validator-base: `AccessDenied` retried over and over in `TipCheckpointSubmitter`, and no checkpoint in the bucket | The bucket policy allows public `GetObject` but not `ListBucket`, so S3 hides the missing `checkpoint_latest_index.json` | Add the `PublicList` statement (§2.2); no restart needed |
| Validator indexing errors for old SOVR heights | Your SOVR node lacks history back to `index.from` | Restore it from the archive snapshot (§2.3) |
| Kubernetes: `CreateContainerConfigError … not found` | A ConfigMap or Secret from 3B.2–3B.4 is missing | Create it; the pod starts by itself |
| Validator: `HYP_VALIDATOR_KEY is not exactly 0x + 64 hex` | The key in `.env` or in `seat-keys` has extra characters, typically a trailing newline from a key file made by an older key script | Kubernetes: recreate `seat-keys` from files that are exactly 66 bytes (§3B.2). Never print the key to look at it |
| `hyperlane-agent-keys: … derived EVM address differs` | The script's address derivation disagrees with cast's | Stop. Don't fund or send any address; tell the bridge operations channel |
| Kubernetes: init container `tools-jq` failing | No outbound access to GitHub, or the checksum didn't match | Open egress to github.com; a checksum failure is a stop: tell the channel |
