"""The SQLite cache check and publication share one per-output lock."""
import fcntl
import hashlib
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sqlite

# Set by `raven builds run`. There is no other place for scratch.
SCRATCH = os.environ["RAVEN_RUN_DIR"]


class BuildLock(unittest.TestCase):
    def test_digest_includes_all_chunks_and_tail(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
            sample = Path(tmp) / "input"
            for data in (b"", bytes(range(256)) * 2048 + b"tail"):
                sample.write_bytes(data)
                self.assertEqual(sqlite.digest(sample), hashlib.sha256(data).hexdigest())

    def test_build_scratch_is_private_and_scoped(self):
        names = ("TMPDIR", "TMP", "TEMP")
        with patch.dict(os.environ, {key: "/missing" for key in names}):
            with tempfile.TemporaryDirectory(dir=SCRATCH, prefix="run with spaces ") as tmp:
                build = Path(tmp).resolve()
                env = sqlite.build_environment(build)
                scratch = Path(env["TMPDIR"])
                self.assertTrue(scratch.is_dir())
                self.assertEqual(scratch.parent, build)
                for name in names:
                    self.assertEqual(env[name], str(scratch))
                    self.assertEqual(os.environ[name], "/missing")
            self.assertFalse(scratch.exists())

    def test_warm_cache_does_not_require_write_access(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
            dest = Path(tmp)
            with patch.object(sqlite, "out", dest), patch.object(sqlite, "build_or_reuse") as check:
                sqlite.build_locked()
                path = dest / "sqlite-build.lock"
                path.chmod(0o400)
                real_open = Path.open

                def read_only(file, mode="r", *args, **kwargs):
                    self.assertEqual(file, path)
                    self.assertEqual(mode, "rb")
                    return real_open(file, mode, *args, **kwargs)

                with patch.object(Path, "open", read_only):
                    sqlite.build_locked()
                self.assertEqual(check.call_count, 2)

    def test_lock_covers_cache_check_and_releases_after_failure(self):
        # A second open file description represents a competing builder.
        with tempfile.TemporaryDirectory(dir=SCRATCH) as tmp:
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
                        sqlite.build_locked()
                probe()
                self.assertTrue(os.path.samefile(dest / "sqlite-build.lock", other.fileno()))


if __name__ == "__main__":
    unittest.main()
