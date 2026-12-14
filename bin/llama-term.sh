#!/usr/bin/bash
# Motri helper: run the given argv in the user's terminal. The command is passed as separate
# arguments and never through a shell string.
set -u

# open_terminal <launcher> <notifier> <terminal>... -- <argv>...
# The paths are parameters so that the tests can hand in stubs; run as a script, the fixed
# /usr/bin paths below are the only ones used. Status 2, with nothing run, when the command is
# missing or its first word is not an absolute path (no launcher or terminal can then read it as
# an option).
open_terminal() {
  local launcher=$1 notifier=$2 term
  local terms=()
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    terms+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  [ "$#" -gt 0 ] && [[ $1 == /* ]] || return 2

  # xdg-terminal-exec skips a desktop entry whose command is not on PATH (here /usr/bin only)
  # and exits 1 when none is left, before it opens anything. --print-id makes the same choice
  # without opening a terminal, so a launcher that would find nothing is passed over. A launcher
  # from before that option would take it for the command to run, so it is asked only when its own
  # file names the option; one that does not comes last, after the direct terminals. A wrapper
  # script that only passes its arguments on looks the same as such a launcher, so it comes last
  # too, unless its text names the option (a comment is enough).
  if [ -x "$launcher" ] && /usr/bin/grep -qF -- --print-id "$launcher" 2>/dev/null; then
    if /usr/bin/timeout -k 1 5 "$launcher" --print-id >/dev/null 2>&1; then
      exec "$launcher" "$@"
    fi
    launcher=""
  fi

  for term in "${terms[@]}"; do
    if [ -x "$term" ]; then
      exec "$term" -e "$@"
    fi
  done

  if [ -n "$launcher" ] && [ -x "$launcher" ]; then
    exec "$launcher" "$@"
  fi

  /usr/bin/timeout -k 1 5 "$notifier" -a "llama.cpp" "llama.cpp" "No terminal emulator found"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  open_terminal /usr/bin/xdg-terminal-exec /usr/bin/notify-send \
    /usr/bin/ghostty /usr/bin/alacritty /usr/bin/kitty /usr/bin/foot -- "$@"
fi
