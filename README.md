# Shatter

A distributed DHCPv4 server written in Elixir. Uses Mnesia for replicated lease storage, libcluster for automatic node discovery, and OTP supervision trees for fault isolation. Multiple nodes share a lease database and serve DHCP requests without double-allocating IPs. Designed around Mnesia's replicated coordination model; explicit quorum-based partition handling is planned but not yet implemented.

Built as a reference implementation for learning how BEAM primitives map to distributed systems problems.

## Architecture

```
Shatter.Application
├── Shatter.Cluster          — libcluster node discovery
├── Shatter.Cluster.NodeMonitor — logs node join/leave, emits cluster telemetry
├── Shatter.Store            — Mnesia abstraction (leases + pools tables)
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
- `Shatter.Network.RequestHandler` — a DISCOVER starts an exchange (OFFER, then wait for the REQUEST); every other message is answered once from the store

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

To form a cluster locally, start additional nodes with different names:

```bash
iex --name a@127.0.0.1 -S mix
iex --name b@127.0.0.1 -S mix
```

### Lease reaper

Every node runs a `Shatter.LeaseReaper` that periodically deletes, in one Mnesia transaction, every lease whose `expires_at` has passed or whose state is `:expired`. Expired leases already stop holding their IP when `expires_at` passes; the reaper only cleans up their records. Concurrent sweeps from several nodes are harmless, and an aborted sweep is logged as a warning and retried at the next interval.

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
| `[:shatter, :lease, :allocation_failed]` | `mac, reason` | Allocating, binding or renewing fails: `:pool_exhausted`, `:taken`, `:not_found`, or a Mnesia abort reason such as `{:no_majority, :leases}` |
| `[:shatter, :cluster, :node_up]` / `:node_down` | `node` | A node connects to / disconnects from this one |
| `[:shatter, :partition, :quorum_lost]` | none | A Mnesia transaction aborts with `{:no_majority, table}` (a warning is logged too) |

Log lines carry structured Logger metadata, printed by the console formatter configured in `config/config.exs`: `node` on every line, `mac` (`aa:bb:cc:dd:ee:ff`) and `ip` (once known) on every line of a DHCP exchange, and `peer` on cluster join/leave lines. At `:info` level an exchange logs `OFFER sent`, `ACK sent`, `NAK sent`, RELEASE and INFORM; DECLINE is a warning. `:debug` adds the received message, pool, xid and lease end.

## Testing

```bash
mix test
```

Integration tests run against a real single-node Mnesia instance (`:ram_copies` in test env — no disk state between runs).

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

**Setup.** The script creates the Docker network `10.77.0.0/24`. It then starts Shatter in an `elixir` container on UDP port 67, built from a copy of your working tree with uncommitted changes included. Finally it creates the pools in `e2e/pools.json` (30 s leases) through `POST /pools`, so the DHCP checks also cover pools created through the API. After the DHCP clients it checks `GET /leases`, `GET /status` and `DELETE /pools/:id` from another container. Every client runs on the same Docker network, where broadcasts work.

| Client | What it checks |
|--------|----------------|
| busybox `udhcpc` | A full DISCOVER/OFFER/REQUEST/ACK cycle, and the mask, router, DNS, lease time and server ID it receives |
| nmap `broadcast-dhcp-discover` | That a second, independent parser decodes the OFFER |
| busybox `udhcpc`, 70 s | That a real client keeps its lease across several lease periods by renewing it, and never loses it |
| `e2e/probe.py` | Wire format and edge cases, using a client with its own encoder and strict parser: resent DISCOVERs, shared `xid`s, re-DISCOVER while bound, another server's ID, NAK, malformed packets, relay (`giaddr`), a client moving subnet, RENEWING / REBINDING / INIT-REBOOT, RELEASE, DECLINE, INFORM and DISCOVER with a requested IP. It also fills the pool, then checks expiry and that an ACK restarts the lease clock. It runs last because it leaves the pool full. The probe container sits on the local pool's last address (`10.77.0.119`) and leases it, so the server's unicast replies to `ciaddr` reach it |

Afterwards the runner fails if the server log contains any crash report.

**Output.** Each line starts with `PASS`, `FAIL`, `GAP` or `NOTE`. A `GAP` is a known missing feature tied to an issue; it doesn't fail the run. Once the feature lands, turn that `GAP` into a hard check.

**Adding a check.** Add a scenario function to `e2e/probe.py` and include it in the list at the bottom of the file. If it needs different pools, change `e2e/pools.json` and the constants at the top of `probe.py` together.

**Requirements and cleanup.** You need Docker. Compiled dependencies are cached in the Docker volumes `shatter-e2e-deps` and `shatter-e2e-build`; run `docker volume rm` on them to force a clean build.

## HTTP API

A JSON API for managing pools and inspecting leases, served by Bandit on the `:http_port` config key (default `4000`; `0` in tests picks a free port). Pools are stored in Mnesia, so a pool created on one node is used by every node in the cluster.

| Method | Path | Success | Description |
|--------|------|---------|-------------|
| `POST` | `/pools` | `201` | Create an IP pool |
| `GET` | `/pools` | `200` | List all pools |
| `DELETE` | `/pools/:id` | `204` | Delete a pool (`404` if it does not exist) |
| `GET` | `/leases` | `200` | List active leases |
| `GET` | `/status` | `200` | This node's view of the cluster, lease and pool counts, and Mnesia status |

IP addresses are dotted-quad strings everywhere. Errors have a JSON body with an `error` message; unknown routes return `404 {"error": "not found"}`. If Mnesia cannot complete a transaction (for example, no quorum), the API returns `503 {"error": "storage unavailable"}`. `GET /status` is the exception: it always returns `200`.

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
{"node":"shatter@127.0.0.1","cluster_nodes":[],"lease_count":3,"pool_count":1,"mnesia_status":"running"}
```

A snapshot of this node's view, taken when the request arrives:

| Field | Type | Meaning |
|-------|------|---------|
| `node` | string | This node's name (`nonode@nohost` when not started as a distributed node) |
| `cluster_nodes` | array of strings | The other nodes this node is connected to right now (`Node.list()`); empty on a single node |
| `lease_count` | integer or `null` | Active leases, counted the same way as `GET /leases` |
| `pool_count` | integer or `null` | All pools |
| `mnesia_status` | string | `running`, `stopped` or `no_majority` |

`mnesia_status` is `stopped` when Mnesia is not running on this node. It is `no_majority` when a table with majority enabled does not have a strict majority of its replicas reachable from this node, so writes to it would be refused. Majority is not enabled yet; it arrives with clustering (#11).

The endpoint returns `200` whatever state the node is in, so it can be used to inspect a degraded node. A count that cannot be read (for example, because Mnesia is stopped) is `null`.
