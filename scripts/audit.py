"""Check the allowlist for Hako's macOS archive and its link probe."""
from pathlib import Path
import subprocess
import sys

from sqlite import archive


def output(*args):
    return subprocess.check_output(args, text=True)

members = output("ar", "-t", str(archive)).splitlines()
objects = [m for m in members if m not in ("__.SYMDEF", "__.SYMDEF SORTED")]
if objects != ["sqlite3.o"]:
    raise SystemExit(f"Unexpected archive members: {members}")

for binary in sys.argv[1:]:
    linked = [s.strip().split(" (compatibility")[0] for s in output("otool", "-L", binary).splitlines()[1:]]
    if not linked or any(s != "/usr/lib/libSystem.B.dylib" for s in linked):
        raise SystemExit(f"Review dynamic dependencies of {binary}: {linked}")
    symbols = set(line.split()[-1] for line in output("nm", "-gU", binary).splitlines() if line.strip())
    if (not {"_sqlite3_open", "_sqlite3_open_v2"} & symbols
            or "_sqlite3_prepare_v2" not in symbols or "_sqlite3_load_extension" in symbols):
        raise SystemExit(f"Expected statically linked SQLite with loadable extensions omitted in {binary}")
    print(f"{Path(binary).name}: sqlite3.o only, dynamic dependencies {linked}")
