#!/usr/bin/env bash
# End-to-end DHCP compliance check: Shatter on port 67 in one container, three
# independent DHCP clients in others, all on one docker bridge network (so
# broadcasts work, which Docker Desktop does not give you towards the host).
#
#   e2e/run.sh            # ~3 min; exits 1 if any check FAILs
#
# Clients:
#   1. busybox udhcpc      a real client: one full DISCOVER/OFFER/REQUEST/ACK
#   2. nmap                broadcast-dhcp-discover, a second independent parser
#   3. busybox udhcpc      70 s against 30 s leases: keeps one lease by renewing it
#   4. e2e/probe.py        hand-written client: wire format + edge cases
# Then the server log is checked for crashes.
#
# Several runs (and e2e/cluster.sh runs) can go at once: each claims a slot
# n (e2e/slots.sh) and uses the network 10.77.n.0/24 and names with "-n" in
# them; slot 0 has no suffix (shatter-e2e, shatter-e2e-server). It waits while
# e2e/load.sh runs.
#
# Env: DOCKER (docker binary, default "docker"), E2E_SLOT (force a slot),
# KEEP=1 (leave the server running afterwards for poking at; the slot stays
# taken while it runs, until you `docker rm -f` it). Compiled deps are cached in the docker
# volumes shatter-e2e[-n]-deps and shatter-e2e[-n]-build; `docker volume rm`
# them to force a clean build. A new slot's volumes start as a copy of slot 0's.
#
# A run that FAILs (or aborts) saves the server log (debug level), its FAIL
# lines and the probe's output under e2e/run-results/<UTC time>-slot<n>/
# (git-ignored) and prints that path. A passing run saves nothing.
set -uo pipefail

D="${DOCKER:-docker}"
E2E="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$E2E/.." && pwd)"
. "$E2E/slots.sh"
e2e_claim_slot
e2e_stay_awake
SFX=; [ "$SLOT" = 0 ] || SFX="-$SLOT"
NET=shatter-e2e$SFX
SERVER=shatter-e2e$SFX-server
DEPS=shatter-e2e$SFX-deps
BUILD=shatter-e2e$SFX-build
LABEL="$E2E_LABEL=$SLOT"
# The network's first three octets: server .2, gateway .1, pools in e2e/pools.json.
PREFIX=10.77.$SLOT
ELIXIR=elixir:1.19
BUSYBOX=busybox:1.36
PYTHON=python:3.12-slim
NMAP=instrumentisto/nmap:7.98
CURL=curlimages/curl:8.11.1

pass=0 fail=0 gap=0
failures= # the FAIL lines, saved with the logs if the run fails
probe_out=
ok()   { echo "PASS $*"; pass=$((pass + 1)); }
bad()  { echo "FAIL $*"; fail=$((fail + 1)); failures="${failures}FAIL $*
"; }
known(){ echo "GAP  $*"; gap=$((gap + 1)); }

# A failed or aborted run keeps the server log (a run interrupted with Ctrl-C
# or SIGTERM only if a check had already failed), before the container goes.
save_results() {
  local dir
  case $1 in 0 | 130 | 143) [ "$fail" -gt 0 ] || return 0 ;; esac
  $D inspect "$SERVER" >/dev/null 2>&1 || return 0
  dir="$E2E/run-results/$(date -u +%Y%m%dT%H%M%SZ)-slot$SLOT"
  mkdir -p "$dir" || return 0
  $D logs -t "$SERVER" >"$dir/server.log" 2>&1
  printf '%s' "$failures" >"$dir/failures.txt"
  [ -n "$probe_out" ] && printf '%s\n' "$probe_out" >"$dir/probe.txt"
  echo "server log of this failed run: $dir"
}

cleanup() {
  save_results "$1"
  if [ "${KEEP:-0}" = 1 ] && [ -n "$($D ps -q --filter "label=$LABEL" 2>/dev/null)" ]; then
    e2e_keep
    echo "KEEP=1: server left running as $SERVER on $NET; slot $SLOT stays taken while it runs (docker rm -f $SERVER)"
    return
  fi
  e2e_remove_slot
  $D rm -f "$SERVER" >/dev/null 2>&1
  $D network rm "$NET" >/dev/null 2>&1
}
trap 'cleanup $?; e2e_release' EXIT

e2e_remove_slot
$D rm -f "$SERVER" >/dev/null 2>&1
$D network rm "$NET" >/dev/null 2>&1
for image in $ELIXIR $BUSYBOX $PYTHON $NMAP $CURL; do
  $D image inspect "$image" >/dev/null 2>&1 || $D pull -q "$image" >/dev/null || { echo "cannot pull $image"; exit 2; }
done
$D network create --label "$LABEL" --subnet "$PREFIX.0/24" --ip-range "$PREFIX.0/26" --gateway "$PREFIX.1" "$NET" >/dev/null || exit 2
e2e_seed_volume shatter-e2e-deps "$DEPS" "$ELIXIR"
e2e_seed_volume shatter-e2e-build "$BUILD" "$ELIXIR"

# ── Server ───────────────────────────────────────────────────────────────────
# A copy of the working tree (uncommitted changes included), never the host's
# _build/deps, with e2e/server_config.exs as its dev config.
$D run -d --name "$SERVER" --label "$LABEL" --network "$NET" --ip "$PREFIX.2" \
  -v "$REPO":/src:ro -v "$DEPS":/work/deps -v "$BUILD":/work/_build "$ELIXIR" bash -c '
    set -e
    tar -C /src --exclude=./_build --exclude=./deps --exclude=./.claude --exclude=./e2e/run-results --exclude=./e2e/load-results -cf - . | tar -C /work -xf -
    cp /work/e2e/server_config.exs /work/config/dev.exs
    cd /work
    mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null
    mix deps.get >/dev/null && mix compile >/dev/null 2>&1
    exec mix run --no-halt' >/dev/null || exit 2

# Talk to the HTTP API from another container on the network, like an operator would.
# Prints the response body, a newline, then the 3-digit status code.
api() { $D run --rm --init --label "$LABEL" --network "$NET" "$CURL" -s -w '\n%{http_code}' "$@" "http://$PREFIX.2:4000${API_PATH}"; }

for _ in $(seq 1 300); do
  $D exec "$SERVER" curl -sf -o /dev/null localhost:4000/status 2>/dev/null && break
  [ -n "$($D ps -q --filter "name=$SERVER" 2>/dev/null)" ] || break
  sleep 1
done
if ! $D exec "$SERVER" curl -sf -o /dev/null localhost:4000/status 2>/dev/null; then
  echo "server did not come up:"; $D logs "$SERVER" 2>&1 | tail -40; exit 2
fi

# Pools are created through the HTTP API (e2e/pools.json, with this slot's
# prefix for "NET"), so DHCP below also proves that API-created pools are served.
echo; echo "== 0. HTTP API: create the pools"
n=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$E2E/pools.json")
for i in $(seq 0 $((n - 1))); do
  body=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))[int(sys.argv[2])]).replace("NET.", sys.argv[3] + "."))' "$E2E/pools.json" "$i" "$PREFIX")
  out=$(API_PATH=/pools api -X POST -H 'content-type: application/json' -d "$body")
  echo "   POST /pools -> $out"
  if [ "${out: -3}" = 201 ]; then ok "POST /pools created pool $((i + 1)) of $n"; else bad "POST /pools returned ${out: -3}"; exit 1; fi
done
out=$(API_PATH=/pools api)
if [ "${out: -3}" = 200 ] && [ "$(echo "${out%???}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" = "$n" ]; then
  ok "GET /pools lists the $n pools"
else
  bad "GET /pools: $out"
fi
echo "server up on $PREFIX.2:67"

# ── 1. udhcpc: one lease ─────────────────────────────────────────────────────
echo; echo "== 1. busybox udhcpc: one full DORA"
out=$($D run --rm --init --label "$LABEL" --network "$NET" --cap-add NET_ADMIN -v "$E2E":/e2e:ro "$BUSYBOX" \
  udhcpc -i eth0 -f -q -n -t 3 -T 2 -s /e2e/udhcpc-hook.sh 2>&1)
echo "$out" | sed 's/^/   /'
if echo "$out" | grep -q "udhcpc-hook: bound ip=$PREFIX.1[01][0-9] mask=255.255.255.0 router=$PREFIX.1 dns=1.1.1.1 8.8.8.8 lease=30 serverid=$PREFIX.2"; then
  ok "udhcpc obtained a lease with the expected mask, router, DNS, lease time and server id"
else
  bad "udhcpc did not obtain the expected lease"
fi

# ── 2. nmap ──────────────────────────────────────────────────────────────────
echo; echo "== 2. nmap broadcast-dhcp-discover"
out=$($D run --rm --init --label "$LABEL" --network "$NET" --cap-add NET_ADMIN --cap-add NET_RAW "$NMAP" \
  -e eth0 --script broadcast-dhcp-discover --script-args broadcast-dhcp-discover.timeout=5 2>&1)
echo "$out" | grep "^|" | sed 's/^/   /'
if echo "$out" | grep -q "DHCP Message Type: DHCPOFFER" && echo "$out" | grep -q "Server Identifier: $PREFIX.2" \
   && echo "$out" | grep -q "IP Address Lease Time: 30s"; then
  ok "nmap decoded a DHCPOFFER with server id and lease time"
else
  bad "nmap did not decode the expected DHCPOFFER"
fi

# ── 3. udhcpc over several lease periods ─────────────────────────────────────
# Runs before the probe: the probe ends by filling the pool, which would starve it.
echo; echo "== 3. busybox udhcpc for 70 s against 30 s leases"
out=$($D run --rm --init --label "$LABEL" --network "$NET" --cap-add NET_ADMIN -v "$E2E":/e2e:ro "$BUSYBOX" \
  timeout 70 udhcpc -i eth0 -f -t 3 -T 2 -A 2 -s /e2e/udhcpc-hook.sh 2>&1)
echo "$out" | grep -v "^udhcpc-hook" | sed 's/^/   /'
obtained=$(echo "$out" | grep -c "obtained from $PREFIX.2")
if echo "$out" | grep -q "leasefail"; then
  bad "udhcpc failed to get a lease after losing one (leasefail)"
elif [ "$obtained" -ge 2 ]; then
  ok "udhcpc kept getting a lease across 70 s ($obtained leases)"
else
  bad "udhcpc obtained only $obtained lease(s) in 70 s"
fi
renewed=$(echo "$out" | grep -c "^udhcpc-hook: renew")
if echo "$out" | grep -q "lease lost"; then
  bad "udhcpc lost its lease: its renewals were not answered"
elif [ "$renewed" -ge 2 ]; then
  ok "udhcpc renewed its lease $renewed times in 70 s and never lost it"
else
  bad "udhcpc renewed its lease only $renewed time(s) in 70 s"
fi

# ── 4. probe.py ──────────────────────────────────────────────────────────────
echo; echo "== 4. e2e/probe.py: wire format and edge cases"
# The probe sits on the local pool's last address so it can lease its own IP
# and receive the server's unicast replies to ciaddr (see ME in probe.py).
out=$($D run --rm --init --label "$LABEL" --network "$NET" --ip "$PREFIX.119" -e ME="$PREFIX.119" -e NET="$PREFIX" -v "$E2E":/e2e:ro "$PYTHON" \
  python -I /e2e/probe.py 2>&1)
status=$?
probe_out=$out
echo "$out" | sed 's/^/   /'
p=$(echo "$out" | grep -c "^PASS"); f=$(echo "$out" | grep -c "^FAIL"); g=$(echo "$out" | grep -c "^GAP")
[ "$f" -gt 0 ] && failures="$failures$(echo "$out" | grep "^FAIL")
"
pass=$((pass + p)); fail=$((fail + f)); gap=$((gap + g))
[ $status -ne 0 ] && [ "$f" -eq 0 ] && bad "probe.py exited $status without reporting a FAIL"

# ── 5. HTTP API views after the DHCP traffic ────────────────────────────────
echo; echo "== 5. HTTP API after the DHCP traffic"
out=$(API_PATH=/leases api)
leases=${out%???}
if [ "${out: -3}" = 200 ] && echo "$leases" | python3 -c '
import json, sys
leases = json.load(sys.stdin)
assert leases, "no active leases"
for l in leases:
    assert set(l) >= {"ip", "mac", "expires_at", "state", "hostname", "granted_by_node"}, l
    assert l["state"] in ("offered", "bound"), l
    assert l["granted_by_node"] and l["mac"].count(":") == 5, l
'; then
  ok "GET /leases returns active leases with ip, mac, expires_at, state, hostname, granted_by_node ($(echo "$leases" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))') leases)"
else
  bad "GET /leases: $out"
fi
out=$(API_PATH=/status api)
if [ "${out: -3}" = 200 ] && echo "${out%???}" | python3 -c '
import json, sys
s = json.load(sys.stdin)
assert s["mnesia_status"] == "running" and s["pool_count"] == 2, s
assert isinstance(s["lease_count"], int) and s["lease_count"] > 0, s
assert isinstance(s["node"], str) and s["cluster_nodes"] == [], s
'; then
  ok "GET /status: running, 2 pools, $(echo "${out%???}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lease_count"])') active leases"
else
  bad "GET /status: $out"
fi
out=$(API_PATH=/pools api)
id=$(echo "${out%???}" | python3 -c 'import json,sys; print([p for p in json.load(sys.stdin) if not p["local"]][0]["id"])')
d1=$(API_PATH=/pools/$id api -X DELETE); d2=$(API_PATH=/pools/$id api -X DELETE)
if [ "${d1: -3}" = 204 ] && [ "${d2: -3}" = 404 ]; then
  ok "DELETE /pools/:id returns 204, then 404 for the same id"
else
  bad "DELETE /pools/$id returned ${d1: -3} then ${d2: -3}"
fi

# ── Server log ───────────────────────────────────────────────────────────────
echo; echo "== server log"
log=$($D logs "$SERVER" 2>&1)
crashes=$(echo "$log" | grep -cE "terminating|\*\* \(")
echo "$log" | grep -E "\[(warning|error)\]" | sed -E 's/^[0-9:.]+ //; s/(node|mac|ip|peer)=[^ ]+ //g; s/xid [0-9]+/xid N/' | sort | uniq -c | sed 's/^/   /'
if [ "$crashes" -eq 0 ]; then
  ok "no process crashed in the server"
else
  bad "$crashes crash report(s) in the server log:"
  echo "$log" | grep -E -A6 "terminating" | head -40 | sed 's/^/   /'
fi

echo
echo "e2e: $pass pass, $fail fail, $gap known gaps"
[ "$fail" -eq 0 ]
