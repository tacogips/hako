"""The SQLite cache check and publication share one per-output lock."""
import fcntl
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sqlite


class BuildLock(unittest.TestCase):
    def test_warm_cache_does_not_require_write_access(self):
        with tempfile.TemporaryDirectory(dir=sqlite.out) as tmp:
            dest = Path(tmp)
            with patch.object(sqlite, "out", dest), patch.object(sqlite, "build_or_reuse") as check:
                sqlite.main()
                path = dest / "sqlite-build.lock"
                path.chmod(0o400)
                real_open = Path.open

                def read_only(file, mode="r", *args, **kwargs):
                    self.assertEqual(file, path)
                    self.assertEqual(mode, "rb")
                    return real_open(file, mode, *args, **kwargs)

                with patch.object(Path, "open", read_only):
                    sqlite.main()
                self.assertEqual(check.call_count, 2)

    def test_lock_covers_cache_check_and_releases_after_failure(self):
        # A second open file description represents a competing builder.
        with tempfile.TemporaryDirectory(dir=sqlite.out) as tmp:
            dest = Path(tmp)
            with (dest / "sqlite-build.lock").open("a+b") as other:
                def probe():
                    fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)

                def fail_build():
                    with self.assertRaises(BlockingIOError):
                        probe()
                    raise RuntimeError("interrupted build")

                with patch.object(sqlite, "out", dest), patch.object(sqlite, "build_or_reuse", fail_build):
                    with self.assertRaisesRegex(RuntimeError, "interrupted build"):
                        sqlite.main()
                probe()
                self.assertTrue(os.path.samefile(dest / "sqlite-build.lock", other.fileno()))


if __name__ == "__main__":
    unittest.main()
