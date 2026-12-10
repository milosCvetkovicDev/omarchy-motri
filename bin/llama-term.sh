#!/usr/bin/bash
# milos.llama helper: run the given argv in the user's terminal. The command is passed as separate
# arguments and never through a shell string.
set -u

# open_terminal <launcher> <notifier> <terminal>... -- <argv>...
# The paths are parameters so that the tests can hand in stubs; run as a script, the fixed
# /usr/bin paths below are the only ones used.
open_terminal() {
  local launcher=$1 notifier=$2 term
  local terms=()
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    terms+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift

  # xdg-terminal-exec skips a desktop entry whose command is not on PATH (here /usr/bin only)
  # and exits 1 when none is left, before it opens anything. --print-id makes the same choice
  # without opening a terminal, so a launcher that would find nothing is passed over.
  if [ -x "$launcher" ] && /usr/bin/timeout -k 1 5 "$launcher" --print-id >/dev/null 2>&1; then
    exec "$launcher" "$@"
  fi

  for term in "${terms[@]}"; do
    if [ -x "$term" ]; then
      exec "$term" -e "$@"
    fi
  done

  "$notifier" -a "llama.cpp" "llama.cpp" "No terminal emulator found"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  open_terminal /usr/bin/xdg-terminal-exec /usr/bin/notify-send \
    /usr/bin/ghostty /usr/bin/alacritty /usr/bin/kitty /usr/bin/foot -- "$@"
fi
