# Shatter

A distributed DHCPv4 server written in Elixir. Uses Mnesia for replicated lease storage, libcluster for automatic node discovery, and OTP supervision trees for fault isolation. Multiple nodes share a lease database and serve DHCP requests without double-allocating IPs. Designed around Mnesia's replicated coordination model; explicit quorum-based partition handling is planned but not yet implemented.

Built as a reference implementation for learning how BEAM primitives map to distributed systems problems.

## Architecture

```
Shatter.Application
├── Shatter.Cluster          — libcluster node discovery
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
- `Shatter.Lease` — lease struct with state machine (`offered → bound → expired`)
- `Shatter.Pool` — pool struct with IP range enumeration
- `Shatter.Store` — Mnesia layer; all reads and writes go through here
- `Shatter.Allocator` — lease allocation logic: find-or-allocate, MAC reuse, pool exhaustion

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

**Setup.** The script creates the Docker network `10.77.0.0/24`. It then starts Shatter in an `elixir` container on UDP port 67, built from a copy of your working tree with uncommitted changes included. Finally it seeds the pools from `e2e/seed.exs`, which uses 30 s leases. Every client runs on the same Docker network, where broadcasts work.

| Client | What it checks |
|--------|----------------|
| busybox `udhcpc` | A full DISCOVER/OFFER/REQUEST/ACK cycle, and the mask, router, DNS, lease time and server ID it receives |
| nmap `broadcast-dhcp-discover` | That a second, independent parser decodes the OFFER |
| busybox `udhcpc`, 70 s | Renewal, rebinding, expiry and getting a new lease across several lease periods |
| `e2e/probe.py` | Wire format and edge cases, using a client with its own encoder and strict parser: resent DISCOVERs, shared `xid`s, re-DISCOVER while bound, another server's ID, NAK, malformed packets, relay (`giaddr`) and a client moving subnet. It also fills the pool, then checks expiry and that an ACK restarts the lease clock. It runs last because it leaves the pool full |

Afterwards the runner fails if the server log contains any crash report.

**Output.** Each line starts with `PASS`, `FAIL`, `GAP` or `NOTE`. A `GAP` is a known missing feature tied to an issue, such as renewal (#7); it doesn't fail the run. Once the feature lands, turn that `GAP` into a hard check.

**Adding a check.** Add a scenario function to `e2e/probe.py` and include it in the list at the bottom of the file. If it needs different pools, change `e2e/seed.exs` and the constants at the top of `probe.py` together.

**Requirements and cleanup.** You need Docker. Compiled dependencies are cached in the Docker volumes `shatter-e2e-deps` and `shatter-e2e-build`; run `docker volume rm` on them to force a clean build.

## HTTP API

> **Not yet implemented.** `Shatter.APISupervisor` and `Shatter.API.Router` are part of the supervision tree but the router currently returns 404 for all paths. The planned endpoints are:

| Method | Path | Description |
|--------|------|-------------|
| `POST` | `/pools` | Create an IP pool |
| `DELETE` | `/pools/:id` | Delete a pool |
| `GET` | `/pools` | List all pools |
| `GET` | `/leases` | List all active leases |
| `GET` | `/status` | Cluster membership and pool utilization |
