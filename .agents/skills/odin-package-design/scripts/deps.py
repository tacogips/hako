"""Check the Odin compiler's local source closure for one entry package."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("entry")
    parser.add_argument("--collection", action="append", default=[], metavar="NAME=DIR")
    parser.add_argument("--attribute", action="append", default=[], metavar="NAME")
    parser.add_argument("--forbid-tests-under", action="append", default=[], metavar="DIR",
                        help="reject *_test.odin in the production source closure below DIR")
    for rule in ("require", "forbid"):
        parser.add_argument("--" + rule, action="append", default=[], metavar="DIR")
    args = parser.parse_args()
    root = Path.cwd().resolve()

    def local_dir(name):
        path = Path(name).resolve()
        if not path.is_dir() or not path.is_relative_to(root):
            parser.error(f"expected a directory in the repository: {name}")
        return path

    entry = local_dir(args.entry)
    required = [local_dir(p) for p in args.require]
    forbidden = [local_dir(p) for p in args.forbid]
    production = [local_dir(p) for p in args.forbid_tests_under]
    collections = []
    for item in args.collection:
        name, sep, path = item.partition("=")
        if not (sep and name.isidentifier() and path):
            parser.error("expected --collection NAME=DIR")
        collections.append(f"-collection:{name}={local_dir(path)}")
    if any(not name.isidentifier() for name in args.attribute):
        parser.error("expected an attribute name")
    attributes = ["-custom-attribute:" + ",".join(args.attribute)] if args.attribute else []
    work = root / ".raven"
    work.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=work, prefix="deps.") as tmp:
        report = Path(tmp) / "files.json"
        status = subprocess.run([
            "odin", "build", str(entry), *collections, *attributes,
            "-build-mode:obj", "-no-entry-point",
            f"-out:{tmp}/entry.o", "-export-dependencies:json",
            f"-export-dependencies-file:{report}",
        ])
        if status.returncode:
            return 1
        sources = {Path(f).resolve() for f in json.loads(report.read_text())["source_files"]}
    dirs = {path.parent for path in sources}
    if entry not in dirs:
        parser.error("no entry package sources in compiler output")
    for path in sorted(dirs):
        if path.is_relative_to(root):
            print(path.relative_to(root))
    failed = False
    for path in sorted(sources):
        if path.name.endswith("_test.odin") and any(path.is_relative_to(p) for p in production):
            print("test source in production", path.relative_to(root))
            failed = True
    for want, rules in ((True, required), (False, forbidden)):
        for rule in rules:
            if any(path.is_relative_to(rule) for path in dirs) != want:
                print("missing" if want else "forbidden", rule.relative_to(root))
                failed = True
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
