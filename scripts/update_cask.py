#!/usr/bin/env python3
"""Point Casks/architect.rb at a published release asset.

Usage:
    update_cask.py --cask FILE --version X.Y.Z --asset FILE [--expected-sha256 HEX]

The release workflow downloads the asset it just published and runs this script
on it. The script replaces the cask's `version` and `sha256` with the version
and the asset's checksum. When --expected-sha256 is given (the checksum the
build job computed for the archive it uploaded), the script refuses to touch the
cask unless the downloaded asset has exactly that checksum, so the cask can only
ever name the bytes that were built, signed, and notarized.

Every edit must match exactly once, and the cask is left unchanged on failure.
"""
import argparse
import hashlib
import re
import sys

VERSION = re.compile(r"^\d+\.\d+\.\d+$")
SHA256 = re.compile(r"^[0-9a-f]{64}$")
VERSION_LINE = re.compile(r'^(\s*version ")[^"]*(")$', re.MULTILINE)
SHA_LINE = re.compile(r'^(\s*sha256 ")[0-9a-f]{64}(")$', re.MULTILINE)


class CaskUpdateError(Exception):
    pass


def replace_once(pattern, value, text, what):
    matches = pattern.findall(text)
    if len(matches) != 1:
        raise CaskUpdateError(f"expected exactly one {what} line in the cask, found {len(matches)}")
    return pattern.sub(lambda m: f"{m.group(1)}{value}{m.group(2)}", text)


def rewrite_cask(cask_text, version, sha256):
    if not VERSION.match(version):
        raise CaskUpdateError(f"version {version!r} is not MAJOR.MINOR.PATCH")
    if not SHA256.match(sha256):
        raise CaskUpdateError(f"checksum {sha256!r} is not a lowercase SHA-256 hex digest")
    cask_text = replace_once(VERSION_LINE, version, cask_text, "version")
    return replace_once(SHA_LINE, sha256, cask_text, "sha256")


def file_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--cask", required=True, help="cask file to rewrite in place")
    parser.add_argument("--version", required=True, help="release version without the leading v")
    parser.add_argument("--asset", required=True, help="local copy of the published release archive")
    parser.add_argument("--expected-sha256", help="checksum the build job computed for the archive")
    args = parser.parse_args(argv)

    try:
        sha256 = file_sha256(args.asset)
        if args.expected_sha256 is not None and sha256 != args.expected_sha256:
            raise CaskUpdateError(
                f"published asset has checksum {sha256}, but the build produced {args.expected_sha256}"
            )
        with open(args.cask, encoding="utf-8") as handle:
            original = handle.read()
        updated = rewrite_cask(original, args.version, sha256)
    except (CaskUpdateError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    with open(args.cask, "w", encoding="utf-8") as handle:
        handle.write(updated)
    print(f"cask now installs {args.version} with sha256 {sha256}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
