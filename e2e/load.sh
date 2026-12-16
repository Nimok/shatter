#!/usr/bin/env bash
# DHCP load test: Shatter in one container, ISC perfdhcp in another, on a
# docker network of their own (10.79.0.0/16).
#
#   e2e/load.sh                  # ramp, then storm, then renew
#   e2e/load.sh ramp             # only the named scenario(s)
#   RATES="100 200" e2e/load.sh ramp
#   RATES=400 RAMP_MACS=1000 e2e/load.sh ramp   # clients come back (repeated MACs)
#
# perfdhcp acts as a DHCP relay: every request carries giaddr = its own
# address, so Shatter answers it by unicast on port 67 and one container can
# simulate thousands of clients (distinct MACs). The pool is a relay pool on
# the giaddr's subnet.
#
# Each step starts a fresh server, so a collapse in one step cannot skew the
# next. The server's memory is capped without swap (MEM), so a runaway server is
# OOM-killed instead of starving the Docker VM. Inside it, e2e/load_sampler.exs
# prints server-side stats once a second.
#
# Scenarios:
#   ramp    new clients (full DORA) at each rate in RATES for STEP_SECONDS;
#           stops at the first rate that is not sustained. With RAMP_MACS
#           set low, perfdhcp draws each exchange's MAC from only that many,
#           so the same clients come back, often with an exchange still in
#           flight (a new DISCOVER from a MAC the server is still serving)
#   storm   STORM_CLIENTS clients start at once (perfdhcp's avalanche
#           scenario, with retransmission back-off), like after a power cut
#   renew   RENEW_RATE new clients/s plus RENEW_PERCENT % as many renewals
#           of leases already granted (perfdhcp -r / -f)
#
# Large-network scenarios (not run by default). These model a site with RELAYS
# relay subnets, each a /16 with a relay pool of RELAY_POOL_SIZE addresses (a
# pool is capped at 65,536 addresses, so a big network is several pools). One
# perfdhcp container per relay runs in parallel, on a second docker network
# shatter-load-relays (10.80.0.0/13): the server is 10.80.0.2, relay i
# (1..RELAYS, at most 8) is 10.(79+i).0.10 and its pool is 10.(79+i).1.0 up.
# The leased addresses carry no traffic. Results are summed over the relays.
#
#   ceiling every total rate in CEILING_RATES, split over the relays, for
#           STEP_SECONDS each on a fresh server; stops at the first rate that
#           is not held (as ramp)
#   fill    cold start: FILL_CLIENTS clients arrive at FILL_RATE/s in total
#           until all are bound, as when a whole network comes back after an
#           outage. Reports the time to bind them all and DISCOVER→OFFER and
#           REQUEST→ACK latency per FILL_WINDOW seconds as the table fills
#   steady  on the server fill left behind (runs fill first if it has not
#           run): the steady state of LEASE_SECONDS leases. Per relay one
#           perfdhcp brings back clients fill bound (same MACs: DORA on their
#           existing lease) and renews each one (perfdhcp -f only renews leases
#           it got in the same run, and never faster than -r), so renewals run
#           at STEADY_RENEW_RATE on top of as many returning-client DORAs; a
#           second one brings STEADY_NEW_RATE new clients/s, at 10.(79+i).0.11,
#           for STEADY_SECONDS
#
#   e2e/load.sh ceiling
#   e2e/load.sh fill steady                    # 250k clients, then steady state
#   RELAYS=4 e2e/load.sh fill steady           # 96% full instead of 77%
#   RELAYS=2 RELAY_POOL_SIZE=5000 FILL_CLIENTS=5000 e2e/load.sh fill steady
#
# Env (defaults in brackets):
#   RATES [50 100 150 200 300 400 600 800]   STEP_SECONDS [15]
#   RAMP_MACS [1000000] distinct MACs ramp draws its clients from (perfdhcp -R)
#   MAX_DROP [1] (% drops above which a step fails)
#   STORM_CLIENTS [2000]   STORM_SECONDS [120] (give up on the storm after this)
#   STORM_LAPSED [0] clients that take a LEASE_SECONDS lease on the storm's
#   server first, at 2,000/s. The storm then starts in the second before the
#   reaper's first sweep after their leases have lapsed (the interval is set
#   so that is its first sweep, unless REAPER_INTERVAL_MS is), so the storm
#   reuses their addresses while that sweep deletes them (with POOL_SIZE =
#   STORM_LAPSED, so the storm's next-fit search starts over among them)
#   RENEW_RATE [100]   RENEW_PERCENT [80]
#   POOL_SIZE [65000] addresses (max 65279)
#   LEASE_SECONDS [3600]   MEM [3g] (250k leases take ~0.3 GB)
#   REAPER_INTERVAL_MS [60000] the server's lease reaper interval
#   LOG_LEVEL [warning] (server Logger level)
#   DISC_COPIES [0] 1 runs the server as a named node (as a release does), so
#   its tables are disc_copies with a transaction log and dumps, instead of the
#   RAM-only tables of an unnamed node
#   RELAYS [5] (1..8)   RELAY_POOL_SIZE [65000] addresses per relay (max 65279)
#   CEILING_RATES [2400 3200 4800 6400 9600 12800 16000 19200 21600] total new
#   clients/s (a rate whose clients do not fit the pools is skipped)
#   FILL_CLIENTS [250000]   FILL_RATE [2000] total new clients/s
#   FILL_WINDOW [10] seconds per row of fill's latency table
#   STEADY_SECONDS [120]   STEADY_RENEW_RATE [FILL_CLIENTS/1800: renewals at
#   T1 of LEASE_SECONDS=3600 leases]   STEADY_NEW_RATE [10]
#   OUT [e2e/load-results/<timestamp>] raw perfdhcp output, server logs and
#   host clock pauses (clock-pauses.txt, see e2e/clock_watch.py)
#   DOCKER [docker]   KEEP=1 leave the last server running
#
# Exit status: 0 when every scenario held (a ramp or ceiling ending at a rate
# the server cannot sustain is its expected result, not a failure), 1 when the
# storm, renew, fill or steady scenario failed or a crash report appeared, 2 on
# setup errors.
set -uo pipefail

D="${DOCKER:-docker}"
E2E="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$E2E/.." && pwd)"
NET=shatter-load
SERVER=shatter-load-server
SERVER_IP=10.79.0.2
CLIENT_IP=10.79.0.10
ELIXIR=elixir:1.19
PERF_IMAGE=shatter-load-perfdhcp
DEBIAN=debian:bookworm-slim

RATES="${RATES:-50 100 150 200 300 400 600 800}"
STEP_SECONDS="${STEP_SECONDS:-15}"
RAMP_MACS="${RAMP_MACS:-1000000}"
MAX_DROP="${MAX_DROP:-1}"
STORM_CLIENTS="${STORM_CLIENTS:-2000}"
STORM_SECONDS="${STORM_SECONDS:-120}"
STORM_LAPSED="${STORM_LAPSED:-0}"
REAPER_INTERVAL_MS="${REAPER_INTERVAL_MS:-}"
RENEW_RATE="${RENEW_RATE:-100}"
RENEW_PERCENT="${RENEW_PERCENT:-80}"
POOL_SIZE="${POOL_SIZE:-65000}"
LEASE_SECONDS="${LEASE_SECONDS:-3600}"
MEM="${MEM:-3g}"
LOG_LEVEL="${LOG_LEVEL:-warning}"
DISC_COPIES="${DISC_COPIES:-0}"
OUT="${OUT:-$E2E/load-results/$(date +%Y%m%d-%H%M%S)}"
SCENARIOS="${*:-ramp storm renew}"

# Large-network scenarios.
RELAY_NET=shatter-load-relays
RELAY_SERVER_IP=10.80.0.2
RELAYS="${RELAYS:-5}"
RELAY_POOL_SIZE="${RELAY_POOL_SIZE:-65000}"
CEILING_RATES="${CEILING_RATES:-2400 3200 4800 6400 9600 12800 16000 19200 21600}"
FILL_CLIENTS="${FILL_CLIENTS:-250000}"
FILL_RATE="${FILL_RATE:-2000}"
FILL_WINDOW="${FILL_WINDOW:-10}"
STEADY_SECONDS="${STEADY_SECONDS:-120}"
STEADY_RENEW_RATE="${STEADY_RENEW_RATE:-$(( (FILL_CLIENTS + 1799) / 1800 ))}"
STEADY_NEW_RATE="${STEADY_NEW_RATE:-10}"
# perfdhcp picks each client's MAC from this many, deterministically from -b:
# the same base gives the same clients in the same order, and 2^32 makes a
# repeat within one run (two exchanges for one MAC at once) vanishingly rare.
MANY=4294967295
case " $SCENARIOS " in *" ceiling "* | *" fill "* | *" steady "*) relays_used=1 ;; *) relays_used=0 ;; esac

# One load test at a time: a second one is refused. It also waits for e2e/run.sh
# and e2e/cluster.sh runs to finish, and they wait for it (e2e/slots.sh).
. "$E2E/slots.sh"
e2e_load_lock || exit 2
# A host sleep freezes the Docker VM and would spoil the measurement.
e2e_stay_awake

fail=0
mkdir -p "$OUT"

# Host clock pauses, for each step's report (e2e/clock_watch.py). Started in
# a subshell, so the scenarios' bare `wait` for their perfdhcps skips it.
clock_watch=$(python3 -I "$E2E/clock_watch.py" "$OUT/clock-pauses.txt" </dev/null >/dev/null 2>&1 & echo $!)

cleanup() {
  kill "$clock_watch" 2>/dev/null
  local relays; relays=$($D ps -aq --filter name=shatter-load-relay- 2>/dev/null)
  # shellcheck disable=SC2086 # one container ID per word
  [ -n "$relays" ] && $D rm -f $relays >/dev/null 2>&1
  if [ "${KEEP:-0}" = 1 ]; then echo "KEEP=1: last server left running as $SERVER"; return; fi
  $D rm -f "$SERVER" >/dev/null 2>&1
  $D network rm "$NET" >/dev/null 2>&1
  [ "$relays_used" = 1 ] && $D network rm "$RELAY_NET" >/dev/null 2>&1
  return 0
}
trap 'cleanup; e2e_release' EXIT
trap 'exit 130' INT TERM

# ── Setup ────────────────────────────────────────────────────────────────────
if [ "$POOL_SIZE" -lt 1 ] || [ "$POOL_SIZE" -gt 65279 ]; then echo "POOL_SIZE must be 1..65279"; exit 2; fi
if [ "$relays_used" = 1 ]; then
  if [ "$RELAYS" -lt 1 ] || [ "$RELAYS" -gt 8 ]; then echo "RELAYS must be 1..8"; exit 2; fi
  if [ "$RELAY_POOL_SIZE" -lt 1 ] || [ "$RELAY_POOL_SIZE" -gt 65279 ]; then echo "RELAY_POOL_SIZE must be 1..65279"; exit 2; fi
fi

$D rm -f "$SERVER" >/dev/null 2>&1
$D network rm "$NET" >/dev/null 2>&1
[ "$relays_used" = 1 ] && $D network rm "$RELAY_NET" >/dev/null 2>&1
$D image inspect "$ELIXIR" >/dev/null 2>&1 || $D pull -q "$ELIXIR" >/dev/null || { echo "cannot pull $ELIXIR"; exit 2; }
# perfdhcp from Debian's own kea-admin package rather than a third-party image.
if ! $D image inspect "$PERF_IMAGE" >/dev/null 2>&1; then
  echo "building $PERF_IMAGE (perfdhcp from Debian's kea-admin)"
  printf 'FROM %s\nRUN apt-get update && apt-get install -y --no-install-recommends kea-admin && rm -rf /var/lib/apt/lists/*\n' "$DEBIAN" \
    | $D build -q -t "$PERF_IMAGE" - >/dev/null || { echo "cannot build $PERF_IMAGE"; exit 2; }
fi
$D network create --subnet 10.79.0.0/16 --ip-range 10.79.0.0/24 --gateway 10.79.0.1 "$NET" >/dev/null || exit 2
# One /13 holding every relay's /16 (10.80-10.87), so the server reaches each
# relay's giaddr directly. Docker hands out addresses only in 10.80.0.0/24; the
# relays get theirs with --ip.
if [ "$relays_used" = 1 ]; then
  $D network create --subnet 10.80.0.0/13 --ip-range 10.80.0.0/24 --gateway 10.80.0.1 "$RELAY_NET" >/dev/null || exit 2
fi

# A relay pool of $2 addresses on 10.$1.0.0/16, after the container addresses
# in 10.$1.0.0/24.
relay_pool() {
  local last=$((256 + $2 - 1))
  printf '{"range_start":"10.%d.1.0","range_end":"10.%d.%d.%d","subnet_mask":"255.255.0.0","gateway":"10.%d.0.1","dns_servers":["1.1.1.1"],"lease_duration_seconds":%d,"local":false}' \
    "$1" "$1" $((last / 256)) $((last % 256)) "$1" "$LEASE_SECONDS"
}
POOL=$(relay_pool 79 "$POOL_SIZE")

# A fresh server (working tree copy, compiled deps cached in the e2e volumes)
# with an empty Mnesia and the load pool. Optional arguments: network, server
# address, then the pools (default: $NET, $SERVER_IP, $POOL).
start_server() {
  local net="${1:-$NET}" ip="${2:-$SERVER_IP}" pool code
  if [ $# -ge 2 ]; then shift 2; fi
  [ $# -gt 0 ] || set -- "$POOL"
  filled=0
  $D rm -f "$SERVER" >/dev/null 2>&1
  $D run -d --name "$SERVER" --network "$net" --ip "$ip" --memory "$MEM" --memory-swap "$MEM" \
    -e LOG_LEVEL="$LOG_LEVEL" -e DISC_COPIES="$DISC_COPIES" -e REAPER_INTERVAL_MS="${reaper_ms:-${REAPER_INTERVAL_MS:-60000}}" -e SHATTER_CLUSTER_STRATEGY=none -e SHATTER_FORMATION_WINDOW_MS=0 \
    -v "$REPO":/src:ro -v shatter-e2e-deps:/work/deps -v shatter-e2e-build:/work/_build "$ELIXIR" bash -c '
      set -e
      tar -C /src --exclude=./_build --exclude=./deps --exclude=./.claude --exclude=./e2e/load-results --exclude=./e2e/run-results -cf - . | tar -C /work -xf -
      cp /work/e2e/server_config.exs /work/config/dev.exs
      cd /work
      mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null
      mix deps.get >/dev/null && mix compile >/dev/null 2>&1
      if [ "$DISC_COPIES" = 1 ]; then exec elixir --sname shatter -S mix run --no-halt e2e/load_sampler.exs; fi
      exec mix run --no-halt e2e/load_sampler.exs' >/dev/null || return 1
  for _ in $(seq 1 300); do
    $D exec "$SERVER" curl -sf -o /dev/null localhost:4000/status 2>/dev/null && break
    [ -n "$($D ps -q --filter "name=$SERVER" 2>/dev/null)" ] || break
    sleep 1
  done
  if ! $D exec "$SERVER" curl -sf -o /dev/null localhost:4000/status 2>/dev/null; then
    echo "server did not come up:"; $D logs "$SERVER" 2>&1 | tail -40; return 1
  fi
  for pool in "$@"; do
    code=$($D exec "$SERVER" curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -d "$pool" localhost:4000/pools)
    [ "$code" = 201 ] || { echo "POST /pools returned $code"; return 1; }
  done
}

server_state() {
  case "$($D inspect -f '{{.State.Status}} {{.State.OOMKilled}}' "$SERVER" 2>/dev/null)" in
    "running "*) echo running ;;
    *" true") echo oom ;;
    *) echo exited ;;
  esac
}

# The last server second the load sampler has reported.
server_second() {
  $D logs "$SERVER" 2>&1 | sed -n 's/^LOADSTAT t=\([0-9]*\).*/\1/p' | tail -1
}

# perfdhcp as a relay at CLIENT_IP. A different MAC base per step keeps every
# step's clients new to the server.
step=0
perfdhcp() {
  step=$((step + 1))
  # SIGINT makes perfdhcp stop and still print its final report.
  $D run --rm --network "$NET" --ip "$CLIENT_IP" "$PERF_IMAGE" \
    timeout -s INT "$STEP_TIMEOUT" perfdhcp -4 -l "$CLIENT_IP" -b "mac=02:$(printf '%02x' $step):00:00:00:00" "$@" "$SERVER_IP" 2>&1
}

# Runs one step: label, then perfdhcp arguments. Sets $verdict.
run_step() {
  local label="$1" name="$2"; shift 2
  STEP_TIMEOUT=$((STEP_SECONDS + 30))
  [ "$name" = storm ] && STEP_TIMEOUT=$STORM_SECONDS
  local since=0 reaper_ms="" interval first_sweep t
  if [ "$name" = storm ] && [ "$STORM_LAPSED" -gt 0 ]; then
    # Unless REAPER_INTERVAL_MS is set, the interval puts the reaper's first
    # sweep after the pre-fill (at 2,000/s) and its leases have lapsed.
    reaper_ms=${REAPER_INTERVAL_MS:-$(((STORM_LAPSED / 2000 + LEASE_SECONDS + 30) * 1000))}
    if [ "$reaper_ms" -lt 1000 ] || [ $((reaper_ms % 1000)) -ne 0 ]; then
      echo "   REAPER_INTERVAL_MS=$reaper_ms: the storm is timed in whole server seconds, so it must be a multiple of 1000" >&2
      exit 2
    fi
    interval=$((reaper_ms / 1000))
  fi
  start_server || exit 2
  if [ -n "$reaper_ms" ]; then
    echo "   $STORM_LAPSED clients take ${LEASE_SECONDS}s leases first"
    STEP_TIMEOUT=$((STORM_LAPSED / 2000 + 60)) perfdhcp -r 2000 -n "$STORM_LAPSED" -R "$MANY" -W 2000000 >"$OUT/$name-lapsed.perfdhcp.txt"
    STEP_TIMEOUT=$STORM_SECONDS
    # The reaper sweeps every $interval server seconds. Its first sweep at which
    # every pre-filled lease has lapsed: the first multiple of the interval
    # after the pre-fill's last grant (in the server second now under way)
    # plus LEASE_SECONDS.
    t=$(server_second); t=${t:-0}
    first_sweep=$(((t + 1 + LEASE_SECONDS + interval - 1) / interval * interval))
    echo "   the pre-fill ended at server second $t; the storm starts just before the reaper's sweep at server second $first_sweep"
    while :; do
      t=$(server_second)
      [ "${t:-0}" -ge $((first_sweep - 2)) ] && break
      [ "$(server_state)" = running ] || break
      sleep 0.5
    done
    if [ "${t:-0}" -ge "$first_sweep" ]; then echo "   the storm starts after the reaper's sweep at server second $first_sweep"; fi
    # Server seconds so far, so the report counts only the storm's samples.
    since=$t
  fi
  step_begin
  perfdhcp "$@" >"$OUT/$name.perfdhcp.txt"
  report_step "$label" "$name" "$OUT/$name.perfdhcp.txt" --since "${since:-0}"
}

# The server's UDP InDatagrams and RcvbufErrors (cumulative, in its network
# namespace), or nothing when it is down.
udp_counters() {
  $D exec "$SERVER" awk '/^Udp:/ { if (!h) { for (i = 2; i <= NF; i++) n[i] = $i; h = 1 }
    else for (i = 2; i <= NF; i++) if (n[i] == "InDatagrams" || n[i] == "RcvbufErrors") printf "%s ", $i }' /proc/net/snmp 2>/dev/null
}

# Marks the start of a step's traffic, for the host and socket lines of its report.
step_begin() {
  step_t0=$(date +%s.%N)
  step_udp=$(udp_counters)
}

# Reports a step: label, name, perfdhcp output file(s) (comma-separated), then
# load_report.py options. Sets $verdict.
report_step() {
  local label="$1" name="$2" files="$3"; shift 3
  sleep 2  # one more sample for packets still in flight
  local state; state=$(server_state)
  $D logs "$SERVER" >"$OUT/$name.server.log" 2>&1
  local report
  report=$(python3 -I "$E2E/load_report.py" "$label" "$files" "$OUT/$name.server.log" "$state" "$MAX_DROP" "$@")
  echo "$report" | grep -v '^VERDICT'
  verdict=$(echo "$report" | sed -n 's/^VERDICT //p')
  # Where lost packets went: a host pause (the test environment, issue #68)
  # or the server's socket buffer overflowing.
  local pause udp
  pause=$(awk -v t0="${step_t0:-0}" '$1 >= t0 && $2 > m { m = $2 } END { print m + 0 }' "$OUT/clock-pauses.txt" 2>/dev/null)
  udp=$(udp_counters)
  if [ -n "$udp" ] && [ -n "$step_udp" ]; then
    # shellcheck disable=SC2086 # two counters per word list
    set -- $udp $step_udp
    echo "   host: longest clock pause ${pause:-0} ms; server socket: $(($1 - $3)) datagrams received, $(($2 - $4)) dropped with its receive buffer full"
  else
    echo "   host: longest clock pause ${pause:-0} ms; server socket: no counters (server down)"
  fi
  if [ "$verdict" = degraded ] && [ "${pause:-0}" -ge 250 ]; then
    echo "   the host stopped for ${pause} ms during this step: perfdhcp's catch-up burst after it overflows the server's socket, so these drops are likely the test environment's (issue #68)"
  fi
  if grep -qE "terminating|\*\* \(" "$OUT/$name.server.log"; then
    echo "   crash report(s) in the server log, see $OUT/$name.server.log"
    [ "$verdict" = ok ] && verdict=crashed
  fi
}

# ── Large network: one perfdhcp per relay ────────────────────────────────────
# Relay i's share of a total ($1): split evenly, the remainder to the first relays.
share() { echo $(($1 / RELAYS + ($2 <= $1 % RELAYS ? 1 : 0))); }
mac_byte() { printf '%02x' $(($1 + $2)); }

# A fresh server with one relay pool per relay.
start_relay_server() {
  local pools=() i
  for i in $(seq 1 "$RELAYS"); do pools+=("$(relay_pool $((79 + i)) "$RELAY_POOL_SIZE")"); done
  start_server "$RELAY_NET" "$RELAY_SERVER_IP" "${pools[@]}"
}

# relay_perfdhcp <relay> <host> <MAC byte> <timeout s> <output file> <perfdhcp args...>
# Starts perfdhcp in the background as relay i at 10.(79+i).0.<host>, with the
# MAC base 02:<MAC byte>:00:00:00:00. `wait` collects it.
relay_perfdhcp() {
  local i=$1 host=$2 mac=$3 tmo=$4 out=$5; shift 5
  local ip="10.$((79 + i)).0.$host"
  $D run --rm --name "shatter-load-relay-$i-$host" --network "$RELAY_NET" --ip "$ip" "$PERF_IMAGE" \
    timeout -s INT "$tmo" perfdhcp -4 -l "$ip" -b "mac=02:$mac:00:00:00:00" "$@" "$RELAY_SERVER_IP" >"$out" 2>&1 &
}

# Cold start: FILL_CLIENTS new clients at FILL_RATE/s over the relays, on a
# fresh server that steady then reuses. MAC bytes 0x11.. (steady brings the
# same clients back).
filled=0
run_fill() {
  local per=$(((FILL_CLIENTS + RELAYS - 1) / RELAYS)) files="" i n r f
  echo; echo "== fill: $FILL_CLIENTS clients at $FILL_RATE/s over $RELAYS relays ($((FILL_CLIENTS * 100 / (RELAYS * RELAY_POOL_SIZE)))% of $((RELAYS * RELAY_POOL_SIZE)) addresses)"
  if [ "$per" -gt "$RELAY_POOL_SIZE" ]; then
    echo "RESULT fill: FAIL, $per clients per relay do not fit a pool of $RELAY_POOL_SIZE (raise RELAYS or RELAY_POOL_SIZE)"
    fail=1; return 1
  fi
  start_relay_server || exit 2
  step_begin
  for i in $(seq 1 "$RELAYS"); do
    n=$(share "$FILL_CLIENTS" "$i") r=$(share "$FILL_RATE" "$i")
    [ "$n" -gt 0 ] || continue
    [ "$r" -gt 0 ] || r=1
    f="$OUT/fill.relay$i.perfdhcp.txt"
    # -x t: every exchange's timestamps, for the latency-over-time table.
    relay_perfdhcp "$i" 10 "$(mac_byte 16 "$i")" $((n / r + 120)) "$f" -r "$r" -n "$n" -R "$MANY" -x t -W 2000000
    files="${files:+$files,}$f"
  done
  wait
  report_step "$FILL_CLIENTS clients at $FILL_RATE/s" fill "$files" --clients "$FILL_CLIENTS" --timeline "$FILL_WINDOW"
  if [ "$verdict" = ok ]; then
    echo "RESULT fill: all clients answered"
  else
    echo "RESULT fill: FAIL ($verdict)"; fail=1
  fi
  [ "$(server_state)" = running ] && filled=1
  return 0
}

echo "pool: $POOL_SIZE addresses, ${LEASE_SECONDS}s leases; server memory capped at $MEM; results in $OUT"
if [ "$relays_used" = 1 ]; then
  echo "relays: $RELAYS, 10.80.0.10 .. 10.$((79 + RELAYS)).0.10, each with a pool of $RELAY_POOL_SIZE addresses ($((RELAYS * RELAY_POOL_SIZE)) in all)"
fi

this=""
for scenario in $SCENARIOS; do
  prev=$this this=$scenario
  case "$scenario" in
  ramp)
    echo; echo "== ramp: new clients, ${STEP_SECONDS}s per rate, a rate holds with ≤ ${MAX_DROP}% drops$([ "$RAMP_MACS" != 1000000 ] && echo ", clients drawn from $RAMP_MACS MACs")"
    sustained=0 limit=""
    for rate in $RATES; do
      clients=$((rate * STEP_SECONDS < RAMP_MACS ? rate * STEP_SECONDS : RAMP_MACS))
      if [ "$clients" -gt "$POOL_SIZE" ]; then
        echo "── $rate/s: skipped, $clients clients would not fit in the pool (raise POOL_SIZE or lower STEP_SECONDS)"
        continue
      fi
      run_step "$rate new clients/s" "ramp-$rate" -r "$rate" -R "$RAMP_MACS" -p "$STEP_SECONDS" -t "$STEP_SECONDS" -W 2000000
      case "$verdict" in
        ok) sustained=$rate ;;
        crashed) limit=$rate; fail=1; break ;;
        *) limit=$rate; break ;;
      esac
    done
    echo "RESULT ramp: highest sustained rate ${sustained}/s${limit:+, not sustained at ${limit}/s}"
    ;;
  storm)
    echo; echo "== storm: $STORM_CLIENTS clients at once"
    run_step "storm of $STORM_CLIENTS clients" storm --scenario avalanche -R "$STORM_CLIENTS"
    # load_report.py judges a storm by whether every client got its ACK.
    if [ "$verdict" = ok ]; then
      echo "RESULT storm: all $STORM_CLIENTS clients bound"
    else
      echo "RESULT storm: FAIL, not every client was bound within ${STORM_SECONDS}s, or the server went down"; fail=1
    fi
    ;;
  renew)
    renewals=$((RENEW_RATE * RENEW_PERCENT / 100))
    echo; echo "== renew: $RENEW_RATE new clients/s plus $renewals renewals/s"
    run_step "$RENEW_RATE new clients/s + $renewals renewals/s" renew -r "$RENEW_RATE" -f "$renewals" -R 1000000 -p "$STEP_SECONDS" -t "$STEP_SECONDS" -W 2000000
    if [ "$verdict" = ok ]; then echo "RESULT renew: held"; else echo "RESULT renew: FAIL ($verdict)"; fail=1; fi
    ;;
  ceiling)
    echo; echo "== ceiling: new clients over $RELAYS relays, ${STEP_SECONDS}s per total rate, a rate holds with ≤ ${MAX_DROP}% drops"
    sustained=0 limit="" note=""
    for rate in $CEILING_RATES; do
      per=$(((rate + RELAYS - 1) / RELAYS))
      if [ $((per * STEP_SECONDS)) -gt "$RELAY_POOL_SIZE" ]; then
        echo "── $rate/s: skipped, $((per * STEP_SECONDS)) clients per relay would not fit a pool of $RELAY_POOL_SIZE (raise RELAYS or lower STEP_SECONDS)"
        continue
      fi
      start_relay_server || exit 2
      step_begin
      files=""
      for i in $(seq 1 "$RELAYS"); do
        r=$(share "$rate" "$i")
        [ "$r" -gt 0 ] || continue
        f="$OUT/ceiling-$rate.relay$i.perfdhcp.txt"
        relay_perfdhcp "$i" 10 "$(mac_byte 48 "$i")" $((STEP_SECONDS + 30)) "$f" -r "$r" -R "$MANY" -p "$STEP_SECONDS" -W 2000000
        files="${files:+$files,}$f"
      done
      wait
      report_step "$rate new clients/s over $RELAYS relays" "ceiling-$rate" "$files" --rate "$rate" --seconds "$STEP_SECONDS"
      case "$verdict" in
        ok) sustained=$rate ;;
        crashed) limit=$rate; fail=1; break ;;
        clientlimited) note=", perfdhcp could not send ${rate}/s (more RELAYS spread the load over more processes)"; break ;;
        *) limit=$rate; break ;;
      esac
    done
    echo "RESULT ceiling: highest sustained rate ${sustained}/s${limit:+, not sustained at ${limit}/s}$note"
    ;;
  fill)
    run_fill
    ;;
  steady)
    if [ "$filled" != 1 ] && [ "$prev" != fill ]; then
      echo; echo "steady needs the server fill leaves behind: running fill first"
      run_fill
    fi
    if [ "$filled" != 1 ]; then echo "RESULT steady: FAIL, fill left no running server"; fail=1; continue; fi
    echo; echo "== steady: ${STEADY_SECONDS}s on the filled server: $STEADY_RENEW_RATE renewals/s (+ as many returning-client DORAs) and $STEADY_NEW_RATE new clients/s"
    # Server seconds so far, so the report counts only steady's samples.
    since=$($D logs "$SERVER" 2>&1 | sed -n 's/^LOADSTAT t=\([0-9]*\).*/\1/p' | tail -1)
    back="" new=""
    step_begin
    for i in $(seq 1 "$RELAYS"); do
      rr=$(share "$STEADY_RENEW_RATE" "$i") rn=$(share "$STEADY_NEW_RATE" "$i")
      if [ "$rr" -gt 0 ]; then
        if [ $((rr * STEADY_SECONDS)) -gt "$(share "$FILL_CLIENTS" "$i")" ]; then
          echo "   relay $i: $((rr * STEADY_SECONDS)) returning clients but fill bound only $(share "$FILL_CLIENTS" "$i"); the rest are new"
        fi
        # Fill's MAC base: the same clients, in the same order, with leases already.
        f="$OUT/steady-renew.relay$i.perfdhcp.txt"
        relay_perfdhcp "$i" 10 "$(mac_byte 16 "$i")" $((STEADY_SECONDS + 30)) "$f" -r "$rr" -f "$rr" -R "$MANY" -p "$STEADY_SECONDS" -W 2000000
        back="${back:+$back,}$f"
      fi
      if [ "$rn" -gt 0 ]; then
        f="$OUT/steady-new.relay$i.perfdhcp.txt"
        relay_perfdhcp "$i" 11 "$(mac_byte 32 "$i")" $((STEADY_SECONDS + 30)) "$f" -r "$rn" -R "$MANY" -p "$STEADY_SECONDS" -W 2000000
        new="${new:+$new,}$f"
      fi
    done
    wait
    groups=()
    [ -n "$back" ] && groups+=(--group "returning clients, each renewed once=$back")
    [ -n "$new" ] && groups+=(--group "new clients=$new")
    report_step "steady state with $FILL_CLIENTS leases" steady "" --since "${since:-0}" ${groups[@]+"${groups[@]}"}
    if [ "$verdict" = ok ]; then echo "RESULT steady: held"; else echo "RESULT steady: FAIL ($verdict)"; fail=1; fi
    ;;
  *) echo "unknown scenario: $scenario (ramp, storm, renew, ceiling, fill, steady)"; exit 2 ;;
  esac
done

echo; echo "raw output: $OUT"
exit $fail
