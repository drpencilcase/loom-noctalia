#!/bin/sh
# Starts loom-bridge.py with its commands on a FIFO in $XDG_RUNTIME_DIR/noctalia-loom (runStream only reads stdout; opened read-write,
# the FIFO never reaches EOF), replacing a bridge left from an earlier start. $1: the bridge's data dir (art cache, state).
# The Nix package ships its own copy of this with store paths; this one finds python3, mkfifo on PATH.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
run="${XDG_RUNTIME_DIR:?}/noctalia-loom"
mkdir -p "$run"
fifo=$run/cmd
if [ ! -p "$fifo" ]; then
  rm -f "$fifo"
  mkfifo -m 600 "$fifo"
fi
if pid=$(cat "$run/bridge.pid" 2>/dev/null) && grep -q loom-bridge "/proc/$pid/cmdline" 2>/dev/null; then
  kill "$pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
fi
echo $$ >"$run/bridge.pid"
exec python3 -I "$here/../bridge/loom-bridge.py" "$@" 0<>"$fifo"
