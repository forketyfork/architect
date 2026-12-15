"""Exercise release policy and signing scripts without Apple credentials."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import unittest


SCRIPTS = Path(__file__).resolve().parent


class ReleaseWorkflow(unittest.TestCase):
    # Check the small set of security-sensitive declarations verbatim. Only
    # GitHub evaluates Actions expressions, but the actual shell runs here.
    workflow = (SCRIPTS.parent / ".github/workflows/release.yaml").read_text()
    preflight, build, cask = re.split(r"^  (?:build-macos|update-cask):$", workflow, flags=re.M)

    def test_signing_gate_matches_credentials_used_by_release_steps(self):
        self.assertIn("    if: ${{ !github.event.repository.fork }}", self.preflight.splitlines())
        self.assertIn("      ready: ${{ steps.check.outputs.ready }}", self.preflight.splitlines())
        self.assertIn("    needs: check-signing", self.build.splitlines())
        self.assertIn("    if: needs.check-signing.outputs.ready == 'true'", self.build.splitlines())
        expression = self.preflight.split("READY: >-")[1].split("run: |")[0].strip()
        required = re.findall(r"secrets\.(APPLE_\w+)", self.build)
        self.assertEqual(len(set(required)), 6)
        self.assertTrue(expression.startswith("${{") and expression.endswith("}}"))
        checks = expression[3:-2].split("&&")
        self.assertCountEqual(
            [check.strip() for check in checks],
            [f"secrets.{name} != ''" for name in required],
        )

    def test_preflight_on_tag_push_and_manual_dispatch(self):
        script = textwrap.dedent(self.preflight.split("run: |")[1])
        self.assertNotIn("${{", script)
        for event, ready, status, output in (
            ("push", "false", 1, ""),
            ("workflow_dispatch", "false", 0, "ready=false"),
            ("push", "true", 0, "ready=true"),
            ("workflow_dispatch", "true", 0, "ready=true"),
        ):
            with self.subTest(event=event, ready=ready), tempfile.NamedTemporaryFile() as step:
                result = subprocess.run(
                    ["bash", "-e", "-c", script],
                    env={"GITHUB_EVENT_NAME": event, "READY": ready, "GITHUB_OUTPUT": step.name},
                    capture_output=True, text=True,
                )
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(step.read().decode().strip(), output)

    def test_only_the_release_job_gets_write_access(self):
        blocks = re.finditer(r"(?m)^( *)permissions:.*\n(?:\1  .+\n)*", self.workflow)
        permissions = [match.group() for match in blocks]
        self.assertEqual([textwrap.dedent(block).strip() for block in permissions], [
            "permissions:\n  contents: read", "permissions:\n  contents: write",
        ])
        self.assertIn(permissions[1], self.build)

    def test_publishing_and_cask_update_require_a_version_tag_push(self):
        publish = self.build.split("      - name: Create Release\n")[1]
        condition = "if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')"
        self.assertIn("        " + condition, publish.splitlines())
        self.assertIn("    " + condition, self.cask.splitlines())
        self.assertIn("    needs: build-macos", self.cask.splitlines())

    def test_cask_names_only_the_bytes_the_build_signed(self):
        # The archive checksum leaves the signing job as an output of the step
        # that verified the archive, and update_cask.py must be given it.
        self.assertIn("archive-sha256: ${{ steps.package.outputs.sha256 }}", self.build)
        package = self.build.split("      - name: Package and verify release archive\n")[1].split("      - name:")[0]
        self.assertIn("        id: package", package)
        self.assertLess(package.index("stapler validate"), package.index('>> "$GITHUB_OUTPUT"'))
        self.assertIn("ARCHIVE_SHA256: ${{ needs.build-macos.outputs.archive-sha256 }}", self.cask)
        self.assertIn('--expected-sha256 "$ARCHIVE_SHA256"', self.cask)
        self.assertIn("releases/download/${TAG}/architect-macos-arm64.tar.gz", self.cask)


class MacOSRelease(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.app = root / "Architect.app"
        macos = self.app / "Contents/MacOS"
        (macos / "lib").mkdir(parents=True)
        (macos / "lib/test.dylib").touch()
        (macos / "architect-mcp").touch()
        (macos / "architect").touch()
        self.scratch = root / "temp"
        self.scratch.mkdir()
        self.trace = root / "trace"
        self.trace.touch()
        self.env = {
            "PATH": f"{root}:{os.environ['PATH']}",
            "TMPDIR": str(self.scratch),
            "TRACE": str(self.trace),
            "APPLE_CERTIFICATE_P12": "Zml4dHVyZQ==",
            "APPLE_CERTIFICATE_PASSWORD": "fixture-password",
            "APPLE_SIGNING_IDENTITY": "Developer ID Application: fixture",
            "APPLE_API_KEY_ID": "fixture-id",
            "APPLE_API_ISSUER_ID": "fixture-issuer",
            "APPLE_API_KEY_P8": "fixture-line-one\nfixture-line-two",
        }
        self.tool("security", """
echo "$1" >> "$TRACE"
case "$1" in
    create-keychain) touch "$4" ;;
    import) test "$(cat "$2")" = fixture ;;
    delete-keychain) rm "$2" ;;
    list-keychains)
        if [[ ${4:-} == -s ]]; then
            [[ $5 == */signing.keychain-db && $6 == /fixture/login.keychain-db ]]
        else
            echo '    "/fixture/login.keychain-db"'
        fi
        ;;
    find-identity) echo '  1) 0123ABCD "Developer ID Application: fixture"' ;;
esac
echo "fixture" >&2
test "$1" != "${FAIL_AT:-}"
""")
        self.tool("codesign", """
if [[ $1 == --verify ]]; then
    echo verify >> "$TRACE"
else
    [[ "$*" == *"--options runtime"* && "$*" == *"--timestamp"* ]]
    [[ "$*" == *"--keychain "* && "$*" == *"--sign Developer ID Application: fixture"* ]]
    if [[ ${!#} == *.app ]]; then
        [[ "$*" == *"--entitlements "*/macos/Architect.entitlements* ]]
    else
        [[ "$*" != *"--entitlements"* ]]
    fi
    basename "${!#}" >> "$TRACE"
fi
if [[ ${FAIL_AT:-} == codesign ]]; then
    echo "no usable identity: Developer ID Application: fixture" >&2
    exit 1
fi
echo "fixture" >&2
""")
        self.tool("ditto", 'touch "${!#}"')
        self.tool("xcrun", """
echo "$1 $2" >> "$TRACE"
if [[ $1 == notarytool ]]; then
    [[ $2 == submit && "$*" == *"--wait"* ]]
    echo "fixture" >&2
    [[ $4 == --key && $(cat "$5") == $'fixture-line-one\\nfixture-line-two' ]]
    printf '{"id":"00000000-0000-0000-0000-000000000000","status":"%s","message":"fixture"}' "${VERDICT:-Accepted}"
fi
test "$2" != "${FAIL_AT:-}"
""")
        self.tool("spctl", 'echo assess >> "$TRACE"')

    def tool(self, name, body):
        path = self.app.parent / name
        path.write_text("#!/usr/bin/env bash\nset -eu\n" + body + "\n")
        path.chmod(0o755)

    def invoke(self, script, *, success=True, **overrides):
        self.trace.write_text("")
        result = subprocess.run(
            ["bash", SCRIPTS / script, self.app],
            env={**self.env, **overrides}, capture_output=True, text=True,
        )
        self.assertNotIn("fixture", result.stdout + result.stderr)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertEqual(list(self.scratch.iterdir()), [])
        return self.trace.read_text().splitlines()

    def test_signs_inside_out_then_removes_keychain(self):
        calls = self.invoke("sign-macos.sh")
        self.assertEqual(calls[-5:], [
            "test.dylib", "architect-mcp", "Architect.app", "verify", "delete-keychain",
        ])

    def test_keychain_cleanup_on_error(self):
        for failure in ("import", "set-key-partition-list", "codesign", "delete-keychain"):
            with self.subTest(failure=failure):
                calls = self.invoke("sign-macos.sh", success=False, FAIL_AT=failure)
                self.assertEqual(calls[-1], "delete-keychain")

    def test_codesign_failure_is_diagnosable_without_the_identity(self):
        self.trace.write_text("")
        result = subprocess.run(
            ["bash", SCRIPTS / "sign-macos.sh", self.app],
            env={**self.env, "FAIL_AT": "codesign"}, capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no usable identity: <signing identity>", result.stderr)
        self.assertIn("kind 'Developer ID Application'", result.stderr)
        self.assertIn("relation: identical", result.stderr)
        self.assertIn("Valid code-signing identities in the temporary keychain: 1", result.stderr)
        self.assertNotIn("fixture", result.stdout + result.stderr)

    def test_no_ad_hoc_release(self):
        for identity in ("", "-"):
            self.assertEqual(self.invoke(
                "sign-macos.sh", success=False, APPLE_SIGNING_IDENTITY=identity,
            ), [])

    def test_missing_notary_key_stops_before_submission(self):
        self.assertEqual(self.invoke(
            "notarize-macos.sh", success=False, APPLE_API_KEY_P8="",
        ), [])

    def test_only_accepted_submissions_are_stapled(self):
        for verdict in ("Invalid", "In Progress", "Rejected"):
            with self.subTest(verdict=verdict):
                calls = self.invoke("notarize-macos.sh", success=False, VERDICT=verdict)
                self.assertEqual(calls, ["notarytool submit"])
        self.assertEqual(self.invoke("notarize-macos.sh"), [
            "notarytool submit", "stapler staple", "stapler validate", "assess",
        ])

    def test_submission_or_stapling_error_blocks_distribution(self):
        for failure in ("submit", "staple", "validate"):
            with self.subTest(failure=failure):
                calls = self.invoke("notarize-macos.sh", success=False, FAIL_AT=failure)
                self.assertTrue(calls[-1].endswith(failure))
