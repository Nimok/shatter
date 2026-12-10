## Verifying DHCP behaviour

After changing anything on the DHCP path (`lib/shatter/dhcp`, `lib/shatter/network`, `Allocator`, `Store`, `Lease`, `Pool`), run `e2e/run.sh` in addition to `mix test` (Docker required, ~3 min; see README "DHCP compliance tests"). It drives the server with real, independent DHCP clients; a `GAP` line is a known missing feature, a `FAIL` is a regression.

After changing clustering or Mnesia handling (`Store`, `lib/shatter/cluster`, `Allocator`, `config/runtime.exs`, `rel/`), also run `e2e/cluster.sh` (~4-5 min; three nodes, partition, heal, restart; see README "Cluster tests"). `mix test` includes multi-node `:peer` tests (tag `:cluster`).

For changes meant to affect DHCP throughput or latency, compare `e2e/load.sh` before and after (see README "Load tests"). It is a measurement, not a regression gate.

## Agent skills

### Issue tracker

Issues live in GitHub Issues; use the `gh` CLI for all operations. See `docs/agents/issue-tracker.md`.

### Triage labels

Default label vocabulary — `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context repo — one `CONTEXT.md` and `docs/adr/` at the root. See `docs/agents/domain.md`.
