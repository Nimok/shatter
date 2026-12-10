# Run slots for the Docker e2e scripts, so several runs can share a machine.
# Sourced (bash 3.2 compatible) by e2e/run.sh and e2e/cluster.sh, which each
# claim a slot, and by e2e/load.sh, which takes the one load lock instead.
#
# A slot is a number 0..E2E_SLOTS-1. Each run derives its container, network
# and volume names and its subnets from it (see the scripts), so runs in
# different slots never touch each other. Slot 0 uses the names and subnets the
# scripts had before slots existed.
#
# Locks are directories, created with mkdir (atomic), under E2E_LOCK_DIR:
# slot-<n> for a run, load for e2e/load.sh. Each holds a file `owner` with the
# PID and start time of the script holding it; a lock whose owner is gone (a
# killed run) is stale and is reclaimed by the next claim. The default
# location is fixed rather than under $TMPDIR, which differs between shells,
# sandboxes and sessions of one user: every checkout and worktree must see the
# same locks, because Docker names and subnets are global to the machine. It is
# per user so that one user's stale locks never block another.
#
# Env: E2E_SLOT forces a slot (it waits while that slot is busy),
# E2E_LOCK_DIR overrides the lock directory.

E2E_SLOTS=8 # the subnet plans of run.sh and cluster.sh have room for 8
E2E_LOCK_DIR="${E2E_LOCK_DIR:-/tmp/shatter-e2e-slots-$(id -u)}"
E2E_LABEL=shatter-e2e-slot # every container and network of slot n has the label shatter-e2e-slot=n
E2E_HELD=    # the lock this script holds: slot-<n>, load or empty
E2E_KEPT=0   # 1 once KEEP=1 has handed the slot over to the kept containers
E2E_SEEDING= # a volume being seeded; removed if the run dies half-way
SLOT=

_e2e_docker() { ${D:-docker} "$@"; }

_e2e_start_time() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' '; }

# True if the lock directory $1 is held: its owner still runs, or it was
# created a moment ago and its owner has not written itself in yet, or (KEEP=1)
# its containers still exist.
_e2e_held() {
  local owner pid
  [ -d "$1" ] || return 1
  if ! owner=$(cat "$1/owner" 2>/dev/null); then
    [ -z "$(find "$1" -maxdepth 0 -mmin +1 2>/dev/null)" ]
    return
  fi
  case $owner in
    kept) [ -n "$(_e2e_docker ps -aq --filter "label=$E2E_LABEL=${1##*slot-}" 2>/dev/null)" ]; return ;;
  esac
  pid=${owner%% *}
  kill -0 "$pid" 2>/dev/null && [ "$(_e2e_start_time "$pid")" = "${owner#* }" ]
}

# Claims the lock $1 (slot-<n> or load) without waiting; reclaims it if stale.
_e2e_claim() {
  local dir="$E2E_LOCK_DIR/$1" ok=1
  if ! mkdir "$dir" 2>/dev/null; then
    _e2e_held "$dir" && return 1
    # Stale. Only the holder of $dir.reclaim may remove it, so two runs that
    # both find it stale cannot remove each other's fresh claim. A reclaim lock
    # left by a run killed in these few lines is itself stale after a minute.
    [ -n "$(find "$dir.reclaim" -maxdepth 0 -mmin +1 2>/dev/null)" ] && rmdir "$dir.reclaim" 2>/dev/null
    mkdir "$dir.reclaim" 2>/dev/null || return 1
    if ! _e2e_held "$dir"; then rm -rf "$dir" && mkdir "$dir" 2>/dev/null && ok=0; fi
    rmdir "$dir.reclaim"
    [ $ok = 0 ] || return 1
  fi
  echo "$$ $(_e2e_start_time $$)" >"$dir/owner"
  E2E_HELD=$1
}

_e2e_traps() {
  trap e2e_release EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# On macOS, keeps the machine from idle-sleeping while this script runs. A
# sleep freezes the Docker VM, and when the machine wakes the VM's clock jumps
# ahead by the time slept: every lease of the run expires at once, and checks
# that time leases fail although the server did nothing wrong. Lid-close sleep
# is not prevented.
e2e_stay_awake() {
  command -v caffeinate >/dev/null 2>&1 || return 0
  caffeinate -i -w $$ >/dev/null 2>&1 &
}

# Releases the lock this script holds (EXIT trap; the scripts call it after
# their own cleanup).
e2e_release() {
  if [ -n "$E2E_SEEDING" ]; then _e2e_docker volume rm -f "$E2E_SEEDING" >/dev/null 2>&1; E2E_SEEDING=; fi
  [ -n "$E2E_HELD" ] || return 0
  [ "$E2E_KEPT" = 1 ] || rm -rf "${E2E_LOCK_DIR:?}/$E2E_HELD"
  E2E_HELD=
}

# KEEP=1: the slot stays taken while containers labelled with it exist.
e2e_keep() { echo kept >"$E2E_LOCK_DIR/$E2E_HELD/owner" && E2E_KEPT=1; }

_e2e_load_running() { _e2e_held "$E2E_LOCK_DIR/load"; }

# Claims a slot and sets SLOT: E2E_SLOT if set, else the first free one. Waits
# while every slot (or the forced one) is busy, and while e2e/load.sh runs, so
# that its measurement is not skewed by other runs.
e2e_claim_slot() {
  local s said=
  mkdir -p "$E2E_LOCK_DIR" || { echo "cannot create $E2E_LOCK_DIR"; exit 2; }
  if [ -n "${E2E_SLOT:-}" ]; then
    case $E2E_SLOT in [0-9]) ;; *) E2E_SLOT=$E2E_SLOTS ;; esac
    [ "$E2E_SLOT" -lt $E2E_SLOTS ] || { echo "E2E_SLOT must be 0..$((E2E_SLOTS - 1))"; exit 2; }
  fi
  _e2e_traps
  while :; do
    if _e2e_load_running; then
      [ "$said" = load ] || echo "waiting for e2e/load.sh to finish ($E2E_LOCK_DIR/load)"
      said=load
    else
      for s in ${E2E_SLOT:-$(seq 0 $((E2E_SLOTS - 1)))}; do
        _e2e_claim "slot-$s" || continue
        # load.sh may have started between the check above and this claim; it
        # waits for slots, so back off and let it go first.
        if _e2e_load_running; then e2e_release; break; fi
        SLOT=$s
        echo "e2e slot $SLOT ($E2E_LOCK_DIR/slot-$SLOT)"
        return 0
      done
      if [ "$said" != slot ] && ! _e2e_load_running; then
        if [ -n "${E2E_SLOT:-}" ]; then echo "waiting for e2e slot $E2E_SLOT ($E2E_LOCK_DIR/slot-$E2E_SLOT)"
        else echo "waiting for a free e2e slot (all $E2E_SLOTS busy, see $E2E_LOCK_DIR)"; fi
        said=slot
      fi
    fi
    sleep 5
  done
}

# Takes the load lock, refusing if another load test runs, then waits for the
# slot runs in progress to finish (kept containers do not count: they idle).
e2e_load_lock() {
  local busy said=0 d owner
  mkdir -p "$E2E_LOCK_DIR" || { echo "cannot create $E2E_LOCK_DIR"; exit 2; }
  _e2e_traps
  if ! _e2e_claim load; then
    owner=$(cat "$E2E_LOCK_DIR/load/owner" 2>/dev/null)
    echo "e2e/load.sh is already running (pid ${owner%% *}, lock $E2E_LOCK_DIR/load): one load test at a time"
    return 1
  fi
  while :; do
    busy=
    for d in "$E2E_LOCK_DIR"/slot-[0-9]; do
      [ "$(cat "$d/owner" 2>/dev/null)" = kept ] && continue
      _e2e_held "$d" && busy="$busy ${d##*/}"
    done
    [ -z "$busy" ] && return 0
    [ $said = 1 ] || echo "waiting for e2e runs to finish:$busy"
    said=1
    sleep 5
  done
}

# Removes every container and network labelled with this slot: what an earlier
# run in it left behind (killed, or KEEP=1), or this run's own at the end.
e2e_remove_slot() {
  local ids
  ids=$(_e2e_docker ps -aq --filter "label=$E2E_LABEL=$SLOT" 2>/dev/null)
  # shellcheck disable=SC2086 # one ID per word
  [ -n "$ids" ] && _e2e_docker rm -f $ids >/dev/null 2>&1
  ids=$(_e2e_docker network ls -q --filter "label=$E2E_LABEL=$SLOT" 2>/dev/null)
  # shellcheck disable=SC2086
  [ -n "$ids" ] && _e2e_docker network rm $ids >/dev/null 2>&1
  return 0
}

# A new volume $2 starts as a copy of $1 (slot 0's), so a run in a fresh slot
# does not compile every dependency from scratch. Shatter's own build output
# (lib/shatter) is left out: it is the only part a run in slot 0 rewrites, and
# every run recompiles it from its own tree anyway.
e2e_seed_volume() {
  [ "$1" = "$2" ] && return 0
  _e2e_docker volume inspect "$2" >/dev/null 2>&1 && return 0
  _e2e_docker volume inspect "$1" >/dev/null 2>&1 || return 0
  echo "seeding volume $2 from $1"
  E2E_SEEDING=$2
  _e2e_docker run --rm --init --label "$E2E_LABEL=$SLOT" -v "$1":/from:ro -v "$2":/to "$3" \
    sh -c 'tar -C /from --exclude=lib/shatter -cf - . | tar -C /to -xf -' \
    || _e2e_docker volume rm -f "$2" >/dev/null 2>&1
  E2E_SEEDING=
}
