#!/usr/bin/env bash
# Exercise real release entrypoints with disposable volumes and no external network.
set -euo pipefail

candidate=${1:?Usage: bash tooling/check_upgrade.sh CANDIDATE_IMAGE [OLD_IMAGE]}
previous=${2:-ghcr.io/kieraneglin/pinchflat@sha256:01b4f98aabaf3f5fe394213f7a32578c9e84e42080f52e2f8334021a4473b202}
config=$(docker volume create)
downloads=$(docker volume create)
mounts=(--network none -v "$config:/config:nocopy" -v "$downloads:/downloads:nocopy")
container=

cleanup() {
  if [[ -n "$container" ]]; then docker rm -f "$container" >/dev/null; fi
  docker volume rm "$config" "$downloads" >/dev/null
}
trap cleanup EXIT

start() {
  container=$(docker run -d "${mounts[@]}" --user 1000:1000 "$1")
  for _ in {1..60}; do
    [[ $(docker inspect -f '{{.State.Running}}' "$container") == true ]] || break
    if docker exec "$container" curl -fs http://localhost:8945/healthcheck >/dev/null; then
      return
    fi
    sleep 1
  done
  docker logs --tail 20 "$container"
  exit 1
}

stop() {
  docker stop "$container" >/dev/null
  docker rm "$container" >/dev/null
  container=
}

docker run --rm "${mounts[@]}" --entrypoint chown "$candidate" 1000:1000 /config /downloads
start "$previous"
stop

docker run --rm -i "${mounts[@]}" --user 1000:1000 --entrypoint python3 "$candidate" - <<'PY'
import sqlite3
import uuid
from pathlib import Path

db = sqlite3.connect("/config/db/pinchflat.db")
db.execute("UPDATE settings SET onboarding=0, extractor_sleep_interval_seconds=7, restrict_filenames=1")
db.execute("""INSERT INTO media_profiles (name, output_path_template, inserted_at, updated_at)
    VALUES ('Upgrade profile', '/Shows/{{ title }}.{{ ext }}', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)""")
db.execute("""INSERT INTO sources (collection_name, collection_id, collection_type, original_url,
    media_profile_id, custom_name, enabled, index_frequency_minutes, download_media, uuid, inserted_at, updated_at)
    VALUES ('Original', 'UC123456', 'channel', 'https://www.youtube.com/@example', 1,
    'Upgrade source', 0, 0, 0, ?, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)""", (str(uuid.uuid4()),))
db.execute("""INSERT INTO media_items (media_id, title, media_filepath, source_id, original_url,
    uuid, uploaded_at, inserted_at, updated_at) VALUES ('videoabc123', 'Upgrade video', '/downloads/kept.mp4',
    1, 'https://www.youtube.com/watch?v=videoabc123', ?, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP,
    CURRENT_TIMESTAMP)""", (str(uuid.uuid4()),))
db.commit()
db.backup(sqlite3.connect("/config/baseline.db"))
Path("/downloads/kept.mp4").write_text("existing media fixture")
Path("/config/extras/cookies.txt").write_text("# Netscape HTTP Cookie File\n")
PY

for boot in 1 2; do
  start "$candidate"
  docker exec "$container" curl -fs http://localhost:8945/sources/1 | grep -F 'Upgrade source' >/dev/null
  docker exec "$container" curl -fs http://localhost:8945/sources/1/media/1 | grep -F 'Upgrade video' >/dev/null
  docker exec "$container" curl -fs http://localhost:8945/settings >/dev/null
  key=$(docker exec "$container" sha256sum /config/.secret_key_base)
  if [[ $boot == 1 ]]; then first_key=$key; else test "$key" = "$first_key"; fi
  stop
done

docker run --rm -i "${mounts[@]}" --user 1000:1000 --entrypoint python3 "$candidate" - <<'PY'
import sqlite3
from pathlib import Path

db = sqlite3.connect("file:/config/db/pinchflat.db?mode=ro", uri=True)
db.execute("ATTACH DATABASE '/config/baseline.db' AS old")
for table in ("settings", "sources", "media_profiles", "media_items"):
    fields = [r[1] for r in db.execute(f"PRAGMA old.table_info({table})")
              if r[1] not in ("yt_dlp_version", "apprise_version")]
    query = f"SELECT {', '.join(fields)} FROM {{}}.{table} ORDER BY id"
    assert db.execute(query.format("main")).fetchall() == db.execute(query.format("old")).fetchall(), table
assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
assert not db.execute("PRAGMA foreign_key_check").fetchall()
assert Path("/downloads/kept.mp4").read_text() == "existing media fixture"
assert Path("/config/extras/cookies.txt").read_text() == "# Netscape HTTP Cookie File\n"
print("Upgrade and restart passed")
PY
