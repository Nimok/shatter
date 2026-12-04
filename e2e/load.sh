#!/usr/bin/env bash
# DHCP load test: Shatter in one container, ISC perfdhcp in another, on a
# docker network of their own (10.79.0.0/16).
#
#   e2e/load.sh                  # ramp, then storm, then renew
#   e2e/load.sh ramp             # only the named scenario(s)
#   RATES="100 200" e2e/load.sh ramp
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
#           stops at the first rate that is not sustained
#   storm   STORM_CLIENTS clients start at once (perfdhcp's avalanche
#           scenario, with retransmission back-off), like after a power cut
#   renew   RENEW_RATE new clients/s plus RENEW_PERCENT % as many renewals
#           of leases already granted (perfdhcp -r / -f)
#
# Env (defaults in brackets):
#   RATES [50 100 150 200 300 400 600 800]   STEP_SECONDS [15]
#   MAX_DROP [1] (% drops above which a step fails)
#   STORM_CLIENTS [2000]   STORM_SECONDS [120] (give up on the storm after this)
#   RENEW_RATE [100]   RENEW_PERCENT [80]
#   POOL_SIZE [65000] addresses (max 65279)
#   LEASE_SECONDS [3600]   MEM [3g]   LOG_LEVEL [warning] (server Logger level)
#   OUT [e2e/load-results/<timestamp>] raw perfdhcp output and server logs
#   DOCKER [docker]   KEEP=1 leave the last server running
#
# Exit status: 0 when every scenario held (a ramp ending at a rate the server
# cannot sustain is its expected result, not a failure), 1 when the storm or
# renew scenario failed or a crash report appeared, 2 on setup errors.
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
MAX_DROP="${MAX_DROP:-1}"
STORM_CLIENTS="${STORM_CLIENTS:-2000}"
STORM_SECONDS="${STORM_SECONDS:-120}"
RENEW_RATE="${RENEW_RATE:-100}"
RENEW_PERCENT="${RENEW_PERCENT:-80}"
POOL_SIZE="${POOL_SIZE:-65000}"
LEASE_SECONDS="${LEASE_SECONDS:-3600}"
MEM="${MEM:-3g}"
LOG_LEVEL="${LOG_LEVEL:-warning}"
OUT="${OUT:-$E2E/load-results/$(date +%Y%m%d-%H%M%S)}"
SCENARIOS="${*:-ramp storm renew}"

fail=0
mkdir -p "$OUT"

cleanup() {
  if [ "${KEEP:-0}" = 1 ]; then echo "KEEP=1: last server left running as $SERVER on $NET"; return; fi
  $D rm -f "$SERVER" >/dev/null 2>&1
  $D network rm "$NET" >/dev/null 2>&1
}
trap cleanup EXIT

# ── Setup ────────────────────────────────────────────────────────────────────
if [ "$POOL_SIZE" -lt 1 ] || [ "$POOL_SIZE" -gt 65279 ]; then echo "POOL_SIZE must be 1..65279"; exit 2; fi

$D rm -f "$SERVER" >/dev/null 2>&1
$D network rm "$NET" >/dev/null 2>&1
$D image inspect "$ELIXIR" >/dev/null 2>&1 || $D pull -q "$ELIXIR" >/dev/null || { echo "cannot pull $ELIXIR"; exit 2; }
# perfdhcp from Debian's own kea-admin package rather than a third-party image.
if ! $D image inspect "$PERF_IMAGE" >/dev/null 2>&1; then
  echo "building $PERF_IMAGE (perfdhcp from Debian's kea-admin)"
  printf 'FROM %s\nRUN apt-get update && apt-get install -y --no-install-recommends kea-admin && rm -rf /var/lib/apt/lists/*\n' "$DEBIAN" \
    | $D build -q -t "$PERF_IMAGE" - >/dev/null || { echo "cannot build $PERF_IMAGE"; exit 2; }
fi
$D network create --subnet 10.79.0.0/16 --ip-range 10.79.0.0/24 --gateway 10.79.0.1 "$NET" >/dev/null || exit 2

# Pool on the relay's /16, after the container addresses in 10.79.0.0/24.
last=$((256 + POOL_SIZE - 1))
POOL=$(printf '{"range_start":"10.79.1.0","range_end":"10.79.%d.%d","subnet_mask":"255.255.0.0","gateway":"10.79.0.1","dns_servers":["1.1.1.1"],"lease_duration_seconds":%d,"local":false}' \
  $((last / 256)) $((last % 256)) "$LEASE_SECONDS")

# A fresh server (working tree copy, compiled deps cached in the e2e volumes)
# with an empty Mnesia and the load pool.
start_server() {
  $D rm -f "$SERVER" >/dev/null 2>&1
  $D run -d --name "$SERVER" --network "$NET" --ip "$SERVER_IP" --memory "$MEM" --memory-swap "$MEM" \
    -e LOG_LEVEL="$LOG_LEVEL" \
    -v "$REPO":/src:ro -v shatter-e2e-deps:/work/deps -v shatter-e2e-build:/work/_build "$ELIXIR" bash -c '
      set -e
      tar -C /src --exclude=./_build --exclude=./deps --exclude=./.claude --exclude=./e2e/load-results -cf - . | tar -C /work -xf -
      cp /work/e2e/server_config.exs /work/config/dev.exs
      cd /work
      mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null
      mix deps.get >/dev/null && mix compile >/dev/null 2>&1
      exec mix run --no-halt e2e/load_sampler.exs' >/dev/null || return 1
  for _ in $(seq 1 300); do
    $D exec "$SERVER" curl -sf -o /dev/null localhost:4000/status 2>/dev/null && break
    $D ps -q --filter "name=$SERVER" | grep -q . || break
    sleep 1
  done
  if ! $D exec "$SERVER" curl -sf -o /dev/null localhost:4000/status 2>/dev/null; then
    echo "server did not come up:"; $D logs "$SERVER" 2>&1 | tail -40; return 1
  fi
  code=$($D exec "$SERVER" curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -d "$POOL" localhost:4000/pools)
  [ "$code" = 201 ] || { echo "POST /pools returned $code"; return 1; }
}

server_state() {
  case "$($D inspect -f '{{.State.Status}} {{.State.OOMKilled}}' "$SERVER" 2>/dev/null)" in
    "running "*) echo running ;;
    *" true") echo oom ;;
    *) echo exited ;;
  esac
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
  start_server || exit 2
  perfdhcp "$@" >"$OUT/$name.perfdhcp.txt"
  sleep 2  # one more sample for packets still in flight
  local state; state=$(server_state)
  $D logs "$SERVER" >"$OUT/$name.server.log" 2>&1
  local report
  report=$(python3 -I "$E2E/load_report.py" "$label" "$OUT/$name.perfdhcp.txt" "$OUT/$name.server.log" "$state" "$MAX_DROP")
  echo "$report" | grep -v '^VERDICT'
  verdict=$(echo "$report" | sed -n 's/^VERDICT //p')
  if grep -qE "terminating|\*\* \(" "$OUT/$name.server.log"; then
    echo "   crash report(s) in the server log, see $OUT/$name.server.log"
    [ "$verdict" = ok ] && verdict=crashed
  fi
}

echo "pool: $POOL_SIZE addresses, ${LEASE_SECONDS}s leases; server memory capped at $MEM; results in $OUT"

for scenario in $SCENARIOS; do
  case "$scenario" in
  ramp)
    echo; echo "== ramp: new clients, ${STEP_SECONDS}s per rate, a rate holds with ≤ ${MAX_DROP}% drops"
    sustained=0 limit=""
    for rate in $RATES; do
      if [ $((rate * STEP_SECONDS)) -gt "$POOL_SIZE" ]; then
        echo "── $rate/s: skipped, $((rate * STEP_SECONDS)) clients would not fit in the pool (raise POOL_SIZE or lower STEP_SECONDS)"
        continue
      fi
      run_step "$rate new clients/s" "ramp-$rate" -r "$rate" -R 1000000 -p "$STEP_SECONDS" -t "$STEP_SECONDS" -W 2000000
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
  *) echo "unknown scenario: $scenario (ramp, storm, renew)"; exit 2 ;;
  esac
done

echo; echo "raw output: $OUT"
exit $fail
