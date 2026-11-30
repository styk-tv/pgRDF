#!/usr/bin/env bash
# Run `cargo pgrx test` so that a stuck test fails within minutes and says
# what it was waiting for, instead of holding the job until its time limit.
#
#   scripts/pgrx-test-watchdog.sh <pg-major> <cargo pgrx test arguments...>
#
# Once the tests start, a run in which no test finishes for
# PGRX_WATCHDOG_STALL seconds (default 300; the whole suite takes three to
# four minutes on CI and its slowest test under 80 seconds) is treated as
# stuck:
#
#   1. every backend of the test instance is printed with its wait event,
#      the backends blocking it, and its transaction's age, followed by
#      the locks that are waited for; on Linux also each busy backend's
#      kernel state, and for one that is running, three stack samples;
#   2. the client backends are terminated, so that cargo finishes and
#      prints its own report, which carries each failed test's error;
#   3. if cargo is still running two minutes later it is stopped.
#
# The script exits non-zero whenever it intervened.
set -uo pipefail

pg="$1"
shift
stall="${PGRX_WATCHDOG_STALL:-300}"
psql="${PSQL:-/usr/lib/postgresql/$pg/bin/psql}"
log="$(mktemp)"

cargo pgrx test "$@" > >(tee "$log") 2>&1 &
cargo_pid=$!

finished() { grep -cE '^test .* \.\.\. (ok|FAILED|ignored)$' "$log"; }

# pgrx 0.20 picks a free port for each run; the instance's postmaster.pid
# (line 4) says which.
port() {
  local pidfile
  pidfile="$(ls -t "${CARGO_TARGET_DIR:-target}/test-pgdata/$pg"-*/postmaster.pid 2>/dev/null | head -1)"
  [ -n "$pidfile" ] && sed -n 4p "$pidfile"
}

sql() {
  local p
  p="$(port)"
  if [ -z "$p" ]; then
    echo "pgrx watchdog: no running test instance under ${CARGO_TARGET_DIR:-target}/test-pgdata"
    return
  fi
  timeout 30 "$psql" -X -h localhost -p "$p" -d pgrx_tests -P pager=off "${@:2}" -c "$1" 2>&1
}

# One line per process or thread: kernel state (R runs, S and D sleep) and
# the kernel function it sleeps in (pipe_write is a blocked write).
proc_line() {
  echo "$1 $(cat "$2/comm" 2>/dev/null) state=$(awk '{print $3}' "$2/stat" 2>/dev/null)" \
       "wchan=$(cat "$2/wchan" 2>/dev/null)"
}

# Linux only: what the backends that wait on nothing PostgreSQL can name
# are doing, who holds their log pipe open, and what the test process's
# threads (its log reader among them) are doing.
kernel_report() {
  [ -d /proc/self ] || return
  local pids fifo pid fd t
  pids="$(sql "SELECT pid FROM pg_stat_activity
                WHERE state = 'active' AND wait_event IS NULL
                  AND pid <> pg_backend_pid()" -qAt)"
  case "$pids" in *[!0-9[:space:]]*) echo "$pids"; return ;; esac
  echo "-- active backends with no wait event: pid comm state wchan"
  for pid in $pids; do
    proc_line "$pid" "/proc/$pid"
  done
  pid="$(echo "$pids" | head -1)"
  fifo="$(readlink "/proc/$pid/fd/2" 2>/dev/null)"
  if [ -n "$fifo" ]; then
    echo "-- processes holding $fifo open (the server log): pid comm fd flags"
    for fd in /proc/[0-9]*/fd/*; do
      [ "$(readlink "$fd" 2>/dev/null)" = "$fifo" ] || continue
      t="${fd%/fd/*}"
      echo "${t#/proc/} $(cat "$t/comm" 2>/dev/null) fd=${fd##*/}" \
           "$(grep -m1 '^flags' "$t/fdinfo/${fd##*/}" 2>/dev/null)"
    done
  fi
  for pid in $(pgrep -f '/pgrdf-[0-9a-f]{16}( |$)'); do
    echo "-- threads of test process $pid: tid comm state wchan"
    for t in /proc/"$pid"/task/*; do
      proc_line "${t##*/}" "$t"
    done
  done
  # A backend that is running (state R) waits on nothing: what it computes
  # is in its stack. Three samples, two seconds apart. The backends are not
  # children of this script, so gdb attaches through sudo; CI runners have
  # it without a password.
  for pid in $pids; do
    [ "$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)" = R ] || continue
    command -v gdb >/dev/null || sudo -n apt-get install -y -qq gdb >/dev/null 2>&1
    if ! command -v gdb >/dev/null || ! sudo -n true 2>/dev/null; then
      echo "-- no stack for $pid: gdb or sudo is not available"
      continue
    fi
    for k in 1 2 3; do
      echo "-- stack of backend $pid, sample $k"
      sudo -n gdb -p "$pid" -batch -nx -ex 'set pagination off' -ex 'bt 50' 2>/dev/null \
        | grep -E '^#' | cut -c1-220
      sleep 2
    done
  done
}

report() {
  echo "::group::pgrx watchdog: wait state of the test instance"
  sql "SELECT pid, backend_type, state, wait_event_type, wait_event,
              pg_blocking_pids(pid) AS blocked_by,
              date_trunc('second', now() - xact_start) AS xact_age,
              left(regexp_replace(query, '\s+', ' ', 'g'), 160) AS query
         FROM pg_stat_activity
        WHERE pid <> pg_backend_pid()
        ORDER BY xact_start NULLS LAST, pid"
  sql "SELECT l.pid, l.locktype, l.mode, l.relation::regclass AS relation,
              l.transactionid, l.classid, l.objid, l.objsubid
         FROM pg_locks l
        WHERE NOT l.granted"
  kernel_report
  echo "::endgroup::"
}

intervened=0
started=0
last=0
since=$SECONDS
while kill -0 "$cargo_pid" 2>/dev/null; do
  sleep 5
  if [ "$started" = 0 ]; then
    # cargo colours "Running", so match the words after it.
    grep -q 'unittests src/lib.rs' "$log" && { started=1; since=$SECONDS; }
    continue
  fi
  now="$(finished)"
  if [ "$now" != "$last" ]; then
    last="$now"
    since=$SECONDS
  elif [ $((SECONDS - since)) -ge "$stall" ]; then
    intervened=1
    echo "::error::pgrx watchdog: no test finished in ${stall}s ($now finished); the run is stuck"
    report
    echo "pgrx watchdog: terminating the client backends of the test instance"
    sql "SELECT pid, pg_terminate_backend(pid)
           FROM pg_stat_activity
          WHERE datname = 'pgrx_tests' AND backend_type = 'client backend'
            AND pid <> pg_backend_pid()"
    for _ in $(seq 1 24); do
      kill -0 "$cargo_pid" 2>/dev/null || break
      sleep 5
    done
    if kill -0 "$cargo_pid" 2>/dev/null; then
      echo "::error::pgrx watchdog: cargo did not finish after the backends ended; stopping it"
      report
      kill "$cargo_pid" 2>/dev/null
    fi
    break
  fi
done

wait "$cargo_pid"
status=$?
rm -f "$log"
if [ "$intervened" = 1 ]; then
  exit 1
fi
exit "$status"
