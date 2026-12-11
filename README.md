# Shatter

A distributed DHCPv4 server written in Elixir. Uses Mnesia for replicated lease storage, libcluster for automatic node discovery, and OTP supervision trees for fault isolation. Multiple nodes share a lease database and serve DHCP requests without double-allocating IPs. During a network partition it favours consistency: both tables require a Mnesia majority for writes, so only the majority side hands out addresses, and a minority node reloads the majority's data on its own once the partition heals.

Built as a reference implementation for learning how BEAM primitives map to distributed systems problems.

## Architecture

```
Shatter.Application
├── Shatter.Cluster          — libcluster node discovery
├── Shatter.Cluster.NodeMonitor — logs node join/leave, emits cluster telemetry
├── Shatter.Store            — Mnesia abstraction (leases + pools tables), cluster formation
├── Shatter.Cluster.Healer   — reloads a minority node from the majority after a partition
├── Shatter.NetworkSupervisor
│   └── Shatter.Network.Listener   — UDP socket on port 67
│       └── Shatter.Network.HandlerSupervisor
│           └── (per-request processes)
├── Shatter.LeaseSupervisor
│   └── Shatter.LeaseReaper  — periodic expired-lease reclamation
└── Shatter.APISupervisor
    └── Shatter.API.Router   — HTTP management API (Bandit + Plug)
```

**Core modules:**

- `Shatter.DHCP.Packet` — pure binary ↔ struct parser/serializer for DHCPv4 packets
- `Shatter.DHCP.Options` — DHCP option encoding/decoding
- `Shatter.DHCP.Reply` — builds OFFER/ACK/NAK replies and picks where each is sent (RFC 2131 §4.1)
- `Shatter.Lease` — lease struct with state machine (`offered → bound → expired`, plus `declined`)
- `Shatter.Pool` — pool struct with IP range enumeration
- `Shatter.Store` — Mnesia layer; all reads and writes go through here
- `Shatter.Allocator` — lease decisions, each in one Mnesia transaction: find-or-allocate (honouring a requested IP), bind, renew, release, decline
- `Shatter.Network.RequestHandler` — a DISCOVER starts an exchange (OFFER, then wait for the REQUEST); every other message is answered once from the store. A client has at most one exchange per node: a DISCOVER with a new `xid` supersedes the one in progress

## DHCP behaviour

| Client message | Server response |
|----------------|-----------------|
| DISCOVER | OFFER: the client's active lease in the pool, else the requested IP (option 50) if it is in the pool and free, else the first free address. Never a NAK (RFC 2131 forbids one in reply to DISCOVER) |
| REQUEST, SELECTING (option 54) | Another server's ID: silent. Ours: ACK if the address is still this client's or free, NAK if someone else took it meanwhile |
| REQUEST, INIT-REBOOT (option 50, no 54) | ACK if the address is this client's lease (active, or lapsed and not reused); NAK if it is outside the client's network or held by another client; silent if we have no record of the client |
| REQUEST, RENEWING / REBINDING (ciaddr set) | ACK and restart the lease clock if the lease on ciaddr is this client's; NAK if another client holds it; silent if we have no record |
| RELEASE | The client's lease is marked `expired`; the address is free at once. No reply |
| DECLINE | The address is held as `declined` (for no one) for one lease duration of its pool, so it is not handed out. No reply |
| INFORM | ACK with mask, router and DNS only: yiaddr 0, no lease time |

Replies go to the relay (`giaddr:67`) when there is one; otherwise a NAK is broadcast, a client with an address (`ciaddr`) gets unicast to `ciaddr:68`, and anything else is broadcast. Hostname (option 12) and client identifier (option 61) are recorded on the lease.

## Running

```bash
mix deps.get
mix run --no-halt
```

An unnamed node like this one runs alone, with RAM-only Mnesia tables.

### Configuration

`config/runtime.exs` reads these environment variables (all optional) when a node starts, so several nodes can run from one checkout or release:

| Variable | Default | Meaning |
|----------|---------|---------|
| `SHATTER_DHCP_PORT` | `6767` in dev, `67` otherwise | UDP port for DHCP |
| `SHATTER_HTTP_PORT` | `4000` | HTTP API port |
| `SHATTER_DHCP_SERVER_IP` | first non-loopback address | Server identifier (option 54); set it on a host with several interfaces |
| `SHATTER_MNESIA_DIR` | `Mnesia.<node name>` in the working directory | Where this node keeps its disc copies |
| `SHATTER_CLUSTER_STRATEGY` | `gossip` (`none` in tests) | Node discovery: `gossip` (libcluster multicast), `epmd` (fixed host list) or `none` |
| `SHATTER_CLUSTER_HOSTS` | | Comma-separated node names for `epmd`, e.g. `a@127.0.0.1,b@127.0.0.1`; setting it selects `epmd` |
| `SHATTER_GOSSIP_IF` | | Interface address for gossip multicast; `127.0.0.1` makes gossip work between nodes on one Mac |
| `SHATTER_FORMATION_WINDOW_MS` | `5000` | How long a fresh node looks for peers before it creates the tables itself |

### A local cluster

Start each node with its own name and ports. Three nodes is the useful minimum: a cluster keeps allocating only while a strict majority of its nodes is reachable, so a two-node cluster stops as soon as either node is down.

```bash
export SHATTER_CLUSTER_HOSTS=a@127.0.0.1,b@127.0.0.1,c@127.0.0.1
ERL="-kernel prevent_overlapping_partitions false"

SHATTER_HTTP_PORT=4000 SHATTER_DHCP_PORT=6767 iex --name a@127.0.0.1 --erl "$ERL" -S mix
SHATTER_HTTP_PORT=4001 SHATTER_DHCP_PORT=6768 iex --name b@127.0.0.1 --erl "$ERL" -S mix
SHATTER_HTTP_PORT=4002 SHATTER_DHCP_PORT=6769 iex --name c@127.0.0.1 --erl "$ERL" -S mix
```

Instead of the host list you can use gossip (`SHATTER_GOSSIP_IF=127.0.0.1` on macOS, where multicast does not loop back by default). Each node keeps its disc copies in its own `Mnesia.<name>` directory; delete those directories to start from scratch. Then `curl -s localhost:4001/status` should list the other two nodes, and a pool `POST`ed to one node's API is listed by all of them.

`prevent_overlapping_partitions false` matters when a partition heals: with the default (`true`), Erlang's `:global` disconnects healthy nodes from each other while connections come back, which splits the majority too. Shatter still recovers, but with needless reloads, and logs a warning at start-up when the flag is not set. The release sets it in `rel/vm.args.eex`.

A release works the same way: `MIX_ENV=prod mix release`, then start each node with `RELEASE_DISTRIBUTION=name RELEASE_NODE=shatter@<ip> RELEASE_COOKIE=<secret>` and the variables above (see `e2e/cluster.sh`).

### Clustering and partitions

**Forming the cluster.** `Shatter.Store` decides how a named node gets its tables when it starts (`Shatter.Cluster.Formation`):

1. A node whose Mnesia directory already has the tables (a restart) loads them: from a peer that stayed up, or from its own disc if it went down last. If no peer has them loaded after 30 s (the whole cluster went down at once), it loads its own copy anyway; writes still need a majority.
2. A fresh node that finds a connected peer with the tables loaded joins it: it connects Mnesia to the peer (`extra_db_nodes`), keeps its schema on disc, and adds a `disc_copies` replica of `leases` and `pools`.
3. When several fresh nodes start together, only the one with the smallest node name creates the tables, once the formation window has passed; the others join it.

Both tables are `disc_copies` on every node and have `majority: true`. A node that joins later, or whose node comes back up, triggers the same logic; `Shatter.Cluster.NodeMonitor` logs every join and leave.

**During a partition.** Mnesia lets a transaction take a write lock only if this node reaches a strict majority of the table's replicas. Every allocator call that hands out an address takes one, so on the minority side `Shatter.Allocator` returns `{:error, :no_majority}`, the DHCP exchange is dropped (no OFFER, no ACK: the client retries and reaches a majority node), `[:shatter, :partition, :quorum_lost]` fires, `GET /status` reports `"no_majority"`, API writes return `503`, and the lease reaper logs a warning and retries later. Reads keep working. The majority side carries on as normal.

**After a partition.** Mnesia does not merge the two sides when the network comes back: it reports `{:inconsistent_database, ...}` and each side keeps its own copy. `Shatter.Cluster.Healer` resolves this without manual steps. Only the majority side could write, so its copy is complete. A node without a majority that sees a connected peer which has one (from the Mnesia event, or its check every second) sets that side as its master nodes, restarts Mnesia, reloads both tables from it, and serves again. This emits `[:shatter, :partition, :healed]`. If no side has a majority (for example, two of three nodes were cut off from each other and the third is down), the node that lost its majority more recently keeps its data (`Shatter.Cluster.Recovery`).

**Limitations.**

- Nodes that start fresh without seeing each other within the formation window each create their own tables, and two such clusters cannot be merged. Shatter logs an error when it meets a node from another cluster; stop that node, delete its Mnesia directory and start it again to join. Use `SHATTER_CLUSTER_HOSTS` where discovery may be slow.
- Healing assumes a partition leaves at most one majority, which `majority: true` guarantees. When no side had a majority, the "lost it more recently" rule uses wall-clock time, so it assumes the nodes' clocks roughly agree.
- A node that restarts while it can reach two sides that have not healed with each other yet may load either side's copy. Heal the partition before restarting nodes.
- A node that leaves for good stays a configured replica, and counts towards the majority, until it is removed by hand (`:mnesia.del_table_copy/2` for both tables and the schema).

### Lease reaper

Every node runs a `Shatter.LeaseReaper` that periodically deletes every lease whose `expires_at` has passed or whose state is `:expired`. Expired leases already stop holding their IP when `expires_at` passes; the reaper only cleans up their records. A sweep takes no table lock: a dirty `select` with a match spec picks the candidates without copying the rest of the table, and each is read again under its record's write lock, in transactions of up to 100, and deleted only if it is still reclaimable. (A sweep used to read the whole table under a table write lock, which held up every allocation for a few hundred milliseconds once a minute on a node with 100,000s of leases.) The sweep gives way to allocations: its transactions are never restarted, a batch that loses a lock conflict is retried once record by record, and a record still contested is left to the next sweep. An allocation reusing a lapsed address writes over its record anyway, and letting the sweep restart instead made it and the allocations restart each other, with Mnesia's backoff growing on every retry, for up to a minute under saturating load. Concurrent sweeps from several nodes are harmless, and an aborted sweep (for example on lost quorum) is logged as a warning and retried at the next interval; the leases it deleted before the abort are still reported.

```elixir
# config/config.exs — default 60 s
config :shatter, Shatter.LeaseReaper, interval_ms: 60_000
```

`Shatter.LeaseReaper.sweep/1` runs a sweep on demand and returns `{:ok, deleted_leases}`.

### Telemetry and logging

Shatter emits these [`:telemetry`](https://hexdocs.pm/telemetry) events. Every event has the measurements `%{count: 1}`; `ip` is an IPv4 tuple and `mac` the raw hardware-address binary, as on `Shatter.Lease`. `Shatter.Telemetry` documents each event and `Shatter.Telemetry.events/0` lists them.

| Event | Metadata | Fires when |
|-------|----------|------------|
| `[:shatter, :lease, :offered]` | `ip, mac, node` | An address is chosen for a DHCPOFFER |
| `[:shatter, :lease, :granted]` | `ip, mac, node` | A lease is bound and ACKed: the REQUEST after an offer, or a renewal / rebind / INIT-REBOOT |
| `[:shatter, :lease, :released]` | `ip, mac` | A client releases its address (DHCPRELEASE) |
| `[:shatter, :lease, :declined]` | `ip, mac` | A client declines its address (DHCPDECLINE) |
| `[:shatter, :lease, :expired]` | `ip, mac` | The lease reaper deletes a lease record (once per record, released ones included) |
| `[:shatter, :lease, :allocation_failed]` | `mac, reason` | Allocating, binding or renewing fails: `:pool_exhausted`, `:taken`, `:not_found`, `:no_majority` (this node is in a minority partition), or another Mnesia abort reason |
| `[:shatter, :cluster, :node_up]` / `:node_down` | `node` | A node connects to / disconnects from this one |
| `[:shatter, :partition, :quorum_lost]` | none | A Mnesia transaction aborts with `{:no_majority, table}` (a warning is logged too) |
| `[:shatter, :partition, :healed]` | `reloaded_from` | After a partition, this minority node reloaded its tables from the majority (`reloaded_from` lists those nodes) |

Log lines carry structured Logger metadata, printed by the console formatter configured in `config/config.exs`: `node` on every line, `mac` (`aa:bb:cc:dd:ee:ff`) and `ip` (once known) on every line of a DHCP exchange, and `peer` on cluster join/leave lines. At `:info` level an exchange logs `OFFER sent`, `ACK sent`, `NAK sent`, RELEASE and INFORM; DECLINE is a warning. `:debug` adds the received message, pool, xid and lease end.

## Testing

```bash
mix test
```

Integration tests run against a real single-node Mnesia instance (`:ram_copies` in test env — no disk state between runs). The test node itself is unnamed.

The multi-node tests in `test/shatter/cluster/cluster_test.exs` (tag `:cluster`, about 15 s) start real named Shatter nodes on this machine with OTP's `:peer`, each with its own Mnesia directory and disc copies: cluster formation, a node joining later or while another is down, a partition (simulated by cookie and disconnect) with allocation refused on the minority and automatic recovery after the heal, two of three nodes down, and a restart. They need `epmd`, which the peers start themselves. Skip them with `mix test --exclude cluster`.

## Docker lab

`lab/compose.yaml` runs a three-node Shatter cluster with one Linux client per node, for poking at by hand:

```
client1 ── lan1 10.88.1.0/24 ── router1 ─┐
client2 ── lan2 10.88.2.0/24 ── router2 ─┼── core 10.88.0.0/24 ── node1 .11, node2 .12, node3 .13
client3 ── lan3 10.88.3.0/24 ── router3 ─┘
```

```bash
docker compose -f lab/compose.yaml up --build -d
docker compose -f lab/compose.yaml logs -f client1 client2 client3   # bound / renew events
curl -s localhost:4001/leases     # node1; node2 is on 4002, node3 on 4003
curl -s localhost:4002/status
docker compose -f lab/compose.yaml exec client1 ping 10.88.2.100
docker compose -f lab/compose.yaml stop node1                         # client1 loses its server
docker compose -f lab/compose.yaml down
```

- **Nodes** run a release built from the working tree (`lab/Dockerfile`). They form the cluster over `core` with the `epmd` strategy. Each node's HTTP API is published on `127.0.0.1:4001`–`4003`.
- **Routers** (Alpine with `dhcp-helper`, `lab/router.sh`) each relay their LAN's DHCP to one node, so each client is served by its own node. A router also routes its LAN to the other LANs and to the nodes, and NATs it to the internet. The nodes route each LAN back through its router, because replies to unicast renewals go straight to the client's address.
- **Pools**: a one-shot `pools` container creates one relayed (`local: false`) pool per LAN through node1: `.100`–`.150`, the LAN's router `.2` as gateway, and 120 s leases, so the clients renew every minute. The pools are in Mnesia, so every node sees them, and every node sees every lease.
- **Clients** are plain `alpine` containers that run busybox `udhcpc`, the DHCP client in Alpine's base image. Their hook script (`lab/client-hook.sh`) replaces the address Docker gave them with the leased one, and sets the default route and `resolv.conf` from the lease. Each client sends its hostname (option 12), so `GET /leases` shows which client holds which address and which node granted it.

## Cluster tests (Docker)

`e2e/cluster.sh` runs the cluster over real networks: three nodes in Docker, a partition by network disconnect, a killed node, healing and a restart, with real DHCP clients.

```bash
e2e/cluster.sh            # ~5 min the first time (builds a release), then ~4 min; exits 1 on any FAIL
KEEP=1 e2e/cluster.sh     # leave the three node containers running afterwards
```

**Setup.** The script builds a `MIX_ENV=prod` release from a copy of your working tree (uncommitted changes included) and starts it in three containers, `shatter-cluster-n1` to `n3`, named `shatter@10.78.1.11` to `.13`. Each container is on two networks: `shatter-cluster-dist` (`10.78.1.0/24`, internal) carries only Erlang distribution, and `shatter-cluster-lan` (`10.78.0.0/24`) is the DHCP segment, where every node serves DHCP on port 67 and the API on 4000. Disconnecting a node from the distribution network partitions the cluster while its DHCP and API stay reachable. The nodes find each other through `SHATTER_CLUSTER_HOSTS` (libcluster's Epmd strategy). The DHCP client is `e2e/cluster_client.py`, a hand-written client that collects the offers of every server.

| Step | What it checks |
|------|----------------|
| Formation | All three nodes see each other and report `running`; both tables are `disc_copies` on all three with majority; exactly one node created the tables |
| Replication | A pool `POST`ed to n1 is listed by n2 and n3 |
| One client | It gets offers from all three servers and an ACK; the lease shows in `GET /leases` on every node |
| Burst | 40 clients at once all get ACKs, from more than one node; no IP goes to two MACs; all nodes list the same leases |
| Partition | n3 cut off: n3 reports `no_majority`, offers nothing, logs why and refuses API writes (`503`); n1 and n2 keep serving |
| Second failure | n2 killed: n1 reports `no_majority` and no node offers an address |
| Heal | n2 restarted, n3 reconnected: n3 reloads from the majority by itself, sees the leases granted during the partition, and DHCP works on all three |
| Restart | n3 stopped, leases granted meanwhile, n3 started: it loads its disc copy and has every lease of the run |

Afterwards it fails if any node log contains a crash report. A failed run saves its three node logs, its `FAIL` lines and the ACKs it recorded under `e2e/run-results/<UTC time>-cluster-slot<n>/`, like `e2e/run.sh` (see **Failure logs** under [DHCP compliance tests](#dhcp-compliance-tests-docker)). Its networks, containers and volumes (`shatter-cluster-deps`, `shatter-cluster-build`, `shatter-cluster-rel`) are separate from `e2e/run.sh`'s, so the two never clash. The names and addresses above are slot 0's; a run in slot *n* uses `shatter-cluster-n-…` names, the LAN `10.78.2n.0/24` and the distribution network `10.78.(2n+1).0/24` (see [Parallel runs](#parallel-runs-docker)).

## Manual DHCP smoke test on macOS

Docker-based DHCP clients are awkward on macOS because Docker Desktop does not expose normal layer-2 networking to containers. For local manual testing, run Shatter on the dev UDP port and use the Elixir smoke client in `scripts/dhcp_smoke.exs`.

Start Shatter:

```bash
iex -S mix
```

Seed a local pool in IEx:

```elixir
Shatter.Store.insert_pool(%Shatter.Pool{
  id: :manual_pool,
  range_start: {10, 0, 0, 100},
  range_end: {10, 0, 0, 110},
  subnet_mask: {255, 255, 255, 0},
  gateway: {10, 0, 0, 1},
  dns_servers: [{1, 1, 1, 1}, {8, 8, 8, 8}],
  lease_duration_seconds: 3600,
  local: true
})
```

In another terminal, run a DHCP DISCOVER -> OFFER -> REQUEST -> ACK exchange against the running server:

```bash
mix run --no-start scripts/dhcp_smoke.exs
```

Useful variants:

```bash
# Reuse the same MAC; should receive the same lease.
mix run --no-start scripts/dhcp_smoke.exs --mac 02:00:00:00:00:01

# Use a different MAC; should receive a different lease while the pool has space.
mix run --no-start scripts/dhcp_smoke.exs --mac 02:00:00:00:00:02

# Print parsed OFFER and ACK packets.
mix run --no-start scripts/dhcp_smoke.exs --verbose
```

The `--no-start` flag is intentional: it loads the project modules for the client script without starting a second Shatter application that would collide with the server already listening on UDP `6767`.

## DHCP compliance tests (Docker)

`e2e/run.sh` checks the server against real, independent DHCP clients over a real network. It complements `mix test`. The ExUnit tests build their client packets with Shatter's own `DHCP.Packet`, so a bug in that module's encoding or decoding would affect both sides and go unnoticed. These clients have their own implementations.

```bash
e2e/run.sh            # ~3 min the first time, then ~2.5 min; exits 1 on any FAIL
KEEP=1 e2e/run.sh     # leave the server container running afterwards to inspect it
```

**Setup.** The script creates the Docker network `10.77.0.0/24` (in slot 0; slot *n* uses `10.77.n.0/24`, see [Parallel runs](#parallel-runs-docker)). It then starts Shatter in an `elixir` container on UDP port 67, built from a copy of your working tree with uncommitted changes included. Finally it creates the pools in `e2e/pools.json` (30 s leases) through `POST /pools`, so the DHCP checks also cover pools created through the API. After the DHCP clients it checks `GET /leases`, `GET /status` and `DELETE /pools/:id` from another container. Every client runs on the same Docker network, where broadcasts work.

| Client | What it checks |
|--------|----------------|
| busybox `udhcpc` | A full DISCOVER/OFFER/REQUEST/ACK cycle, and the mask, router, DNS, lease time and server ID it receives |
| nmap `broadcast-dhcp-discover` | That a second, independent parser decodes the OFFER |
| busybox `udhcpc`, 70 s | That a real client keeps its lease across several lease periods by renewing it, and never loses it |
| `e2e/probe.py` | Wire format and edge cases, using a client with its own encoder and strict parser: resent DISCOVERs, shared `xid`s, re-DISCOVER while bound, another server's ID, NAK, malformed packets, relay (`giaddr`), a client moving subnet, RENEWING / REBINDING / INIT-REBOOT, RELEASE, DECLINE, INFORM and DISCOVER with a requested IP. It also fills the pool, then checks expiry and that an ACK restarts the lease clock. It runs last because it leaves the pool full. The probe container sits on the local pool's last address (`10.77.0.119`) and leases it, so the server's unicast replies to `ciaddr` reach it |

Afterwards the runner fails if the server log contains any crash report.

**Output.** Each line starts with `PASS`, `FAIL`, `GAP` or `NOTE`. A `GAP` is a known missing feature tied to an issue; it doesn't fail the run. Once the feature lands, turn that `GAP` into a hard check.

**Failure logs.** When a run ends with any `FAIL`, or aborts with an error, the script saves the evidence before it removes the server container, and prints the path:

```
server log of this failed run: e2e/run-results/20261210T141502Z-slot1/
```

The directory (git-ignored) holds `server.log` (`docker logs -t`, so each line has a full timestamp), `failures.txt` (the run's `FAIL` lines) and `probe.txt` (the probe's whole output). The server logs at `debug` level, so the log shows every received message with its xid, each offer and bind with the lease end, and how many leases each reaper sweep reclaimed. A passing run saves nothing and prints the same output as before; a run stopped with Ctrl-C or SIGTERM saves nothing unless a check had already failed. `e2e/cluster.sh` does the same with its three node logs.

**Sleep.** On macOS, `e2e/run.sh`, `e2e/cluster.sh` and `e2e/load.sh` run `caffeinate -i` while they run, so the machine doesn't idle-sleep in the middle of a run (closing the lid still sleeps it). A sleep freezes the Docker VM, and on wake the VM's clock jumps ahead by the time slept, so every lease of the run expires at once and timing checks fail for no fault of the server. The probe's check that a re-ACK extends a lease measures its own timing: if it ran too late to mean anything, it fails with "not checked, the run stalled" and says whether the clock jumped. Rerun such a run.

**Adding a check.** Add a scenario function to `e2e/probe.py` and include it in the list at the bottom of the file. If it needs different pools, change `e2e/pools.json` and the constants at the top of `probe.py` together. Addresses in both are written from the run's network prefix (`NET` in `pools.json`, the `NET` variable in `probe.py`), never as literal `10.77.0.x`, so they work in every slot.

**Requirements and cleanup.** You need Docker. Compiled dependencies are cached in the Docker volumes `shatter-e2e-deps` and `shatter-e2e-build` (`shatter-e2e-n-deps` and `-build` in slot *n*); run `docker volume rm` on them to force a clean build.

## Parallel runs (Docker)

Several `e2e/run.sh` and `e2e/cluster.sh` runs can go at once, from one checkout or from several worktrees: each run claims a *slot*, a number from 0 to 7, and keeps to its own containers, networks, subnets and build volumes. A single run gets slot 0, which has the names and subnets described above, so it looks and behaves as before.

```bash
e2e/run.sh & e2e/run.sh & e2e/cluster.sh & wait   # three slots
E2E_SLOT=2 e2e/run.sh                              # force slot 2 (waits while it is busy)
```

| Slot *n* | `e2e/run.sh` | `e2e/cluster.sh` |
|----------|--------------|------------------|
| Names | `shatter-e2e-n`, `shatter-e2e-n-server` (slot 0: `shatter-e2e`, `shatter-e2e-server`) | `shatter-cluster-n-…` (slot 0: `shatter-cluster-…`) |
| Subnets | `10.77.n.0/24` | LAN `10.78.2n.0/24`, distribution `10.78.(2n+1).0/24` |
| Volumes | `shatter-e2e-n-deps`, `-build` | `shatter-cluster-n-deps`, `-build`, `-rel` |

The subnets of different slots never overlap each other or the load test's (`10.79.0.0/16`, `10.80.0.0/13`). Every container and network of slot *n* also carries the label `shatter-e2e-slot=n`.

**Claiming a slot.** A run takes the first free slot by creating the directory `/tmp/shatter-e2e-slots-<uid>/slot-n` (`mkdir` is atomic) with its PID and start time (read in UTC and the C locale, so runs from shells with another `TZ` or `LANG` agree) in it, and removes it when it exits: normally, on a failure, or on Ctrl-C / `SIGTERM`, after removing its containers and networks. Ctrl-C reaches the step's container too and stops the run at once; a `SIGTERM` sent to the script alone takes effect when the current step's container exits (at most about 70 s). A slot whose owner is no longer running (a run killed with `kill -9`, or a reboot) is stale and is reclaimed by the next run, which first removes whatever that run left behind. When all 8 slots are busy, a run waits for one. The lock directory sits at a fixed path rather than under `$TMPDIR`, which can differ between shells and sessions of one user: Docker names and subnets are global to the machine, so every checkout and worktree must see the same locks. Override it with `E2E_LOCK_DIR`. A run refuses a lock directory that is not owned by you or is a symlink, and makes it private (`chmod 700`). With `KEEP=1`, the slot stays taken while its containers run; once they stop or you remove them, the next run in the slot cleans up what is left.

**First run in a new slot.** Each slot compiles into its own volumes. A slot's volumes are created as a copy of slot 0's dependencies and build (without Shatter's own build output, which every run recompiles), so a new slot does not compile every dependency from scratch, as long as slot 0 has run once. The copy is made only while slot 0 is free (the run holds slot 0's lock for those seconds), so it never catches a slot 0 run half-way through compiling. Without slot 0's volumes, or while slot 0 is busy, the first run in a slot compiles everything, which takes a few minutes longer. A copy cut short (`kill -9`) leaves a marker in the volume, and the next run in that slot copies it again.

**Timing.** Concurrent runs share the Docker VM's CPUs, so each takes longer than it would alone.

`e2e/load.sh` is exclusive: it is a measurement, so it takes the single lock `/tmp/shatter-e2e-slots-<uid>/load` instead of a slot. A second `e2e/load.sh` is refused with a message while one runs. A load test waits for the slot runs in progress to finish before it starts, and slot runs wait while a load test runs.

## Load tests (Docker)

`e2e/load.sh` measures how much DHCP traffic one node handles, using ISC's `perfdhcp` (from Debian's `kea-admin` package, built locally into the image `shatter-load-perfdhcp`).

```bash
e2e/load.sh                          # ramp, storm, renew: ~5-10 min
e2e/load.sh ramp                     # one scenario
RATES="100 200 300" STEP_SECONDS=30 e2e/load.sh ramp
STORM_CLIENTS=500 e2e/load.sh storm
RATES=400 RAMP_MACS=1000 e2e/load.sh ramp   # the same 1,000 clients over and over
POOL_SIZE=50000 STORM_LAPSED=50000 LEASE_SECONDS=60 STORM_CLIENTS=5000 e2e/load.sh storm   # amid 50,000 lapsed leases
```

**Setup.** One Shatter node and `perfdhcp` sit on the Docker network `shatter-load` (`10.79.0.0/16`). `perfdhcp` acts as a DHCP relay: every request carries `giaddr` set to its own address, so Shatter answers by unicast to port 67, and one container can simulate any number of clients with distinct MACs. The pool is a relay pool of up to 65,279 addresses on that `/16`. Each step starts a fresh server, with an empty Mnesia, so a collapse in one step does not affect the next. The server's memory is capped without swap (`MEM`, default `3g`), so a runaway server is OOM-killed instead of starving the Docker VM.

| Scenario | What it does |
|----------|--------------|
| `ramp` | New clients (full DORA) at each rate in `RATES`, `STEP_SECONDS` each. Stops at the first rate with more than `MAX_DROP` % (default 1) unanswered packets, and reports the highest rate that held. `RAMP_MACS` (default 1,000,000) is how many MACs `perfdhcp` draws its clients from (`-R`): set low, the same clients come back again and again, each DORA finding its existing lease |
| `storm` | `STORM_CLIENTS` clients start at once, retransmitting with back-off until all are bound (perfdhcp's avalanche scenario), as after a power cut. Fails if they are not all bound within `STORM_SECONDS`. With `STORM_LAPSED` set, that many clients first take leases of `LEASE_SECONDS` on the same server, and the storm starts in the second before the lease reaper's first sweep after those leases have lapsed, so it reuses their addresses while that sweep deletes them. The reaper interval is set for that, unless `REAPER_INTERVAL_MS` sets it (it defaults to 60,000 otherwise). Set `POOL_SIZE` to `STORM_LAPSED`, so the storm's next-fit search wraps round to the lapsed addresses |
| `renew` | `RENEW_RATE` new clients/s plus `RENEW_PERCENT` % as many renewals of leases already granted |

**A large network.** A pool holds at most 65,536 addresses, so a network of 250,000 clients is several relay subnets. The scenarios `ceiling`, `fill` and `steady` (not run by default) model `RELAYS` relays (default 5, at most 8), each with its own `/16` and a relay pool of `RELAY_POOL_SIZE` addresses (default 65,000: 325,000 in all, 77 % full with 250,000 clients; `RELAYS=4` makes it 96 %). They run on a second Docker network, `shatter-load-relays` (`10.80.0.0/13`): the server is `10.80.0.2`, relay *i* is `10.(79+i).0.10` with its pool from `10.(79+i).1.0`, and one `perfdhcp` container per relay runs in parallel. The leased addresses carry no traffic. Results are summed over the relays (answered and sent added up, average weighted by answered packets, the largest maximum), with one line per relay below.

```bash
e2e/load.sh ceiling                   # how many new clients/s, over 5 relays
e2e/load.sh fill steady               # 250,000 clients from cold, then the steady state
RELAYS=4 e2e/load.sh fill steady      # the same, 96 % full
FILL_RATE=5000 e2e/load.sh fill
```

| Scenario | What it does |
|----------|--------------|
| `ceiling` | Like `ramp`, with total rates from `CEILING_RATES` (default 2,400 up to 21,600/s) split over the relays, on a fresh server per step. Skips a rate whose clients do not fit the pools, and stops early if `perfdhcp` could not send at the rate asked (the step then says nothing about the server) |
| `fill` | Cold start: `FILL_CLIENTS` (default 250,000) new clients at `FILL_RATE`/s in total (default 2,000) until all are bound, as when a whole network comes back after an outage. Reports how many were bound (perfdhcp does not retry a lost exchange), the time until the last ACK, and a table of DISCOVER→OFFER and REQUEST→ACK average/maximum per `FILL_WINDOW` seconds (default 10) with the number of clients bound so far and the server's memory, transaction restarts and listener queue, from `perfdhcp -x t`'s per-exchange timestamps |
| `steady` | On the server `fill` left behind (it runs `fill` first if needed): the steady state of one-hour leases, renewals at T1 of `STEADY_RENEW_RATE`/s (default `FILL_CLIENTS`/1800, 139/s) plus `STEADY_NEW_RATE` new clients/s (default 10) for `STEADY_SECONDS` (default 120) |

`perfdhcp -f` only renews leases it got in the same run, and never faster than its rate of new exchanges (`-r`). So in `steady` each relay's renewing `perfdhcp` uses `fill`'s MAC base: its "new" clients are `fill`'s clients coming back, whose DORA finds their existing lease, and it then renews each one once. The server sees `STEADY_RENEW_RATE` renewals/s plus as many DORAs on existing leases, more than a real network at T1, and no allocations from them; the lease count stays put apart from the genuinely new clients, which a second `perfdhcp` per relay sends from `10.(79+i).0.11`. `perfdhcp` derives each client's MAC from `-b` deterministically, and the large-network scenarios draw from 2³² MACs so a client never has two exchanges in flight at once.

250,000 leases take about 0.3 GB on the server (about 0.85 KB a lease), so the default `MEM=3g` is enough. One `perfdhcp` process sends at least 4,000 new clients/s, so 5 relays cover the default ceiling rates.

**Exclusive.** Only one `e2e/load.sh` runs at a time on a machine; a second one is refused. It waits for running `e2e/run.sh` and `e2e/cluster.sh` runs to finish, and new ones wait for it, so nothing else skews the measurement (see [Parallel runs](#parallel-runs-docker)).

**Output.** Per step: answered/sent, drop percentage and average/maximum latency for DISCOVER→OFFER, REQUEST→ACK and renewals, plus server-side figures. `e2e/load_sampler.exs` runs inside the server and prints a `LOADSTAT` line each second: offers, grants and allocation failures (by reason), Mnesia transaction restarts and commits, the UDP listener's message queue, live request handlers, lease count, memory and scheduler run queue. The raw `perfdhcp` output and each server log go to `e2e/load-results/<timestamp>/` (git-ignored). The server logs at `warning` by default; `LOG_LEVEL=info` includes the cost of per-exchange logging. The script exits 1 if the storm or renew scenario fails or a crash report appears. A ramp that stops at some rate is its result, not a failure. All settings are listed at the top of the script.

The sampler also reports what can stall the server for a moment: time spent in lease-reaper sweeps, in Mnesia transaction-log dumps and in rewriting whole tables to their `.DCD` files, the longest garbage collection over 50 ms, and Mnesia system events such as `mnesia_overload`. `fill`'s timeline has a column for each, per window, and the server log has a `LOADEVENT` line for each sweep, table dump, slow log dump, long GC or Mnesia event, plus a `LOADINFO` line with the `:leases` storage type and Mnesia's dump settings.

**RAM or disc.** The load server is an unnamed node, so its tables are `ram_copies`: no transaction log, no dumps. `DISC_COPIES=1` runs it as a named node, as a release does, so `:leases` is `disc_copies` like in production. Measured with `fill` (250,000 clients at 2,000/s), the disc copy changes little. Mnesia dumps its log about every 1,000 writes (`dump_log_write_threshold`, so a few times a second here) and rewrites the whole `:leases` table to its `.DCD` file whenever the log has grown past a quarter of the table's size (`dc_dump_limit` 4): every second or so early on, every ~10 s at 200,000 leases, taking up to ~200 ms each and logging `Mnesia is overloaded: {dump_log, write_threshold}` while the next dump waits. None of that holds up a transaction: windows with a 200 ms table dump and no reaper sweep kept their maximum latency at a few milliseconds and had no transaction restarts. So Shatter keeps Mnesia's dump defaults. Raising `dump_log_write_threshold` or `dc_dump_limit` would only trade fewer, larger dumps for a longer log to replay when a node restarts, and lowering them more disk writes; neither is worth it while the dumps cost no latency. At 250,000 leases the `.DCD` file is about 75 MB (some 300 bytes a lease), one full rewrite of it takes about 200 ms, and a node restart reads it, plus a log of at most a quarter of its size, in well under a second (590 ms on a laptop).

## HTTP API

A JSON API for managing pools and inspecting leases, served by Bandit on the `:http_port` config key (default `4000`; `0` in tests picks a free port). Pools are stored in Mnesia, so a pool created on one node is used by every node in the cluster.

| Method | Path | Success | Description |
|--------|------|---------|-------------|
| `POST` | `/pools` | `201` | Create an IP pool |
| `GET` | `/pools` | `200` | List all pools |
| `DELETE` | `/pools/:id` | `204` | Delete a pool (`404` if it does not exist) |
| `GET` | `/leases` | `200` | List active leases |
| `GET` | `/status` | `200` | This node's view of the cluster, lease counts per node, pool utilization, and Mnesia status |

IP addresses are dotted-quad strings everywhere. Errors have a JSON body with an `error` message; unknown routes return `404 {"error": "not found"}`. If Mnesia cannot complete a transaction, the API returns `503 {"error": "storage unavailable"}`; a write on a node in a minority partition returns `503` with an `error` that starts with `no majority`. Reads keep working there. `GET /status` is the exception: it always returns `200`.

### Create a pool

```bash
curl -i -X POST localhost:4000/pools \
  -H 'content-type: application/json' \
  -d '{
    "range_start": "10.0.0.100",
    "range_end": "10.0.0.110",
    "subnet_mask": "255.255.255.0",
    "gateway": "10.0.0.1",
    "dns_servers": ["1.1.1.1", "8.8.8.8"],
    "lease_duration_seconds": 3600,
    "local": true
  }'
```

```
HTTP/1.1 201 Created
content-type: application/json; charset=utf-8

{"id":"70e5ffba6df8163a","range_start":"10.0.0.100","range_end":"10.0.0.110","subnet_mask":"255.255.255.0",
 "gateway":"10.0.0.1","dns_servers":["1.1.1.1","8.8.8.8"],"lease_duration_seconds":3600,"local":true}
```

All fields are required except `local`. `local` defaults to `false`. A `local: true` pool serves clients on the server's own link (no relay). A `local: false` pool serves relayed clients whose relay address (`giaddr`) falls in its subnet. The server generates the `id`.

The server rejects a body with:

| Status | When |
|--------|------|
| `415` | `content-type` is missing or is not `application/json` |
| `400` | the body is not valid JSON |
| `413` | the body is larger than 64 KiB |
| `422` | the body is valid JSON but not an object, or the pool is invalid |
| `409` | the pool's range overlaps an existing pool, or it is `local` and a local pool already exists |

An invalid pool returns every problem at once, keyed by field:

```bash
curl -s -X POST localhost:4000/pools -H 'content-type: application/json' \
  -d '{"range_start":"10.0.0.200","range_end":"10.0.0.110","subnet_mask":"255.0.255.0",
       "gateway":"10.0.0.999","dns_servers":[],"lease_duration_seconds":0,"extra":1}'
```

```json
{"error":"invalid pool","details":{
  "dns_servers":"must be a non-empty list of IPv4 address strings",
  "extra":"is not a known field",
  "gateway":"must be a dotted-quad IPv4 address string",
  "lease_duration_seconds":"must be a positive integer",
  "subnet_mask":"must be a contiguous, non-zero subnet mask"}}
```

Validation rules:

- A missing required field returns `is required`. Unknown fields are rejected.
- `range_start`, `range_end`, `subnet_mask` and `gateway` must be dotted-quad IPv4 strings.
- `subnet_mask` must be contiguous and non-zero, for example `255.255.255.0` (not `255.0.255.0`).
- `range_start` must not be greater than `range_end`.
- `range_start` and `range_end` must both be in the gateway's subnet.
- The range holds at most 65,536 addresses. It must not include the subnet's network or broadcast address (masks up to /30) or the gateway.
- `dns_servers` must be a non-empty list of at most 8 IPv4 strings.
- `lease_duration_seconds` must be a positive integer of at most 4,294,967,295, because DHCP option 51 is 32 bits.
- `local`, if present, must be a boolean.

The server checks the range rules only after the individual fields are valid. Conflicts with stored pools are checked last, in the same transaction as the insert, and return `409` with `{"error":"pool conflict","details":"range overlaps pool <id>"}`. There must be exactly one pool that serves non-relayed clients, so a second `local` pool also returns `409`.

### List pools

```bash
curl -s localhost:4000/pools
```

```json
[{"id":"70e5ffba6df8163a","range_start":"10.0.0.100","range_end":"10.0.0.110","subnet_mask":"255.255.255.0",
  "gateway":"10.0.0.1","dns_servers":["1.1.1.1","8.8.8.8"],"lease_duration_seconds":3600,"local":true}]
```

### Delete a pool

```bash
curl -i -X DELETE localhost:4000/pools/70e5ffba6df8163a   # 204 No Content
curl -s -X DELETE localhost:4000/pools/70e5ffba6df8163a   # 404 {"error":"pool not found"}
```

Pools seeded from code with atom ids (such as `:manual_pool` in the IEx example above) are addressed by their string form, for example `DELETE /pools/manual_pool`. Deleting a pool does not reclaim its leases: they stay in place until they expire.

### List active leases

```bash
curl -s localhost:4000/leases
```

```json
[{"ip":"10.0.0.100","mac":"02:00:00:00:00:01","expires_at":"2026-12-04T12:32:52.290824Z","state":"bound",
  "hostname":null,"client_id":null,"granted_by_node":"shatter@127.0.0.1"}]
```

Only active leases are listed: those in state `offered` or `bound` whose `expires_at` (ISO 8601, UTC) is still in the future. `mac` is colon-separated lowercase hex. `client_id` is lowercase hex, or `null`. `granted_by_node` is the name of the node that handed out the lease.

### Node status

```bash
curl -s localhost:4000/status
```

```json
{
  "node": "shatter@10.0.0.2",
  "cluster_nodes": ["shatter@10.0.0.3"],
  "lease_count": 3,
  "pool_count": 2,
  "mnesia_status": "running",
  "leases_by_node": {"shatter@10.0.0.2": 2, "shatter@10.0.0.3": 1},
  "pools": [
    {"id": "lab", "size": 4, "active": 2, "declined": 1, "utilization": 0.75},
    {"id": "office", "size": 101, "active": 1, "declined": 0, "utilization": 0.0099}
  ]
}
```

A snapshot of this node's view, taken when the request arrives:

| Field | Type | Meaning |
|-------|------|---------|
| `node` | string | This node's name (`nonode@nohost` when not started as a distributed node) |
| `cluster_nodes` | array of strings | The other nodes this node is connected to right now (`Node.list()`); empty on a single node |
| `lease_count` | integer or `null` | Active leases, counted the same way as `GET /leases` |
| `pool_count` | integer or `null` | All pools |
| `mnesia_status` | string | `running`, `stopped` or `no_majority` |
| `leases_by_node` | object or `null` | Active leases per node that granted them (`granted_by_node`), keyed by node name. Nodes with no active leases are left out. Counted from the replicated lease table, not from live membership, so a node that has left the cluster still appears while its leases are active. A lease with no recorded node is counted under `unknown` |
| `pools` | array or `null` | One entry per pool, sorted by `id` (see below) |

Each entry of `pools`:

| Field | Type | Meaning |
|-------|------|---------|
| `id` | string | The pool's id |
| `size` | integer | Addresses in the range, `range_start` to `range_end` inclusive |
| `active` | integer | Active leases on addresses in the range |
| `declined` | integer | Addresses in the range a client declined (DHCPDECLINE) that are still held; one is released at its `expires_at` |
| `utilization` | number | `(active + declined) / size`, rounded to 4 decimals: the share of the pool that cannot be offered now. `1.0` is a full pool, `0.0` an unused one |

"Active" means the same in every field: state `offered` or `bound`, `expires_at` still in the future, judged at one instant for the whole response. So the values of `leases_by_node` add up to `lease_count`, and the `active` counts of `pools` do too when every active lease lies in a pool (an address inside two overlapping ranges counts toward both). Expired leases count nowhere. The lease figures come from one dirty read of the lease table, which takes no lock, so polling `/status` never holds up allocation; on a busy node they may miss a write that is in flight.

`mnesia_status` is `stopped` when Mnesia is not running on this node. It is `no_majority` when a table with majority enabled does not have a strict majority of its replicas reachable from this node, so writes to it would be refused (see "Clustering and partitions"). Both Shatter tables have majority enabled on a named node; an unnamed node has no majority to lose.

The endpoint returns `200` whatever state the node is in, so it can be used to inspect a degraded node. A field that cannot be read (for example, because Mnesia is stopped) is `null`. On a node in a minority partition the counts are still read, from that node's own copy of the tables.
