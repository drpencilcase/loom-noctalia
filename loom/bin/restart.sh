#!/bin/sh
# Turns the plugin off and on through Noctalia's IPC, detached so it outlives the plugin it disables.
exec setsid -f sh -c "noctalia msg plugins disable barbo/loom; sleep 1; noctalia msg plugins enable barbo/loom" >/dev/null 2>&1 </dev/null
