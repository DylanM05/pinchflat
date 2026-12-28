#!/bin/sh
# yt-dlp writes session changes back to its cookie jar. Only give it a private copy.
set -eu
exec >/dev/null 2>&1
umask 077
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
cp -- "$1" "$dir/cookies.txt"

# Watch Later requires login. Never download media or print playlist contents.
timeout -k 3s 30s "$2" --ignore-config --no-plugin-dirs --no-cache-dir \
  --quiet --no-warnings --simulate --flat-playlist --playlist-end 1 \
  --cookies "$dir/cookies.txt" 'https://www.youtube.com/playlist?list=WL'
