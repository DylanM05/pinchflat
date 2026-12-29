#!/usr/bin/env bash

# Keep the lock in the wrapper through teardown. A waiting port can close
# before any command starts, so wait on stdin when all slots are busy.
slots=
deadline=
if [[ $1 == --yt-dlp-slots ]]; then
  slots=$2
  shift 2
  [[ $slots =~ ^[1-9][0-9]?$ && $slots -le 64 ]] || exit 64
  if [[ $1 == --login-timeout ]]; then
    deadline=$((SECONDS + $2))
    shift 2
  fi
  while true; do
    if [[ -n $deadline ]] && (( SECONDS >= deadline )); then exit 124; fi
    for ((slot=0; slot<slots; slot++)); do
      exec 9>>".yt-dlp-$slot.lock" || exit 1
      flock -n -E 75 9 && break 2
      [[ $? == 75 ]] || exit 1
    done
    # A timeout (>128) means retry. EOF means the caller was cancelled.
    IFS= read -r -t 0.5
    (( $? > 128 )) || exit 1
  done
  if [[ -n $deadline ]]; then
    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || exit 124
    set -- "$@" "$remaining"
  fi
fi

# Watch the port before dispatch. The child also checks for EOF *after*
# setsid so a cancellation during launch cannot start a waiting command.
while IFS= read -r; do :; done <&0 >/dev/null 2>&1 &
watcher_pid=$!

# The standalone yt-dlp launcher spawns a separate worker. Keep the entire
# command in its own process group, separate from the wrapper and the VM.
if [[ -n $slots ]]; then
  setsid -- bash -c 'if read -t 0; then exit 1; fi; exec "$@" </dev/null' -- "$@" <&0 &
else
  setsid -- "$@" </dev/null &
fi
command_pid=$!

exec >/dev/null 2>&1

wait -n -p finished "$command_pid" "$watcher_pid"
status=$?
if [[ $finished == "$command_pid" ]]; then
  kill "$watcher_pid"
  wait "$watcher_pid"
  if [[ -z $slots ]] || ! kill -0 -- "-$command_pid"; then exit "$status"; fi
fi

# Cancellation can race setsid. A launcher may also exit before its worker.
if ! kill -TERM -- "-$command_pid" && [[ $finished != "$command_pid" ]]; then
  kill -TERM "$command_pid"
fi
for _ in {1..20}; do
  kill -0 -- "-$command_pid" || break
  sleep 0.05
done
kill -KILL -- "-$command_pid"
if [[ $finished == "$command_pid" ]]; then exit "$status"; fi
wait "$command_pid"
exit "$?"
