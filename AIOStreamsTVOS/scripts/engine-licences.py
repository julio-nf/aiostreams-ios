#!/usr/bin/env python3
"""
Writes App/Support/EngineLicences.swift: the crates.io crates the engine is built with, from
Engine/Cargo.lock, with each one's licence and repository, for the page's Licences list
(`AppAnswers.licenses`). Run it after Engine/Cargo.lock changes.

    python3 scripts/engine-licences.py                  # cargo metadata, from Engine/ (needs cargo)
    python3 scripts/engine-licences.py --crates-io      # crates.io's API instead, for a machine without cargo
"""
import json
import pathlib
import re
import subprocess
import sys
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
LOCK = ROOT / "Engine" / "Cargo.lock"
OUT = ROOT / "App" / "Support" / "EngineLicences.swift"
AGENT = "AIOStreamsTVOS licence list (github.com/mickey2266/AIOStreamsTVOS)"


def locked():
    """The crates.io packages in Cargo.lock, as (name, version)."""
    packages = []
    for block in LOCK.read_text().split("[[package]]")[1:]:
        name = re.search(r'^name = "([^"]+)"', block, re.M).group(1)
        version = re.search(r'^version = "([^"]+)"', block, re.M).group(1)
        if re.search(r'^source = "registry\+', block, re.M):
            packages.append((name, version))
    return packages


def from_cargo():
    """Each locked crate's licence and repository, as cargo reads them from the crates themselves."""
    out = subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--locked"],
        cwd=ROOT / "Engine", check=True, capture_output=True, text=True,
    ).stdout
    known = {(p["name"], p["version"]): p for p in json.loads(out)["packages"]}
    found = {}
    for key in locked():
        p = known.get(key)
        if p:
            found[key] = (p.get("license"), p.get("repository"))
    return found


def get(url):
    request = urllib.request.Request(url, headers={"User-Agent": AGENT})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=30) as r:
                return json.load(r)
        except Exception:
            if attempt == 2:
                raise
            time.sleep(2)


def from_crates_io():
    """The same from crates.io's API, a second between asks, as its crawler policy asks."""
    found = {}
    for name, version in locked():
        licence = get(f"https://crates.io/api/v1/crates/{name}/{version}")["version"]["license"]
        time.sleep(1)
        repository = get(f"https://crates.io/api/v1/crates/{name}")["crate"]["repository"]
        time.sleep(1)
        found[(name, version)] = (licence, repository)
    return found


def swift(found):
    def text(s):
        return json.dumps(s, ensure_ascii=False)

    rows = []
    for (name, version), (licence, repository) in sorted(found.items()):
        url = repository or f"https://crates.io/crates/{name}"
        rows.append(
            f"    EngineCrate(name: {text(name)}, version: {text(version)}, "
            f"licence: {text(licence or 'unknown')}, url: {text(url)}),"
        )
    return (
        "// Written by scripts/engine-licences.py from Engine/Cargo.lock; run it again after the lock changes.\n"
        "\n"
        "/// A crates.io crate the engine is built with, for the page's Licences list (`AppAnswers.licenses`).\n"
        "struct EngineCrate {\n"
        "    let name: String\n"
        "    let version: String\n"
        "    /// Its SPDX expression, as the crate declares it.\n"
        "    let licence: String\n"
        "    let url: String\n"
        "}\n"
        "\n"
        "let engineCrates: [EngineCrate] = [\n" + "\n".join(rows) + "\n]\n"
    )


def main():
    found = from_crates_io() if "--crates-io" in sys.argv else from_cargo()
    missing = sorted(set(locked()) - set(found))
    if missing:
        sys.exit("No licence found for " + ", ".join(f"{n} {v}" for n, v in missing))
    OUT.write_text(swift(found))
    print(f"Wrote {len(found)} crates to {OUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
