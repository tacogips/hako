"""Bootstrap the vendored CLI before Raven's output directory exists."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from odin_paths import build_dir

PROJECT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", nargs="?", choices=("install", "prepare", "migrate"),
                        default="install")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="run.", dir=build_dir(PROJECT)) as scratch:
        bootstrap = Path(scratch) / "raven-boot"
        env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
        subprocess.run(["odin", "build", "vendor/raven/cli", f"-out:{bootstrap}"],
                       cwd=PROJECT, env=env, check=True)
        command = ["install", ".raven"] if args.action == "install" else ["builds", args.action]
        subprocess.run([bootstrap, *command], cwd=PROJECT, env=env, check=True)


if __name__ == "__main__":
    main()
