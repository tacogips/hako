"""Direct callers of scripts/sqlite.py write only to lib/ of their checkout.

Each case runs the real script in a private fixture checkout without Raven,
with an unrelated working directory and an empty HOME. All storage lives in
the private directory of `raven builds run`, never in system temp.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
SCRATCH = os.environ["RAVEN_RUN_DIR"]


def snapshot(path):
    return sorted(str(p.relative_to(path)) for p in path.rglob("*"))


class DirectEntry(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="entry with spaces ", dir=SCRATCH)
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name).resolve()
        self.checkout = base / "check out"
        script = self.checkout / "scripts/sqlite.py"
        script.parent.mkdir(parents=True)
        shutil.copy2(REPO / "scripts/sqlite.py", script)
        self.lib = self.checkout / "lib"
        self.home = base / "home"
        self.cwd = base / "elsewhere"
        self.root = base / "external root"
        for d in (self.home, self.cwd, self.root):
            d.mkdir()
        scratch = base / "tmp"
        scratch.mkdir()
        self.env = {"PATH": os.environ["PATH"], "HOME": str(self.home),
                    "XDG_CONFIG_HOME": str(self.home / "config"),
                    "TMPDIR": str(scratch), "TMP": str(scratch), "TEMP": str(scratch),
                    "RAVEN_BUILD_ROOT": str(self.root)}

    def run_script(self):
        return subprocess.run([sys.executable, "-B", str(self.checkout / "scripts/sqlite.py")], cwd=self.cwd,
                              env=self.env, capture_output=True, text=True)

    def assert_untouched_elsewhere(self):
        for path in (self.home, self.cwd, self.root):
            self.assertEqual(snapshot(path), [])

    def assert_reached_sqlite(self, result):
        # vendor/sqlite is absent, so the run ends there and not at the output.
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("vendor/sqlite", result.stderr)

    def test_cold_run_writes_only_lib(self):
        self.assert_reached_sqlite(self.run_script())
        self.assertFalse(self.lib.is_symlink())
        self.assertEqual(snapshot(self.checkout),
                         ["lib", "lib/sqlite-build.lock", "scripts", "scripts/sqlite.py"])
        self.assert_untouched_elsewhere()

    def test_warm_repeat_keeps_directory_and_lock(self):
        def state():
            return [(p.lstat().st_ino, p.lstat().st_mtime_ns) for p in (self.lib, self.lib / "sqlite-build.lock")]
        self.assert_reached_sqlite(self.run_script())
        before = state()
        self.assert_reached_sqlite(self.run_script())
        self.assertEqual(state(), before)
        self.assert_untouched_elsewhere()

    def refused(self):
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not a directory", result.stderr)
        self.assert_untouched_elsewhere()

    def test_file_in_the_way_is_untouched(self):
        self.lib.write_text("keep")
        self.refused()
        self.assertEqual(self.lib.read_text(), "keep")

    def test_link_in_the_way_is_untouched(self):
        old = self.checkout.parent / "old root"
        old.mkdir()
        (old / "sentinel").write_text("keep")
        self.lib.symlink_to(old, target_is_directory=True)
        self.refused()
        self.assertEqual(os.readlink(self.lib), str(old))
        self.assertEqual(snapshot(old), ["sentinel"])

    def test_dangling_link_is_untouched(self):
        gone = self.checkout.parent / "gone"
        self.lib.symlink_to(gone, target_is_directory=True)
        self.refused()
        self.assertEqual(os.readlink(self.lib), str(gone))
        self.assertFalse(gone.exists())

    def test_old_raven_entries_are_ignored(self):
        # An older checkout has a link or a directory .raven. Neither decides anything now.
        entry = self.checkout / ".raven"
        old = self.checkout.parent / "old root"
        old.mkdir()
        (old / "libhako_sqlite.a").write_text("keep")
        for kind in ("link", "dangling", "directory"):
            with self.subTest(kind):
                if kind == "directory":
                    entry.mkdir()
                    (entry / "libhako_sqlite.a").write_text("keep")
                else:
                    entry.symlink_to(old if kind == "link" else old / "gone", target_is_directory=True)
                self.assert_reached_sqlite(self.run_script())
                self.assertEqual(snapshot(old), ["libhako_sqlite.a"])
                self.assertEqual((old / "libhako_sqlite.a").read_text(), "keep")
                if kind == "directory":
                    self.assertEqual(snapshot(entry), ["libhako_sqlite.a"])
                    self.assertEqual((entry / "libhako_sqlite.a").read_text(), "keep")
                else:
                    self.assertEqual(os.readlink(entry), str(old if kind == "link" else old / "gone"))
                    self.assertFalse((old / "gone").exists())
                    entry.unlink()
                self.assert_untouched_elsewhere()

    def test_import_creates_no_output(self):
        code = """
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("sqlite_under_test", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
"""
        before = snapshot(self.checkout)
        result = subprocess.run([sys.executable, "-B", "-c", code, str(self.checkout / "scripts/sqlite.py")],
                                cwd=self.cwd, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(snapshot(self.checkout), before)
        self.assert_untouched_elsewhere()


if __name__ == "__main__":
    unittest.main()
