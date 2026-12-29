#!/bin/sh
# yt-dlp writes session changes back to its cookie jar. Only give it a private copy.
set -eu
exec >/dev/null 2>&1
umask 077
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
trap 'exit 143' TERM
cp -- "$1" "$dir/cookies.txt"

# Watch Later requires login. Never download media or print playlist contents.
# The limited wrapper owns the process group. Keep timeout in that group.
timeout ${3:+--foreground} -k 3s "${3:-30}s" "$2" --ignore-config --no-plugin-dirs --no-cache-dir \
  --quiet --no-warnings --simulate --flat-playlist --playlist-end 1 \
  --cookies "$dir/cookies.txt" 'https://www.youtube.com/playlist?list=WL' &
# Let TERM interrupt wait so the cookie copy is removed before escalation.
wait "$!"
