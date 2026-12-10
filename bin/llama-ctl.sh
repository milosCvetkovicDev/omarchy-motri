#!/usr/bin/bash
# milos.llama helper: control one local llama-server.
#
# Usage: llama-ctl.sh start|stop|restart|logs <port> [<unit>]
#        llama-ctl.sh load|unload <port> <model>
#
# start|stop|restart|logs act on a systemd user unit:
# - with <unit> (from the widget's `units` setting, for a server that has a real unit file, e.g.
#   the router's llama.service): `systemctl --user start|stop|restart <unit>.service`, and logs
#   follow that unit;
# - without it: the transient unit milos-llama-server-<port>, which `start` creates with
#   systemd-run around the fixed SERVER script below, passing the port as LLAMA_ARG_PORT
#   (llama-server's own environment variable for --port). systemd owns the process tree: no PID
#   files, stop reaches every child, the log is in the user journal. Type=exec makes a missing
#   server fail the start; without --collect a server that exits with an error stays "failed"
#   until the next start resets it.
# load|unload ask a llama-server in router mode on http://127.0.0.1:<port> to load or unload one
# model (POST /models/load or /models/unload, JSON body built by jq). They never start a process.
#
# Every argument is validated before anything runs: the port is an integer 1-65535, a unit name
# matches ^llama[A-Za-z0-9_-]{0,59}$ (it must start with "llama": no other user service can be
# named; no dots, no @, no path), a model id matches the same identifier rule as llama-info.sh,
# and extra arguments are refused (exit 2). The transient name milos-llama-server-<port> is built
# here from the validated port.
# stop and start read the unit's ActiveState first; a state that cannot be read (no output, a
# timeout, the user manager unreachable) is a failure, never a no-op success. Only "inactive"
# (and "failed", which is reset) makes stop a successful no-op.
# Exit status: 0 done, 1 failed (with a desktop notification), 2 bad arguments.
# Messages shown to the user are fixed strings plus validated values (notification bodies are
# markup-capable); each is also printed to stderr as "llama-ctl: <message>". LLAMA_CTL_QUIET=1
# skips the notification (the test suite sets it).
set -uo pipefail
export LC_ALL=C
export PATH=/usr/bin

readonly SERVER="$HOME/.local/bin/qwen4-server"
readonly HERE=${BASH_SOURCE[0]%/*}
readonly UNIT_RE='^llama[A-Za-z0-9_-]{0,59}$'
readonly IDENT_RE='^[A-Za-z0-9][A-Za-z0-9._:/+-]{0,127}$'

usage() {
  echo "usage: llama-ctl.sh start|stop|restart|logs <port> [<unit>] | load|unload <port> <model>" >&2
  exit 2
}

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
    if [ "$#" -eq 3 ]; then
      [[ $arg =~ $UNIT_RE ]] || usage
      UNIT="$arg.service"
      TRANSIENT=0
    else
      UNIT="milos-llama-server-$port.service"
      TRANSIENT=1
    fi
    ;;
  load | unload)
    [ "$#" -eq 3 ] || usage
    [[ $arg =~ $IDENT_RE ]] || usage
    ;;
  *) usage ;;
esac

notify() {
  printf 'llama-ctl: %s\n' "$1" >&2
  [ "${LLAMA_CTL_QUIET:-}" = 1 ] && return 0
  /usr/bin/notify-send -a "llama.cpp" "llama.cpp" "$1"
}

# read_state: STATE = the unit's ActiveState; status 1 (after telling the user) when it cannot be
# read: systemctl failed or timed out, or printed nothing or something outside systemd's set
read_state() {
  STATE=$(/usr/bin/timeout -k 1 3 /usr/bin/systemctl --user show --property=ActiveState --value -- "$UNIT" 2>/dev/null |
    /usr/bin/head -c 64)
  local rc=$?
  case $STATE in
    active | reloading | inactive | failed | activating | deactivating | maintenance | refreshing)
      [ "$rc" -eq 0 ] && return 0 ;;
  esac
  notify "Could not read the state of $UNIT."
  return 1
}

start() {
  if [ "$TRANSIENT" = 0 ]; then
    read_state || return 1
    case $STATE in
      active | activating | reloading | refreshing) return 0 ;;
      deactivating | maintenance)
        notify "$UNIT is still $STATE; try again in a moment."
        return 1
        ;;
    esac
    if ! /usr/bin/timeout -k 2 30 /usr/bin/systemctl --user start -- "$UNIT"; then
      notify "Could not start $UNIT. Log: journalctl --user -u $UNIT"
      return 1
    fi
    return 0
  fi
  if [ ! -x "$SERVER" ]; then
    notify "Server script not found: ~/.local/bin/qwen4-server"
    return 1
  fi
  read_state || return 1
  case $STATE in
    active | activating | reloading | refreshing) return 0 ;;
    deactivating | maintenance)
      notify "$UNIT is still $STATE; try again in a moment."
      return 1
      ;;
  esac
  # inactive or failed. A failed earlier run keeps the unit name loaded; clear it before reuse
  /usr/bin/timeout -k 1 3 /usr/bin/systemctl --user reset-failed -- "$UNIT" 2>/dev/null
  if ! /usr/bin/timeout -k 2 10 /usr/bin/systemd-run --user --quiet \
    --unit="$UNIT" --description="llama-server on port $port (milos.llama widget)" \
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
      [ "$TRANSIENT" = 1 ] && /usr/bin/timeout -k 1 3 /usr/bin/systemctl --user reset-failed -- "$UNIT" 2>/dev/null
      return 0
      ;;
  esac
  if ! /usr/bin/timeout -k 2 30 /usr/bin/systemctl --user stop -- "$UNIT"; then
    notify "Could not stop $UNIT. Try: systemctl --user stop $UNIT"
    return 1
  fi
  # A stop the user asked for is never a failure, whatever exit code the server returns on SIGTERM
  [ "$TRANSIENT" = 1 ] && /usr/bin/timeout -k 1 3 /usr/bin/systemctl --user reset-failed -- "$UNIT" 2>/dev/null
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

case $action in
  start) start ;;
  stop) stop ;;
  restart) stop && start ;;
  load) model load ;;
  unload) model unload ;;
  logs)
    exec /usr/bin/bash "$HERE/llama-term.sh" \
      /usr/bin/journalctl --user -u "$UNIT" -f -n 200 -o cat
    ;;
esac
