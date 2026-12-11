#!/bin/sh
# Writes one JSON command line ($1) to the running bridge's FIFO.
fifo="${XDG_RUNTIME_DIR:?}/noctalia-loom/cmd"
[ -p "$fifo" ] || exit 1
exec 3<>"$fifo"
printf '%s\n' "$1" >&3
