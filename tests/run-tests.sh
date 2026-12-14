#!/usr/bin/bash
# Motri regression tests. Offline: bin/llama-info.sh runs against tests/fake-llama.py on free
# loopback ports (one or two at a time) with good, hostile, oversized, loading, foreign, auth,
# disabled, slow and router answers; the fake server records every request, so the suite asserts
# what the helper asked (autoload=false on every per-model GET, nothing for a model that is not
# loaded). llama-ctl.sh is checked for argument refusal, and load/unload run against the fake
# router only (start, stop and restart are never run here). Model.js runs under qmltestrunner; the
# QML audit is checked against generated fixtures and then the plugin.
#
# Not hermetic: full mode also asks the real nvidia-smi, every run asks the real systemd user
# manager for unit states and `ss` for listening sockets (all read-only).
#
# Usage: tests/run-tests.sh        exit status 0 = every check passed
set -uo pipefail
export LC_ALL=C
export PATH=/usr/bin

here=$(/usr/bin/realpath -- "${BASH_SOURCE[0]%/*}")
root=${here%/tests}
info=$root/bin/llama-info.sh
ctl=$root/bin/llama-ctl.sh
# Both temp dirs come from a fixed template and are checked against it before anything can delete
# inside them; a failed mktemp stops the suite before the cleanup trap exists.
tmp=$(/usr/bin/mktemp -d /tmp/llama-v2-tests.XXXXXX) || { echo "ABORTED: mktemp failed"; exit 3; }
sbhome=$(/usr/bin/mktemp -d /tmp/llama-v2-tests.XXXXXX) || { echo "ABORTED: mktemp failed"; exit 3; }
for d in "$tmp" "$sbhome"; do
  [[ $d =~ ^/tmp/llama-v2-tests\.[A-Za-z0-9]{6}$ ]] && [ -d "$d" ] || { echo "ABORTED: unexpected temp dir"; exit 3; }
done
readonly tmp sbhome   # sbhome is HOME inside the ctl sandbox
pid_a=""
pid_b=""
port=""
port_b=""
fails=0
checks=0

stop_fake() {
  local p
  case $1 in a) p=$pid_a; pid_a="" ;; b) p=$pid_b; pid_b="" ;; esac
  if [ -n "$p" ]; then
    kill "$p" 2>/dev/null
    wait "$p" 2>/dev/null
  fi
  /usr/bin/rm -f -- "$tmp/port_$1" "$tmp/port_$1.part" "$tmp/port_$1.log"
}

cleanup() {
  stop_fake a
  stop_fake b
  /usr/bin/rm -f -- "$tmp/pwned" "$tmp/audit/bad.qml" "$tmp/audit/good.qml" "$tmp/ctl.err"
  /usr/bin/rmdir -- "$tmp/audit" 2>/dev/null
  /usr/bin/rm -f -- "$tmp/term/launcher-none" "$tmp/term/launcher-ok" "$tmp/term/launcher-old" "$tmp/term/term" \
    "$tmp/term/notifier" "$tmp/term/notifier-slow" "$tmp/term/log" \
    "$tmp/term/wrapper-silent" "$tmp/term/wrapper-named"
  /usr/bin/rmdir -- "$tmp/term" 2>/dev/null
  /usr/bin/rm -f -- "$tmp/jr/nomatch" "$tmp/jr/fail" "$tmp/jr/other" "$tmp/jr/lines" "$tmp/jr/slow" \
    "$tmp/jr/fixture" "$tmp/jr/log" "$tmp/jr/partial" "$tmp/jr/slow2"
  /usr/bin/rmdir -- "$tmp/jr" 2>/dev/null
  /usr/bin/rm -f -- "$tmp/cs/systemctl" "$tmp/cs/systemd-run" "$tmp/cs/state" "$tmp/cs/log" \
    "$tmp/cs/stalled" "$tmp/cs/gap"
  /usr/bin/rmdir -- "$tmp/cs" 2>/dev/null
  /usr/bin/rm -f -- "$tmp/is/systemctl" "$tmp/is/out" "$tmp/is/rc" "$tmp/is/log"
  /usr/bin/rmdir -- "$tmp/is" 2>/dev/null
  /usr/bin/rmdir -- "$tmp"
  /usr/bin/rm -f -- "$sbhome/prog/ok" "$sbhome/prog/noexec" "$sbhome/prog/groupw" "$sbhome/prog/a b" \
    "$sbhome/prog/link" "$sbhome/prog/spaced"
  /usr/bin/rmdir -- "$sbhome/prog" 2>/dev/null
  /usr/bin/rmdir -- "$sbhome"
}
trap cleanup EXIT
trap 'echo "ABORTED: a test named a live port; nothing was sent to it"; exit 3' TERM

# --- live-port guard (2026-12-05, see the ctl section) ---
# Every port that listens when the suite starts, plus 8080 and 9931 (the real servers' ports even
# when they are down), is off limits: no test of llama-info.sh or llama-ctl.sh may name one. The
# fake servers bind fresh ports later, so they are never in this set.
declare -A LIVE=([8080]=1 [9931]=1)
while read -r _ _ _ la _; do
  lp=${la##*:}
  [[ $lp =~ ^[0-9]{1,5}$ ]] && LIVE[$((10#$lp))]=1
done < <(/usr/bin/ss -Hltn)

# live_port_in <args...>: status 0 when any integer in the arguments is an off-limits port
live_port_in() {
  local a n
  for a in "$@"; do
    while [[ $a =~ ([0-9]+)(.*) ]]; do
      n=${BASH_REMATCH[1]}
      a=${BASH_REMATCH[2]}
      [ "${#n}" -le 5 ] && [ -n "${LIVE[$((10#$n))]+x}" ] && return 0
    done
  done
  return 1
}

# guard <args...>: stop the whole suite (also from inside $(...)) before a live port is named
guard() {
  if live_port_in "$@"; then
    echo "guard: refused to run with arguments: $*" >&2
    kill -TERM $$
    exit 3
  fi
}

# Spare ports: not listening at the start, and refusing a connection now
spare=()
for c in $(seq 47011 47099); do
  [ -n "${LIVE[$c]+x}" ] && continue
  /usr/bin/curl -q -s --max-time 1 --connect-timeout 1 --noproxy '*' -o /dev/null -- "http://127.0.0.1:$c/"
  [ "$?" -eq 7 ] && spare+=("$c")
  [ "${#spare[@]}" -ge 2 ] && break
done
if [ "${#spare[@]}" -lt 2 ]; then
  echo "ABORTED: no two closed spare ports in 47011-47099"
  exit 3
fi
sp1=${spare[0]}
sp2=${spare[1]}

run_info() {
  guard "$@"
  /usr/bin/bash "$info" "$@"
}

# serve <scenario> [a|b]: start a fake server; its port lands in $port (a) or $port_b (b)
serve() {
  local slot=${2:-a} p
  stop_fake "$slot"
  /usr/bin/python3 -I "$here/fake-llama.py" "$1" "$tmp/port_$slot" &
  p=$!
  for _ in $(seq 1 50); do
    [ -s "$tmp/port_$slot" ] && break
    sleep 0.1
  done
  case $slot in
    a) pid_a=$p; port=$(cat -- "$tmp/port_a") ;;
    b) pid_b=$p; port_b=$(cat -- "$tmp/port_b") ;;
  esac
}

# requests <slot> <extended regexp>: how many recorded requests match. The fake creates its log
# (empty) before it reports its port, so a missing log prints "nolog", which fails every expect,
# an "expect 0" included: a check cannot pass because the fake never started.
requests() {
  local n
  [ -f "$tmp/port_$1.log" ] || { echo nolog; return; }
  n=$(grep -cE -- "$2" "$tmp/port_$1.log")
  echo "${n:-0}"
}

# unmarked <slot> <extended regexp> <extended regexp>: how many requests match the first regexp
# but not the second ("nolog" as above)
unmarked() {
  local n
  [ -f "$tmp/port_$1.log" ] || { echo nolog; return; }
  n=$(grep -E -- "$2" "$tmp/port_$1.log" | grep -vcE -- "$3")
  echo "${n:-0}"
}

# clear_log <slot>: empty the request log of a running fake (it stays present)
clear_log() {
  : >"$tmp/port_$1.log"
}

pass() {
  checks=$((checks + 1))
  echo "ok   $1"
}

fail() {
  checks=$((checks + 1))
  echo "FAIL $1"
  fails=$((fails + 1))
}

# check <name> <jq filter that must be true> <json>
check() {
  if printf '%s' "$3" | jq -e "$2" >/dev/null 2>&1; then
    pass "$1"
  else
    fail "$1"
    printf '     %s\n' "$(printf '%s' "$3" | head -c 600)"
  fi
}

# expect <name> <actual> <expected>
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

S='.servers[0]'

# --- well-formed single server: modes decide what is asked ---
serve good
out=$(run_info "$port" bar)
check "good/bar: schema v3, one server, ready single, slots and metrics typed" \
  ".v == 3 and .mode == \"bar\" and (.servers | length) == 1 and $S.port == $port
   and $S.server == \"ready\" and $S.role == \"single\" and $S.slotsState == \"ok\" and $S.metricsState == \"ok\"
   and $S.slots[0].processing == true and $S.slots[0].n_decoded == 136 and $S.slots[0].n_remain == 464
   and $S.metrics.predicted_tokens_seconds == 31.5" "$out"
check "good/bar: idle slot with only id and n_ctx (real b12977 shape)" \
  "$S.slots[1] == {\"id\": 1, \"task\": null, \"n_ctx\": 65536, \"processing\": false, \"n_decoded\": null, \"n_remain\": null}" "$out"
check "good/bar: /props read for the role and name, no GPU" \
  "$S.props.alias == \"qwen4\" and $S.propsState == \"ok\" and .gpu == null" "$out"
check "good/bar: transient unit, state from the allowlist" \
  "$S.unit == \"motri-llama-server-$port\" and $S.unitKind == \"transient\"
   and ($S.unitState | IN(\"active\", \"activating\", \"deactivating\", \"reloading\", \"failed\", \"inactive\", \"unknown\"))" "$out"
check "good/bar: listener seen; owner is null or a unit name" \
  "$S.ownerSeen == true and ($S.owner == null or ($S.owner | test(\"^[A-Za-z0-9][A-Za-z0-9_.@-]{0,63}\$\")))" "$out"
check "good/bar: single server has no model list" "$S.models == null" "$out"
out=$(run_info "$port" props)
check "good/props: props parsed" \
  "$S.props.alias == \"qwen4\" and $S.props.file == \"Qwen4-35B-A3B-Q4_K_M.gguf\" and $S.props.n_ctx == 65536
   and $S.props.build == \"b12977-abc1234\" and $S.props.vision == true and $S.props.reasoning == [\"low\", \"medium\", \"high\"]" "$out"
check "good/props: no GPU query" '.gpu == null' "$out"
out=$(run_info "$port" full)
check "good/full: props and a gpu field" "$S.props.alias == \"qwen4\" and has(\"gpu\")" "$out"
expect "good: no request carries a model parameter" "$(requests a 'model=')" 0

# --- hostile answers: markup, wrong types, out-of-range numbers, junk metric lines ---
serve hostile
out=$(run_info "$port" full)
check "hostile: server ready" "$S.server == \"ready\"" "$out"
check "hostile: markup alias rejected" "$S.props.alias == null" "$out"
check "hostile: markup file name rejected" "$S.props.file == null" "$out"
check "hostile: string n_ctx rejected" "$S.props.n_ctx == null" "$out"
check "hostile: negative total_slots rejected" "$S.props.total_slots == null" "$out"
check "hostile: markup build rejected" "$S.props.build == null" "$out"
check "hostile: non-boolean flags are false" "$S.props.sleeping == false and $S.props.vision == false" "$out"
check "hostile: reasoning levels filtered" "$S.props.reasoning == [\"low\", \"high\"]" "$out"
check "hostile: only allowlisted finite metrics" \
  "$S.metrics == {\"predicted_tokens_seconds\": 21.5, \"requests_processing\": 1} and $S.metricsState == \"ok\"" "$out"
check "hostile: slots capped at 16" "($S.slots | length) == 16" "$out"
check "hostile: slot values typed" \
  "$S.slots[0].processing == true and $S.slots[0].n_decoded == 42 and $S.slots[1].n_decoded == null" "$out"
check "hostile: no markup characters anywhere" 'tostring | test("[<>&]") | not' "$out"
if [ -e "$tmp/pwned" ]; then
  fail "hostile: canary metric line was executed"
else
  pass "hostile: canary metric line not executed"
fi

# --- oversized answers: each capped response is dropped, never truncated into shape ---
for scenario in huge nolen; do
  serve "$scenario"
  start=$(date +%s)
  out=$(run_info "$port" full)
  elapsed=$(($(date +%s) - start))
  check "$scenario: /props read, role single" "$S.role == \"single\" and $S.props.alias == \"qwen4\"" "$out"
  check "$scenario: metrics over 64 KiB dropped" "$S.metrics == null and $S.metricsState == \"unavailable\"" "$out"
  check "$scenario: slots over 1 MiB dropped" "$S.slots == null and $S.slotsState == \"unavailable\"" "$out"
  expect "$scenario: /metrics and /slots were asked" "$(requests a '^GET /(metrics|slots)$')" 2
  check "$scenario: finished within 15 s ($elapsed s)" "$elapsed < 15" '{}'
done

# --- /props fails on a ready port (over 2 MiB with and without Content-Length, 500, not JSON):
# the role is unknown (null), and nothing else is asked without a model ---
for scenario in huge-props nolen-props props-500 props-junk; do
  serve "$scenario"
  out=$(run_info "$port" full)
  check "$scenario: ready, role null, props dropped, endpoints unavailable" \
    "$S.server == \"ready\" and $S.role == null and $S.props == null and $S.propsState == \"unavailable\"
     and $S.metricsState == \"unavailable\" and $S.slotsState == \"unavailable\" and $S.metrics == null
     and $S.slots == null and $S.models == null and $S.modelsState == \"unavailable\"" "$out"
  expect "$scenario: /props asked once" "$(requests a '^GET /props$')" 1
  expect "$scenario: no /slots, /metrics or /models asked" "$(requests a '^GET /(slots|metrics|models)')" 0
done

# --- a sleeping single server: /slots would wake it (it is not exempt), so it is not asked ---
serve sleeping
out=$(run_info "$port" bar)
check "sleeping: role single, props say sleeping, metrics read, slots not asked" \
  "$S.role == \"single\" and $S.props.sleeping == true and $S.metricsState == \"ok\"
   and $S.slotsState == \"unavailable\" and $S.slots == null" "$out"
expect "sleeping: /metrics asked" "$(requests a '^GET /metrics$')" 1
expect "sleeping: /slots never asked" "$(requests a '^GET /slots')" 0

# --- a real timeout on /health stays "timeout" ---
serve slow-health
out=$(run_info "$port" bar)
check "slow-health: a /health timeout is reported as timeout, nothing else asked" \
  "$S.server == \"timeout\" and $S.role == null and $S.propsState == \"unavailable\"" "$out"
expect "slow-health: /health asked" "$(requests a '^GET /health$')" 1

# --- model still loading: /health answers 503 ---
serve loading
out=$(run_info "$port" bar)
check "loading: state" "$S.server == \"loading\" and $S.metrics == null and $S.slots == null and $S.role == null" "$out"

# --- another web app on the port ---
serve notllama
out=$(run_info "$port" full)
check "notllama: reported as foreign, nothing else asked" \
  "$S.server == \"foreign\" and $S.metrics == null and $S.slots == null and $S.props == null and $S.models == null" "$out"

# --- server with --api-key ---
# (until 2026-12-05 round 1 this pinned metricsState and slotsState "auth": /props answers 401 too,
# so the role is unknown and /metrics and /slots are no longer asked; propsState carries the 401)
serve auth
out=$(run_info "$port" props)
check "auth: ready, role unknown, /props 401 reported as propsState auth" \
  "$S.server == \"ready\" and $S.role == null and $S.propsState == \"auth\" and $S.metricsState == \"unavailable\"
   and $S.slotsState == \"unavailable\" and $S.slots == null and $S.props == null" "$out"
expect "auth: no /slots or /metrics asked" "$(requests a '^GET /(slots|metrics)')" 0

# --- server without --metrics and with --no-slots ---
serve disabled
out=$(run_info "$port" props)
check "disabled: 501 is reported as disabled" \
  "$S.metricsState == \"disabled\" and $S.slotsState == \"disabled\" and $S.props.alias == \"qwen4\"" "$out"

# --- router mode ---
serve router b
out=$(run_info "$port_b" full)
R='.servers[0]'
check "router: role, build, models listed" \
  "$R.server == \"ready\" and $R.role == \"router\" and $R.build == \"b12977-1579b0254\" and $R.modelsState == \"ok\"
   and $R.modelsTotal == 12 and $R.metrics == null and $R.slots == null" "$out"
check "router: hostile, oversized and non-string ids skipped; unknown status kept as unknown" \
  "[$R.models[].id] == [\"inkling-mini\", \"org/tiny-GGUF:Q4_K_M\", \"qwen-small\", \"broken\", \"sleepy\", \"warming\", \"fetching\", \"weird-status\"]
   and ($R.models[] | select(.id == \"weird-status\") | .status) == \"unknown\"" "$out"
check "router: statuses and failed load" \
  "[$R.models[] | .status] == [\"loaded\", \"loaded\", \"unloaded\", \"unloaded\", \"sleeping\", \"loading\", \"downloading\", \"unknown\"]
   and ($R.models[3] | .failed == true and .exitCode == 1) and ($R.models[2] | .failed == false and .exitCode == null)" "$out"
check "router: loaded model has slots, metrics and props" \
  "$R.models[0] | .slotsState == \"ok\" and .metricsState == \"ok\" and .slots[0].n_decoded == 136
   and .metrics.predicted_tokens_seconds == 31.5 and .props.alias == \"inkling-mini\" and .props.n_ctx == 65536" "$out"
check "router: per-model 501 and 401 reported, nothing parsed" \
  "$R.models[1] | .metricsState == \"disabled\" and .slotsState == \"auth\" and .metrics == null and .slots == null and .props == null" "$out"
check "router: models that are not loaded carry no endpoint data" \
  "[$R.models[2:][] | .slots, .metrics, .props] | all(. == null)" "$out"
check "router: no markup characters anywhere" 'tostring | test("[<>&]") | not' "$out"
check "router: modelsTotal is the router's own count (12), more than the 8 listed ids" \
  "$R.modelsTotal == 12 and ($R.models | length) == 8 and $R.propsState == \"ok\"" "$out"
check "router: the four left out are counted; three loaded ones hold the GPU, the bare string is unknown" \
  "$R.modelsOmitted == {count: 4, holding: 3, unknown: 1}" "$out"
expect "router: every per-model GET carries autoload=false" \
  "$(unmarked b '^GET /(slots|metrics|props)\?' '&autoload=false$')" 0
expect "router: per-model GETs were sent (for the two loaded, listed models)" \
  "$(requests b '^GET /(slots|metrics|props)\?model=')" 6
expect "router: no request names a model that is not loaded" \
  "$(requests b 'model=(qwen-small|broken|sleepy|warming|fetching|weird-status|42|xxxx|%3Cimg)')" 0
expect "router: ids are URL-encoded" "$(requests b '^GET /slots\?model=org%2Ftiny-GGUF%3AQ4_K_M&autoload=false$')" 1
expect "router: full mode asks per-model /props" "$(requests b '^GET /props\?model=inkling-mini&autoload=false$')" 1
expect "router: no POST was sent" "$(requests b '^POST ')" 0
clear_log b
out=$(run_info "$port_b" bar)
check "router/bar: no per-model props in bar mode" "$R.models[0].props == null and $R.models[0].slotsState == \"ok\"" "$out"
expect "router/bar: no per-model /props requested" "$(requests b '^GET /props\?')" 0
expect "router/bar: per-model GETs still carry autoload=false" \
  "$(unmarked b '^GET /(slots|metrics)\?' '&autoload=false$')" 0
expect "router/bar: per-model /slots and /metrics were sent" "$(requests b '^GET /(slots|metrics)\?model=')" 4

# --- router model list that is not known: 500, not JSON, no "data" array, over 256 KiB ---
for scenario in router-models-500 router-models-junk router-models-shape router-models-huge; do
  serve "$scenario" b
  out=$(run_info "$port_b" bar)
  check "$scenario: role router, modelsState unavailable, no list, no total" \
    "$R.role == \"router\" and $R.modelsState == \"unavailable\" and $R.models == [] and $R.modelsTotal == null" "$out"
  expect "$scenario: /models asked once" "$(requests b '^GET /models$')" 1
  expect "$scenario: no per-model request" "$(requests b 'model=')" 0
done

# --- router statuses outside the known set, and a sleeping model ---
serve router-odd b
out=$(run_info "$port_b" props)
check "router-odd: every model kept; unknown, missing and bare-string statuses are unknown" \
  "[$R.models[] | [.id, .status]] == [[\"inkling-mini\", \"loaded\"], [\"sleepy\", \"sleeping\"],
   [\"future\", \"unknown\"], [\"no-status\", \"unknown\"], [\"bare-status\", \"unknown\"]]
   and $R.modelsTotal == 5 and $R.modelsState == \"ok\"" "$out"
expect "router-odd: the loaded model is asked (slots, metrics, props)" \
  "$(requests b '^GET /(slots|metrics|props)\?model=inkling-mini&autoload=false$')" 3
expect "router-odd: no request for a sleeping or unknown-status model" \
  "$(requests b 'model=(sleepy|future|no-status|bare-status)')" 0

# --- two servers in one call, port-to-unit mapping ---
out=$(run_info "$port,$port_b,$port" full "$port_b=llama-v2-test-nounit")
check "two servers: duplicates dropped, order kept" \
  "[.servers[].port] == [$port, $port_b] and .servers[0].role == \"single\" and .servers[1].role == \"router\"" "$out"
check "two servers: mapped unit reported as a service unit" \
  ".servers[1].unit == \"llama-v2-test-nounit\" and .servers[1].unitKind == \"service\" and .servers[1].unitState == \"inactive\"
   and .servers[0].unitKind == \"transient\"" "$out"

# --- unit states from a stub systemctl (PR 5 R2-14, PR 6 CR-2): the helper is sourced and its
# SYSTEMCTL replaced; the stub prints the file "out" and exits with the number in "rc". The port
# asked is a closed spare one, so the HTTP side only sees "off". ---
/usr/bin/mkdir -m 700 -- "$tmp/is"
printf '#!/usr/bin/bash\necho "$*" >>"${0%%/*}/log"\n/usr/bin/cat -- "${0%%/*}/out"\nexit "$(/usr/bin/cat -- "${0%%/*}/rc")"\n' \
  >"$tmp/is/systemctl"
/usr/bin/chmod 700 -- "$tmp/is/systemctl"
info_stub() {
  guard "$@"
  : >"$tmp/is/log"
  printf '%s' "$1" >"$tmp/is/rc"
  /usr/bin/env -i PATH=/usr/bin LC_ALL=C /usr/bin/bash -c '. "$1"; SYSTEMCTL=$2; shift 2; main "$@"' \
    _ "$info" "$tmp/is/systemctl" "${@:2}" </dev/null
}
w=$((sp1 + 1000))
printf 'Id=motri-llama-server-%s.service\nActiveState=active\n\n' "$sp1" "$w" >"$tmp/is/out"
printf 'Id=milos-llama-server-%s.service\nActiveState=activating\n\n' "$sp2" >>"$tmp/is/out"
printf 'Id=motri-llama-server-%s.service\nActiveState=inactive\n\n' $((sp1 + 1001)) >>"$tmp/is/out"
printf 'Id=motri-llama-server-%s.service\nActiveState=refreshing\n\n' $((sp1 + 1002)) >>"$tmp/is/out"
printf 'Id=llama-other.service\nActiveState=active\n\n' >>"$tmp/is/out"
out=$(info_stub 0 "$sp1" bar)
check "stub systemctl: the watched unit's state is read" ".servers[0].unitState == \"active\"" "$out"
check "stub systemctl: running widget units on other ports are listed, by port" \
  ".unwatched == ([{port: $w, unit: \"motri-llama-server-$w\", state: \"active\"},
    {port: $((sp1 + 1002)), unit: \"motri-llama-server-$((sp1 + 1002))\", state: \"refreshing\"},
    {port: $sp2, unit: \"milos-llama-server-$sp2\", state: \"activating\"}] | sort_by(.port))" "$out"
expect "stub systemctl: one call, with the widget unit patterns" \
  "$(grep -cF -- "--user show --property=Id,ActiveState -- motri-llama-server-$sp1.service motri-llama-server-*.service milos-llama-server-*.service" "$tmp/is/log")/$(grep -c . "$tmp/is/log")" "1/1"
# PR 8 review R1-1: the port's own unit (its state is in the poll) is not listed. Rounds 4 and 5:
# a widget unit under the other name on a watched port is (a 2.x unit, a leftover transient unit
# beside a mapped one): it may hold the GPU with the port closed, and a switch, which stops the
# port's own unit, cannot stop it. The spare ports have five digits, so a name with a leading
# zero (R2-2) cannot be built from them.
printf 'Id=motri-llama-server-%s.service\nActiveState=active\n\n' "$sp1" >"$tmp/is/out"
printf 'Id=llama-v2-test-nounit.service\nActiveState=active\n\n' >>"$tmp/is/out"
out=$(info_stub 0 "$sp1,$sp2" bar "$sp2=llama-v2-test-nounit")
check "stub systemctl: the watched ports' own units are not unwatched" ".unwatched == []" "$out"
printf 'Id=milos-llama-server-%s.service\nActiveState=active\n\n' "$sp1" >"$tmp/is/out"
printf 'Id=motri-llama-server-%s.service\nActiveState=reloading\n\n' "$sp2" >>"$tmp/is/out"
printf 'Id=motri-llama-server-%s.service\nActiveState=deactivating\n\n' "$sp1" >>"$tmp/is/out"
out=$(info_stub 0 "$sp1,$sp2" bar "$sp2=llama-v2-test-nounit")
check "stub systemctl: other-name widget units on watched ports are listed" \
  "(.unwatched | map(.unit)) == [\"milos-llama-server-$sp1\", \"motri-llama-server-$sp2\"]" "$out"
# PR 8 review R2-1: an answer longer than the cap is cut, so it is not trusted
printf 'Id=motri-llama-server-%s.service\nActiveState=active\n\n' "$sp1" >"$tmp/is/out"
for i in $(seq 1 200); do
  printf 'Id=llama-filler-%03d.service\nActiveState=inactive\n\n' "$i" >>"$tmp/is/out"
done
out=$(info_stub 0 "$sp1" bar)
check "stub systemctl: an answer over 8 KiB makes the states unknown" \
  ".servers[0].unitState == \"unknown\" and .unwatched == null" "$out"
# PR 5 review R2-14: states printed before systemctl failed are not trusted
out=$(info_stub 1 "$sp1" bar)
check "stub systemctl fails after printing: state unknown, unwatched unknown (null)" \
  ".servers[0].unitState == \"unknown\" and .unwatched == null" "$out"
: >"$tmp/is/out"
out=$(info_stub 0 "$sp1" bar)
# PR 8 review round 2: the named units always print, so an empty answer is not "none" (fails closed)
check "stub systemctl prints nothing: state unknown, unwatched unknown (null)" \
  ".servers[0].unitState == \"unknown\" and .unwatched == null" "$out"
: >"$tmp/is/out"
for i in $(seq 1 12); do
  printf 'Id=motri-llama-server-%s.service\nActiveState=active\n\n' $((sp1 + 2000 + i)) >>"$tmp/is/out"
done
out=$(info_stub 0 "$sp1" bar)
check "stub systemctl: the unwatched list is capped at 8" "(.unwatched | length) == 8" "$out"

serve router-many b
out=$(run_info "$port_b" bar)
# Pins changed 2026-12-10 (review finding 4, owner's pick "Holders first"): a model that holds the
# GPU is listed even past the first 16, so the switch can release it; the list keeps the router's order
check "router-many: 16 of 20 listed; the loaded model past the cap is listed, in the router's order" \
  "$R.modelsTotal == 20 and ($R.models | length) == 16 and $R.models[15].id == \"m17\"
   and [$R.models[].id] == ([range(0; 15)] | map(\"m\" + (if . < 10 then \"0\" else \"\" end) + tostring)) + [\"m17\"]
   and $R.modelsOmitted == {count: 4, holding: 0, unknown: 0}" "$out"
expect "router-many: loaded model inside the cap asked" "$(requests b 'model=m03&autoload=false$')" 2
expect "router-many: loaded model past the cap asked too, with autoload=false" "$(requests b 'model=m17&autoload=false$')" 2

# More holders than the cap, a holder with an id outside the identifier rule, an entry that is not an
# object and a duplicate id: what is left out is counted, by whether it holds the GPU
serve router-crowd b
out=$(run_info "$port_b" bar)
check "router-crowd: the first 16 holders listed, the rest counted (holding, unknown)" \
  "$R.modelsTotal == 22 and ($R.models | length) == 16 and $R.models[0].id == \"h00\" and $R.models[15].id == \"h15\"
   and $R.modelsOmitted == {count: 6, holding: 3, unknown: 1}" "$out"
check "router-crowd: no markup characters anywhere" 'tostring | test("[<>&]") | not' "$out"

serve router-auth b
out=$(run_info "$port_b" bar)
check "router-auth: /models 401 reported" "$R.role == \"router\" and $R.modelsState == \"auth\" and $R.models == []" "$out"

# --- time budget: two slow servers stay inside the stated bound ---
serve slow a
serve slow b
start=$(date +%s)
out=$(run_info "$port,$port_b" bar)
elapsed=$(($(date +%s) - start))
check "slow: both servers ready; /props timed out, so role unknown and data unavailable" \
  "(.servers | length) == 2 and all(.servers[]; .server == \"ready\" and .role == null and .metricsState == \"unavailable\")" "$out"
expect "slow: /props asked on the first port" "$(requests a '^GET /props$')" 1
expect "slow: nothing asked without a model after /props failed" "$(requests a '^GET /(metrics|slots)')" 0
check "slow: inside the 16 s bound ($elapsed s)" "$elapsed <= 16" '{}'

# --- shared budget used up by the first port: the second is "skipped", not "timeout" ---
serve router-slow a
serve good b
start=$(date +%s)
out=$(run_info "$port,$port_b" bar)
elapsed=$(($(date +%s) - start))
check "budget: first port a ready router, second port skipped (not asked), role null" \
  ".servers[0].server == \"ready\" and .servers[0].role == \"router\" and .servers[1].server == \"skipped\"
   and .servers[1].role == null and .servers[1].metrics == null" "$out"
expect "budget: the first port was asked for its models" "$(requests a '^GET /models$')" 1
expect "budget: nothing was sent to the skipped port" "$(requests b '.')" 0
check "budget: inside the 14 s bound ($elapsed s)" "$elapsed <= 14" '{}'
stop_fake a
stop_fake b

# --- the live-port guard itself (pure checks; nothing is run) ---
live_port_in "x" "9931" && pass "guard: flags 9931" || fail "guard: flags 9931"
live_port_in "$sp1,8080" && pass "guard: flags 8080 inside a list" || fail "guard: flags 8080 inside a list"
live_port_in "load" "$sp1" "org/tiny-GGUF:Q4_K_M" && fail "guard: passes spare port $sp1" \
  || pass "guard: passes spare port $sp1"

# assert_closed <port>: the port refuses a connection right now
assert_closed() {
  /usr/bin/curl -q -s --max-time 1 --connect-timeout 1 --noproxy '*' -o /dev/null -- "http://127.0.0.1:$1/"
  expect "spare port $1 is closed" "$?" 7
}

# --- nothing listening ---
stop_fake a
assert_closed "$sp1"
out=$(run_info "$sp1" bar)
check "off: state" "$S.server == \"off\" and $S.ownerSeen == false and $S.owner == null" "$out"

# --- argument validation (refused before any request; the ports named are spare ones) ---
for bad in "" "0" "65536" "-1" "$sp1;id" "$sp1 x" "1e3" "123456" "0${sp1}x" "$sp1," ",$sp1" "$sp1,,$sp2" \
  "1,2,3,4,5" "$sp1,0" "$sp1, $sp2" "$(printf '1,%.0s' {1..40})1"; do
  out=$(run_info "$bad" bar)
  check "info: bad ports '${bad:0:24}' refused" '.error == "invalid ports"' "$out"
done
out=$(run_info "$sp1" 'full;id')
check "info: bad mode refused" '.error == "invalid mode"' "$out"
out=$(run_info "$sp1" bar "" extra)
check "info: a fourth argument refused" '.error == "invalid arguments"' "$out"
out=$(run_info "$sp1" bar "$sp2=llama" "$sp2=llama")
check "info: a fourth argument refused after valid units" '.error == "invalid arguments"' "$out"
# Mapped unit names must start with "llama" (S-05): ^llama[A-Za-z0-9_-]{0,59}$
for bad in "$sp2=llama;id" "$sp2=../x" "$sp2=a.b" "x=llama" "$sp2=" "$sp2=llama,$sp2=llamb" "70000=llama" \
  "$sp2=-x" "$sp2=llama," "$sp2=a@b" "$sp2=$(printf 'x%.0s' {1..65})" "$sp2=xllama-v2-test" "$sp2=Llama-v2-test" \
  "$sp2=llam" "$sp2=other" "$sp2=llama$(printf 'x%.0s' {1..60})"; do
  out=$(run_info "$sp1" bar "$bad")
  check "info: bad units '${bad:0:24}' refused" '.error == "invalid units"' "$out"
done
long=llama$(printf 'x%.0s' {1..59})
out=$(run_info "$sp1,$sp2" bar "$sp2=$long")
check "info: a 64-character unit name starting with llama is accepted" \
  ".servers[1].unit == \"$long\" and .servers[1].unitKind == \"service\" and .servers[0].unitKind == \"transient\"" "$out"

# --- llama-ctl.sh ---
# 2026-12-05 incident: an earlier version of this suite ran its refusal list against the v1 ctl,
# which ignored arguments after the port, so "stop 8080 ../x" and "restart 8080 a.b" stopped and
# restarted the real server on 8080. Since then, structurally:
# - sandbox() is the only way this file runs llama-ctl.sh (a check below counts the call sites):
#   an empty environment (env -i) with HOME in its own mktemp dir and PATH=/usr/bin, so there is
#   no XDG_RUNTIME_DIR, no DBUS_SESSION_BUS_ADDRESS (systemctl --user and systemd-run --user
#   cannot reach the user manager), and no WAYLAND_DISPLAY or DISPLAY (no terminal can open);
#   the only programs the start checks below name are `exit 0` stubs under that HOME and
#   /usr/bin/true, which nothing can run because systemd-run has no bus to reach;
# - the section stops the suite unless systemctl --user is unreachable inside that sandbox;
# - guard() refuses any live port (see the top), and refusal cases use closed spare ports.
sandbox() {
  /usr/bin/env -i HOME="$sbhome" PATH=/usr/bin LC_ALL=C LLAMA_CTL_QUIET=1 "$@"
}

# ctl_env: extra env(1) arguments for the next sandbox_ctl calls (the HOME cases); empty otherwise
ctl_env=()
sandbox_ctl() {
  guard "$@"
  sandbox /usr/bin/env "${ctl_env[@]}" /usr/bin/bash "$ctl" "$@"
}

# Control first: the probe reaches the user manager outside the sandbox, so its failure inside
# means something
/usr/bin/systemctl --user show --property=Version >/dev/null 2>&1
expect "sandbox control: systemctl --user reachable outside the sandbox" "$?" 0
if sandbox /usr/bin/systemctl --user show --property=Version >/dev/null 2>&1; then
  fail "sandbox: systemctl --user is reachable inside the sandbox"
  echo "ABORTED: the ctl sandbox reaches the user manager; no ctl test was run"
  exit 3
fi
pass "sandbox: systemctl --user is unreachable inside the sandbox"
env_out=$(sandbox /usr/bin/env)
expect "sandbox: no bus, runtime dir or display variables" \
  "$(printf '%s\n' "$env_out" | grep -cE '^(XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|WAYLAND_DISPLAY|DISPLAY)=')" 0
callsite='bash "$'"ctl"'"'
expect "sandbox: llama-ctl.sh has one call site in this file" "$(grep -cF -- "$callsite" "$here/run-tests.sh")" 1

assert_closed "$sp1"
p=$sp1

# refusal: bad input stops before systemd or the network (exit 2, usage on stderr)
for args in "start" "start 0" "start 65536" "start $p;id" "stop -1" "logs 1e3" "bogus $p" "" \
  "start $p bad;unit" "load" "load $p" "load 0 m" "unload $p <b>x</b>" "load $p x;rm" "load $p -m" \
  "unload $p $(printf 'x%.0s' {1..130})"; do
  read -r -a argv <<<"$args"
  sandbox_ctl "${argv[@]}" 2>/dev/null
  rc=$?
  expect "ctl: '${args:0:30}' refused" "$rc" 2
done

# Regression, 2026-12-05: arguments after the port. v1 ignored them and acted on the port. v2
# takes at most one (a unit name for start|stop|restart|logs, a model id for load|unload), checks
# it, and refuses anything more. These are the incident's own argument shapes, on a spare port.
for args in "stop $p ../x" "restart $p a.b" "logs $p -x" "stop $p a@b" "start $p bad;unit" \
  "start $p llama extra" "stop $p llama extra" "restart $p llama extra" "logs $p llama extra" \
  "load $p m extra" "unload $p m extra"; do
  read -r -a argv <<<"$args"
  sandbox_ctl "${argv[@]}" 2>/dev/null
  rc=$?
  expect "ctl regression: extra or bad argument after the port refused: '${args:0:30}'" "$rc" 2
done

# Mapped unit names must start with "llama" (S-05). The names below exist nowhere, so even a
# version that accepted them could only fail to reach a unit (and the sandbox has no bus).
for args in "stop $p xllama-v2-test" "start $p Llama-v2-test" "restart $p llam" \
  "stop $p llama$(printf 'x%.0s' {1..60})"; do
  read -r -a argv <<<"$args"
  sandbox_ctl "${argv[@]}" 2>/dev/null
  rc=$?
  expect "ctl: unit name outside ^llama[A-Za-z0-9_-]{0,59}\$ refused: '${args:0:30}'" "$rc" 2
done

# --- serverProgram (owner pick 2026-12-10: one program for every port without a unit, empty by
# default, strict checks) ---
# A program is a third argument for start and restart only: an absolute or ~/ path from
# [A-Za-z0-9._/+-], no empty, . or .. segment, at most 256 characters, no arguments. Anything else
# is refused before systemd or the network (exit 2).
for args in "start $p relative/x" "start $p ~" "start $p ~/" "start $p /" "start $p ~user/x" "start $p /a/../b" \
  "start $p /a/./b" "start $p /a//b" "start $p /a/" "start $p /a;id" "start $p /a\$x" "start $p ~/a/.." \
  "restart $p x/y" "stop $p /usr/bin/true" "logs $p /usr/bin/true" "start $p /usr/bin/true extra" \
  "start $p /$(printf 'x%.0s' {1..256})" "start $p /a<b>"; do
  read -r -a argv <<<"$args"
  sandbox_ctl "${argv[@]}" 2>/dev/null
  rc=$?
  expect "ctl program: '${args:0:30}' refused" "$rc" 2
done

# The file checks run before the state read and before a restart's stop: a program that fails one
# is reported (exit 1) and nothing else is tried. The test files are reached through ~/ (HOME is
# the sandbox home), so no argument carries the random temp name the live-port guard would scan.
# Every file here sits below /tmp, which others can write, so even a clean file is refused by the
# folder check; the passing cases use /usr/bin/true (root's), which the sandbox cannot run.
# (mode 700 whatever the umask: the first folder refused must be /tmp, review R1-4)
/usr/bin/mkdir -m 700 -- "$sbhome/prog"
printf '#!/usr/bin/bash\nexit 0\n' >"$sbhome/prog/ok"
printf '#!/usr/bin/bash\nexit 0\n' >"$sbhome/prog/noexec"
printf '#!/usr/bin/bash\nexit 0\n' >"$sbhome/prog/groupw"
printf '#!/usr/bin/bash\nexit 0\n' >"$sbhome/prog/a b"
/usr/bin/chmod 700 -- "$sbhome/prog/ok" "$sbhome/prog/a b"
/usr/bin/chmod 600 -- "$sbhome/prog/noexec"
/usr/bin/chmod 770 -- "$sbhome/prog/groupw"
/usr/bin/ln -s -- /usr/bin/true "$sbhome/prog/link"
/usr/bin/ln -s -- "$sbhome/prog/a b" "$sbhome/prog/spaced"
unit=motri-llama-server-$p.service
# prog_case <name> <expected stderr line> <args...>
prog_case() {
  local name=$1 want=$2
  shift 2
  sandbox_ctl "$@" 2>"$tmp/ctl.err"
  expect "ctl program $name: exit 1" "$?" 1
  expect "ctl program $name: says why" "$(grep -cxF -- "llama-ctl: $want" "$tmp/ctl.err")" 1
  expect "ctl program $name: tried nothing after that" \
    "$(grep -cE -- 'Could not (read|start|stop)' "$tmp/ctl.err")" 0
}
prog_case "unset, start" "No server program is set for port $p (the serverProgram setting)." start "$p"
prog_case "unset, restart" "No server program is set for port $p (the serverProgram setting)." restart "$p"
prog_case "missing (~/ is the sandbox HOME)" \
  "Server program not found, or a folder on its path cannot be read: $sbhome/prog/none" start "$p" "~/prog/none"
prog_case "a folder" "Server program is not an executable file: $sbhome/prog" start "$p" "~/prog"
prog_case "not executable" "Server program is not an executable file: $sbhome/prog/noexec" \
  start "$p" "~/prog/noexec"
prog_case "writable by the group" \
  "Server program must be owned by you or root and not writable by group or others: $sbhome/prog/groupw" \
  start "$p" "~/prog/groupw"
prog_case "below a folder others can write (/tmp)" \
  "A folder above the server program must be owned by you or root and not writable by group or others: /tmp" \
  start "$p" "~/prog/ok"
# Review R1-8: exactly 256 characters passes the syntax check (and then is not found)
long_prog=/$(printf 'x%.0s' {1..255})
prog_case "exactly 256 characters is accepted, then not found" \
  "Server program not found, or a folder on its path cannot be read: $long_prog" start "$p" "$long_prog"
# Review R2-3: realpath and stat run under a deadline (a stalled mount cannot hang the helper)
expect "ctl program: realpath has a deadline" \
  "$(grep -cF -- '$(/usr/bin/timeout -k 1 3 /usr/bin/realpath -e -- "$p"' "$ctl")" 1
expect "ctl program: stat has a deadline" "$(grep -cF -- '$(/usr/bin/timeout -k 1 3 /usr/bin/stat -c' "$ctl")" 1
expect "ctl program: those are the only realpath and stat calls" \
  "$(grep -cE -- '/usr/bin/(realpath|stat) ' "$ctl")" 2
prog_case "resolves to a path outside the allowlist" \
  "Server program path has characters outside [A-Za-z0-9._/+-]." start "$p" "~/prog/spaced"
prog_case "restart checks before it stops" "Server program is not an executable file: $sbhome/prog/noexec" \
  restart "$p" "~/prog/noexec"
# Passing cases reach the state read (and fail there: no user manager in the sandbox). The link
# sits in a folder below /tmp, so it passes only because the resolved file is checked.
for args in "start $p /usr/bin/true" "restart $p /usr/bin/true" "start $p ~/prog/link"; do
  read -r -a argv <<<"$args"
  sandbox_ctl "${argv[@]}" 2>"$tmp/ctl.err"
  expect "ctl program $args: checks pass -> state read" \
    "$(grep -cxF -- "llama-ctl: Could not read the state of $unit." "$tmp/ctl.err")" 1
  expect "ctl program $args: no program complaint" "$(grep -cE -- 'program|folder' "$tmp/ctl.err")" 0
done
# What systemd-run runs is the checked, resolved path, never the setting's text
expect "ctl program: systemd-run runs the resolved path" \
  "$(grep -cE -- '^    -- "\$SERVER"; then$' "$ctl")" 1
expect "ctl program: SERVER comes from realpath" "$(grep -cE -- '^  SERVER=\$real$' "$ctl")" 1
# QML wiring (review R1-9; the decisions themselves are tested in tst_model.qml): a bad value is a
# config error, a start without a program never runs a helper (a swap fails visibly instead), and
# without a program the panel offers no start or restart and always says why
bw=$root/BarWidget.qml
lsq=$root/LlamaServer.qml
expect "qml program: a bad serverProgram is a config error" \
  "$(grep -cF -- 'configError: portsCfg.error || unitsCfg.error || programCfg.error' "$bw")" 1
expect "qml program: runCtl runs nothing for a null argv" "$(grep -cE -- '^    if \(argv === null\) \{$' "$bw")" 1
expect "qml program: a swap without a program fails visibly" \
  "$(grep -cF -- 'root.swap = Model.withSwap(root.swap, { failed: Model.NO_PROGRAM })' "$bw")" 1
expect "qml program: request and restart check the program first" \
  "$(grep -cF -- 'root.programMissing(port)) {' "$bw")" 2
expect "qml program: start and restart chips hidden without a program" "$(grep -cF -- '!root.noProgram &&' "$lsq")" 2
expect "qml program: the note shows whenever the program is missing" \
  "$(grep -cxF -- '    visible: root.noProgram' "$lsq")" 1

# An unreadable unit state (here: no user manager in the sandbox) is a failure, never a no-op
# success (E-09). Start and restart on the widget's own unit name /usr/bin/true as the program so
# that they get as far as reading the state; nothing can run it, because systemd-run has no bus.
# Review finding 10 (2026-12-10): start on a mapped unit reads the state first as well.
for args in "stop $p" "restart $p /usr/bin/true" "start $p /usr/bin/true" "stop $p llama-v2-test-nounit" \
  "restart $p llama-v2-test-nounit" "start $p llama-v2-test-nounit"; do
  read -r -a argv <<<"$args"
  unit=motri-llama-server-$p.service
  [ "${#argv[@]}" -eq 3 ] && [[ ${argv[2]} == llama* ]] && unit=${argv[2]}.service
  sandbox_ctl "${argv[@]}" 2>"$tmp/ctl.err"
  rc=$?
  expect "ctl $args: unreadable unit state -> exit 1" "$rc" 1
  expect "ctl $args: says the state could not be read" \
    "$(grep -cxF -- "llama-ctl: Could not read the state of $unit." "$tmp/ctl.err")" 1
  expect "ctl $args: tried nothing after that" "$(grep -cE -- 'Could not (start|stop)' "$tmp/ctl.err")" 0
done

# --- llama-ctl.sh with stub systemctl and systemd-run (PR 5 R1-2, PR 6 CR-3 and R2-9) ---
# The helper is sourced inside the sandbox and its SYSTEMCTL and SYSTEMD_RUN are replaced by stubs
# that only log their arguments; nothing reaches systemd (the sandbox has no bus either). The
# stub's answer to `show` is the file "state" next to it. Only the ctl arguments go through the
# live-port guard: the stub paths carry the random temp name.
/usr/bin/mkdir -m 700 -- "$tmp/cs"
for stub in systemctl systemd-run; do
  case $stub in
    # a stop leaves the unit inactive, so a restart goes on to its start
    systemctl) body='echo "systemctl $*" >>"${0%/*}/log"; case " $* " in *" show "*) /usr/bin/cat -- "${0%/*}/state" ;; *" stop "*) printf "ActiveState=inactive\\nSubState=dead\\n" >"${0%/*}/state" ;; esac' ;;
    systemd-run) body='for a in "$@"; do echo "run> $a" >>"${0%/*}/log"; done' ;;
  esac
  printf '#!/usr/bin/bash\n%s\n' "$body" >"$tmp/cs/$stub"
  /usr/bin/chmod 700 -- "$tmp/cs/$stub"
done
ctl_trace=()   # (-x): the next ctl_stubbed calls write bash's trace to ctl.err
ctl_stubbed() {
  guard "$@"
  : >"$tmp/cs/log"
  sandbox /usr/bin/bash "${ctl_trace[@]}" -c '. "$1"; SYSTEMCTL=$2; SYSTEMD_RUN=$3; shift 3; main "$@"' \
    _ "$ctl" "$tmp/cs/systemctl" "$tmp/cs/systemd-run" "$@" 2>"$tmp/ctl.err"
}
stub_state() {
  printf 'ActiveState=%s\nSubState=%s\n' "$1" "$2" >"$tmp/cs/state"
}
srcsite='SYSTEMCTL=$2; SYSTEMD_RUN=$'"3"
expect "sandbox: the ctl stub seam (SYSTEMCTL and SYSTEMD_RUN) is set at one place in this file" \
  "$(grep -cF -- "$srcsite" "$here/run-tests.sh")" 1

# PR 5 review R1-2: a unit in systemd's auto-restart (ActiveState activating) failed and waits to
# run again; a start reports that instead of success. A start already under way is still a success.
mu=llama-v2-test-nounit
for sub in auto-restart auto-restart-queued; do
  stub_state activating "$sub"
  ctl_stubbed start "$p" "$mu"
  expect "ctl stub start, mapped unit in $sub: exit 1" "$?" 1
  expect "ctl stub start, mapped unit in $sub: says why" \
    "$(grep -cxF -- "llama-ctl: $mu.service failed and is waiting to restart. Log: journalctl --user -u $mu.service" "$tmp/ctl.err")" 1
  expect "ctl stub start, mapped unit in $sub: starts nothing" "$(grep -cE -- ' (start|restart) ' "$tmp/cs/log")" 0
done
stub_state activating auto-restart
ctl_stubbed start "$p" /usr/bin/true
expect "ctl stub start, widget unit in auto-restart: exit 1, no systemd-run" \
  "$?/$(grep -c '^run> ' "$tmp/cs/log")" "1/0"
stub_state activating start
ctl_stubbed start "$p" "$mu"
expect "ctl stub start, mapped unit already starting: exit 0, no second start" \
  "$?/$(grep -cE -- ' start ' "$tmp/cs/log")" "0/0"
stub_state inactive dead
ctl_stubbed start "$p" "$mu"
expect "ctl stub start, mapped unit inactive: exit 0" "$?" 0
expect "ctl stub start, mapped unit inactive: one systemctl start of that unit" \
  "$(grep -cxF -- "systemctl --user start -- $mu.service" "$tmp/cs/log")" 1

# PR 6 review R2-9: the argv systemd-run gets for a port without a unit (the program through a link
# below the sandbox HOME, so it is the resolved path that runs)
stub_state inactive dead
ctl_stubbed start "$p" "~/prog/link"
expect "ctl stub start, widget unit: exit 0" "$?" 0
want=$(printf 'run> %s\n' --user --quiet "--unit=motri-llama-server-$p.service" \
  "--description=llama-server on port $p (Motri widget)" "--setenv=LLAMA_ARG_PORT=$p" --property=Type=exec \
  --property=KillMode=control-group --property=TimeoutStopSec=20 -- "$(/usr/bin/realpath -e -- /usr/bin/true)")
expect "ctl stub start, widget unit: systemd-run gets exactly this argv" "$(grep '^run> ' "$tmp/cs/log")" "$want"
expect "ctl stub start, widget unit: the failed state is reset first" \
  "$(grep -cxF -- "systemctl --user reset-failed -- motri-llama-server-$p.service" "$tmp/cs/log")" 1

# Issue 2: the widget kills a control command at ctlDeadline (BarWidget.qml), so a restart's worst
# case must end before it, whatever program is set. restart_budget adds up every
# `timeout -k <kill after> <limit>` a restart really runs, read from bash's trace; the stubs answer
# at once, with the states that make a restart run every step.
restart_budget() {
  local line sum=0
  stub_state active running
  ctl_trace=(-x)
  ctl_stubbed restart "$p" "$1"
  ctl_trace=()
  while IFS= read -r line; do
    [[ $line =~ ^\++\ /usr/bin/timeout\ -k\ ([0-9]+)\ ([0-9]+)\  ]] && sum=$((sum + BASH_REMATCH[1] + BASH_REMATCH[2]))
  done <"$tmp/ctl.err"
  echo "$sum"
}
deadline_s=$(($(grep -A1 -E '^    id: ctlDeadline$' "$root/BarWidget.qml" | grep -oE '[0-9]+$') / 1000))
expect "ctl budget: the widget's deadline was read" "$((deadline_s > 0))" 1
deep=$(/usr/bin/realpath -e -- /usr/lib/qt6/bin/qmltestrunner)
for prog in "$mu" /usr/bin/true "$deep"; do
  case $prog in "$mu") want=72 ;; *) want=68 ;; esac
  got=$(restart_budget "$prog")
  expect "ctl budget: the limits of a restart of $prog add up to $want s" "$got" "$want"
  # 6 s: the notification of a failed step (5+1, pinned below)
  expect "ctl budget: that and a notification end before the widget's deadline ($((got + 6)) < $deadline_s)" \
    "$((got + 6 < deadline_s))" 1
  expect "ctl budget: that restart went through to its start" "$(grep -cE -- '^(systemctl --user start|run> --$)' "$tmp/cs/log")" 1
done
# The owner checks share one time limit: when it runs out the message says that, not that an owner
# or a mode is wrong, and nothing was stopped
printf '%s\n' 'function /usr/bin/timeout {' '  case " $* " in *" /usr/bin/stat "*) return 124 ;; esac' \
  '  command /usr/bin/timeout "$@"' '}' >"$tmp/cs/stalled"
true_real=$(/usr/bin/realpath -e -- /usr/bin/true)
ctl_env=("BASH_ENV=$tmp/cs/stalled")
prog_case "on a stalled mount" \
  "The owner and permissions of the server program's path could not be read in time: $true_real" \
  restart "$p" /usr/bin/true
# One folder stat gives no line for (here /usr, whatever the exit status) refuses the program and is
# the one named, not the next folder whose line took its place
printf '%s\n' 'function /usr/bin/timeout {' '  case " $* " in *" /usr/bin/stat "*) command /usr/bin/timeout "$@" |' \
  '    /usr/bin/grep -v " /usr$"; return 0 ;; esac' '  command /usr/bin/timeout "$@"' '}' >"$tmp/cs/gap"
ctl_env=("BASH_ENV=$tmp/cs/gap")
prog_case "with a folder that cannot be read" \
  "A folder above the server program must be owned by you or root and not writable by group or others: /usr" \
  start "$p" /usr/bin/true
ctl_env=()

# PR 6 review CR-3: `check` runs the program checks alone, before a switch releases anything. It
# never reaches systemd: the stub logs no call, and in the plain sandbox no state read is tried.
for args in "check $p" "check $p $mu" "check $p relative/x" "check $p /usr/bin/true extra" "check $p ~/a/../b"; do
  read -r -a argv <<<"$args"
  sandbox_ctl "${argv[@]}" 2>/dev/null
  expect "ctl check: '${args:0:30}' refused" "$?" 2
done
for prog in /usr/bin/true "~/prog/link"; do
  sandbox_ctl check "$p" "$prog" 2>"$tmp/ctl.err"
  expect "ctl check $prog: exit 0, nothing else tried" "$?/$(grep -c . "$tmp/ctl.err")" "0/0"
  ctl_stubbed check "$p" "$prog"
  expect "ctl check $prog: no systemctl or systemd-run call" "$?/$(grep -c . "$tmp/cs/log")" "0/0"
done
sandbox_ctl check "$p" "~/prog/noexec" 2>"$tmp/ctl.err"
expect "ctl check: a program that fails a check -> exit 1" "$?" 1
expect "ctl check: says why" \
  "$(grep -cxF -- "llama-ctl: Server program is not an executable file: $sbhome/prog/noexec" "$tmp/ctl.err")" 1

# PR 6 review R2-9: HOME cases for a ~/ program (through check, which stops after the file checks)
for home in unset relative/home; do
  if [ "$home" = unset ]; then ctl_env=(-u HOME); else ctl_env=("HOME=$home"); fi
  sandbox_ctl check "$p" "~/prog/link" 2>"$tmp/ctl.err"
  expect "ctl check, HOME $home: exit 1" "$?" 1
  expect "ctl check, HOME $home: says why" \
    "$(grep -cxF -- 'llama-ctl: HOME is not an absolute path, so ~/ cannot be used.' "$tmp/ctl.err")" 1
done
ctl_env=("HOME=$sbhome/")
sandbox_ctl check "$p" "~/prog/link" 2>/dev/null
expect "ctl check, HOME with a trailing slash: exit 0" "$?" 0
ctl_env=("HOME=/")
sandbox_ctl check "$p" "~/usr/bin/true" 2>/dev/null
expect "ctl check, HOME is /: ~/usr/bin/true is /usr/bin/true" "$?" 0
ctl_env=()

# load and unload against the fake router only
serve router b
sandbox_ctl load "$port_b" inkling-mini
expect "ctl load: exit 0" "$?" 0
expect "ctl load: POST /models/load with a jq-built body" "$(requests b '^POST /models/load \{"model":"inkling-mini"\}$')" 1
sandbox_ctl unload "$port_b" "org/tiny-GGUF:Q4_K_M"
expect "ctl unload: exit 0" "$?" 0
expect "ctl unload: body keeps the id intact" \
  "$(requests b '^POST /models/unload \{"model":"org/tiny-GGUF:Q4_K_M"\}$')" 1
expect "ctl: no GET sent by load/unload" "$(requests b '^GET ')" 0
serve router-refuse b
sandbox_ctl load "$port_b" inkling-mini
expect "ctl load: refused by the server -> exit 1" "$?" 1
stop_fake b
assert_closed "$sp2"
sandbox_ctl unload "$sp2" inkling-mini
expect "ctl unload: nothing listening -> exit 1" "$?" 1

# --- llama-term.sh (review finding 12, 2026-12-10): a launcher that finds no terminal ---
# xdg-terminal-exec exits 1 when no desktop entry's command is on PATH (the helpers run with
# PATH=/usr/bin). Then the direct terminals are tried, and with none the notice is sent. Stubs
# under $tmp stand in for the launcher, a terminal and notify-send; each logs how it was called.
/usr/bin/mkdir -- "$tmp/term"
for stub in launcher-none launcher-ok launcher-old wrapper-silent wrapper-named term notifier notifier-slow; do
  case $stub in
    launcher-none) body='[ "${1:-}" = --print-id ] && exit 1; echo "launched $*" >>"${0%/*}/log"; exit 1' ;;
    launcher-ok) body='[ "${1:-}" = --print-id ] && { echo t.desktop; exit 0; }; echo "launched $*" >>"${0%/*}/log"' ;;
    # a launcher from before the probe option: it would take any first word for the command
    launcher-old) body='echo "launched $*" >>"${0%/*}/log"' ;;
    # wrapper scripts around the launcher above that knows the option
    wrapper-silent) body='exec "${0%/*}/launcher-ok" "$@"' ;;
    wrapper-named) body='exec "${0%/*}/launcher-ok" "$@"   # passes --print-id on' ;;
    term) body='echo "term $*" >>"${0%/*}/log"' ;;
    notifier) body='echo "notice $*" >>"${0%/*}/log"' ;;
    notifier-slow) body='/usr/bin/sleep 30; echo "late notice" >>"${0%/*}/log"' ;;
  esac
  printf '#!/usr/bin/bash\n%s\n' "$body" >"$tmp/term/$stub"
  /usr/bin/chmod 700 -- "$tmp/term/$stub"
done
term_run() {
  : >"$tmp/term/log"
  sandbox /usr/bin/bash -c '. "$1"; shift; open_terminal "$@"' _ "$root/bin/llama-term.sh" "$@" >/dev/null 2>&1
  /usr/bin/cat -- "$tmp/term/log"
}
expect "term: a launcher that finds no terminal falls through to the first direct terminal" \
  "$(term_run "$tmp/term/launcher-none" "$tmp/term/notifier" "$tmp/term/absent" "$tmp/term/term" -- /usr/bin/journalctl -f)" \
  "term -e /usr/bin/journalctl -f"
expect "term: no launcher terminal and no direct terminal sends the notice" \
  "$(term_run "$tmp/term/launcher-none" "$tmp/term/notifier" "$tmp/term/absent" -- /usr/bin/journalctl -f)" \
  "notice -a llama.cpp llama.cpp No terminal emulator found"
expect "term: a launcher that finds a terminal runs the command through it" \
  "$(term_run "$tmp/term/launcher-ok" "$tmp/term/notifier" "$tmp/term/term" -- /usr/bin/journalctl -f)" \
  "launched /usr/bin/journalctl -f"
# PR 5 review CR-3 / R1-5 / R2-9: a launcher whose file does not name --print-id is never probed
# with it (it would run "--print-id" as a command); the direct terminals come first, and it is the
# last resort before the notice
expect "term: an older launcher is not probed; a direct terminal runs the command" \
  "$(term_run "$tmp/term/launcher-old" "$tmp/term/notifier" "$tmp/term/term" -- /usr/bin/journalctl -f)" \
  "term -e /usr/bin/journalctl -f"
expect "term: an older launcher is the last resort before the notice" \
  "$(term_run "$tmp/term/launcher-old" "$tmp/term/notifier" "$tmp/term/absent" -- /usr/bin/journalctl -f)" \
  "launched /usr/bin/journalctl -f"
# Issue 3: a wrapper script that does not name the option cannot be told from an older launcher, so
# it is treated as one; naming it, in a comment too, is enough (README, Requirements)
expect "term: a wrapper that does not name --print-id comes after the direct terminals" \
  "$(term_run "$tmp/term/wrapper-silent" "$tmp/term/notifier" "$tmp/term/term" -- /usr/bin/journalctl -f)" \
  "term -e /usr/bin/journalctl -f"
expect "term: that wrapper still runs the command when there is no direct terminal" \
  "$(term_run "$tmp/term/wrapper-silent" "$tmp/term/notifier" "$tmp/term/absent" -- /usr/bin/journalctl -f)" \
  "launched /usr/bin/journalctl -f"
expect "term: a wrapper that names --print-id is asked first" \
  "$(term_run "$tmp/term/wrapper-named" "$tmp/term/notifier" "$tmp/term/term" -- /usr/bin/journalctl -f)" \
  "launched /usr/bin/journalctl -f"
# PR 5 review R2-10: the command must be there and start with an absolute path, so no launcher or
# terminal can read it as an option; anything else runs nothing and sends no notice
for argv in "" "journalctl -f" "-e /usr/bin/journalctl" "--print-id"; do
  read -r -a words <<<"$argv"
  expect "term: command '$argv' refused, nothing run" \
    "$(term_run "$tmp/term/launcher-ok" "$tmp/term/notifier" "$tmp/term/term" -- "${words[@]}")" ""
done
expect "term: no -- at all, nothing run" "$(term_run "$tmp/term/launcher-ok" "$tmp/term/notifier" "$tmp/term/term")" ""
# PR 5 review R2-11: notify-send gets a deadline, in this helper and in llama-ctl.sh
t0=$SECONDS
out=$(term_run "$tmp/term/launcher-none" "$tmp/term/notifier-slow" "$tmp/term/absent" -- /usr/bin/journalctl -f)
expect "term: a notifier that hangs is stopped within its deadline" "$(( SECONDS - t0 <= 9 ))/$out" "1/"
expect "ctl: notify-send runs under a deadline, and only so" \
  "$(grep -cF -- '/usr/bin/timeout -k 1 5 /usr/bin/notify-send' "$ctl")/$(grep -cF -- '/usr/bin/notify-send' "$ctl")" "1/1"

# --- Model.js under the QML engine ---
if QT_QPA_PLATFORM=offscreen /usr/lib/qt6/bin/qmltestrunner -input "$here/tst_model.qml" >"$tmp/qmltest.log" 2>&1; then
  pass "Model.js: $(grep -E '^Totals:' "$tmp/qmltest.log")"
else
  fail "Model.js tests"
  grep -E 'FAIL|Totals|error' "$tmp/qmltest.log" | head -n 30
fi
# LlamaChip.qml needs the shell's qs.Commons; tests/stubs has the one function it uses
if QT_QPA_PLATFORM=offscreen /usr/lib/qt6/bin/qmltestrunner -import "$here/stubs" -input "$here/tst_chip.qml" \
  >"$tmp/qmltest.log" 2>&1; then
  pass "LlamaChip.qml: $(grep -E '^Totals:' "$tmp/qmltest.log")"
else
  fail "LlamaChip.qml tests"
  grep -E -A 2 'FAIL|Totals|error|not installed' "$tmp/qmltest.log" | head -n 40
fi
/usr/bin/rm -f -- "$tmp/qmltest.log"

# --- the QML audit itself: it must flag every unsafe form ---
/usr/bin/mkdir -- "$tmp/audit"
printf '%s\n' \
  'import QtQuick' \
  'Item {' \
  '  Text { text: "a" }' \
  '  Text {' \
  '    textFormat: Text.RichText' \
  '  }' \
  '  Text {' \
  '    // textFormat: Text.PlainText' \
  '  }' \
  '  Text {' \
  '    /* textFormat: Text.PlainText */' \
  '  }' \
  '}' >"$tmp/audit/bad.qml"
out=$(python3 -I "$here/qml-textformat-audit.py" "$tmp/audit")
rc=$?
missing=$(printf '%s\n' "$out" | grep -c '^MISSING ')
if [ "$rc" -eq 1 ] && [ "$missing" -eq 4 ]; then
  pass "audit: flags missing, RichText and commented-out textFormat (4/4)"
else
  fail "audit: expected 4 flagged elements and exit 1, got $missing and exit $rc"
fi
/usr/bin/rm -f -- "$tmp/audit/bad.qml"
printf '%s\n' \
  'import QtQuick' \
  'Text {' \
  '  textFormat: Text.PlainText // safe' \
  '}' >"$tmp/audit/good.qml"
if python3 -I "$here/qml-textformat-audit.py" "$tmp/audit" >/dev/null; then
  pass "audit: accepts PlainText"
else
  fail "audit: rejected a PlainText element"
fi
# S-12: textFormat on a child element does not make its parent Text safe
printf '%s\n' 'import QtQuick' 'Text {' '  text: "a"' '  Item {' '    textFormat: Text.PlainText' '  }' '}' \
  >"$tmp/audit/nested.qml"
out=$(python3 -I "$here/qml-textformat-audit.py" "$tmp/audit")
rc=$?
/usr/bin/rm -f -- "$tmp/audit/nested.qml"
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qE '^MISSING .*/nested\.qml:2$'; then
  pass "audit: textFormat set only on a child element is flagged"
else
  fail "audit: a Text whose child sets textFormat passed (exit $rc)"
fi

# --- QML invariants of the plugin ---
if python3 -I "$here/qml-textformat-audit.py" "$root" >/dev/null; then
  pass "qml: every Text sets textFormat: Text.PlainText"
else
  python3 -I "$here/qml-textformat-audit.py" "$root"
  fail "qml: Text without textFormat: Text.PlainText"
fi
if grep -rqE --include='*.qml' 'StdioCollector[[:space:]]*[{]' -- "$root"; then
  fail "qml: StdioCollector present"
else
  pass "qml: no StdioCollector"
fi
if grep -rqE --include='*.qml' '"#[0-9A-Fa-f]{6}"' -- "$root"; then
  fail "qml: fixed hex colors present (use Commons.Color)"
else
  pass "qml: no fixed hex colors"
fi
# E-01: Quickshell's Process has no enums of its own (NormalExit lives on the opaque QProcess)
if grep -rqE --include='*.qml' '\bProcess\.[A-Z]' -- "$root"; then
  fail "qml: an enum is read from Process (exitStatus is compared with 0)"
else
  pass "qml: no enum read from Process"
fi
# S-09: both helper processes start from a cleared environment (Model.helperEnv)
n=$(grep -cE '^[[:space:]]*clearEnvironment: true$' -- "$root/BarWidget.qml")
if [ "$n" -eq 2 ]; then
  pass "qml: both helper processes clear their environment"
else
  fail "qml: expected clearEnvironment on 2 processes, found $n"
fi
# A Repeater's modelData is a copy in which nested arrays are no longer JS arrays, so Model.js
# would read a complete model list as unknown: both delegates index the validated original.
if grep -qF 'server: (root.info && root.info.servers && root.info.servers[block.index]) || null' -- "$root/Panel.qml" \
  && ! grep -qE 'server:[[:space:]]*block\.modelData' -- "$root/Panel.qml"; then
  pass "qml: the server block reads info.servers by index, not the Repeater's copy"
else
  fail "qml: Panel.qml hands LlamaServer the Repeater's modelData copy"
fi
# Pin changed 2026-12-10 (review finding 5, owner's pick "Replace", 17:55 CET): the row used to
# fall back to modelData; with a count model there is no copy, so it falls back to a placeholder.
if grep -qF 'readonly property var m: root.mine[index] || root.noInstance' -- "$root/LlamaServer.qml" \
  && ! grep -qE 'modelData' -- "$root/LlamaServer.qml"; then
  pass "qml: a router model row reads the instance by index, not the Repeater's copy"
else
  fail "qml: LlamaServer.qml hands the model row the Repeater's modelData copy"
fi
# Review finding 5: a poll builds new arrays, and a Repeater whose model is a new array rebuilds
# every delegate. A count model that did not change keeps them (tst_model.qml shows both).
if grep -qF 'model: root.info && root.info.servers ? root.info.servers.length : 0' -- "$root/Panel.qml" \
  && grep -qF 'model: root.router && root.ready ? root.mine.length : 0' -- "$root/LlamaServer.qml"; then
  pass "qml: both Repeaters take a count, so a poll with the same number of rows keeps them"
else
  fail "qml: a Repeater takes a fresh array as its model and is rebuilt on every poll"
fi
# Review findings 6-9: the widget goes through the Model.js functions tst_model.qml tests
if grep -qF 'root.gpu = Model.gpuAfter(v)' -- "$root/BarWidget.qml" \
  && ! grep -qE 'root\.gpu = (v|root\.info)\.gpu' -- "$root/BarWidget.qml"; then
  pass "qml: every answer sets the GPU sample through Model.gpuAfter (finding 6)"
else
  fail "qml: BarWidget.qml keeps a GPU sample past a bar poll"
fi
if grep -qF 'visible: !root.locked && Model.canUnload(modelBlock.m)' -- "$root/LlamaServer.qml"; then
  pass "qml: the unload chip follows Model.canUnload, sleeping models included (finding 7)"
else
  fail "qml: LlamaServer.qml offers unload only for loaded and loading models"
fi
if grep -qF 'var s = Model.demoState(root.demo)' -- "$root/BarWidget.qml" \
  && ! grep -qF 'if (root.demo === "") return' -- "$root/BarWidget.qml"; then
  pass "qml: clearing demo clears the fixture state (finding 8)"
else
  fail "qml: BarWidget.qml leaves the fixture state in place when demo is cleared"
fi
if grep -qF 'readonly property string dir: Model.localPath(Qt.resolvedUrl(".").toString())' -- "$root/BarWidget.qml" \
  && grep -qF 'root.dir === "" ?' -- "$root/BarWidget.qml"; then
  pass "qml: the plugin folder is a decoded local path, and an unusable one is a config error (finding 9)"
else
  fail "qml: BarWidget.qml uses the plugin folder URL undecoded"
fi
# PR 5 review R2-1: a router's restart may load its startup models, so ctl() asks the guard first
if grep -qF 'var why = Model.restartBlocked(root.info, port, root.roles, Date.now(), root.infoAt, 2 * pollTimer.interval)' -- "$root/BarWidget.qml"; then
  pass "qml: restart goes through Model.restartBlocked on a fresh status (R2-1)"
else
  fail "qml: BarWidget.qml restarts a router without the swap guard"
fi
# PR 5 review R2-7: a demo change also clears the selection and the age of the last answer
if grep -qF 'root.selected = s.selected' -- "$root/BarWidget.qml" \
  && grep -qF 'root.infoAt = s.infoAt' -- "$root/BarWidget.qml"; then
  pass "qml: a demo change clears the selected model and infoAt (R2-7)"
else
  fail "qml: BarWidget.qml keeps the selected model or infoAt across a demo change"
fi
# PR 5 review R2-6: the placeholder row (key "") never matches the default selection ("")
if grep -qF 'modelBlock.m.key !== "" && modelBlock.m.key === root.selectedKey' -- "$root/LlamaServer.qml"; then
  pass "qml: the placeholder row is never drawn as the selected model (R2-6)"
else
  fail "qml: LlamaServer.qml can draw the placeholder row as selected"
fi
# Issue 3: a click dropped because the rows moved says so, on every chip that has a row's key
expect "qml: each chip with a row's key flashes when its click is dropped (chips with a key / with the flash)" \
  "$(grep -cE '^ +key: modelBlock\.m\.key$' "$root/LlamaServer.qml")/$(grep -cE '^ +onDropped: root\.host\.setFlash\(Model\.LIST_CHANGED\)$' "$root/LlamaServer.qml")" "3/3"
# Issue 3 and PR 5 review 1: a status asked for with other ports or units is no status for a click,
# both the one already there and the one a running poll still brings, and moves no switch on
expect "qml: changed ports or units void the last status and the running poll's" \
  "$(grep -cxF -- '  readonly property string asking: portsArg + " " + unitsArg' "$root/BarWidget.qml")$(
    grep -cxF -- '  onAskingChanged: root.infoAt = 0' "$root/BarWidget.qml")$(
    grep -cxF -- '    infoProc.askedFor = root.asking' "$root/BarWidget.qml")$(
    grep -cxF -- '      var startedAt = Model.statusAt(infoProc.startedAt, infoProc.askedFor, root.asking)' "$root/BarWidget.qml")$(
    grep -cxF -- '    if (startedAt > 0) root.advanceSwap(now)' "$root/BarWidget.qml")/$(
    grep -cF -- 'infoProc.startedAt)' "$root/BarWidget.qml")" "11111/0"

# ---- README: the programs the plugin runs (issue 4) ----
# programs <file>...: every program those files name by its /usr/bin path
programs() { grep -ohE '/usr/bin/[a-z0-9-]+' -- "$@" | sort -u; }
# unnamed <text>: the programs on stdin that the text does not show as `name`, `name arguments` or
# `/usr/bin/name`
unnamed() {
  local prog
  while IFS= read -r prog; do
    prog=${prog##*/}
    grep -qE -- "\`(/usr/bin/)?$prog[\` ]" <<<"$1" || printf '%s ' "$prog"
  done
}
requirements=$(sed -n '/^## Requirements$/,/^## Install$/p' "$root/README.md")
processes=$(sed -n '/^- Processes:/,/^$/p' "$root/README.md")
all=$(programs "$root"/bin/*.sh "$root"/*.qml "$root/Model.js")
# control: the lists and the two parts of the README were found, and a missing name is reported
expect "readme: the check sees the programs, and reports one that is missing" \
  "$(grep -cxE '/usr/bin/(curl|grep|wl-copy|xdg-open)' <<<"$all")/$(unnamed "$requirements" <<<"/usr/bin/nosuch")/$(unnamed "$processes" <<<"/usr/bin/curl")" \
  "4/nosuch /"
expect "readme: Requirements names every program the plugin runs" "$(unnamed "$requirements" <<<"$all")" ""
# what the widget itself runs: not llama-report.sh, and bash and the four terminals go without saying
expect "readme: Processes names every program the widget runs" \
  "$(programs "$root"/bin/llama-{info,ctl,term}.sh "$root"/*.qml "$root/Model.js" \
    | grep -vxE '/usr/bin/(bash|ghostty|alacritty|kitty|foot)' | unnamed "$processes")" ""

# ---- llama-report.sh: per-request history from the journal (fixture on stdin, no journal read) ----
report="$root/bin/llama-report.sh"
fixture="$here/fixtures/journal-report.jsonl"
# The units after "-" (PR 7 review R1-3: stdin mode used to fix its own test-only units)
RU=motri-llama-server-18080,milos-llama-server-18081,llama
out=$(TZ=UTC /usr/bin/bash "$report" 7d json - "$RU" <"$fixture" 2>/dev/null)
Q='.rows[] | select(.unit == "motri-llama-server-18080")'
I='.rows[] | select(.model == "inkling-mini")'
check "report: schema, period and four rows (day, unit, model)" \
  '.v == 1 and .since == "7d" and (.rows | length) == 4' "$out"
check "report: single server named by its model file, day in the local zone" \
  "[$Q] | length == 1 and .[0].model == \"Qwen4-35B-A3B-Q4_K_M\" and .[0].day == \"2026-12-05\"" "$out"
check "report: finished requests counted; a request without a release line is unfinished" \
  "($Q | .requests) == 3 and .unfinished == 1" "$out"
check "report: generation speed over requests with at least 10 generated tokens" \
  "($Q | .gen_tps_p50) == 10 and ($Q | .gen_tps_p05) == 10 and ($Q | .gen_timed) == 2" "$out"
check "report: prompt speed over prompts of at least 100 tokens" "($Q | .prompt_tps_p50) == 200" "$out"
check "report: prompt sizes, context peak, truncated and generated totals" \
  "($Q | .prompt_tokens_p50) == 100 and ($Q | .prompt_tokens_max) == 200 and ($Q | .ctx_max) == 386 and ($Q | .truncated) == 1 and ($Q | .gen_tokens) == 82" "$out"
check "report: request duration p50 and p95, busy seconds" \
  "($Q | .total_ms_p50) == 3000 and ($Q | .total_ms_p95) == 4500 and ($Q | .busy_s) == 7.65" "$out"
check "report: the rate is the one the server printed (9.80), not tokens / time (10)" \
  "[$I] | .[0].gen_tps_p50 == 9.8" "$out"
check "report: router child lines are tied to the model by the spawn line" \
  "[$I] | length == 1 and .[0].unit == \"llama\" and .[0].requests == 1 and .[0].prompt_tps_p50 == null and .[0].ctx_max == 73" "$out"
check "report: a reused port and task id belong to the model spawned last, on its own day" \
  '[.rows[] | select(.model == "other-model")] | length == 1 and .[0].day == "2026-12-06" and .[0].requests == 1 and .[0].gen_tps_p50 == 50' "$out"
check "report: a spawn line with a hostile name gives the model \"unknown\"" \
  '[.rows[] | select(.model == "unknown")] | length == 1 and .[0].requests == 1 and .[0].total_ms_p50 == null' "$out"
check "report: warnings and errors counted by class, text never copied" \
  '(.warnings | length) == 1 and .warnings[0].count == 2 and .warnings[0].what == "srv operator()" and .warnings[0].unit == "motri-llama-server-18080" and (.errors | length) == 1 and .errors[0].what == "srv send_error" and .errors[0].count == 1' "$out"
check "report: unit failures from systemd counted" '.unitFailures == 1' "$out"
check "report: no markup characters anywhere" 'tostring | test("[<>&]") | not' "$out"
# Review finding 1 (2026-12-10): on a real journal systemd's "Failed with result" line comes from the
# user manager, so _SYSTEMD_USER_UNIT is "init.scope" and only USER_UNIT names the unit. A failure
# of a unit that was not asked for (here an app scope) is not counted. The manager's other lines
# about the unit (stdin skips journalctl's --grep, so they reach the parser here) count as nothing.
out=$(printf '%s\n' \
  '{"_SYSTEMD_USER_UNIT":"init.scope","USER_UNIT":"llama.service","MESSAGE":"llama.service: Main process exited, code=exited, status=1/FAILURE","_PID":"1126","__REALTIME_TIMESTAMP":"1796472500000000"}' \
  '{"_SYSTEMD_USER_UNIT":"init.scope","USER_UNIT":"llama.service","MESSAGE":"llama.service: Failed with result '"'"'exit-code'"'"'.","_PID":"1126","__REALTIME_TIMESTAMP":"1796472500000000"}' \
  '{"_SYSTEMD_USER_UNIT":"init.scope","USER_UNIT":"llama.service","MESSAGE":"llama.service: Consumed 1min 2.5s CPU time, 9.1G memory peak.","_PID":"1126","__REALTIME_TIMESTAMP":"1796472500000000"}' \
  '{"_SYSTEMD_USER_UNIT":"init.scope","USER_UNIT":"app-x-1.scope","MESSAGE":"app-x-1.scope: Failed with result '"'"'timeout'"'"'.","_PID":"1126","__REALTIME_TIMESTAMP":"1796472500000000"}' |
  TZ=UTC /usr/bin/bash "$report" 7d json - 2>/dev/null)
check "report: a unit failure logged by the user manager (init.scope) counts for its USER_UNIT" \
  '.v == 1 and .unitFailures == 1' "$out"
check "report: the manager's other lines about the unit add no rows, warnings, errors or open requests" \
  '.rows == [] and .warnings == [] and .errors == [] and .unfinished == 0' "$out"
txt=$(TZ=UTC /usr/bin/bash "$report" 7d text - "$RU" <"$fixture" 2>/dev/null)
if printf '%s\n' "$txt" | grep -qE '^2026-12-05 +Qwen4-35B-A3B-Q4_K_M +3 ' \
  && printf '%s\n' "$txt" | grep -qF 'unfinished requests: 1' && ! printf '%s' "$txt" | grep -q '[<>&]'; then
  pass "report: text table has the row, the unfinished count and no markup"
else
  fail "report: text table"
  printf '     %s\n' "$(printf '%s' "$txt" | head -c 600)"
fi
out=$(TZ=UTC /usr/bin/bash "$report" 7d json - </dev/null 2>/dev/null)
check "report: an empty journal gives an empty report, not an error" \
  '.v == 1 and .rows == [] and .unfinished == 0 and .warnings == [] and .errors == [] and .unitFailures == 0' "$out"
# Review finding 2 (2026-12-10): input over the 64 MiB cap gives the documented report with
# capped: true, not {"error": "report failed"} (the cut used to end the pipeline with SIGPIPE).
capline='{"MESSAGE":"'$(printf 'x%.0s' {1..1000})'"}'
out=$(/usr/bin/yes -- "$capline" | /usr/bin/head -c 70000000 | TZ=UTC /usr/bin/bash "$report" 7d json - 2>/dev/null)
check "report: input over 64 MiB gives the report with capped: true" \
  '.v == 1 and .capped == true and .rows == [] and .unitFailures == 0' "$out"
txt=$(/usr/bin/yes -- "$capline" | /usr/bin/head -c 70000000 | TZ=UTC /usr/bin/bash "$report" 7d text - 2>/dev/null)
expect "report: the text report says the input was capped" \
  "$(printf '%s\n' "$txt" | grep -cxF 'INPUT CAPPED at 64 MiB: this report is incomplete')" 1
for bad in "" "7" "7w" "1000d" "0d" "today;id" "-1h" "1h 2h"; do
  out=$(/usr/bin/bash "$report" "$bad" json - </dev/null 2>/dev/null)
  check "report: bad period '${bad:0:16}' refused" '.error == "invalid period"' "$out"
done
out=$(/usr/bin/bash "$report" 1d xml - </dev/null 2>/dev/null)
check "report: bad format refused" '.error == "invalid format"' "$out"
for bad in "llama;id" "other" "llama,,llama" "motri-llama-server-0" "motri-llama-server-99999999" \
  "milos-llama-server-0" "milos-llama-server-99999999" "motri-llama-server-" "motri-server-1" "llama,llama" \
  "motri-llama-server-01808" "milos-llama-server-01808"; do
  out=$(/usr/bin/bash "$report" 1d json "$bad" </dev/null 2>/dev/null)
  check "report: bad units '${bad:0:28}' refused" '.error == "invalid units"' "$out"
done
# 3.0.0: the widget's unit is motri-llama-server-<port>; the 2.x name milos-llama-server-<port>
# stays accepted so the history of a server started by 2.x can still be read. Offline: the stdin
# units name both prefixes, and a 2.x server's request gives its own row.
out=$(printf '%s\n' \
  '{"MESSAGE":"0.00.869.454 I srv    load_model: loading model '"'"'/home/x/models/old-model.gguf'"'"'","_PID":"700","__REALTIME_TIMESTAMP":"1796472000000000","_SYSTEMD_USER_UNIT":"milos-llama-server-18081.service"}' \
  '{"MESSAGE":"1.00.000.001 I slot print_timing: id  0 | task 1 |        eval time =    2000.00 ms /    40 tokens (   50.00 ms per token,    20.00 tokens per second)","_PID":"700","__REALTIME_TIMESTAMP":"1796472060000001","_SYSTEMD_USER_UNIT":"milos-llama-server-18081.service"}' \
  '{"MESSAGE":"1.00.000.004 I slot      release: id  0 | task 1 | stop processing: n_tokens = 240, truncated = 0","_PID":"700","__REALTIME_TIMESTAMP":"1796472060000003","_SYSTEMD_USER_UNIT":"milos-llama-server-18081.service"}' |
  TZ=UTC /usr/bin/bash "$report" 7d json - "$RU" 2>/dev/null)
check "report: stdin mode reads the units that follow \"-\" (3.0.0 and 2.x prefix)" \
  '.v == 1 and .units == ["motri-llama-server-18080","milos-llama-server-18081","llama"]' "$out"
check "report: a 2.x unit's request history is read" \
  '[.rows[] | select(.unit == "milos-llama-server-18081")] | length == 1 and .[0].model == "old-model" and .[0].requests == 1 and .[0].gen_tps_p50 == 20' "$out"
# PR 7 review CR-3: the default units are the plugin's default `units` mapping (llama), in both modes
out=$(/usr/bin/bash "$report" 1d json - </dev/null 2>/dev/null)
check "report: stdin mode without units uses the default units" '.v == 1 and .units == ["llama"]' "$out"
out=$(/usr/bin/bash "$report" 1d json - "llama;id" </dev/null 2>/dev/null)
check "report: bad units after \"-\" refused" '.error == "invalid units"' "$out"
# PR 8 review R2-10: an empty units argument is refused, not taken for the default
out=$(/usr/bin/bash "$report" 1d json - "" </dev/null 2>/dev/null)
check "report: empty units after \"-\" refused" '.error == "invalid units"' "$out"
out=$(/usr/bin/bash "$report" 1d json "" </dev/null 2>/dev/null)
check "report: empty units refused" '.error == "invalid units"' "$out"
for args in "1d json llama extra" "1d json - llama extra" "1d json llama -"; do
  read -r -a argv <<<"$args"
  out=$(/usr/bin/bash "$report" "${argv[@]}" </dev/null 2>/dev/null)
  check "report: arguments '$args' refused" '.error == "invalid arguments"' "$out"
done

# PR 5 review CR-2 / R2-13: a journal read that fails is an error, never an empty report.
# journalctl --grep exits 1 both when nothing matches and when it fails; the helper tells them
# apart by the same read without --grep and without output (-n 0). The stubs stand in for
# journalctl (the report is sourced and JOURNALCTL replaced; nothing reads the real journal).
/usr/bin/mkdir -m 700 -- "$tmp/jr"
for stub in nomatch fail other lines slow partial slow2; do
  case $stub in
    nomatch) body='echo "$*" >>"${0%/*}/log"; case " $* " in *" --grep "*) exit 1 ;; esac; exit 0' ;;
    # PR 8 review R1-2: lines, then status 1 (a read that failed part-way); the plain read works
    partial) body='case " $* " in *" --grep "*) /usr/bin/cat -- "${0%/*}/fixture"; exit 1 ;; esac; exit 0' ;;
    # PR 8 review R1-7: status 1, then the plain read times out
    slow2) body='case " $* " in *" --grep "*) exit 1 ;; esac; exit 124' ;;
    fail) body='echo "$*" >>"${0%/*}/log"; exit 1' ;;
    other) body='echo "$*" >>"${0%/*}/log"; exit 3' ;;
    lines) body='echo "$*" >>"${0%/*}/log"; /usr/bin/cat -- "${0%/*}/fixture"' ;;
    slow) body='exit 124' ;;
  esac
  printf '#!/usr/bin/bash\n%s\n' "$body" >"$tmp/jr/$stub"
  /usr/bin/chmod 700 -- "$tmp/jr/$stub"
done
/usr/bin/cp -- "$fixture" "$tmp/jr/fixture"
report_stub() {
  : >"$tmp/jr/log"
  /usr/bin/env -i PATH=/usr/bin LC_ALL=C TZ=UTC /usr/bin/bash -c '. "$1"; JOURNALCTL=$2; shift 2; main "$@"' \
    _ "$report" "$tmp/jr/$1" "${@:2}" </dev/null 2>/dev/null
}
out=$(report_stub nomatch 1d json motri-llama-server-18080)
check "report: --grep found nothing and the plain read works -> an empty report" \
  '.v == 1 and .rows == [] and .unitFailures == 0 and .capped == false' "$out"
expect "report: that plain read has -n 0 and no --grep" \
  "$(grep -c -- ' -n 0 ' "$tmp/jr/log")/$(grep -c -- '--grep' "$tmp/jr/log")" "1/1"
out=$(report_stub fail 1d json motri-llama-server-18080)
check "report: a journal read that fails (status 1, plain read fails too) is an error" \
  '. == {"error": "journal read failed"}' "$out"
out=$(report_stub other 1d json motri-llama-server-18080)
check "report: a journal read with another failure status is an error" '. == {"error": "journal read failed"}' "$out"
out=$(report_stub slow 1d json motri-llama-server-18080)
check "report: a journal read that timed out says so" '. == {"error": "journal read timed out"}' "$out"
out=$(report_stub lines 7d json "$RU")
check "report: a journal read that works gives the rows" '.v == 1 and (.rows | length) == 4' "$out"
expect "report: the journal is read with the units and --grep" \
  "$(grep -cF -- '-u motri-llama-server-18080.service -u milos-llama-server-18081.service -u llama.service --grep' "$tmp/jr/log")" 1
expect "report: a working read needs no second read" "$(grep -c . "$tmp/jr/log")" 1
out=$(report_stub partial 7d json "$RU")
check "report: lines and then status 1 is a failed read, not a short report" '. == {"error": "journal read failed"}' "$out"
out=$(report_stub slow2 1d json motri-llama-server-18080)
check "report: status 1 and a plain read that times out says timed out" '. == {"error": "journal read timed out"}' "$out"
# PR 7 review CR-3, PR 8 review R1-8: without units the journal is read for llama.service
out=$(report_stub nomatch 1d json)
expect "report: the journal mode's default unit is llama" \
  "$(grep -c -- '-u llama.service --grep' "$tmp/jr/log")/$(grep -c -- ' -u ' "$tmp/jr/log")" "1/2"
/usr/bin/rm -f -- "$tmp/jr/nomatch" "$tmp/jr/fail" "$tmp/jr/other" "$tmp/jr/lines" "$tmp/jr/slow" "$tmp/jr/fixture" \
  "$tmp/jr/log" "$tmp/jr/partial" "$tmp/jr/slow2"
/usr/bin/rmdir -- "$tmp/jr"

echo
if [ "$fails" -eq 0 ]; then
  echo "all checks passed ($checks checks)"
else
  echo "$fails of $checks check(s) failed"
fi
[ "$fails" -eq 0 ]
