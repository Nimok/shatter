# shellcheck shell=bash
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
# killed run) is stale and is reclaimed by the next claim. The start time is
# read in the C locale and UTC, so that runs from shells with a different
# TZ or LANG agree on it. The default
# location is fixed rather than under $TMPDIR, which differs between shells,
# sandboxes and sessions of one user: every checkout and worktree must see the
# same locks, because Docker names and subnets are global to the machine. It is
# per user so that one user's stale locks never block another, and a run
# refuses a lock directory that is not its user's own (or is a symlink).
#
# Env: E2E_SLOT forces a slot (it waits while that slot is busy),
# E2E_LOCK_DIR overrides the lock directory.

E2E_SLOTS=8 # the subnet plans of run.sh and cluster.sh have room for 8
E2E_LOCK_DIR="${E2E_LOCK_DIR:-/tmp/shatter-e2e-slots-$(id -u)}"
E2E_LABEL=shatter-e2e-slot # every container and network of slot n has the label shatter-e2e-slot=n
E2E_HELD=    # the lock this script holds: slot-<n>, load or empty
E2E_KEPT=0   # 1 once KEEP=1 has handed the slot over to the kept containers
E2E_SEEDING= # a volume being seeded; removed if the run dies half-way
E2E_SEED_HELD= # slot-0 while this run copies slot 0's volumes, else empty
SLOT=

_e2e_docker() { ${D:-docker} "$@"; }

_e2e_start_time() { LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | tr -s ' '; }

# Creates E2E_LOCK_DIR if needed and checks that it is ours: a directory
# another user created first could be unwritable (every run would wait
# forever) or let them swap our lock files.
_e2e_lock_dir() {
  local d=$E2E_LOCK_DIR
  mkdir -p "$d" 2>/dev/null
  if [ -L "$d" ] || [ ! -d "$d" ] || [ ! -O "$d" ] || ! chmod 700 "$d" 2>/dev/null; then
    echo "e2e lock directory $d must be a directory owned by you and not a symlink; remove it or set E2E_LOCK_DIR"
    exit 2
  fi
}

# True if the lock directory $1 is held: its owner still runs, or it was
# created a moment ago and its owner has not written itself in yet, or (KEEP=1)
# its containers still run. Kept containers that have stopped (crashed, or a
# Docker restart) free the slot; the next run in it removes them.
_e2e_held() {
  local owner pid
  [ -d "$1" ] || return 1
  if ! owner=$(cat "$1/owner" 2>/dev/null); then
    [ -z "$(find "$1" -maxdepth 0 -mmin +1 2>/dev/null)" ]
    return
  fi
  case $owner in
    kept) [ -n "$(_e2e_docker ps -q --filter "label=$E2E_LABEL=${1##*slot-}" 2>/dev/null)" ]; return ;;
  esac
  pid=${owner%% *}
  kill -0 "$pid" 2>/dev/null && [ "$(_e2e_start_time "$pid")" = "${owner#* }" ]
}

# Claims the lock $1 (slot-<n> or load) without waiting; reclaims it if stale.
# Sets the variable $2 (default E2E_HELD) to $1 as soon as the lock directory
# is ours. INT and TERM are held back until the end, so that a signal arriving
# while mkdir runs cannot exit before the lock is recorded (and so released)
# or leave $1.reclaim behind.
_e2e_claim() {
  local dir="$E2E_LOCK_DIR/$1" var=${2:-E2E_HELD} got=1 sig=
  trap 'sig=130' INT
  trap 'sig=143' TERM
  _e2e_claim_now "$1"; got=$?
  _e2e_signal_traps
  [ -z "$sig" ] || exit "$sig"
  return $got
}

# The body of _e2e_claim; uses its locals dir, var and got.
_e2e_claim_now() {
  if mkdir "$dir" 2>/dev/null; then
    got=0; printf -v "$var" %s "$1"
  else
    _e2e_held "$dir" && return 1
    # Stale. Only the holder of $dir.reclaim may remove it, so two runs that
    # both find it stale cannot remove each other's fresh claim.
    if [ -n "$(find "$dir.reclaim" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      # A reclaim lock left by a run killed in these few lines. Remove it but
      # do not go on: another run may have found it stale too, removed it and
      # taken a fresh one that our rmdir just removed. The next poll competes
      # through a plain mkdir again.
      rmdir "$dir.reclaim" 2>/dev/null
      return 1
    fi
    mkdir "$dir.reclaim" 2>/dev/null || return 1
    if ! _e2e_held "$dir" && rm -rf "$dir" && mkdir "$dir" 2>/dev/null; then
      got=0; printf -v "$var" %s "$1"
    fi
    rmdir "$dir.reclaim" 2>/dev/null
    [ $got = 0 ] || return 1
  fi
  # Written aside and renamed into place, so a reader never sees it half-written.
  echo "$$ $(_e2e_start_time $$)" >"$dir/owner.$$" && mv -f "$dir/owner.$$" "$dir/owner"
}

_e2e_signal_traps() {
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

_e2e_traps() {
  trap e2e_release EXIT
  _e2e_signal_traps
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
  if [ -n "$E2E_SEED_HELD" ]; then rm -rf "${E2E_LOCK_DIR:?}/$E2E_SEED_HELD"; E2E_SEED_HELD=; fi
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
  _e2e_lock_dir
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
  _e2e_lock_dir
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
# (lib/shatter) is left out: every run recompiles it from its own tree anyway.
#
# The copy is made only while this run holds slot 0 for a moment, so that no
# run in slot 0 is writing $1 meanwhile (compiling changed deps, say); when
# slot 0 is busy, $2 starts empty and this run compiles everything. A marker
# file in $2 lives until the copy is complete, so a copy cut short by kill -9
# is found and redone by the next run in this slot.
e2e_seed_volume() {
  [ "$1" = "$2" ] && return 0
  if _e2e_docker volume inspect "$2" >/dev/null 2>&1; then
    _e2e_docker run --rm --label "$E2E_LABEL=$SLOT" -v "$2":/to:ro "$3" test -e /to/.e2e-seeding || return 0
    echo "volume $2 was seeded only in part; seeding it again"
    _e2e_docker volume rm -f "$2" >/dev/null 2>&1 || return 0
  fi
  _e2e_docker volume inspect "$1" >/dev/null 2>&1 || return 0
  if ! _e2e_claim slot-0 E2E_SEED_HELD; then
    echo "slot 0 is busy: $2 starts empty, so this run compiles all dependencies"
    return 0
  fi
  echo "seeding volume $2 from $1"
  E2E_SEEDING=$2
  _e2e_docker run --rm --init --label "$E2E_LABEL=$SLOT" -v "$1":/from:ro -v "$2":/to "$3" \
    sh -c 'touch /to/.e2e-seeding && tar -C /from --exclude=lib/shatter -cf - . | tar -C /to -xf - && rm /to/.e2e-seeding' \
    || _e2e_docker volume rm -f "$2" >/dev/null 2>&1
  E2E_SEEDING=
  rm -rf "${E2E_LOCK_DIR:?}/$E2E_SEED_HELD"
  E2E_SEED_HELD=
}
