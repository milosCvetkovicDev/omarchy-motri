#!/usr/bin/bash
# Render the bar widget in each demo state (Model.demo) with `omarchy agent look plugin`.
# The demo property starts no helper process, so this touches no server.
# Usage: tests/look.sh [out-dir]   (default /tmp/llama-v2-look); prints one line per state and
# exits 1 when any render reports an error.
set -uo pipefail

here=${BASH_SOURCE[0]%/*}
plugin=$(cd -- "$here/.." && pwd)
out=${1:-/tmp/llama-v2-look}
/usr/bin/mkdir -p -- "$out"

# The look tool renders the bar only: the panel (and the flash text of plan-blocked) is not seen.
states=(off qwen4-idle qwen4-generating inkling-loading inkling-idle switching two-models helper-error
        unknown-port plan-blocked switch-failed)
status=0
for s in "${states[@]}"; do
  log=$(omarchy agent look plugin "$plugin" --set "demo=$s" --out "$out/$s.png" 2>&1)
  rc=$?
  # The look tool lists QML errors and warnings under a "problems:" line
  if [ "$rc" -ne 0 ] || printf '%s\n' "$log" | /usr/bin/grep -q -E '^problems:|\.qml\[[0-9]+'; then
    echo "FAIL $s (exit $rc)"
    printf '%s\n' "$log"
    status=1
  else
    echo "ok   $s -> $out/$s.png"
  fi
done
exit "$status"
