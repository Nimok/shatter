#!/usr/bin/env bash
# End-to-end cluster check: three Shatter nodes in Docker, a partition, a
# killed node, healing and a restart, with real DHCP clients.
#
#   e2e/cluster.sh        # ~6 min (first run builds the release); exits 1 on any FAIL
#
# Topology (slot 0; see Slots below). Each node (container
# shatter-cluster-n1..n3) runs a release built from a copy of the working tree,
# named shatter@10.78.1.1<i>, and is attached to two Docker networks:
#   shatter-cluster-dist  10.78.1.0/24  Erlang distribution only (internal). Disconnecting
#                                       a node from it partitions the cluster
#                                       without touching DHCP or the API.
#   shatter-cluster-lan   10.78.0.0/24  the DHCP segment: every node serves DHCP
#                                       on port 67 (server id 10.78.0.1<i>) and
#                                       the API on 4000; the DHCP clients
#                                       (e2e/cluster_client.py) live here.
# Nodes find each other with libcluster's Epmd strategy (SHATTER_CLUSTER_HOSTS).
#
# Scenarios: formation, replication of pools and leases, many clients at once,
# partition of n3 (minority refuses, majority serves), n2 killed (nobody
# serves), heal (n2 restarted, n3 reconnected: n3 reloads from the majority
# on its own), and a restart of n3 (rejoins with its disc data).
#
# Slots. Several runs of this script and of e2e/run.sh can go at once: each
# claims a slot n (e2e/slots.sh). Slot n uses the LAN 10.78.2n.0/24 and the
# distribution network 10.78.(2n+1).0/24, and "-n" in its container, network
# and volume names (shatter-cluster-1-n1, ...); slot 0 has no suffix. It waits
# while e2e/load.sh runs.
#
# Env: DOCKER (docker binary, default "docker"), E2E_SLOT (force a slot),
# KEEP=1 (leave the containers running afterwards; the slot stays taken while
# they run, until you `docker rm -f` them). Names, networks and volumes are distinct from
# e2e/run.sh's, so the two scripts never clash. Compiled deps and the release
# are cached in the volumes shatter-cluster[-n]-deps, shatter-cluster[-n]-build
# and shatter-cluster[-n]-rel; `docker volume rm` them to force a clean build.
# A new slot's deps and build volumes start as a copy of slot 0's.
#
# A run that FAILs (or aborts) saves the three node logs, its FAIL lines and ACKs
# under e2e/run-results/<UTC time>-cluster-slot<n>/ (git-ignored) and prints
# that path. A passing run saves nothing.
set -uo pipefail

D="${DOCKER:-docker}"
E2E="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$E2E/.." && pwd)"
. "$E2E/slots.sh"
e2e_claim_slot
e2e_stay_awake
SFX=; [ "$SLOT" = 0 ] || SFX="-$SLOT"
P=shatter-cluster$SFX
LABEL="$E2E_LABEL=$SLOT"
LAN_NET=10.78.$((2 * SLOT))      # first three octets of the LAN
DIST_NET=10.78.$((2 * SLOT + 1)) # and of the distribution network
DIST=$P-dist
LAN=$P-lan
NODES="n1 n2 n3"
ELIXIR=elixir:1.19
PYTHON=python:3.12-slim
CURL=curlimages/curl:8.11.1
COOKIE=shatter-cluster-e2e

pass=0 fail=0
failures= # the FAIL lines, saved with the logs if the run fails
ok()  { echo "PASS $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); failures="${failures}FAIL $*
"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

c()       { echo "$P-$1"; }
dist_ip() { echo "$DIST_NET.1${1#n}"; }
lan_ip()  { echo "$LAN_NET.1${1#n}"; }
HOSTS="shatter@$(dist_ip n1),shatter@$(dist_ip n2),shatter@$(dist_ip n3)"
# The node names and the node LAN addresses (server ids) as Python lists.
NODE_NAMES="['shatter@$(dist_ip n1)', 'shatter@$(dist_ip n2)', 'shatter@$(dist_ip n3)']"
SERVER_IDS="['$(lan_ip n1)', '$(lan_ip n2)', '$(lan_ip n3)']"

# A failed or aborted run keeps the node logs (a run interrupted with Ctrl-C
# or SIGTERM only if a check had already failed) and the recorded ACKs (ip mac), before the containers go.
save_results() {
  local dir n
  case $1 in 0 | 130 | 143) [ "$fail" -gt 0 ] || return 0 ;; esac
  $D inspect "$(c n1)" >/dev/null 2>&1 || return 0
  dir="$E2E/run-results/$(date -u +%Y%m%dT%H%M%SZ)-cluster-slot$SLOT"
  mkdir -p "$dir" || return 0
  for n in $NODES; do $D logs -t "$(c "$n")" >"$dir/$n.log" 2>&1; done
  printf '%s' "$failures" >"$dir/failures.txt"
  [ -s "${ACKS:-}" ] && cp "$ACKS" "$dir/acks.txt"
  echo "node logs of this failed run: $dir"
}

cleanup() {
  save_results "$1"
  rm -f "${ACKS:-}"
  if [ "${KEEP:-0}" = 1 ] && [ -n "$($D ps -q --filter "label=$LABEL" 2>/dev/null)" ]; then
    e2e_keep
    echo "KEEP=1: containers left running ($P-n1..n3); slot $SLOT stays taken while they run (docker rm -f them)"
    return
  fi
  e2e_remove_slot
  for n in $NODES; do $D rm -f "$(c "$n")" >/dev/null 2>&1; done
  $D network rm "$DIST" "$LAN" >/dev/null 2>&1
}
trap 'cleanup $?; e2e_release' EXIT

# ── Helpers ──────────────────────────────────────────────────────────────────

# Evaluate a Python expression over JSON on stdin (as `d`): exit status / value.
pycheck() { python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if eval(sys.argv[1]) else 1)' "$1"; }
pyval()   { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

# GET a path from a node's API, from inside its container (works while it is
# cut off from the distribution network). Empty output if it does not answer.
get() { $D exec "$(c "$1")" curl -s -m 5 "localhost:4000$2" 2>/dev/null; }
status_field() { get "$1" /status | pyval "d['$2']" 2>/dev/null; }
status_is() { [ "$(status_field "$1" mnesia_status)" = "$2" ]; }
peers_are() { [ "$(get "$1" /status | pyval "len(d['cluster_nodes'])" 2>/dev/null)" = "$2" ]; }

# The HTTP API as an operator on the LAN sees it: body, newline, status code.
api() { local n=$1; shift; $D run --rm --init --label "$LABEL" --network "$LAN" "$CURL" -s -m 10 -w '\n%{http_code}' "$@" "http://$(lan_ip "$n"):4000${API_PATH}"; }

# Runs an Elixir expression on a node (release rpc) and prints its output.
rpc() { $D exec "$(c "$1")" /rel/shatter/bin/shatter rpc "$2" 2>/dev/null; }

client() { $D run --rm --init --label "$LABEL" --network "$LAN" -v "$E2E":/e2e:ro "$PYTHON" python -I /e2e/cluster_client.py "$@"; }

# Polls "$@" once a second for up to $1 seconds.
wait_until() { local secs=$1; shift; for _ in $(seq 1 "$secs"); do "$@" && return 0; sleep 1; done; return 1; }
all_running() { for n in "$@"; do status_is "$n" running || return 1; done; }
all_meshed() { for n in $NODES; do status_is "$n" running && peers_are "$n" 2 || return 1; done; }

# Every (ip, mac) ACKed so far, one "ip mac" per line; no IP may go to two MACs.
ACKS=$(mktemp)
record_acks() { echo "$1" | python3 -c 'import json,sys; [print(c["ack"]["ip"], c["mac"]) for c in json.load(sys.stdin)["clients"] if c["ack"]]' >>"$ACKS"; }

# True if node $1's GET /leases holds every recorded ack (and there is one).
has_all_acks() {
  [ -s "$ACKS" ] || return 1
  get "$1" /leases | python3 -c '
import json, sys
leases = {(l["ip"], l["mac"]) for l in json.load(sys.stdin)}
want = {tuple(line.split()) for line in open(sys.argv[1]) if line.strip()}
sys.exit(0 if want <= leases else 1)' "$ACKS" 2>/dev/null
}

# How many lines of node $1's log contain $2 (and, if given, also $3).
logged() { $D logs "$(c "$1")" 2>&1 | grep -F -- "$2" | grep -cF -- "${3:-$2}"; }
log_has() { [ "$(logged "$@")" -gt 0 ]; }

n3_recovered() { status_is n3 running && has_all_acks n3; }

lease_set() { get "$1" /leases | python3 -c 'import json,sys; print(sorted((l["ip"], l["mac"]) for l in json.load(sys.stdin)))'; }

# ── Setup ────────────────────────────────────────────────────────────────────

e2e_remove_slot
for n in $NODES; do $D rm -f "$(c "$n")" >/dev/null 2>&1; done
$D network rm "$DIST" "$LAN" >/dev/null 2>&1
for image in $ELIXIR $PYTHON $CURL; do
  $D image inspect "$image" >/dev/null 2>&1 || $D pull -q "$image" >/dev/null || { echo "cannot pull $image"; exit 2; }
done

e2e_seed_volume shatter-cluster-deps $P-deps "$ELIXIR"
e2e_seed_volume shatter-cluster-build $P-build "$ELIXIR"
echo "== building the release (MIX_ENV=prod) from the working tree"
$D run --rm --init --label "$LABEL" -v "$REPO":/src:ro -v $P-deps:/work/deps -v $P-build:/work/_build -v $P-rel:/rel "$ELIXIR" bash -c '
    set -e
    tar -C /src --exclude=./_build --exclude=./deps --exclude=./.claude --exclude=./e2e/run-results --exclude=./e2e/load-results -cf - . | tar -C /work -xf -
    cd /work
    mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null
    export MIX_ENV=prod
    mix deps.get >/dev/null
    rm -rf /rel/shatter
    mix release --path /rel/shatter --quiet' || { echo "release build failed"; exit 2; }

# The distribution network is internal (no gateway). The LAN has one, which
# gives the nodes the default route they need to broadcast DHCP replies to
# 255.255.255.255; Docker does not route between bridge networks, so a node
# cut off from the distribution network cannot reach its peers through it
# (section 5 checks that it really loses them). Containers started without an
# --ip (the clients) get addresses from .32-.63, away from the nodes and the pool.
$D network create --label "$LABEL" --internal --subnet "$DIST_NET.0/24" "$DIST" >/dev/null || exit 2
$D network create --label "$LABEL" --subnet "$LAN_NET.0/24" --ip-range "$LAN_NET.32/27" --gateway "$LAN_NET.1" "$LAN" >/dev/null || exit 2

for n in $NODES; do
  $D create --name "$(c "$n")" --label "$LABEL" --hostname "$n" --network "$DIST" --ip "$(dist_ip "$n")" \
    -v $P-rel:/rel:ro \
    -e RELEASE_DISTRIBUTION=name -e RELEASE_NODE="shatter@$(dist_ip "$n")" -e RELEASE_COOKIE=$COOKIE -e RELEASE_TMP=/tmp \
    -e SHATTER_CLUSTER_HOSTS="$HOSTS" -e SHATTER_DHCP_PORT=67 -e SHATTER_HTTP_PORT=4000 \
    -e SHATTER_DHCP_SERVER_IP="$(lan_ip "$n")" -e SHATTER_MNESIA_DIR=/data/mnesia \
    -e SHATTER_FORMATION_WINDOW_MS=15000 \
    -e ERL_AFLAGS="-kernel net_ticktime 8" \
    "$ELIXIR" /rel/shatter/bin/shatter start >/dev/null || exit 2
  $D network connect --ip "$(lan_ip "$n")" "$LAN" "$(c "$n")" || exit 2
done
for n in $NODES; do $D start "$(c "$n")" >/dev/null || exit 2; done

# ── 1. Formation ─────────────────────────────────────────────────────────────
echo; echo "== 1. cluster formation"
if ! wait_until 180 all_meshed; then
  for n in $NODES; do echo "-- $n: $(get "$n" /status)"; $D logs "$(c "$n")" 2>&1 | tail -15 | sed 's/^/   /'; done
  bad "the three nodes did not form a cluster"; exit 1
fi
for n in $NODES; do
  s=$(get "$n" /status)
  echo "   $n: $s"
  check "$n: /status running, connected to the 2 other nodes" \
    pycheck "d['mnesia_status'] == 'running' and sorted(d['cluster_nodes'] + [d['node']]) == $NODE_NAMES" <<<"$s"
done
tables=$(rpc n2 'IO.puts(inspect(for t <- [:leases, :pools], do: {t, Enum.sort(:mnesia.table_info(t, :disc_copies)), :mnesia.table_info(t, :majority)}))')
echo "   tables on n2: $tables"
nodes="[:\"shatter@$(dist_ip n1)\", :\"shatter@$(dist_ip n2)\", :\"shatter@$(dist_ip n3)\"]"
expected="[{:leases, $nodes, true}, {:pools, $nodes, true}]"
check "both tables are disc_copies on all 3 nodes, with majority" [ "$tables" = "$expected" ]
creators=0
for n in $NODES; do creators=$((creators + $(logged "$n" "creating them on this node"))); done
check "exactly one node created the tables, the others joined ($creators creator)" [ "$creators" = 1 ]

# ── 2. Pools replicate ───────────────────────────────────────────────────────
echo; echo "== 2. a pool created on n1 is listed by n2 and n3"
pool='{"range_start":"'$LAN_NET'.100","range_end":"'$LAN_NET'.199","subnet_mask":"255.255.255.0","gateway":"'$LAN_NET'.1","dns_servers":["1.1.1.1"],"lease_duration_seconds":900,"local":true}'
out=$(API_PATH=/pools api n1 -X POST -H 'content-type: application/json' -d "$pool")
echo "   POST n1 /pools -> $out"
[ "${out: -3}" = 201 ] || { bad "POST /pools on n1 returned ${out: -3}"; exit 1; }
id=$(echo "${out%???}" | pyval "d['id']")
for n in n2 n3; do
  check "GET /pools on $n lists pool $id" pycheck "[p['id'] for p in d] == ['$id']" <<<"$(get "$n" /pools)"
done

# ── 3. One client, three servers ─────────────────────────────────────────────
echo; echo "== 3. one DHCP client, three servers"
out=$(client dora --count 1)
echo "   $out"
record_acks "$out"
check "the client got an ACK" pycheck "d['clients'][0]['ack'] is not None" <<<"$out"
check "all three servers offered" pycheck "d['clients'][0]['offers'] == $SERVER_IDS" <<<"$out"
for n in $NODES; do check "the lease is in GET /leases on $n" has_all_acks "$n"; done

# ── 4. A burst of clients ────────────────────────────────────────────────────
echo; echo "== 4. 40 clients at once"
out=$(client dora --count 40)
record_acks "$out"
echo "$out" | python3 -c '
import json, sys, collections
cs = json.load(sys.stdin)["clients"]
print("   acked %d/%d, ACKs per server %s" % (sum(1 for c in cs if c["ack"]), len(cs),
      dict(collections.Counter(c["ack"]["server"] for c in cs if c["ack"]))))'
check "all 40 clients got an ACK" pycheck "all(c['ack'] for c in d['clients'])" <<<"$out"
check "ACKs came from more than one node" pycheck "len({c['ack']['server'] for c in d['clients'] if c['ack']}) > 1" <<<"$out"
check "no IP was ACKed to two MACs" [ "$(cut -d' ' -f1 "$ACKS" | sort | uniq -d | wc -l | tr -d ' ')" = 0 ]
for n in $NODES; do check "GET /leases on $n holds every ACKed lease" has_all_acks "$n"; done
check "the three nodes list identical leases" [ "$(lease_set n1)" = "$(lease_set n2)" -a "$(lease_set n2)" = "$(lease_set n3)" ]

# ── 5. Partition: n3 alone ───────────────────────────────────────────────────
echo; echo "== 5. partition: n3 cut off from the distribution network"
$D network disconnect "$DIST" "$(c n3)"
check "n3 reports no_majority" wait_until 60 status_is n3 no_majority
check "n1 and n2 keep their majority" wait_until 30 all_running n1 n2
out=$(client discover --wait 4)
echo "   offers: $out"
check "n3 offers nothing; n1 and n2 still offer" \
  pycheck "sorted({o['server'] for o in d['offers']}) == ['$(lan_ip n1)', '$(lan_ip n2)']" <<<"$out"
out=$(client dora --count 5)
record_acks "$out"
check "5 clients get leases from n1 and n2 during the partition" \
  pycheck "all(c['ack'] and c['ack']['server'] in ('$(lan_ip n1)', '$(lan_ip n2)') for c in d['clients'])" <<<"$out"
check "n3 logs that it dropped DISCOVERs for lack of a majority" log_has n3 "no offer for xid" ": :no_majority"
# A pool that conflicts with nothing, so the write itself is what the minority refuses
# (a duplicate of $pool would get 409 from the conflict check, which only reads).
spare='{"range_start":"'$LAN_NET'.210","range_end":"'$LAN_NET'.220","subnet_mask":"255.255.255.0","gateway":"'$LAN_NET'.1","dns_servers":["1.1.1.1"],"lease_duration_seconds":900}'
out=$(API_PATH=/pools api n3 -X POST -H 'content-type: application/json' -d "$spare")
check "POST /pools on n3 is refused with 503 (got ${out: -3})" [ "${out: -3}" = 503 ]
check "GET /pools on n3 still answers (reads need no majority)" pycheck "[p['id'] for p in d] == ['$id']" <<<"$(get n3 /pools)"

# ── 6. A second node dies ────────────────────────────────────────────────────
echo; echo "== 6. n2 killed as well: no node has a majority"
$D kill "$(c n2)" >/dev/null
check "n1 reports no_majority" wait_until 60 status_is n1 no_majority
out=$(client discover --wait 4)
echo "   offers: $out"
check "no node hands out an address" pycheck "d['offers'] == []" <<<"$out"

# ── 7. Heal ──────────────────────────────────────────────────────────────────
echo; echo "== 7. heal: n2 restarted, then n3 reconnected"
$D start "$(c n2)" >/dev/null
check "n1 and n2 have a majority again" wait_until 120 all_running n1 n2
$D network connect --ip "$(dist_ip n3)" "$DIST" "$(c n3)"
check "n3 recovers on its own: running, and sees the leases granted during the partition" wait_until 120 n3_recovered
check "all three nodes are connected and running" wait_until 60 all_meshed
check "n3 reloaded its tables from the majority" log_has n3 "reloading the tables from"
out=$(client dora --count 3)
record_acks "$out"
check "DHCP works after the heal: 3 clients, offers from all three nodes" \
  pycheck "all(c['ack'] and c['offers'] == $SERVER_IDS for c in d['clients'])" <<<"$out"

# ── 8. Restart ───────────────────────────────────────────────────────────────
echo; echo "== 8. n3 restarted; the cluster allocates while it is down"
$D stop "$(c n3)" >/dev/null
check "n1 and n2 keep serving with n3 down" wait_until 60 all_running n1 n2
out=$(client dora --count 3)
record_acks "$out"
check "3 clients get leases while n3 is down" pycheck "all(c['ack'] for c in d['clients'])" <<<"$out"
$D start "$(c n3)" >/dev/null
check "n3 is back: running and connected" wait_until 180 all_meshed
check "n3 loaded its tables from disc (schema kept across the restart)" log_has n3 "Mnesia: loading the tables"
for n in $NODES; do check "GET /leases on $n holds every lease ACKed in this run" has_all_acks "$n"; done
out=$(client dora --count 10)
record_acks "$out"
check "10 more clients get leases from the full cluster" pycheck "all(c['ack'] for c in d['clients'])" <<<"$out"
check "no IP was ACKed to two MACs in the whole run ($(wc -l <"$ACKS" | tr -d ' ') leases)" \
  [ "$(cut -d' ' -f1 "$ACKS" | sort | uniq -d | wc -l | tr -d ' ')" = 0 ]

# ── Logs ─────────────────────────────────────────────────────────────────────
echo; echo "== node logs"
for n in $NODES; do
  log=$($D logs "$(c "$n")" 2>&1)
  echo "$log" | grep -E "\[(warning|error)\]" | sed -E 's/^[0-9:.]+ //; s/(node|mac|ip|peer)=[^ ]+ //g; s/xid [0-9]+/xid N/g' \
    | sort | uniq -c | sort -rn | head -12 | sed "s/^/   $n /"
  crashes=$(echo "$log" | grep -cE "terminating|\*\* \(")
  if [ "$crashes" -eq 0 ]; then ok "no process crashed on $n"; else
    bad "$crashes crash report(s) on $n:"; echo "$log" | grep -E -A6 "terminating|\*\* \(" | head -30 | sed 's/^/   /'
  fi
done

echo
echo "cluster e2e: $pass pass, $fail fail"
[ "$fail" -eq 0 ]
