"""Run with python3 tooling/test_database.py."""

import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path


class DatabaseTest(unittest.TestCase):
    def test_compaction(self):
        for mode in ("wal", "delete"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as folder:
                path = Path(folder, "test #1.db")
                command = [sys.executable, Path(__file__).with_name("database.py")]

                def run(*args):
                    return subprocess.run(command + list(args), env=dict(os.environ, DATABASE_PATH=str(path)),
                                          capture_output=True, text=True, timeout=10)

                self.assertNotEqual(run("--compact").returncode, 0)
                self.assertFalse(path.exists())
                with closing(sqlite3.connect(path)) as db:
                    db.executescript(f"""
                        PRAGMA journal_mode={mode};
                        CREATE TABLE sources (id INTEGER PRIMARY KEY);
                        CREATE TABLE media_items (id INTEGER PRIMARY KEY, data BLOB);
                        INSERT INTO media_items VALUES (1, 'keep'), (2, zeroblob(1000000));
                        DELETE FROM media_items WHERE id = 2;
                        BEGIN IMMEDIATE;
                    """)
                    self.assertNotEqual(run("--compact").returncode, 0)
                    self.assertFalse(list(path.parent.glob("*.bak")))

                before = path.stat().st_size
                self.assertEqual(run().returncode, 0)
                self.assertEqual(path.stat().st_size, before)
                result = run("--compact")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertLess(path.stat().st_size, before)
                backup, = path.parent.glob("*.bak")
                for file in (path, backup):
                    with closing(sqlite3.connect(file)) as db:
                        self.assertEqual(db.execute("SELECT * FROM media_items").fetchall(), [(1, "keep")])


if __name__ == "__main__":
    unittest.main()
