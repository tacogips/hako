"""Generate and compile the pinned SQLite amalgamation, entirely under .raven."""
import argparse
from pathlib import Path
import fcntl
import hashlib
import json
import os
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
src = root / "vendor/sqlite"
out = root / ".raven"
bootstrap = root / "scripts/build_raven.py"
archive = out / "libhako_sqlite.a"
amalgamation = out / "amalgamation"
files = (amalgamation / "sqlite3.c", amalgamation / "sqlite3.h", archive)
stamp = out / "sqlite-build.json"
flags = ["-O2", "-fPIC", "-DSQLITE_ENABLE_FTS5", "-DSQLITE_OMIT_LOAD_EXTENSION",
         "-DSQLITE_DQS=0", "-DSQLITE_THREADSAFE=1"]
pin = "65ceee7c97b1ec3db2c2e76a78f3c254abc1d473"

def digest(path):
    # A fresh checkout may bootstrap directly with macOS Python 3.9.
    checksum = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(256 * 1024):
            checksum.update(chunk)
    return checksum.hexdigest()

def prepare_output(raven):
    # Prepare through Raven so direct calls also honor the checkout's build root.
    if raven is None:
        subprocess.run([sys.executable, "-B", str(bootstrap), "prepare"], check=True)
    else:
        subprocess.run([raven, "builds", "prepare", "--project", root], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--raven", type=Path, help="use an already built Raven CLI")
    args = parser.parse_args()
    prepare_output(args.raven.resolve(strict=True) if args.raven is not None else None)
    build_locked()


def build_locked():
    # The application and standalone tests may build this checkout at once.
    # Keep the inode in place so every waiter locks the same file, including
    # when .raven is a symlink. Recheck the cache only after taking the lock.
    # A warm cache can be mounted read-only by a dependent verifier.
    # flock still synchronizes on the existing inode in this mode.
    path = out / "sqlite-build.lock"
    try:
        lock = path.open("rb")
    except FileNotFoundError:
        lock = path.open("a+b")
    with lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        build_or_reuse()


def build_environment(build):
    # Jim Tcl falls back to /tmp when its inherited TMPDIR is inaccessible.
    # Keep compiler scratch outside the source export and under our lock.
    scratch = build / "scratch"
    scratch.mkdir(mode=0o700)
    return dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))


def build_or_reuse():
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=src, text=True).strip()
    if revision != pin:
        raise SystemExit("Unexpected SQLite revision. Check vendor/sqlite against the reviewed pin.")
    inputs = dict(sqlite=revision, flags=flags, arch=os.uname().machine, os=os.uname().sysname,
                  compiler=subprocess.check_output(["cc", "--version"], text=True),
                  recipe=digest(Path(__file__)))
    if stamp.exists() and all(p.is_file() for p in files):
        info = json.loads(stamp.read_text())
        if info["inputs"] == inputs and all(info["sha256"].get(p.name) == digest(p) for p in files):
            print("Verified cached SQLite amalgamation and archive", revision)
            return

    amalgamation.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out) as temp:
        build = Path(temp).resolve()
        env = build_environment(build)
        # Export just the committed tree. The upstream checkout stays untouched.
        with (build / "source.tar").open("wb") as f:
            subprocess.run(["git", "archive", "--prefix=upstream/", revision],
                           cwd=src, stdout=f, check=True, env=env)
        def run(*args):
            subprocess.run(args, cwd=build, check=True, env=env)
        run("tar", "-xf", "source.tar")
        # Autosetup canonicalizes both directories, including symlinked SSD
        # paths. Give the exported recipe relative names for the fixed layout.
        # Keep SQLite's own path checks and all amalgamation sources intact.
        build = build / "upstream"
        recipe = build / "hako.def"
        recipe.write_text("set autosetup(srcdir) .\nset autosetup(builddir) .\n" + (build / "auto.def").read_text())
        # mkfts5c interpolates the normalized path into an unquoted Tcl list.
        # TOP=. supplies a relative script path, so retain it for each input.
        generator = build / "ext/fts5/tool/mkfts5c.tcl"
        original = generator.read_text()
        normalize = "[file normalize [info script]]"
        if original.count(normalize) != 1:
            raise SystemExit("Review FTS5 generator paths for the new SQLite pin")
        # The system Tcl may use a global temporary directory for exec
        # redirections. Autosetup prefers a local jimsh0, which honors TMPDIR.
        run("cc", "-o", "jimsh0", "autosetup/jimsh0.c")
        run("./configure", "--conf=hako.def", "--disable-shared", "--enable-fts5")
        # Generate only the FTS5 inputs with relative paths. Restore the pinned
        # generator before SQLite audits its source manifest and emits its ID.
        generator.write_text(original.replace(normalize, "[info script]"))
        run("make", "-j2", "TOP=.", "fts5.c")
        generator.write_text(original)
        run("make", "-j2", "TOP=.", "sqlite3.c")
        source_id = (build / "manifest.uuid").read_bytes().strip()
        for name in ("sqlite3.c", "sqlite3.h"):
            with (build / name).open("rb") as generated:
                ids = [line for line in generated if line.startswith(b"#define SQLITE_SOURCE_ID ")]
            if len(ids) != 1 or not ids[0].rstrip().endswith(source_id + b'"'):
                raise SystemExit(f"SQLite source identity mismatch in {name}")
        # Only this object enters the library. The shell and build tools stay here.
        run("cc", *flags, "-c", "sqlite3.c", "-o", "sqlite3.o")
        run("ar", "rcs", archive.name, "sqlite3.o")
        hashes = {p.name: digest(build / p.name) for p in files}
        manifest = dict(inputs=inputs, sha256=hashes)
        (build / stamp.name).write_text(json.dumps(manifest, indent=2) + "\n")
        for dest in (*files, stamp):
            os.replace(build / dest.name, dest)

if __name__ == "__main__":
    main()
