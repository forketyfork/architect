#!/usr/bin/env python3
"""Point Formula/architect.rb at a release tarball and the Zig it needs.

Usage:
    update_formula.py --formula FILE --url URL --tarball FILE [--formulae-api URL]

The release workflow downloads the tagged source tarball and runs this script
on it. The script

  * replaces the formula's `url` and (first) `sha256` with the tarball's,
  * reads the Zig version the tarball's own `build.zig.zon` pins as
    `.minimum_zig_version`, and
  * sets the formula's Zig build dependency to the Homebrew formula that
    provides that Zig: plain `zig` when homebrew-core's `zig` is the pinned
    minor release (same major.minor, patch at least the pin), otherwise the
    versioned `zig@X.Y` formula under the same condition.

Every edit must match exactly once, and the script exits non-zero without
touching the formula when no Homebrew formula provides the pinned Zig.
"""
import argparse
import hashlib
import json
import re
import sys
import tarfile
import urllib.error
import urllib.request

FORMULAE_API = "https://formulae.brew.sh/api/formula"

ZON_PIN = re.compile(r'^\s*\.minimum_zig_version\s*=\s*"([^"]*)"\s*,?\s*$', re.MULTILINE)
VERSION = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
URL_LINE = re.compile(r'^(\s*url ")[^"]+\.tar\.gz(")$', re.MULTILINE)
SHA_LINE = re.compile(r'^(\s*sha256 ")[0-9a-f]{64}(")$', re.MULTILINE)
ZIG_DEPENDENCY = re.compile(r'^(\s*depends_on ")zig(?:@[0-9.]+)?(" => :build)$', re.MULTILINE)


class FormulaUpdateError(Exception):
    pass


def parse_version(text, what):
    match = VERSION.match(text)
    if not match:
        raise FormulaUpdateError(f"{what} {text!r} is not a MAJOR.MINOR.PATCH version")
    return tuple(int(part) for part in match.groups())


def read_zon_from_tarball(tarball_path):
    with tarfile.open(tarball_path) as archive:
        # A GitHub archive nests everything under one directory.
        members = [
            member
            for member in archive.getmembers()
            if member.isfile() and member.name.count("/") == 1 and member.name.endswith("/build.zig.zon")
        ]
        if len(members) != 1:
            raise FormulaUpdateError(f"expected one top-level build.zig.zon in {tarball_path}, found {len(members)}")
        manifest = archive.extractfile(members[0])
        if manifest is None:
            raise FormulaUpdateError(f"{members[0].name} in {tarball_path} is not a regular file")
        return manifest.read().decode("utf-8")


def read_minimum_zig_version(zon_text):
    pins = ZON_PIN.findall(zon_text)
    if len(pins) != 1:
        raise FormulaUpdateError(f"expected one .minimum_zig_version in build.zig.zon, found {len(pins)}")
    parse_version(pins[0], ".minimum_zig_version")
    return pins[0]


def provides_pin(stable, pin):
    s_major, s_minor, s_patch = parse_version(stable, "Homebrew version")
    p_major, p_minor, p_patch = parse_version(pin, "pinned version")
    return (s_major, s_minor) == (p_major, p_minor) and s_patch >= p_patch


def resolve_zig_formula(pin, fetch_formula):
    """Return the Homebrew formula name that provides the pinned Zig.

    fetch_formula(name) returns the formula's API record, or None when no such
    formula exists.
    """
    major, minor, _ = parse_version(pin, "pinned version")
    tried = []
    for name in ("zig", f"zig@{major}.{minor}"):
        record = fetch_formula(name)
        if record is None:
            tried.append(f"{name} (no such formula)")
            continue
        stable = record["versions"]["stable"]
        if provides_pin(stable, pin):
            return name
        tried.append(f"{name} ({stable})")
    raise FormulaUpdateError(
        f"no Homebrew formula provides Zig {pin} (the pinned minor release): tried " + ", ".join(tried)
    )


def fetch_formula_from_api(api_base):
    def fetch(name):
        url = f"{api_base}/{name}.json"
        try:
            with urllib.request.urlopen(url, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            error.close()
            if error.code == 404:
                return None
            raise FormulaUpdateError(f"GET {url} failed: HTTP {error.code}") from error
        except urllib.error.URLError as error:
            raise FormulaUpdateError(f"GET {url} failed: {error.reason}") from error

    return fetch


def replace_once(pattern, replacement, text, what):
    matches = pattern.findall(text)
    if len(matches) != 1:
        raise FormulaUpdateError(f"expected exactly one {what} line in the formula, found {len(matches)}")
    return pattern.sub(replacement, text)


def rewrite_formula(formula_text, url, sha256, zig_formula):
    formula_text = replace_once(URL_LINE, lambda m: f"{m.group(1)}{url}{m.group(2)}", formula_text, "url")
    formula_text = replace_once(SHA_LINE, lambda m: f"{m.group(1)}{sha256}{m.group(2)}", formula_text, "sha256")
    return replace_once(
        ZIG_DEPENDENCY,
        lambda m: f'{m.group(1)}{zig_formula}{m.group(2)}',
        formula_text,
        'depends_on "zig..." => :build',
    )


def file_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--formula", required=True, help="formula file to rewrite in place")
    parser.add_argument("--url", required=True, help="release tarball URL to put in the formula")
    parser.add_argument("--tarball", required=True, help="local copy of that tarball")
    parser.add_argument("--formulae-api", default=FORMULAE_API, help="Homebrew formula API base URL")
    args = parser.parse_args(argv)

    try:
        pin = read_minimum_zig_version(read_zon_from_tarball(args.tarball))
        zig_formula = resolve_zig_formula(pin, fetch_formula_from_api(args.formulae_api))
        with open(args.formula, encoding="utf-8") as handle:
            original = handle.read()
        updated = rewrite_formula(original, args.url, file_sha256(args.tarball), zig_formula)
    except FormulaUpdateError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    with open(args.formula, "w", encoding="utf-8") as handle:
        handle.write(updated)
    print(f"build.zig.zon pins Zig {pin}; formula depends on {zig_formula}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
