"""Check the Odin compiler's local source closure for one entry package."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


RESOLVER_REL = Path("cli/build_paths.py")


class _ResolverFailed(Exception):
    def __init__(self, returncode):
        super().__init__(returncode)
        self.returncode = returncode


def _declared_raven_dirs(root):
    """Yield (section, path) for each .gitmodules entry that names Raven."""
    metadata = root / ".gitmodules"
    if not metadata.is_file():
        return
    try:
        result = subprocess.run(
            ["git", "config", "--null", "--file", str(metadata), "--list"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        raise RuntimeError(f"Cannot read submodule declarations: {error}") from error
    prefix = "submodule."
    sections = {}
    for item in result.stdout.split(b"\0"):
        if not item:
            continue
        key, separator, value = item.partition(b"\n")
        key = os.fsdecode(key)
        if key.startswith(prefix) and "." in key[len(prefix):]:
            section, field = key.rsplit(".", 1)
            if field in ("path", "url"):
                sections.setdefault(section, {})[field] = os.fsdecode(value) if separator else ""
    for section, values in sections.items():
        path = values.get("path", "")
        url = values.get("url", "").rstrip("/")
        repository = url.rsplit("/", 1)[-1].rsplit(":", 1)[-1]
        if (path == "vendor/raven" or section == "submodule.raven"
                or repository in ("raven", "raven.git")):
            yield section, path


def _find_raven_resolver(root):
    """Return the Raven path resolver for root, or None when Raven is absent."""
    declared = []
    for section, path in _declared_raven_dirs(root):
        candidate = root / path / RESOLVER_REL
        if not path or not candidate.is_file():
            raise RuntimeError(
                f"Raven submodule is not initialized; initialize {path or section} before continuing")
        declared.append(candidate)
    candidates = (root / "vendor/raven" / RESOLVER_REL, *declared, root / RESOLVER_REL)
    return next((p for p in candidates if p.is_file()), None)


def _links_to(active, expected):
    """True when active is a symlink to a directory that resolves to expected."""
    return active.is_symlink() and active.is_dir() and active.resolve(strict=True) == expected


def _prepare_raven_home(root, active, resolver):
    """Run the resolver and return the verified Raven home; fail closed on mismatch."""
    command = [sys.executable, "-I", "-B", str(resolver), "--project", str(root)]

    def query(flag):
        result = subprocess.run([*command, flag], stdout=subprocess.PIPE)
        if result.returncode:
            raise RuntimeError("Raven path lookup failed")
        value = os.fsdecode(result.stdout.removesuffix(b"\n"))
        if not value or not Path(value).is_absolute():
            raise RuntimeError("Raven returned an invalid absolute path")
        return Path(value)

    expected = query("--print-path")
    if expected.is_symlink():
        raise RuntimeError("configured Raven destination is a symlink")
    if os.path.lexists(active) and not _links_to(active, expected):
        raise RuntimeError("active Raven home does not match configured placement")
    result = subprocess.run(command)
    if result.returncode:
        raise _ResolverFailed(result.returncode)
    work = query("--print-home")
    if expected.is_symlink() or work != expected or not _links_to(active, expected):
        raise RuntimeError("prepared Raven home does not match configured placement")
    return work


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
    active = root / ".raven"
    try:
        resolver = _find_raven_resolver(root)
    except (OSError, subprocess.CalledProcessError, ValueError, RuntimeError) as error:
        print(error, file=sys.stderr)
        return 1
    if resolver:
        try:
            work = _prepare_raven_home(root, active, resolver)
        except _ResolverFailed as failure:
            return failure.returncode
        except (OSError, RuntimeError) as error:
            print(f"Invalid Raven home: {error}", file=sys.stderr)
            return 1
    else:
        work = active
        if os.path.lexists(work) and (work.is_symlink() or not work.is_dir()):
            print("Invalid local Raven scratch directory", file=sys.stderr)
            return 1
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
