"""Offline Linux benchmark for the yt-dlp child process during collection indexing.

Run python3 tooling/yt_dlp_memory.py [entry count] [--lazy-playlist].
Run each variant separately so peak RSS belongs to just one child.
"""

import argparse
import json
import os
import tempfile
from pathlib import Path

# Keep the playlist entries small and resolve each one to a larger video record.
PLUGIN = """
from yt_dlp.extractor.common import InfoExtractor

class FixturePlaylistIE(InfoExtractor):
    _VALID_URL = r'fixture:(?P<id>[0-9]+)'

    def _real_extract(self, url):
        count = int(self._match_id(url))
        entries = (self.url_result(f'item:{i}', FixtureVideoIE) for i in range(count))
        return self.playlist_result(entries, playlist_id='fixture')

class FixtureVideoIE(InfoExtractor):
    _VALID_URL = r'item:(?P<id>[0-9]+)'

    def _real_extract(self, url):
        key = self._match_id(url)
        return dict(id=key, title=f'Video {key}', description=key + 'x' * 16384,
                    url=f'https://example.invalid/{key}.mp4', upload_date='20260101')
"""

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("count", type=int, nargs="?", default=1000)
parser.add_argument("--lazy-playlist", action="store_true")
args = parser.parse_args()
if args.count < 1:
    parser.error("count must be positive")

with tempfile.TemporaryDirectory() as tmp:
    plugin = Path(tmp, "plugins/yt_dlp_plugins/extractor/fixture.py")
    plugin.parent.mkdir(parents=True)
    plugin.write_text(PLUGIN)
    output = Path(tmp, "index.jsonl")
    template = "%(.{id,title,live_status,availability,original_url,description,aspect_ratio,duration,upload_date,timestamp,playlist_index,filename})j"
    command = [
        "yt-dlp", "--ignore-config", "--no-plugin-dirs", "--plugin-dirs", tmp,
        "--simulate", "--skip-download", "--ignore-no-formats-error", "--no-warnings",
        "--quiet", "--print-to-file", template, str(output),
    ]
    if args.lazy_playlist:
        command.append("--lazy-playlist")
    # A shell may have waited for other children before exec'ing this script.
    # Measure just this yt-dlp invocation, not the cumulative child high-water mark.
    pid = os.posix_spawnp(command[0], [*command, f"fixture:{args.count}"], os.environ)
    _, status, usage = os.wait4(pid, 0)
    if status:
        raise SystemExit(f"yt-dlp exited with status {os.waitstatus_to_exitcode(status)}")

    with output.open() as rows:
        for index in range(args.count):
            item = json.loads(next(rows))
            if item["id"] != str(index) or item["playlist_index"] != index + 1:
                raise ValueError(f"Unexpected result at index {index}")
        if next(rows, None) is not None:
            raise ValueError("Extra entries")

    print(f"entries={args.count} lazy={args.lazy_playlist} peak_rss_kib={usage.ru_maxrss}")
