#!/usr/bin/env python3
"""Regenerate or validate index.json, the extension distribution index.

Each top-level directory containing a manifest.lua is one extension. The
index entry records the manifest identity and every file in the extension
directory with its SHA-256, so a client can download the files from
https://raw.githubusercontent.com/watashi-00/aither-extensions/main/<path>
and verify each checksum before loading anything.

Usage:
    python3 scripts/generate_index.py           # rewrite index.json
    python3 scripts/generate_index.py --check   # fail if index.json is stale
"""

import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INDEX_PATH = ROOT / "index.json"
SKIP_DIRS = {".git", ".github", "scripts", "__pycache__"}

MANIFEST_FIELDS = {
    "name": re.compile(r'^\s*name\s*=\s*"([^"]+)"', re.MULTILINE),
    "version": re.compile(r'^\s*version\s*=\s*"([^"]+)"', re.MULTILINE),
    "aither_version": re.compile(
        r'^\s*aither_version\s*=\s*"([^"]+)"', re.MULTILINE),
    "compatibility": re.compile(
        r"^\s*compatibility\s*=\s*(\d+)", re.MULTILINE),
}


def parse_manifest(path: Path) -> dict:
    text = path.read_text(encoding="utf-8")
    parsed = {}
    for field, pattern in MANIFEST_FIELDS.items():
        match = pattern.search(text)
        if match is None:
            raise SystemExit(f"{path}: manifest is missing {field}")
        parsed[field] = match.group(1)
    parsed["compatibility"] = int(parsed["compatibility"])
    return parsed


def extension_files(directory: Path) -> list:
    files = []
    for path in sorted(directory.rglob("*")):
        if not path.is_file():
            continue
        if "__pycache__" in path.parts or path.name.endswith(".pyc"):
            continue
        relative = path.relative_to(ROOT).as_posix()
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        files.append({"path": relative, "sha256": digest})
    return files


def build_index() -> dict:
    entries = []
    for directory in sorted(ROOT.iterdir()):
        if not directory.is_dir() or directory.name in SKIP_DIRS:
            continue
        manifest_path = directory / "manifest.lua"
        if not manifest_path.is_file():
            continue
        manifest = parse_manifest(manifest_path)
        entries.append({
            "name": directory.name,
            "package": manifest["name"],
            "version": manifest["version"],
            "aither_version": manifest["aither_version"],
            "compatibility": manifest["compatibility"],
            "path": directory.name,
            "files": extension_files(directory),
        })
    if not entries:
        raise SystemExit("no extension directories with manifest.lua found")
    return {"entries": entries}


def render(index: dict) -> str:
    return json.dumps(index, indent=2) + "\n"


def main() -> int:
    expected = render(build_index())
    if "--check" in sys.argv[1:]:
        if not INDEX_PATH.is_file():
            print("index.json is missing; run scripts/generate_index.py",
                  file=sys.stderr)
            return 1
        actual = INDEX_PATH.read_text(encoding="utf-8")
        if actual != expected:
            print("index.json is stale; run scripts/generate_index.py",
                  file=sys.stderr)
            return 1
        print("index.json is up to date")
        return 0
    INDEX_PATH.write_text(expected, encoding="utf-8")
    print(f"wrote {INDEX_PATH.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
