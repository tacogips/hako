"""Direct callers of scripts/sqlite.py honor Raven's configured output root.

Each case runs the real script and the pinned resolver in a private fixture
checkout, with an unrelated working directory and an empty HOME. All storage
lives under the checkout's prepared .raven output, never system temp.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
BOOTSTRAP = "scripts/build_raven.py"


def snapshot(path):
    return sorted(str(p.relative_to(path)) for p in path.rglob("*"))


class DirectEntry(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="entry with spaces ", dir=REPO / ".raven")
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name).resolve()
        self.checkout = base / "check out"
        for rel in ("scripts/sqlite.py", "scripts/odin_paths.py", BOOTSTRAP):
            dest = self.checkout / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / rel, dest)
        vendor = self.checkout / "vendor"
        vendor.mkdir()
        (vendor / "raven").symlink_to(REPO / "vendor/raven", target_is_directory=True)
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
                    "RAVEN_BUILD_ROOT": str(self.root),
                    "ODIN_BUILD_ROOT": str(base / "odin builds")}

    def run_script(self, name="scripts/sqlite.py"):
        return subprocess.run([sys.executable, "-B", str(self.checkout / name)], cwd=self.cwd,
                              env=self.env, capture_output=True, text=True)

    def expected(self):
        out = subprocess.check_output(
            [REPO / ".raven/raven", "builds", "path", "--project", self.checkout],
            env=self.env, text=True, cwd=self.cwd)
        return Path(out.strip())

    def assert_untouched_elsewhere(self):
        self.assertEqual(snapshot(self.home), [])
        self.assertEqual(snapshot(self.cwd), [])

    def test_cold_run_prepares_links_before_sqlite_failure(self):
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)  # vendor/sqlite is absent
        target = self.expected()
        self.assertTrue(str(target).startswith(str(self.root)))
        local = self.checkout / ".raven"
        paired = self.checkout / "_apalache-out"
        self.assertTrue(local.is_symlink())
        self.assertEqual(local.resolve(), target.resolve())
        self.assertTrue(paired.is_symlink())
        self.assertEqual(paired.resolve(), (target / "_apalache-out").resolve())
        self.assert_untouched_elsewhere()

    def test_warm_repeat_keeps_links_and_cache_entries(self):
        self.run_script()
        local = self.checkout / ".raven"
        target = local.resolve()
        before = (snapshot(target), os.lstat(local).st_ino, os.lstat(local).st_mtime_ns)
        self.run_script()
        after = (snapshot(target), os.lstat(local).st_ino, os.lstat(local).st_mtime_ns)
        self.assertEqual(before, after)

    def test_real_directory_conflict_is_untouched(self):
        real = self.checkout / ".raven"
        real.mkdir()
        (real / "sentinel").write_text("keep")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(real.is_symlink())
        self.assertEqual(snapshot(real), ["sentinel"])
        self.assertEqual((real / "sentinel").read_text(), "keep")
        self.assertEqual(snapshot(self.root), [])
        self.assert_untouched_elsewhere()

    def test_link_to_previous_root_is_untouched(self):
        old = self.checkout.parent / "old root" / "slot"
        old.mkdir(parents=True)
        (old / "sentinel").write_text("keep")
        (self.checkout / ".raven").symlink_to(old, target_is_directory=True)
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(os.readlink(self.checkout / ".raven"), str(old))
        self.assertEqual(snapshot(old), ["sentinel"])
        self.assertEqual(snapshot(self.root), [])
        self.assert_untouched_elsewhere()

    def test_dangling_link_is_untouched(self):
        gone = self.checkout.parent / "gone"
        (self.checkout / ".raven").symlink_to(gone, target_is_directory=True)
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(os.readlink(self.checkout / ".raven"), str(gone))
        self.assertFalse(gone.exists())
        self.assertEqual(snapshot(self.root), [])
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
        self.assertEqual(snapshot(self.root), [])
        self.assert_untouched_elsewhere()

    def test_unavailable_resolver_fails_closed(self):
        (self.checkout / BOOTSTRAP).unlink()
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(os.path.lexists(self.checkout / ".raven"))
        self.assertEqual(snapshot(self.root), [])
        self.assert_untouched_elsewhere()


if __name__ == "__main__":
    unittest.main()
