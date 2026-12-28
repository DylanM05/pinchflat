"""Report reusable SQLite pages, or compact a stopped Pinchflat instance."""

import argparse
import os
import shutil
import sqlite3
import tempfile
from contextlib import closing
from pathlib import Path


def check(db):
    if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
        raise SystemExit("SQLite quick_check failed. Inspect the database before proceeding.")


def compact(db, path, size, page_size):
    # Retain the exclusive lock between backup and VACUUM. Fail fast on contention.
    db.execute("PRAGMA locking_mode=EXCLUSIVE")
    db.execute("BEGIN EXCLUSIVE")
    db.commit()
    check(db)
    if shutil.disk_usage(path.parent).free < 3 * size:
        raise SystemExit("Allow three times the database size for the backup and VACUUM.")

    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=path.name + ".", suffix=".bak", delete=False) as f:
        backup = f.name
    with closing(sqlite3.connect(backup)) as dest:
        db.backup(dest)
        check(dest)
    print(f"Verified backup: {backup}", flush=True)
    db.execute("VACUUM")
    check(db)
    print(f"Compacted database: {db.execute('PRAGMA page_count').fetchone()[0] * page_size} bytes")


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--compact", action="store_true", help="back up and rebuild the database offline")
args = parser.parse_args()
default = Path(os.getenv("CONFIG_PATH", "/config")) / "db" / "pinchflat.db"
path = Path(os.getenv("DATABASE_PATH", default)).resolve()
mode = "rw" if args.compact else "ro"

try:
    with closing(sqlite3.connect(f"{path.as_uri()}?mode={mode}", uri=True, timeout=0)) as db:
        db.execute("SELECT id FROM media_items LIMIT 0")
        db.execute("SELECT id FROM sources LIMIT 0")
        page_size = db.execute("PRAGMA page_size").fetchone()[0]
        size = db.execute("PRAGMA page_count").fetchone()[0] * page_size
        free = db.execute("PRAGMA freelist_count").fetchone()[0] * page_size
        print(f"Database: {size} bytes, including {free} bytes of reusable pages")
        if args.compact and free:
            compact(db, path, size, page_size)
except (OSError, sqlite3.Error) as error:
    raise SystemExit(f"Database maintenance stopped: {error}") from error
