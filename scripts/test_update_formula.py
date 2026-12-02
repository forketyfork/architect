#!/usr/bin/env python3
"""Tests for update_formula.py: Zig pin to Homebrew formula mapping and the formula edit."""
import hashlib
import http.server
import io
import json
import os
import tarfile
import tempfile
import threading
import unittest

import update_formula as uf

FIXTURE_FORMULA = """class Architect < Formula
  desc "Terminal window manager"
  url "https://github.com/forketyfork/architect/archive/refs/tags/v0.72.1.tar.gz"
  sha256 "32864f9162d2fbdb600e8ca04eb3ed2cbcc0476f5020a348285b46b5145fc292"
  license "MIT"

  depends_on "pkg-config" => :build
  depends_on "zig@0.16" => :build
  depends_on "sdl3"

  def install
    system "zig", "build"
  end
end
"""

NEW_URL = "https://github.com/forketyfork/architect/archive/refs/tags/v0.73.0.tar.gz"


def zon(pin):
    return f'.{{\n    .name = .architect,\n    .minimum_zig_version = "{pin}",\n}}\n'


def make_tarball(directory, files):
    path = os.path.join(directory, "source.tar.gz")
    with tarfile.open(path, "w:gz") as archive:
        for name, content in files.items():
            data = content.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return path


def homebrew(**stable_by_name):
    """A fetch_formula stand-in; names absent from the mapping do not exist."""

    def fetch(name):
        stable = stable_by_name.get(name.replace("@", "_").replace(".", "_"))
        return None if stable is None else {"versions": {"stable": stable}}

    return fetch


class ResolveZigFormula(unittest.TestCase):
    def test_plain_zig_when_it_is_the_pinned_minor(self):
        self.assertEqual(uf.resolve_zig_formula("0.17.1", homebrew(zig="0.17.1")), "zig")

    def test_plain_zig_when_its_patch_is_newer_than_the_pin(self):
        self.assertEqual(uf.resolve_zig_formula("0.17.0", homebrew(zig="0.17.2")), "zig")

    def test_versioned_formula_when_plain_zig_moved_on(self):
        fetch = homebrew(zig="0.17.1", zig_0_16="0.16.0")
        self.assertEqual(uf.resolve_zig_formula("0.16.0", fetch), "zig@0.16")

    def test_fails_when_plain_zig_is_older_than_the_pin_and_no_versioned_formula_exists(self):
        with self.assertRaisesRegex(uf.FormulaUpdateError, r"no Homebrew formula provides Zig 0\.17\.1"):
            uf.resolve_zig_formula("0.17.1", homebrew(zig="0.17.0"))

    def test_fails_for_a_minor_release_homebrew_does_not_have_yet(self):
        with self.assertRaisesRegex(uf.FormulaUpdateError, r"zig \(0\.17\.1\), zig@0\.18 \(no such formula\)"):
            uf.resolve_zig_formula("0.18.0", homebrew(zig="0.17.1", zig_0_16="0.16.0"))

    def test_fails_when_the_versioned_formula_is_older_than_the_pin(self):
        with self.assertRaises(uf.FormulaUpdateError):
            uf.resolve_zig_formula("0.16.1", homebrew(zig="0.17.1", zig_0_16="0.16.0"))

    def test_does_not_accept_a_newer_minor_release(self):
        with self.assertRaises(uf.FormulaUpdateError):
            uf.resolve_zig_formula("0.16.0", homebrew(zig="0.17.1"))

    def test_rejects_a_pin_that_is_not_a_full_version(self):
        with self.assertRaisesRegex(uf.FormulaUpdateError, "not a MAJOR.MINOR.PATCH"):
            uf.resolve_zig_formula("0.17", homebrew(zig="0.17.1"))


class RewriteFormula(unittest.TestCase):
    def test_updates_url_checksum_and_zig_dependency_only(self):
        sha = "a" * 64
        updated = uf.rewrite_formula(FIXTURE_FORMULA, NEW_URL, sha, "zig")
        expected = (
            FIXTURE_FORMULA.replace("v0.72.1.tar.gz", "v0.73.0.tar.gz")
            .replace("32864f9162d2fbdb600e8ca04eb3ed2cbcc0476f5020a348285b46b5145fc292", sha)
            .replace('"zig@0.16"', '"zig"')
        )
        self.assertEqual(updated, expected)

    def test_switches_back_to_a_versioned_dependency(self):
        updated = uf.rewrite_formula(FIXTURE_FORMULA.replace('"zig@0.16"', '"zig"'), NEW_URL, "b" * 64, "zig@0.18")
        self.assertIn('depends_on "zig@0.18" => :build', updated)

    def test_fails_when_the_formula_has_no_zig_dependency(self):
        formula = FIXTURE_FORMULA.replace('  depends_on "zig@0.16" => :build\n', "")
        with self.assertRaisesRegex(uf.FormulaUpdateError, "found 0"):
            uf.rewrite_formula(formula, NEW_URL, "a" * 64, "zig")

    def test_fails_when_the_formula_has_two_zig_dependencies(self):
        formula = FIXTURE_FORMULA.replace('  depends_on "sdl3"\n', '  depends_on "zig" => :build\n')
        with self.assertRaisesRegex(uf.FormulaUpdateError, "found 2"):
            uf.rewrite_formula(formula, NEW_URL, "a" * 64, "zig")

    def test_fails_when_the_url_line_is_missing(self):
        formula = FIXTURE_FORMULA.replace('  url "https://github.com/forketyfork/architect/archive/refs/tags/v0.72.1.tar.gz"\n', "")
        with self.assertRaisesRegex(uf.FormulaUpdateError, "url"):
            uf.rewrite_formula(formula, NEW_URL, "a" * 64, "zig")


class ReadPin(unittest.TestCase):
    def test_reads_the_pin_from_the_archive_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            tarball = make_tarball(tmp, {"architect-0.73.0/build.zig.zon": zon("0.17.1")})
            self.assertEqual(uf.read_minimum_zig_version(uf.read_zon_from_tarball(tarball)), "0.17.1")

    def test_ignores_nested_build_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            tarball = make_tarball(
                tmp,
                {"architect-0.73.0/build.zig.zon": zon("0.17.1"), "architect-0.73.0/vendor/build.zig.zon": zon("0.1.0")},
            )
            self.assertEqual(uf.read_minimum_zig_version(uf.read_zon_from_tarball(tarball)), "0.17.1")

    def test_fails_without_a_build_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            tarball = make_tarball(tmp, {"architect-0.73.0/README.md": "hi"})
            with self.assertRaisesRegex(uf.FormulaUpdateError, "found 0"):
                uf.read_zon_from_tarball(tarball)

    def test_fails_without_a_pin(self):
        with self.assertRaisesRegex(uf.FormulaUpdateError, "found 0"):
            uf.read_minimum_zig_version(".{ .name = .architect }")


class FakeFormulaeApi(http.server.BaseHTTPRequestHandler):
    records = {}

    def do_GET(self):
        name = self.path.rsplit("/", 1)[-1].removesuffix(".json")
        record = self.records.get(name)
        if record == "error":
            self.send_response(500)
            self.end_headers()
            return
        if record is None:
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps({"versions": {"stable": record}}).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


class Main(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.server = http.server.HTTPServer(("127.0.0.1", 0), FakeFormulaeApi)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.api = f"http://127.0.0.1:{self.server.server_port}"
        self.formula = os.path.join(self.tmp.name, "architect.rb")
        with open(self.formula, "w", encoding="utf-8") as handle:
            handle.write(FIXTURE_FORMULA)

    def run_main(self, pin):
        tarball = make_tarball(self.tmp.name, {"architect-0.73.0/build.zig.zon": zon(pin)})
        status = uf.main(["--formula", self.formula, "--url", NEW_URL, "--tarball", tarball, "--formulae-api", self.api])
        with open(tarball, "rb") as handle:
            return status, hashlib.sha256(handle.read()).hexdigest()

    def formula_text(self):
        with open(self.formula, encoding="utf-8") as handle:
            return handle.read()

    def test_rewrites_the_formula_from_the_tarball(self):
        FakeFormulaeApi.records = {"zig": "0.17.1", "zig@0.16": "0.16.0"}
        status, sha = self.run_main("0.17.1")
        self.assertEqual(status, 0)
        text = self.formula_text()
        self.assertIn(f'url "{NEW_URL}"', text)
        self.assertIn(f'sha256 "{sha}"', text)
        self.assertIn('depends_on "zig" => :build', text)

    def test_keeps_a_versioned_dependency_for_an_older_pin(self):
        FakeFormulaeApi.records = {"zig": "0.17.1", "zig@0.16": "0.16.0"}
        status, _ = self.run_main("0.16.0")
        self.assertEqual(status, 0)
        self.assertIn('depends_on "zig@0.16" => :build', self.formula_text())

    def test_leaves_the_formula_untouched_when_no_formula_matches(self):
        FakeFormulaeApi.records = {"zig": "0.17.1"}
        status, _ = self.run_main("0.18.0")
        self.assertEqual(status, 1)
        self.assertEqual(self.formula_text(), FIXTURE_FORMULA)

    def test_fails_loudly_on_an_api_error_instead_of_guessing(self):
        FakeFormulaeApi.records = {"zig": "error"}
        status, _ = self.run_main("0.17.1")
        self.assertEqual(status, 1)
        self.assertEqual(self.formula_text(), FIXTURE_FORMULA)


if __name__ == "__main__":
    unittest.main()
