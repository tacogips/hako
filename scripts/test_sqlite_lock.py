"""The SQLite cache check and publication share one per-output lock."""
import fcntl
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sqlite


class BuildLock(unittest.TestCase):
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
