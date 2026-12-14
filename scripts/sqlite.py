"""Generate and compile the pinned SQLite amalgamation, entirely under .raven."""
from pathlib import Path
import hashlib
import json
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
src = root / "vendor/sqlite"
out = root / ".raven"
out.mkdir(exist_ok=True)
archive = out / "libhako_sqlite.a"
amalgamation = out / "amalgamation"
amalgamation.mkdir(exist_ok=True)
files = (amalgamation / "sqlite3.c", amalgamation / "sqlite3.h", archive)
stamp = out / "sqlite-build.json"
flags = ["-O2", "-fPIC", "-DSQLITE_ENABLE_FTS5", "-DSQLITE_OMIT_LOAD_EXTENSION",
         "-DSQLITE_DQS=0", "-DSQLITE_THREADSAFE=1"]
pin = "65ceee7c97b1ec3db2c2e76a78f3c254abc1d473"

def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()

def main():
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

    with tempfile.TemporaryDirectory(dir=out) as temp:
        build = Path(temp)
        # Export just the committed tree. The upstream checkout stays untouched.
        with (build / "source.tar").open("wb") as f:
            subprocess.run(["git", "archive", "--prefix=upstream/", revision],
                           cwd=src, stdout=f, check=True)
        def run(*args):
            subprocess.run(args, cwd=build, check=True)
        run("tar", "-xf", "source.tar")
        run("./upstream/configure", "--disable-shared", "--enable-fts5")
        run("make", "-j2", "sqlite3.c")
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
