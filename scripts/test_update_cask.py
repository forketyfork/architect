#!/usr/bin/env python3
"""Tests for update_cask.py: the cask edit and the checksum gate."""
import hashlib
import os
import tempfile
import unittest

import update_cask as uc

OLD_SHA = "0" * 64

FIXTURE_CASK = f"""cask "architect" do
  version "0.74.1"
  sha256 "{OLD_SHA}"

  url "https://github.com/forketyfork/architect/releases/download/v#{{version}}/architect-macos-arm64.tar.gz"
  name "Architect"

  app "Architect.app"
end
"""


class RewriteCask(unittest.TestCase):
    def test_updates_version_and_checksum_only(self):
        updated = uc.rewrite_cask(FIXTURE_CASK, "0.75.0", "a" * 64)
        self.assertEqual(updated, FIXTURE_CASK.replace("0.74.1", "0.75.0").replace(OLD_SHA, "a" * 64))

    def test_keeps_the_url_interpolated_from_the_version(self):
        self.assertIn("v#{version}/", uc.rewrite_cask(FIXTURE_CASK, "0.75.0", "a" * 64))

    def test_rejects_malformed_versions(self):
        for version in ("v0.75.0", "0.75", "0.75.0-rc1", ""):
            with self.subTest(version=version), self.assertRaisesRegex(uc.CaskUpdateError, "version"):
                uc.rewrite_cask(FIXTURE_CASK, version, "a" * 64)

    def test_rejects_malformed_checksums(self):
        for sha in ("A" * 64, "a" * 63, "sha256:" + "a" * 64):
            with self.subTest(sha=sha), self.assertRaisesRegex(uc.CaskUpdateError, "checksum"):
                uc.rewrite_cask(FIXTURE_CASK, "0.75.0", sha)

    def test_fails_when_a_line_is_missing_or_duplicated(self):
        cases = {
            "version": FIXTURE_CASK.replace('  version "0.74.1"\n', ""),
            "sha256": FIXTURE_CASK.replace(f'  sha256 "{OLD_SHA}"\n', ""),
        }
        for what, cask in cases.items():
            with self.subTest(what=what), self.assertRaisesRegex(uc.CaskUpdateError, f"{what}.*found 0"):
                uc.rewrite_cask(cask, "0.75.0", "a" * 64)
        duplicated = FIXTURE_CASK.replace("  app ", '  version "0.1.0"\n  app ')
        with self.assertRaisesRegex(uc.CaskUpdateError, "version.*found 2"):
            uc.rewrite_cask(duplicated, "0.75.0", "a" * 64)


class Main(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cask = os.path.join(tmp.name, "architect.rb")
        self.asset = os.path.join(tmp.name, "architect-macos-arm64.tar.gz")
        with open(self.cask, "w", encoding="utf-8") as handle:
            handle.write(FIXTURE_CASK)
        with open(self.asset, "wb") as handle:
            handle.write(b"signed bytes")
        self.sha = hashlib.sha256(b"signed bytes").hexdigest()

    def cask_text(self):
        with open(self.cask, encoding="utf-8") as handle:
            return handle.read()

    def run_main(self, *extra):
        return uc.main(["--cask", self.cask, "--version", "0.75.0", "--asset", self.asset, *extra])

    def test_takes_the_checksum_from_the_asset(self):
        self.assertEqual(self.run_main(), 0)
        self.assertIn(f'sha256 "{self.sha}"', self.cask_text())
        self.assertIn('version "0.75.0"', self.cask_text())

    def test_accepts_the_checksum_the_build_computed(self):
        self.assertEqual(self.run_main("--expected-sha256", self.sha), 0)
        self.assertIn(f'sha256 "{self.sha}"', self.cask_text())

    def test_refuses_an_asset_that_differs_from_the_build(self):
        self.assertEqual(self.run_main("--expected-sha256", "b" * 64), 1)
        self.assertEqual(self.cask_text(), FIXTURE_CASK)

    def test_refuses_an_empty_expected_checksum(self):
        self.assertEqual(self.run_main("--expected-sha256", ""), 1)
        self.assertEqual(self.cask_text(), FIXTURE_CASK)

    def test_leaves_the_cask_untouched_when_the_asset_is_missing(self):
        os.remove(self.asset)
        self.assertEqual(self.run_main(), 1)
        self.assertEqual(self.cask_text(), FIXTURE_CASK)


if __name__ == "__main__":
    unittest.main()
