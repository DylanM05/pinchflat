#!/usr/bin/env bash

# Stop on a cancel newline from a port owner or EOF when the caller exits.
IFS= read -r <&0 >/dev/null 2>&1 &
watcher_pid=$!

# The standalone yt-dlp launcher spawns a separate worker. Keep the entire
# command in its own process group, separate from the wrapper and the VM.
setsid -- "$@" </dev/null &
command_pid=$!

# Leave stdout and stderr to the command; the wrapper stays silent.
exec >/dev/null 2>&1

wait -n -p finished "$command_pid" "$watcher_pid"
status=$?
if [[ $finished == "$command_pid" ]]; then
  kill "$watcher_pid"
  wait "$watcher_pid"
  if ! kill -0 -- "-$command_pid"; then exit "$status"; fi
fi

# Cancellation can race setsid. A launcher may also exit before its worker.
if ! kill -TERM -- "-$command_pid" && [[ $finished != "$command_pid" ]]; then
  kill -TERM "$command_pid"
fi
for _ in {1..20}; do
  kill -0 -- "-$command_pid" || break
  sleep 0.05
done
if ! kill -KILL -- "-$command_pid" && [[ $finished != "$command_pid" ]]; then
  kill -KILL "$command_pid"
fi
if [[ $finished != "$command_pid" ]]; then
  wait "$command_pid"
  cancel_status=$?
fi
for _ in {1..10}; do
  kill -0 -- "-$command_pid" || break
  sleep 0.05
done
if [[ $finished == "$command_pid" ]]; then exit "$status"; fi
exit "$cancel_status"
