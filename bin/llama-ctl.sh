#!/usr/bin/bash
# Motri helper: control one local llama-server.
#
# Usage: llama-ctl.sh start|restart <port> [<unit>|<program>]
#        llama-ctl.sh stop|logs <port> [<unit>]
#        llama-ctl.sh load|unload <port> <model>
#        llama-ctl.sh check <port> <program>
#
# check runs only the program checks of a start (check_program) and touches nothing else: the
# widget runs it before a switch releases another model, so a program that would fail the last
# step fails the switch before anything was stopped or unloaded.
#
# start|stop|restart|logs act on a systemd user unit:
# - with <unit> (from the widget's `units` setting, for a server that has a real unit file, e.g.
#   the router's llama.service): `systemctl --user start|stop|restart <unit>.service`, and logs
#   follow that unit;
# - without it: the transient unit motri-llama-server-<port>, which `start` creates with
#   systemd-run around <program> (the widget's `serverProgram` setting; without one, start and
#   restart fail), passing the port as LLAMA_ARG_PORT (llama-server's own environment variable
#   for --port). The program is checked before anything else runs (check_program) and systemd-run
#   gets its resolved path. systemd owns the process tree: no PID files, stop reaches every child,
#   the log is in the user journal. Type=exec makes a server that cannot be executed fail the
#   start; without --collect a server that exits with an error stays "failed" until the next
#   start resets it.
# load|unload ask a llama-server in router mode on http://127.0.0.1:<port> to load or unload one
# model (POST /models/load or /models/unload, JSON body built by jq). They never start a process.
#
# Every argument is validated before anything runs: the port is an integer 1-65535, a unit name
# matches ^llama[A-Za-z0-9_-]{0,59}$ (it must start with "llama": no other user service can be
# named; no dots, no @, no path), a program (start and restart only) is "/" or "~/" plus
# [A-Za-z0-9._/+-] with no empty, . or .. segment and at most 256 characters, a model id matches
# the same identifier rule as llama-info.sh, and extra arguments are refused (exit 2). The
# transient name motri-llama-server-<port> is built here from the validated port (2.x used
# milos-llama-server-<port>; a server still running under that name is stopped by hand, see README).
# stop and start read the unit's ActiveState (and SubState) first; a state that cannot be read (no
# output, a timeout, the user manager unreachable) is a failure, never a no-op success. Only
# "inactive" (and "failed", which is reset) makes stop a successful no-op. A start on a unit that is
# already starting is a success, but not on one in systemd's auto-restart (ActiveState activating,
# SubState auto-restart or auto-restart-queued): that unit failed and waits to run again.
# Exit status: 0 done, 1 failed (with a desktop notification), 2 bad arguments.
# Messages shown to the user are fixed strings plus validated values (notification bodies are
# markup-capable); each is also printed to stderr as "llama-ctl: <message>". LLAMA_CTL_QUIET=1
# skips the notification (the test suite sets it); notify-send gets 5 s.
#
# Run as a script, the tool paths are fixed. The tests source this file and replace SYSTEMCTL and
# SYSTEMD_RUN with stubs before they call main (the same seam as llama-term.sh).
set -uo pipefail
export LC_ALL=C
export PATH=/usr/bin

readonly HERE=${BASH_SOURCE[0]%/*}
SYSTEMCTL=/usr/bin/systemctl
SYSTEMD_RUN=/usr/bin/systemd-run
readonly UNIT_RE='^llama[A-Za-z0-9_-]{0,59}$'
readonly IDENT_RE='^[A-Za-z0-9][A-Za-z0-9._:/+-]{0,127}$'
readonly PROG_RE='^(~/|/)[A-Za-z0-9._/+-]+$'
readonly REAL_RE='^/[A-Za-z0-9._/+-]*$'
PROG=""      # the serverProgram argument as given (start and restart without a unit)
SERVER=""    # the checked, resolved program that systemd-run runs (check_program)

usage() {
  echo "usage: llama-ctl.sh start|restart <port> [<unit>|<program>] | stop|logs <port> [<unit>] |" \
    "load|unload <port> <model> | check <port> <program>" >&2
  exit 2
}

# prog_ok <arg>: the serverProgram rule of Model.parseProgram: "/" or "~/", allowlisted
# characters, no empty, . or .. segment, at most 256 characters
prog_ok() {
  local rest
  [ "${#1}" -le 256 ] && [[ $1 =~ $PROG_RE ]] || return 1
  case $1 in "~/"*) rest=${1#\~/} ;; *) rest=${1#/} ;; esac
  case /$rest/ in *//* | */./* | */../*) return 1 ;; esac
  return 0
}

notify() {
  printf 'llama-ctl: %s\n' "$1" >&2
  [ "${LLAMA_CTL_QUIET:-}" = 1 ] && return 0
  /usr/bin/timeout -k 1 5 /usr/bin/notify-send -a "llama.cpp" "llama.cpp" "$1"
}

# safe_owners <path>...: status 0 when every path is owned by this user or root and its mode lets
# neither group nor others write (a POSIX ACL that grants a write shows in the group bits as its
# mask, so it is refused too). Status 1: BAD = the first path that fails or cannot be read. Status
# 2: the time limit ran out. One stat reads them all, so the limit does not grow with the depth of
# the path (the widget's deadline counts on that, see ctlProc in BarWidget.qml).
safe_owners() {
  local out rc path i=0
  local lines=()
  BAD=$1
  out=$(/usr/bin/timeout -k 1 3 /usr/bin/stat -c '%u %a %n' -- "$@" 2>/dev/null)
  rc=$?
  case $rc in 124 | 137) return 2 ;; esac
  mapfile -t lines <<<"$out"
  for path in "$@"; do
    BAD=$path
    # a path stat could not read has no line, so the next line names another path.
    # %a drops leading zeros (0055 prints as 55)
    [[ ${lines[i]:-} =~ ^([0-9]+)\ ([0-7]{1,4})\ (/.*)$ ]] && [ "${BASH_REMATCH[3]}" = "$path" ] || return 1
    { [ "${BASH_REMATCH[1]}" = "$EUID" ] || [ "${BASH_REMATCH[1]}" = 0 ]; } || return 1
    [ $((8#${BASH_REMATCH[2]} & 8#022)) -eq 0 ] || return 1
    i=$((i + 1))
  done
  [ "$rc" -eq 0 ]
}

# check_program: SERVER = the resolved serverProgram, after the checks below; status 1 (after
# telling the user) when there is none or it fails one. Runs before the state read and before a
# restart's stop. Every symlink is resolved and the result is what systemd-run runs, so the file
# and every folder above it are the ones checked; as only this user or root can change them, the
# time between this check and the start gives no one else a way in.
check_program() {
  local p=$PROG real d
  local paths=()
  if [ -z "$p" ]; then
    notify "No server program is set for port $port (the serverProgram setting)."
    return 1
  fi
  if [ "${p:0:2}" = "~/" ]; then
    [[ ${HOME:-} =~ ^/ ]] || { notify "HOME is not an absolute path, so ~/ cannot be used."; return 1; }
    p=${HOME%/}/${p:2}
  fi
  # realpath and stat have a deadline (a stalled mount); every path a message prints is at most
  # 512 characters of the allowlist
  if ! real=$(/usr/bin/timeout -k 1 3 /usr/bin/realpath -e -- "$p" 2>/dev/null) || [ -z "$real" ]; then
    if [[ $p =~ $REAL_RE ]] && [ "${#p}" -le 512 ]; then
      notify "Server program not found, or a folder on its path cannot be read: $p"
    else
      notify "Server program not found, or a folder on its path cannot be read."
    fi
    return 1
  fi
  if ! [[ $real =~ $REAL_RE ]]; then
    notify "Server program path has characters outside [A-Za-z0-9._/+-]."
    return 1
  fi
  if [ "${#real}" -gt 512 ]; then
    notify "Server program path is longer than 512 characters."
    return 1
  fi
  if [ ! -f "$real" ] || [ ! -x "$real" ]; then
    notify "Server program is not an executable file: $real"
    return 1
  fi
  # the program first, then the folders above it up to /
  paths=("$real")
  d=$real
  while [ "$d" != / ]; do
    d=${d%/*}
    [ -z "$d" ] && d=/
    paths+=("$d")
  done
  safe_owners "${paths[@]}"
  case $? in
    0) ;;
    2)
      notify "The owner and permissions of the server program's path could not be read in time: $real"
      return 1
      ;;
    *)
      if [ "$BAD" = "$real" ]; then
        notify "Server program must be owned by you or root and not writable by group or others: $real"
      else
        notify "A folder above the server program must be owned by you or root and not writable by group or others: $BAD"
      fi
      return 1
      ;;
  esac
  SERVER=$real
  return 0
}

# read_state: STATE = the unit's ActiveState, SUB = its SubState; status 1 (after telling the
# user) when they cannot be read: systemctl failed or timed out, or printed no ActiveState from
# systemd's set or no SubState of the allowed form. systemctl prints the properties in its own
# order, so each line is read by its key.
read_state() {
  local out rc line
  out=$(/usr/bin/timeout -k 1 3 "$SYSTEMCTL" --user show --property=ActiveState,SubState -- "$UNIT" 2>/dev/null |
    /usr/bin/head -c 160)
  rc=$?
  STATE=""
  SUB=""
  while IFS= read -r line; do
    case $line in
      ActiveState=*) STATE=${line#ActiveState=} ;;
      SubState=*) SUB=${line#SubState=} ;;
    esac
  done <<<"$out"
  if [ "$rc" -eq 0 ] && [[ $SUB =~ ^[a-z-]{1,32}$ ]]; then
    case $STATE in
      active | reloading | inactive | failed | activating | deactivating | maintenance | refreshing) return 0 ;;
    esac
  fi
  notify "Could not read the state of $UNIT."
  return 1
}

# start_state: after read_state, for a start. Status 0 with GO=1: start the unit; status 0 with
# GO=0: it already runs or starts (nothing to do); status 1 (after telling the user): it cannot
# start now
start_state() {
  GO=0
  case $STATE in
    activating)
      case $SUB in
        auto-restart | auto-restart-queued)
          notify "$UNIT failed and is waiting to restart. Log: journalctl --user -u $UNIT"
          return 1
          ;;
      esac
      return 0
      ;;
    active | reloading | refreshing) return 0 ;;
    deactivating | maintenance)
      notify "$UNIT is still $STATE; try again in a moment."
      return 1
      ;;
  esac
  GO=1
  return 0
}

start() {
  if [ "$TRANSIENT" = 0 ]; then
    read_state || return 1
    start_state || return 1
    [ "$GO" = 1 ] || return 0
    if ! /usr/bin/timeout -k 2 30 "$SYSTEMCTL" --user start -- "$UNIT"; then
      notify "Could not start $UNIT. Log: journalctl --user -u $UNIT"
      return 1
    fi
    return 0
  fi
  [ -n "$SERVER" ] || check_program || return 1
  read_state || return 1
  start_state || return 1
  [ "$GO" = 1 ] || return 0
  # inactive or failed. A failed earlier run keeps the unit name loaded; clear it before reuse
  /usr/bin/timeout -k 1 3 "$SYSTEMCTL" --user reset-failed -- "$UNIT" 2>/dev/null
  if ! /usr/bin/timeout -k 2 10 "$SYSTEMD_RUN" --user --quiet \
    --unit="$UNIT" --description="llama-server on port $port (Motri widget)" \
    --setenv=LLAMA_ARG_PORT="$port" \
    --property=Type=exec --property=KillMode=control-group --property=TimeoutStopSec=20 \
    -- "$SERVER"; then
    notify "Could not start llama-server. Log: journalctl --user -u $UNIT"
    return 1
  fi
}

stop() {
  read_state || return 1
  case $STATE in
    inactive) return 0 ;;
    failed)
      [ "$TRANSIENT" = 1 ] && /usr/bin/timeout -k 1 3 "$SYSTEMCTL" --user reset-failed -- "$UNIT" 2>/dev/null
      return 0
      ;;
  esac
  if ! /usr/bin/timeout -k 2 30 "$SYSTEMCTL" --user stop -- "$UNIT"; then
    notify "Could not stop $UNIT. Try: systemctl --user stop $UNIT"
    return 1
  fi
  # A stop the user asked for is never a failure, whatever exit code the server returns on SIGTERM
  [ "$TRANSIENT" = 1 ] && /usr/bin/timeout -k 1 3 "$SYSTEMCTL" --user reset-failed -- "$UNIT" 2>/dev/null
  return 0
}

# model <load|unload>: POST the request to the router on loopback; a bounded answer is read and
# must be HTTP 200 with {"success": true}. A load that outlasts the deadline is not reported as a
# failure: the router keeps loading, and the widget's next poll shows the model's real status.
model() {
  local verb=$1 body out rc code
  body=$(/usr/bin/jq -n -c --arg m "$arg" '{model: $m}') || return 1
  out=$(printf '%s' "$body" | /usr/bin/curl -q -sS --max-time 15 --connect-timeout 1 --max-filesize 4096 \
    --noproxy '*' --proto '=http' -X POST -H 'Content-Type: application/json' --data-binary @- \
    -w '\n%{http_code}' -- "http://127.0.0.1:$port/models/$verb" 2>/dev/null | /usr/bin/head -c 4101)
  rc=$?
  [ "$rc" -eq 28 ] && [ "$verb" = load ] && return 0
  code=${out##*$'\n'}
  out=${out%$'\n'*}
  if [ "$rc" -eq 0 ] && [ "$code" = 200 ] &&
    printf '%s' "$out" | /usr/bin/jq -e 'type == "object" and .success == true' >/dev/null 2>&1; then
    return 0
  fi
  notify "Could not $verb the model on port $port. See the router's log."
  return 1
}

main() {
  [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
  action=$1
  port=$2
  arg=${3:-}
  case $port in '' | *[!0-9]*) usage ;; esac
  [ "${#port}" -le 5 ] || usage
  port=$((10#$port))
  { [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; } || usage

  case $action in
    start | stop | restart | logs)
      if [ "$#" -eq 3 ] && [[ $arg =~ $UNIT_RE ]]; then
        UNIT="$arg.service"
        TRANSIENT=0
      elif [ "$#" -eq 3 ]; then
        { [ "$action" = start ] || [ "$action" = restart ]; } && prog_ok "$arg" || usage
        PROG=$arg
        UNIT="motri-llama-server-$port.service"
        TRANSIENT=1
      else
        UNIT="motri-llama-server-$port.service"
        TRANSIENT=1
      fi
      ;;
    check)
      # a program only (a mapped unit has none to check)
      [ "$#" -eq 3 ] && ! [[ $arg =~ $UNIT_RE ]] && prog_ok "$arg" || usage
      PROG=$arg
      ;;
    load | unload)
      [ "$#" -eq 3 ] || usage
      [[ $arg =~ $IDENT_RE ]] || usage
      ;;
    *) usage ;;
  esac

  case $action in
    start) start ;;
    stop) stop ;;
    restart)
      # a restart that could not start again stops nothing
      if [ "$TRANSIENT" = 1 ]; then check_program || return 1; fi
      stop && start
      ;;
    check) check_program ;;
    load) model load ;;
    unload) model unload ;;
    logs)
      exec /usr/bin/bash "$HERE/llama-term.sh" \
        /usr/bin/journalctl --user -u "$UNIT" -f -n 200 -o cat
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
