#!/usr/bin/bash
# milos.llama helper: run the given argv in the user's terminal. The command is passed as separate
# arguments and never through a shell string.
set -u

if [ -x /usr/bin/xdg-terminal-exec ]; then
  exec /usr/bin/xdg-terminal-exec "$@"
fi

for term in /usr/bin/ghostty /usr/bin/alacritty /usr/bin/kitty /usr/bin/foot; do
  if [ -x "$term" ]; then
    exec "$term" -e "$@"
  fi
done

/usr/bin/notify-send -a "llama.cpp" "llama.cpp" "No terminal emulator found"
