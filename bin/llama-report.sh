#!/usr/bin/bash
# Motri helper: per-request history of the local llama-servers, read from the systemd user
# journal (read-only; nothing is sent to a server and nothing is written).
#
# Usage: llama-report.sh <period> [text|json] [<units>]
#        llama-report.sh <period> text|json - [<units>]
#   <period>  today | yesterday (since yesterday 00:00) | <N>h | <N>d   with N from 1 to 999
#   <units>   comma-separated systemd user units, at most 4: the widget's transient unit
#             motri-llama-server-<port>, its 2.x name milos-llama-server-<port> (to read the
#             history of a server started before 3.0.0), or a unit matching ^llama[A-Za-z0-9_-]{0,59}$.
#             Default: llama (the unit of the plugin's default `units` setting)
#   -         read `journalctl -o json` lines from stdin instead of the journal (a saved journal
#             export, or the tests' fixtures), for the units that follow it (default as above)
# Any other argument count or shape is refused.
#
# What llama-server b12977 logs for every finished request (checked in the journal, 2026-12-05):
#   slot print_timing: id N | task T | prompt eval time = X ms / N tokens (...)
#   slot print_timing: id N | task T |        eval time = X ms / N tokens (...)
#   slot print_timing: id N | task T |       total time = X ms / N tokens
#   slot      release: id N | task T | stop processing: n_tokens = N, truncated = 0|1
# A router's child instance logs into the router's unit with the prefix "[<child port>] ", and
# "load: spawning server instance with name=<model> on port <port>" ties that port to a model.
# A single server is named by its model file ("load_model: loading model '<path>'").
# Task ids restart with every process, so a request is keyed by unit, PID, child port and task,
# and it is closed by its release line.
#
# Report, one row per local day, unit and model:
#   requests           finished requests (a release line was seen)
#   gen_tps_p50/_p05   generation tokens/s, median and slowest 5 %, over the gen_timed requests
#                      that generated at least 10 tokens (nearest-rank percentiles). The rate is
#                      the one the server printed on the line (for generation it divides by
#                      tokens - 1), and only computed here when the line has none
#   prompt_tps_p50     prompt tokens/s over prompts of at least 100 new tokens
#   prompt_tokens_*    new (not cached) prompt tokens per request
#   ctx_max            largest context in use at the end of a request; truncated: how many were cut
#   total_ms_p50/_p95  request duration; busy_s: their sum
# Also: requests still open, warning and error lines counted by class (level, tag and function
# only, never the message text), and "Failed with result" lines from systemd.
#
# Limits, said plainly: a model whose start lies before the period is "unknown"; the numbers are
# what the server logged, so a request that never reached a release line has no row; "capped":
# true means the input was cut at 64 MiB and the report is incomplete.
#
# Safety, as for the other helpers: validated arguments, absolute tool paths, a fixed PATH,
# bounded input and time (journalctl gets 30 s, the second read below 10 s), and every value re-shaped by jq into a closed
# schema (numbers, dates, identifiers from an allowlisted alphabet). Bad arguments print
# {"error": "..."} with exit status 0. A journal read that fails prints {"error": "journal read
# failed"} (or "journal read timed out"), never an empty report: journalctl --grep exits 1 both
# when nothing matches and when it fails, so a status 1 counts as "nothing matched" only when no
# line came and the same read without --grep and without output (-n 0) succeeds.
#
# Run as a script, the tool paths below are fixed. The tests source this file and replace
# JOURNALCTL with a stub before they call main (the same seam as llama-term.sh).

set -uo pipefail
export LC_ALL=C
export PATH=/usr/bin
exec 2>/dev/null

readonly JQ=/usr/bin/jq
readonly HEAD=/usr/bin/head
readonly CAT=/usr/bin/cat
readonly TIMEOUT=/usr/bin/timeout
JOURNALCTL=/usr/bin/journalctl
readonly CAP=67108864
readonly UNIT_RE='^(llama[A-Za-z0-9_-]{0,59}|(motri|milos)-llama-server-([0-9]{1,5}))$'
readonly GREP='time = +[0-9.]+ ms / +[0-9]+ tokens|stop processing: n_tokens|spawning server instance with name=|load_model: loading model|^(\[[0-9]+\] )?[0-9.]+ [EW] |Failed with result'

die() {
  "$JQ" -n -c --arg e "$1" '{error: $e}'
  exit 0
}

main() {
[ "$#" -ge 1 ] && [ "$#" -le 4 ] || die "invalid arguments"
stdin=0
if [ "$#" -ge 3 ] && [ "$3" = "-" ]; then
  stdin=1
  units_arg=${4-llama}
else
  [ "$#" -le 3 ] || die "invalid arguments"
  units_arg=${3-llama}
fi

period=$1
format=${2:-text}

case "$period" in
today | yesterday) since=$period ;;
*)
  [[ "$period" =~ ^([1-9][0-9]{0,2})([hd])$ ]] || die "invalid period"
  since="-${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  ;;
esac
[ "$format" = "text" ] || [ "$format" = "json" ] || die "invalid format"

[[ "$units_arg" =~ ^[A-Za-z0-9_,-]{1,300}$ ]] || die "invalid units"
case "$units_arg" in ,* | *, | *,,*) die "invalid units" ;; esac
IFS=, read -r -a units <<<"$units_arg"
[ "${#units[@]}" -ge 1 ] && [ "${#units[@]}" -le 4 ] || die "invalid units"
unit_flags=()
seen=,
for u in "${units[@]}"; do
  [[ "$u" =~ $UNIT_RE ]] || die "invalid units"
  if [ -n "${BASH_REMATCH[3]}" ]; then
    port=$((10#${BASH_REMATCH[3]}))
    # A leading zero names no real unit (the widget writes the plain number), so it is refused.
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] && [ "${BASH_REMATCH[3]}" = "$port" ] || die "invalid units"
  fi
  case "$seen" in *",$u,"*) die "invalid units" ;; esac
  seen="$seen$u,"
  unit_flags+=(-u "$u.service")
done
units_json=$(printf '%s\n' "${units[@]}" | "$JQ" -R -n -c '[inputs]') || die "invalid units"

source_lines() {
  local rc
  if [ "$stdin" -eq 1 ]; then
    "$CAT"
    return
  fi
  "$TIMEOUT" -k 2 30 "$JOURNALCTL" --user --no-pager -o json \
    --output-fields=MESSAGE,_PID,_SYSTEMD_USER_UNIT,USER_UNIT \
    --since "$since" "${unit_flags[@]}" --grep "$GREP"
  rc=$?
  # Status 1: nothing matched, or the read failed. The same read without --grep and without
  # output tells them apart (it exits 0 when the journal can be read for these units). Status 1
  # stays 1 then, and the report counts it as "nothing matched" only when no line came: lines and
  # then status 1 are a read that failed part-way. A second read that fails keeps its own status
  # when it timed out, and is a failed read (2) otherwise.
  if [ "$rc" -eq 1 ]; then
    "$TIMEOUT" -k 2 10 "$JOURNALCTL" --user --no-pager -q -n 0 --since "$since" "${unit_flags[@]}" >/dev/null
    case $? in
      0) ;;
      124 | 137) rc=124 ;;
      *) rc=2 ;;
    esac
  fi
  return "$rc"
}

# The sentinel line carries the source's exit status; when it is missing the cap cut the input.
# After the cut the source dies of SIGPIPE, which pipefail would turn into a failed report, so
# the status is jq's own (the third command of the pipeline).
out=$({
  source_lines
  printf '\n{"__end":%d}\n' "$?"
} | "$HEAD" -c "$CAP" | "$JQ" -R -n -c --arg since "$period" --arg q "'" --argjson units "$units_json" '
  def cap(re): capture(re) // null;
  def pct(p): if length == 0 then null else sort | .[((p * length) | ceil) - 1] end;
  def r2: if . == null then null else (. * 100 | round) / 100 end;
  def bump(k): .[k] = ((.[k] // 0) + 1);
  def classes: to_entries
    | map({unit: (.key | split("\t")[0]), what: (.key | split("\t")[1]), count: .value})
    | sort_by(-.count, .unit, .what) | .[0:10];

  reduce (inputs | fromjson? | select(type == "object")) as $l
    ({names: {}, open: {}, done: [], warn: {}, err: {}, fail: 0, end: null, n: 0};
     (if ($l | keys) == ["__end"] then . else .n += 1 end)
     | if ($l | keys) == ["__end"] and ($l.__end | type) == "number" then .end = $l.__end
     elif ($l.MESSAGE | type) != "string" then .
     else
       # A unit logs as itself; the user manager logs about a unit ("Failed with result") as
       # init.scope, naming that unit in USER_UNIT only
       ((if ($l._SYSTEMD_USER_UNIT // "init.scope") == "init.scope" then $l.USER_UNIT // ""
         else $l._SYSTEMD_USER_UNIT end) | tostring | sub("\\.service$"; "")) as $unit
       | if ($units | index($unit)) == null then . else
           (($l._PID // "") | tostring | select(test("^[0-9]{1,10}$")) // "0") as $pid
           | ((($l.__REALTIME_TIMESTAMP // "0") | tostring | tonumber? // 0) / 1000000 | floor) as $ts
           | $l.MESSAGE[0:600] as $raw
           | ($raw | cap("^\\[(?<p>[0-9]{1,5})\\] (?<rest>.*)$") // {p: "", rest: $raw}) as $c
           | $c.rest as $m
           | ($unit + "|" + $pid + "|" + $c.p) as $inst
           | ($m | cap("\\| task (?<t>[0-9]{1,9}) \\| +(?<kind>prompt eval|eval|total) time = +(?<ms>[0-9]{1,9}(\\.[0-9]{1,3})?) ms / +(?<n>[0-9]{1,9}) tokens( \\( *[0-9.]{1,12} ms per token, +(?<tps>[0-9]{1,7}(\\.[0-9]{1,3})?) tokens per second\\))?")) as $t
           | if $t != null then
               ($inst + "|" + $t.t) as $k
               | ({"prompt eval": "p", "eval": "g", "total": "t"}[$t.kind]) as $f
               | .open[$k] = ((.open[$k] // {}) + {($f + "ms"): ($t.ms | tonumber), ($f + "n"): ($t.n | tonumber),
                   ($f + "tps"): (if $t.tps == null then null else ($t.tps | tonumber) end)})
             else
               ($m | cap("\\| task (?<t>[0-9]{1,9}) \\| stop processing: n_tokens = (?<n>[0-9]{1,9}), truncated = (?<tr>[0-9])")) as $r
               | if $r != null then
                   ($inst + "|" + $r.t) as $k
                   | .done += [(.open[$k] // {}) + {
                       unit: $unit, model: (.names[$inst] // "unknown"),
                       day: ($ts | strflocaltime("%Y-%m-%d")),
                       ctx: ($r.n | tonumber), tr: ($r.tr | tonumber)}]
                   | del(.open[$k])
                 else
                   ($m | cap("spawning server instance with name=(?<n>.*) on port (?<p>[0-9]{1,5})$")) as $s
                   | if $s != null and $c.p == "" then
                       .names[$unit + "|" + $pid + "|" + $s.p] =
                         (if ($s.n | test("^[A-Za-z0-9._:/-]{1,64}$")) then $s.n else "unknown" end)
                     else
                       ($m | cap("load_model: loading model " + $q + "(?<path>[^" + $q + "]{1,400})" + $q)) as $p
                       | if $p != null then
                           if .names[$inst] != null then . else
                             ($p.path | sub("^.*/"; "") | sub("\\.gguf$"; "")) as $b
                             | .names[$inst] = (if ($b | test("^[A-Za-z0-9._:-]{1,64}$")) then $b else "unknown" end)
                           end
                         elif ($c.p == "" and ($m | test("^[A-Za-z0-9@._-]{1,80}: Failed with result "))) then .fail += 1
                         else
                           ($m | cap("^[0-9.]{1,20} (?<lvl>[EW]) (?<what>[A-Za-z_]{1,24}( +[A-Za-z_]{1,24}(\\(\\))?)?):")) as $w
                           | if $w == null then .
                             else ($unit + "\t" + ($w.what | gsub(" +"; " "))) as $key
                               | if $w.lvl == "E" then .err |= bump($key) else .warn |= bump($key) end
                             end
                         end
                     end
                 end
             end
         end
     end)
  | if .end == 124 or .end == 137 then {error: "journal read timed out"}
    elif .end != null and .end != 0 and (.end != 1 or .n > 0) then {error: "journal read failed"}
    else {
      v: 1, since: $since, units: $units, capped: (.end == null),
      rows: (.done | group_by([.day, .unit, .model]) | map(
        ([.[] | select(.gn != null and .gn >= 10 and .gms > 0) | .gtps // (.gn * 1000 / .gms)]) as $g
        | ([.[] | select(.pn != null and .pn >= 100 and .pms > 0) | .ptps // (.pn * 1000 / .pms)]) as $p
        | ([.[] | .pn | select(. != null)]) as $pn
        | ([.[] | .tms | select(. != null)]) as $tm
        | {day: .[0].day, unit: .[0].unit, model: .[0].model, requests: length,
           gen_timed: ($g | length), gen_tps_p50: ($g | pct(0.5) | r2), gen_tps_p05: ($g | pct(0.05) | r2),
           prompt_tps_p50: ($p | pct(0.5) | r2),
           prompt_tokens_p50: ($pn | pct(0.5)), prompt_tokens_max: ($pn | max),
           ctx_max: ([.[] | .ctx] | max), truncated: ([.[] | select(.tr > 0)] | length),
           gen_tokens: ([.[] | .gn // 0] | add),
           total_ms_p50: ($tm | pct(0.5) | r2), total_ms_p95: ($tm | pct(0.95) | r2),
           busy_s: (($tm | add // 0) / 1000 | r2)})),
      unfinished: (.open | length),
      warnings: (.warn | classes), errors: (.err | classes), unitFailures: .fail
    } end
'
exit "${PIPESTATUS[2]}") || die "report failed"
[ -n "$out" ] || die "report failed"

if [ "$format" = "json" ]; then
  printf '%s\n' "$out"
  exit 0
fi

printf '%s' "$out" | "$JQ" -r '
  def pad(n): tostring | if length >= n then . else . + (" " * (n - length)) end;
  def v: if . == null then "-" else . end;
  if .error then "error: " + .error else
    "llama-server requests since " + .since + "  (" + (.units | join(", ") ) + ")",
    "",
    ([("day" | pad(10)), ("model" | pad(28)), ("req" | pad(5)), ("gen t/s p50" | pad(12)), ("slow 5%" | pad(8)),
      ("prompt t/s" | pad(11)), ("prompt tok p50/max" | pad(19)), ("ctx max" | pad(8)), ("trunc" | pad(6)),
      "dur ms p50/p95"] | join(" ")),
    (.rows[] | [(.day | pad(10)), (.model | pad(28)), (.requests | pad(5)), (.gen_tps_p50 | v | pad(12)),
      (.gen_tps_p05 | v | pad(8)), (.prompt_tps_p50 | v | pad(11)),
      (((.prompt_tokens_p50 | v | tostring) + "/" + (.prompt_tokens_max | v | tostring)) | pad(19)),
      (.ctx_max | v | pad(8)), (.truncated | pad(6)),
      ((.total_ms_p50 | v | tostring) + "/" + (.total_ms_p95 | v | tostring))] | join(" ")),
    (if (.rows | length) == 0 then "(no finished request in this period)" else empty end),
    "",
    "unfinished requests: " + (.unfinished | tostring),
    "unit failures: " + (.unitFailures | tostring),
    (.errors[] | "error    x" + (.count | tostring) + "  " + .unit + "  " + .what),
    (.warnings[] | "warning  x" + (.count | tostring) + "  " + .unit + "  " + .what),
    (if .capped then "INPUT CAPPED at 64 MiB: this report is incomplete" else empty end)
  end
'
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
