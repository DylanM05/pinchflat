#!/usr/bin/env bash

# The standalone yt-dlp launcher spawns a separate worker. Keep the entire
# command in its own process group, separate from the wrapper and the VM.
setsid -- "$@" </dev/null &
command_pid=$!

# Only the watcher reads the job's port. Leave stdout and stderr to the command.
exec >/dev/null 2>&1
while IFS= read -r; do :; done <&0 &
watcher_pid=$!

wait -n -p finished "$command_pid" "$watcher_pid"
status=$?
if [[ $finished == "$command_pid" ]]; then
  kill "$watcher_pid"
  wait "$watcher_pid"
  exit "$status"
fi

# The port closed. Give yt-dlp time to reap its worker and clean up its
# extraction directory. Cancellation can also race the initial setsid call.
kill -TERM -- "-$command_pid" || kill -TERM "$command_pid"
for _ in {1..20}; do
  kill -0 -- "-$command_pid" || break
  sleep 0.05
done
kill -KILL -- "-$command_pid"
wait "$command_pid"
exit "$?"
