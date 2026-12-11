#!/usr/bin/bash
# Motri helper: read-only status of up to four local llama-servers, printed as one small
# JSON object (schema v3).
#
# Usage: llama-info.sh <ports> [bar|props|full] [<units>]     (a fourth argument is refused)
#   <ports>  comma-separated integers 1-65535, at most 4 after duplicates are dropped, e.g. 8080,9931
#   <units>  optional port=unit pairs for servers that have a real systemd user unit file, e.g.
#            9931=llama; a unit name must match ^llama[A-Za-z0-9_-]{0,59}$. A port not listed uses
#            the widget's transient unit motri-llama-server-<port> (built here, not from input)
#   bar      per port: /health, /props (role and model name), then for a single-model server
#            /metrics and /slots, for a router GET /models and, for each model whose status is
#            "loaded", /slots and /metrics with ?model=<id>&autoload=false (cheap, polled by the bar)
#   props    bar plus /props?model=<id>&autoload=false for each loaded router model
#   full     props plus the first NVIDIA GPU (polled while the panel is open)
#
# Router rule: a GET with ?model=<id> makes llama-server's router LOAD that model unless
# autoload=false is present. Every per-model request here carries autoload=false, and only models
# the router reports as "loaded" are asked about (never sleeping, loading or unknown ones), so this
# helper never causes a model load.
#
# Unknown stays unknown (the widget's swap guard relies on it):
# - /props not answering 200 with a JSON object: role null, propsState says why, and nothing else
#   is asked on that port (a router answers 400 to /slots and /metrics without a model);
# - a single server whose /props says is_sleeping: no /slots (it is not exempt from waking a
#   sleeping server; /health, /props, /models and /metrics are);
# - modelsState is "ok" only when /models answered 200 with a "data" array; modelsTotal is the
#   router's own count (before the cap of 16 and before dropping ids outside the ident rule);
#   models that hold the GPU or have an unknown status are listed first, and modelsOmitted counts
#   the entries left out ({count, holding, unknown}); a status outside the known set is "unknown";
# - a port not asked because the shared HTTP budget ran out is "skipped", a real timeout "timeout";
# - unit states come from one systemctl show; when it fails (even after printing some), every
#   state is "unknown" and "unwatched" is null. An answer cut at 8 KiB, or with no unit in it, is
#   not trusted either.
#
# unwatched: the widget's own units (motri-llama-server-<port>, and 2.x milos-llama-server-<port>)
# that run, start, reload, refresh or stop on a port not in <ports> (or on one in it, under the name the
# poll does not read for that port), as [{port, unit, state}] by port, at most 8 (a unit whose number is not a port, 0 or over 65535, cannot listen and is left out).
# Such a server may hold the GPU where the widget cannot see it; the widget refuses starts, loads
# and router or transient restarts while the list is not empty or not known (null).
#
# Safety, following the Omarchy plugin marketplace review rules (see README.md, "Security"):
# - loopback only (http://127.0.0.1:<port>), fixed paths, http only, no redirects, proxies ignored;
# - every response is capped at the producer (curl --max-filesize plus head -c); an overflow is a
#   failure, never a silent truncation;
# - HTTP status codes are read, not folded: 503 on /health is "loading", 401/403 is "auth",
#   501 is "disabled", any other answer on /health is "foreign" (not a llama-server);
# - absolute tool paths, a fixed PATH, and LC_ALL=C so ${#var} counts bytes;
# - every value is re-shaped by jq into a closed schema: finite numbers in range, short strings
#   without control or bidi characters, identifiers from an allowlisted alphabet.
# Bad arguments print {"error": "..."} with exit status 0, so the widget always receives JSON.
#
# Time bound: the HTTP budget of 10 s starts AFTER the one systemctl show (<= 3 s: timeout 2 s plus
# 1 s kill grace) and the one ss call (<= 3 s), so neither can use it up. Inside it each curl gets at
# most 2 s and never more than what is left; a call with under 0.25 s left is not sent (status
# "skipped" for /health). The clock is /proc/uptime (monotonic), so a wall-clock step cannot
# stretch or empty the budget. After the budget: jq on the last answers (measured 0.015 s for a
# 2 MiB body) and nvidia-smi (full only, <= 4 s). Worst case 3 + 3 + 10 + 4 = 20 s plus well under
# 1 s of jq and process start-up, so about 21 s: under the widget's outer deadline of 25 s, which
# sends SIGTERM and then SIGKILL 2 s later.

set -uo pipefail
export LC_ALL=C
export PATH=/usr/bin
exec 2>/dev/null

readonly JQ=/usr/bin/jq
readonly CURL=/usr/bin/curl
readonly HEAD=/usr/bin/head
readonly TIMEOUT=/usr/bin/timeout
readonly UNIT_RE='^llama[A-Za-z0-9_-]{0,59}$'
readonly OWN_RE='^((motri|milos)-llama-server-([0-9]{1,5}))\.service$'
readonly MAX_UNWATCHED=8
# The tests source this file and replace SYSTEMCTL with a stub before they call main
SYSTEMCTL=/usr/bin/systemctl
readonly BUDGET_MS=10000
readonly SKIPPED=250         # fetch status: not sent, the shared budget ran out (no curl status)
readonly MAX_MODELS=16       # models listed per router
readonly MAX_DETAILED=4      # loaded models per router asked for slots, metrics and props

# Shared jq definitions: the closed schema every value has to fit.
readonly JQ_DEFS='
  def num: if type == "number" and (isinfinite | not) and (isnan | not) and . >= 0 and . < 1e15
           then . else null end;
  def signed: if type == "number" and (isinfinite | not) and (isnan | not) and . >= -1 and . < 1e15
              then . else null end;
  def txt($n): if type == "string"
               then gsub("[[:cntrl:]​-‏‪-‮⁦-⁩]"; "") | .[0:$n]
               else null end;
  def ident: if type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._:/+-]{0,127}$") then . else null end;
  def build: if type == "string" and test("^[A-Za-z0-9._-]{1,64}$") then . else null end;
'

# Prometheus text from /metrics -> allowlisted finite values
readonly JQ_METRICS='
  [inputs
   | select(test("^llamacpp:[a-z_]{1,64} [0-9.eE+-]{1,32}$"))
   | split(" ")
   | {key: (.[0] | ltrimstr("llamacpp:")), value: (.[1] | (tonumber? // null) | num)}
   | select(.value != null)
   | select(.key | IN("prompt_tokens_total", "prompt_seconds_total", "prompt_tokens_seconds",
                      "tokens_predicted_total", "tokens_predicted_seconds_total",
                      "predicted_tokens_seconds", "requests_processing", "requests_deferred",
                      "n_tokens_max", "n_decode_total"))]
  | from_entries'

# /slots -> at most 16 typed slots. b12977 sends next_token as an array of one object (the README
# shows an object): take both
readonly JQ_SLOTS='
  if type == "array" then
    [.[0:16][] | select(type == "object") | {
      id: (.id | num),
      task: (.id_task | signed),
      n_ctx: (.n_ctx | num),
      processing: (.is_processing == true),
      n_decoded: (.next_token | if type == "array" then .[0] else . end
                  | if type == "object" then (.n_decoded | num) else null end),
      n_remain: (.next_token | if type == "array" then .[0] else . end
                 | if type == "object" then (.n_remain | signed) else null end)
    }]
  else null end'

# /props -> model facts (the chat template alone can be tens of KiB, so it is never kept)
readonly JQ_PROPS='
  if type == "object" then {
    alias: (.model_alias | ident),
    file: (.model_path | if type == "string" then (split("/") | last | ident) else null end),
    n_ctx: (.default_generation_settings.n_ctx | num),
    total_slots: (.total_slots | num),
    build: (.build_info | build),
    sleeping: (.is_sleeping == true),
    vision: (.modalities.vision == true),
    audio: (.modalities.audio == true),
    reasoning: (.chat_template_caps.reasoning_effort_levels
                | if type == "array"
                  then [.[0:8][] | select(type == "string" and test("^[a-z_]{1,16}$"))]
                  else [] end)
  } else null end'

# GET /models of a router -> {total, list, omitted}: total is the router's own count of entries;
# list holds at most MAX_MODELS entries with an id that passes ident (first occurrence of each id),
# a status outside the closed set kept as "unknown". The models that hold the GPU (loaded,
# loading, sleeping) or whose status is unknown are taken first, the rest fill the list up, and
# the list keeps the router's order. omitted counts every entry left out (past the cap, a bad id,
# not an object, a duplicate) and how many of those hold the GPU or have an unknown status: the
# swap guard needs those to be zero. No output (the list is not known) unless the answer is an
# object with a "data" array.
readonly JQ_MODELS='
  def holds: IN("loaded", "loading", "sleeping");
  if type == "object" and (.data | type) == "array" then .data else empty end
  | . as $d
  | [range(0; $d | length) as $i | $d[$i] as $e
     | if ($e | type) == "object" then
         ($e.status | if type == "object" then . else {} end) as $s
         | {i: $i, id: ($e.id | ident),
            status: ($s.value | if type == "string" and IN("unloaded", "loading", "loaded",
                       "sleeping", "downloading", "incomplete") then . else "unknown" end),
            failed: ($s.failed == true),
            exitCode: ($s.exit_code | if type == "number" and . == floor and . >= -255
                         and . <= 255 then . else null end)}
       else {i: $i, id: null, status: "unknown"} end] as $all
  | (reduce $all[] as $x ({seen: {}, ok: []};
       if $x.id == null or .seen[$x.id] == true then . else .seen[$x.id] = true | .ok += [$x] end)).ok as $valid
  | ($valid | map(select(.status | holds or . == "unknown"))) as $first
  | ($valid | map(select(.status | (holds or . == "unknown") | not))) as $rest
  | ($first[0:$max] + $rest[0:([$max - ($first | length), 0] | max)] | sort_by(.i)) as $list
  | ($list | map(.i)) as $listed
  | ($all | map(select(.i | IN($listed[]) | not))) as $left
  | {total: ($d | length),
     list: [$list[] | {id, status, failed, exitCode}],
     omitted: {count: ($left | length),
               holding: ($left | map(select(.status | holds)) | length),
               unknown: ($left | map(select(.status == "unknown")) | length)}}'

fail_json() {
  "$JQ" -n -c --arg e "$1" '{error: $e}'
  exit 0
}

main() {
# ---- arguments ----
[ "$#" -le 3 ] || fail_json "invalid arguments"
ports_arg=${1:-}
mode=${2:-bar}
units_arg=${3:-}

[ "${#ports_arg}" -le 64 ] && [[ $ports_arg =~ ^[0-9]{1,5}(,[0-9]{1,5})*$ ]] || fail_json "invalid ports"
PORTS=()
IFS=, read -r -a parts <<<"$ports_arg"
for p in "${parts[@]}"; do
  p=$((10#$p))
  { [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; } || fail_json "invalid ports"
  dup=0
  for q in "${PORTS[@]}"; do [ "$q" -eq "$p" ] && dup=1; done
  [ "$dup" -eq 1 ] || PORTS+=("$p")
done
[ "${#PORTS[@]}" -ge 1 ] && [ "${#PORTS[@]}" -le 4 ] || fail_json "invalid ports"

case $mode in bar | props | full) ;; *) fail_json "invalid mode" ;; esac

declare -A UNITS=()
if [ -n "$units_arg" ]; then
  [ "${#units_arg}" -le 512 ] || fail_json "invalid units"
  [[ $units_arg =~ ^[0-9]{1,5}=[A-Za-z0-9_-]{1,64}(,[0-9]{1,5}=[A-Za-z0-9_-]{1,64})*$ ]] ||
    fail_json "invalid units"
  IFS=, read -r -a parts <<<"$units_arg"
  for e in "${parts[@]}"; do
    k=$((10#${e%%=*}))
    v=${e#*=}
    { [ "$k" -ge 1 ] && [ "$k" -le 65535 ]; } || fail_json "invalid units"
    [[ $v =~ $UNIT_RE ]] || fail_json "invalid units"
    [ -z "${UNITS[$k]+x}" ] || fail_json "invalid units"
    UNITS[$k]=$v
  done
fi

# ---- time budget for HTTP calls (DEADLINE is set after the systemctl and ss calls below) ----
# now_ms: NOW = milliseconds since boot from /proc/uptime (monotonic, 10 ms steps, no fork);
# status 1 when it cannot be read
now_ms() {
  local up _
  read -r up _ </proc/uptime || return 1
  [[ $up =~ ^([0-9]{1,12})\.([0-9]{2})$ ]] || return 1
  NOW=$((10#${BASH_REMATCH[1]} * 1000 + 10#${BASH_REMATCH[2]} * 10))
}
DEADLINE=0

# fetch <path> <max-bytes>: GET $BASE<path>; sets BODY and CODE (the HTTP status). Returns 0 when
# the server answered and the body fits in max-bytes, 63 on overflow or a malformed answer,
# SKIPPED (250) when the request was not sent because the shared budget ran out (or the clock is
# unreadable), otherwise curl's exit status (7 = connection refused, 28 = curl's own timeout).
# The status code travels after the body as "\nNNN"; the cap of max+5 bytes leaves room for it,
# so a body longer than max always fails.
fetch() {
  local path=$1 max=$2 out rc rem mt
  BODY=''
  CODE=0
  now_ms || return "$SKIPPED"
  rem=$((DEADLINE - NOW))
  [ "$rem" -ge 250 ] || return "$SKIPPED"
  [ "$rem" -le 2000 ] || rem=2000
  printf -v mt '%d.%03d' $((rem / 1000)) $((rem % 1000))
  out=$("$CURL" -q -sS --max-time "$mt" --connect-timeout 1 --max-filesize "$max" \
    --noproxy '*' --proto '=http' -w '\n%{http_code}' -- "$BASE$path" | "$HEAD" -c $((max + 5)))
  rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  CODE=${out##*$'\n'}
  BODY=${out%$'\n'*}
  case $CODE in [1-5][0-9][0-9]) ;; *) CODE=0; BODY=''; return 63 ;; esac
  [ "${#BODY}" -le "$max" ] || { BODY=''; return 63; }
  return 0
}

# endpoint_state <fetch status>: ok | auth | disabled | unavailable, from fetch's status and CODE
endpoint_state() {
  [ "$1" -eq 0 ] || { echo unavailable; return; }
  case $CODE in
    200) echo ok ;;
    401 | 403) echo auth ;;
    501) echo disabled ;;
    *) echo unavailable ;;
  esac
}

# get_metrics <query>, get_slots <query>, get_props <query>: set M_STATE/M_JSON, S_STATE/S_JSON,
# P_JSON for the endpoint with the given query string ("" or "?model=...&autoload=false")
get_metrics() {
  M_JSON=null
  fetch "/metrics$1" 65536
  M_STATE=$(endpoint_state $?)
  if [ "$M_STATE" = ok ]; then
    M_JSON=$(printf '%s\n' "$BODY" | "$JQ" -R -n -c "$JQ_DEFS$JQ_METRICS")
    [ -n "$M_JSON" ] || { M_JSON=null; M_STATE=unavailable; }
  fi
}

get_slots() {
  S_JSON=null
  fetch "/slots$1" 1048576
  S_STATE=$(endpoint_state $?)
  if [ "$S_STATE" = ok ]; then
    S_JSON=$(printf '%s' "$BODY" | "$JQ" -c "$JQ_DEFS$JQ_SLOTS")
    { [ -n "$S_JSON" ] && [ "$S_JSON" != null ]; } || { S_JSON=null; S_STATE=unavailable; }
  fi
}

get_props() {
  P_JSON=null
  fetch "/props$1" 2097152 && [ "$CODE" = 200 ] && P_JSON=$(printf '%s' "$BODY" | "$JQ" -c "$JQ_DEFS$JQ_PROPS")
  [ -n "$P_JSON" ] || P_JSON=null
}

# ---- systemd user units: one call for every port ----
declare -A UNIT_NAME=() UNIT_KIND=() UNIT_STATE=()
names=()
for p in "${PORTS[@]}"; do
  if [ -n "${UNITS[$p]+x}" ]; then
    UNIT_NAME[$p]=${UNITS[$p]}
    UNIT_KIND[$p]=service
  else
    UNIT_NAME[$p]=motri-llama-server-$p
    UNIT_KIND[$p]=transient
  fi
  names+=("${UNIT_NAME[$p]}.service")
done
# The patterns add the loaded widget units of every port; the last line carries the status of the
# pipeline (pipefail), so states printed before a failure are not trusted. An answer over 8 KiB is
# cut, and a cut answer is not trusted either (systemctl may have written it all before head
# stopped reading, so the pipeline alone can still report success).
declare -A STATE_OF=() WATCHED_PORT=()
for p in "${PORTS[@]}"; do WATCHED_PORT[$p]=1; done
id=''
st=''
sysrc=1
while IFS= read -r line; do
  case $line in
    Id=*) id=${line#Id=} ;;
    ActiveState=*) st=${line#ActiveState=} ;;
    '#rc='*) sysrc=${line#'#rc='} ;;
    '')
      [ -n "$id" ] && STATE_OF[$id]=$st
      id=''
      st=''
      ;;
  esac
done < <(out=$("$TIMEOUT" -k 1 2 "$SYSTEMCTL" --user show --property=Id,ActiveState -- "${names[@]}" \
    'motri-llama-server-*.service' 'milos-llama-server-*.service' | "$HEAD" -c 8193
  echo "#rc=$?")
  r=${out##*#rc=}
  out=${out%#rc=*}
  [ "${#out}" -le 8192 ] || r=99
  printf '%s\n\n#rc=%s\n' "$out" "$r")
# A watched port's own unit is in the poll itself: a widget unit on another port, or under the
# other name on a watched port, is listed
unwatched=null
# The named units always print, so an answer without any unit is not trusted either
[ "${#STATE_OF[@]}" -gt 0 ] || sysrc=98
if [ "$sysrc" = 0 ]; then
  uw=''
  for id in "${!STATE_OF[@]}"; do
    [[ $id =~ $OWN_RE ]] || continue
    case ${STATE_OF[$id]} in active | activating | deactivating | reloading | refreshing) ;; *) continue ;; esac
    p=$((10#${BASH_REMATCH[3]}))
    { [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; } || continue
    # the port's own unit has its state in the poll; another name there may hold the GPU with the
    # port closed, and a switch, which stops the port's own unit, cannot stop it
    if [ -n "${WATCHED_PORT[$p]+x}" ] && [ "$id" = "${UNIT_NAME[$p]}.service" ]; then continue; fi
    uw+="$p ${BASH_REMATCH[1]} ${STATE_OF[$id]}"$'\n'
  done
  unwatched=$(printf '%s' "$uw" | "$JQ" -R -s -c --argjson max "$MAX_UNWATCHED" \
    '[split("\n")[] | select(. != "") | split(" ") | {port: (.[0] | tonumber), unit: .[1], state: .[2]}]
     | sort_by(.port, .unit) | .[:$max]')
  [ -n "$unwatched" ] || unwatched=null
else
  STATE_OF=()
fi
for p in "${PORTS[@]}"; do
  st=${STATE_OF[${UNIT_NAME[$p]}.service]:-}
  case $st in
    active | activating | deactivating | reloading | failed | inactive) ;;
    *) st=unknown ;;
  esac
  UNIT_STATE[$p]=$st
done

# ---- who listens: the systemd user service that owns the listening process, when readable ----
# ss -p lists only this user's own processes. The owner is taken from /proc/<pid>/cgroup and kept
# only when it is a .service of this user's manager with a plain name.
readonly CG_RE='^0::/user\.slice/user-([0-9]+)\.slice/user@([0-9]+)\.service/([a-z0-9_.-]+\.slice/)*([A-Za-z0-9][A-Za-z0-9_.@-]{0,63})\.service$'
declare -A OWNER=() SEEN=()
while IFS= read -r line; do
  read -r _ _ _ local_addr _ procs <<<"$line"
  lport=${local_addr##*:}
  [[ $lport =~ ^[0-9]{1,5}$ ]] || continue
  lport=$((10#$lport))
  [ -n "${UNIT_NAME[$lport]+x}" ] || continue
  [ -z "${SEEN[$lport]+x}" ] || continue
  [[ $procs =~ pid=([0-9]{1,9}), ]] || continue
  pid=${BASH_REMATCH[1]}
  SEEN[$lport]=1
  cg=$("$HEAD" -c 1024 -- "/proc/$pid/cgroup")
  if [[ $cg =~ $CG_RE ]] && [ "${BASH_REMATCH[1]}" = "$UID" ] && [ "${BASH_REMATCH[2]}" = "$UID" ]; then
    OWNER[$lport]=${BASH_REMATCH[4]}
  fi
done < <("$TIMEOUT" -k 1 2 /usr/bin/ss -Hltnp | "$HEAD" -c 65536)

# The HTTP budget starts only now, so a slow systemctl or ss cannot use it up (S-06). An unreadable
# clock leaves DEADLINE at 0: every request is then "skipped", never sent without a bound.
if now_ms; then
  DEADLINE=$((NOW + BUDGET_MS))
fi
readonly DEADLINE

# ---- one server ----
# probe <port>: prints the server's JSON object on one line
probe() {
  local port=$1 rc server role=null build=null props=null metrics=null slots=null
  local metrics_state=unavailable slots_state=unavailable models=null models_state=unavailable
  local props_state=unavailable sleeping=false
  local models_total=null models_omitted=null listing details id enc n q
  BASE="http://127.0.0.1:$port"

  # /health is public: 200 {"status":"ok"} when ready, 503 while loading
  fetch /health 4096
  rc=$?
  case $rc in
    0)
      case $CODE in
        200)
          if printf '%s' "$BODY" | "$JQ" -e 'type == "object" and .status == "ok"' >/dev/null; then
            server=ready
          else
            server=foreign
          fi
          ;;
        503) server=loading ;;
        *) server=foreign ;;
      esac
      ;;
    7) server=off ;;
    28) server=timeout ;;
    "$SKIPPED") server=skipped ;;
    *) server=error ;;
  esac

  if [ "$server" = ready ]; then
    # /props tells a router ("role":"router") from a single-model server, and names the model.
    # Only a 200 with a JSON object gives a role; anything else leaves role null (unknown).
    fetch /props 2097152
    props_state=$(endpoint_state $?)
    if [ "$props_state" = ok ]; then
      role=$(printf '%s' "$BODY" | "$JQ" -c 'if type == "object" then (if .role == "router" then "router" else "single" end) else empty end')
      if [ -n "$role" ]; then
        build=$(printf '%s' "$BODY" | "$JQ" -c "$JQ_DEFS"'.build_info | build')
        [ "$role" = '"router"' ] || props=$(printf '%s' "$BODY" | "$JQ" -c "$JQ_DEFS$JQ_PROPS")
      else
        props_state=unavailable
      fi
    fi
    [ -n "$role" ] || role=null
    [ -n "$build" ] || build=null
    [ -n "$props" ] || props=null
    [ "$props" = null ] || sleeping=$(printf '%s' "$props" | "$JQ" -c '.sleeping == true')

    if [ "$role" = '"router"' ]; then
      # ---- router: the model list, then only LOADED models, always with autoload=false ----
      models=[]
      fetch /models 262144
      models_state=$(endpoint_state $?)
      if [ "$models_state" = ok ]; then
        listing=$(printf '%s' "$BODY" | "$JQ" -c --argjson max "$MAX_MODELS" "$JQ_DEFS$JQ_MODELS")
        # 200 but not JSON, or no "data" array: the list is not known
        [ -n "$listing" ] || models_state=unavailable
        if [ -n "$listing" ]; then
          models_total=$(printf '%s' "$listing" | "$JQ" -c '.total')
          models_omitted=$(printf '%s' "$listing" | "$JQ" -c '.omitted')
          details='{}'
          n=0
          while IFS=$'\t' read -r id enc; do
            [ "$n" -lt "$MAX_DETAILED" ] || break
            n=$((n + 1))
            q="?model=$enc&autoload=false"
            get_slots "$q"
            get_metrics "$q"
            P_JSON=null
            [ "$mode" = bar ] || get_props "$q"
            details=$("$JQ" -n -c --argjson d "$details" --arg id "$id" \
              --arg ms "$M_STATE" --arg ss "$S_STATE" \
              --argjson m "$M_JSON" --argjson s "$S_JSON" --argjson p "$P_JSON" \
              '$d + {($id): {metricsState: $ms, slotsState: $ss, metrics: $m, slots: $s, props: $p}}')
          done < <(printf '%s' "$listing" | "$JQ" -r '.list[] | select(.status == "loaded") | [.id, (.id | @uri)] | @tsv')
          models=$(printf '%s' "$listing" | "$JQ" -c --argjson d "$details" '.list | map(. + ($d[.id] //
            {metricsState: "unavailable", slotsState: "unavailable", metrics: null, slots: null, props: null}))')
        fi
      fi
      [ -n "$models" ] || models=[]
      [ -n "$models_total" ] || models_total=null
      [ -n "$models_omitted" ] || models_omitted=null
    elif [ "$role" = '"single"' ]; then
      # ---- single-model server; /slots would wake a sleeping one, /metrics does not ----
      get_metrics ""
      metrics=$M_JSON
      metrics_state=$M_STATE
      if [ "$sleeping" != true ]; then
        get_slots ""
        slots=$S_JSON
        slots_state=$S_STATE
      fi
    fi
    # role null: nothing more is asked (it may be a router, which answers 400 without a model)
  fi

  "$JQ" -n -c \
    --argjson port "$port" --arg server "$server" --argjson role "$role" --argjson build "$build" \
    --arg unit "${UNIT_NAME[$port]}" --arg unitKind "${UNIT_KIND[$port]}" --arg unitState "${UNIT_STATE[$port]}" \
    --arg owner "${OWNER[$port]:-}" --argjson ownerSeen "$([ -n "${SEEN[$port]+x}" ] && echo true || echo false)" \
    --arg metricsState "$metrics_state" --arg slotsState "$slots_state" --arg propsState "$props_state" \
    --argjson metrics "$metrics" --argjson slots "$slots" --argjson props "$props" \
    --arg modelsState "$models_state" --argjson modelsTotal "$models_total" --argjson models "$models" \
    --argjson modelsOmitted "$models_omitted" \
    '{port: $port, server: $server, role: $role, build: $build, unit: $unit, unitKind: $unitKind,
      unitState: $unitState, owner: (if $owner == "" then null else $owner end), ownerSeen: $ownerSeen,
      propsState: $propsState, metricsState: $metricsState, slotsState: $slotsState, metrics: $metrics,
      slots: $slots, props: $props, modelsState: $modelsState, modelsTotal: $modelsTotal, models: $models,
      modelsOmitted: $modelsOmitted}'
}

servers=''
for p in "${PORTS[@]}"; do
  obj=$(probe "$p")
  [ -n "$obj" ] || obj=$("$JQ" -n -c --argjson port "$p" '{port: $port, server: "error"}')
  servers+=$obj$'\n'
done

# ---- first NVIDIA GPU (full mode only; works whether or not a server runs) ----
gpu=null
if [ "$mode" = full ] && [ -x /usr/bin/nvidia-smi ]; then
  out=$("$TIMEOUT" -k 1 3 /usr/bin/nvidia-smi \
    --query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw \
    --format=csv,noheader,nounits | "$HEAD" -c 4097)
  rc=$?
  if [ "$rc" -eq 0 ] && [ "${#out}" -le 4096 ]; then
    gpu=$(printf '%s\n' "$out" | "$HEAD" -n 1 | "$JQ" -R -c "$JQ_DEFS"'
      split(", ")
      | if length == 6 then {
          name: (.[0] | txt(64)),
          mem_used_mib: (.[1] | (tonumber? // null) | num),
          mem_total_mib: (.[2] | (tonumber? // null) | num),
          util_pct: (.[3] | (tonumber? // null) | num | if . != null and . <= 100 then . else null end),
          temp_c: (.[4] | (tonumber? // null) | num | if . != null and . <= 150 then . else null end),
          power_w: (.[5] | (tonumber? // null) | num | if . != null and . <= 2000 then . else null end)
        } else null end')
  fi
fi
[ -n "$gpu" ] || gpu=null

printf '%s' "$servers" | "$JQ" -s -c --arg mode "$mode" --argjson gpu "$gpu" --argjson unwatched "$unwatched" \
  '{v: 3, mode: $mode, servers: ., gpu: $gpu, unwatched: $unwatched}'
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
