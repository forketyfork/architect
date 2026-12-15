"""Exercise release scripts with stand-ins for the macOS tools on both CI hosts."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent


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
    basename "${!#}" >> "$TRACE"
fi
echo "fixture" >&2
test "${FAIL_AT:-}" != codesign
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
