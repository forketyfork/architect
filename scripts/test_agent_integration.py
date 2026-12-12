"""Exercise `architect integrate` against stand-ins for the claude and codex CLIs."""

import contextlib
import importlib.util
import io
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("agent_integration", root / "src" / "agent_integration.py")
integration = importlib.util.module_from_spec(spec)
spec.loader.exec_module(integration)

SKILL = (root / "src" / "architect_skill.md").read_text(encoding="utf-8")

# Records its arguments; behaves like the real CLIs: `claude mcp add` refuses a
# duplicate, `codex mcp get` fails until an entry was added.
FAKE_CLI = """#!/bin/sh
echo "$0 $*" >> "$FAKE_CLI_LOG"
state="$FAKE_CLI_STATE/$(basename "$0")"
case "$(basename "$0") $1 $2" in
  "claude mcp add")
    if [ -e "$state" ]; then echo "MCP server architect already exists in user config" >&2; exit 1; fi
    : > "$state"; echo "Added" ;;
  "codex mcp get")
    [ -e "$state" ] || { echo "Error: No MCP server named 'architect' found." >&2; exit 1; } ;;
  "codex mcp add")
    : > "$state"; echo "Added global MCP server" ;;
esac
"""


class IntegrateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.home = base / "home"
        self.bin = base / "bin"
        self.state = base / "state"
        for directory in (self.home, self.bin, self.state):
            directory.mkdir()
        self.log = base / "cli.log"
        self.log.touch()
        self.env = {
            "HOME": str(self.home),
            "PATH": str(self.bin) + os.pathsep + "/usr/bin:/bin",
            "FAKE_CLI_LOG": str(self.log),
            "FAKE_CLI_STATE": str(self.state),
        }
        self.install_cli(integration.MCP_COMMAND)

    def install_cli(self, name):
        path = self.bin / name
        path.write_text(FAKE_CLI)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def integrate(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = integration.run_integrate(list(args), SKILL)
        return code, out.getvalue(), err.getvalue()

    def calls(self):
        return [line.split(" ", 1)[1] for line in self.log.read_text().splitlines()]

    def test_claude_is_registered_at_user_scope_and_skill_installed(self):
        self.install_cli("claude")
        code, out, _ = self.integrate("claude")
        self.assertEqual(code, 0)
        self.assertEqual(self.calls(), ["mcp add --scope user architect -- architect-mcp"])
        skill = self.home / ".claude" / "skills" / "architect" / "SKILL.md"
        self.assertEqual(skill.read_text(), SKILL)
        self.assertIn("Installed skill", out)

    def test_running_twice_changes_nothing(self):
        self.install_cli("claude")
        self.assertEqual(self.integrate("claude")[0], 0)
        skill = self.home / ".claude" / "skills" / "architect" / "SKILL.md"
        mtime = skill.stat().st_mtime_ns
        code, out, _ = self.integrate("claude")
        self.assertEqual(code, 0)
        self.assertIn("already registered", out)
        self.assertIn("already up to date", out)
        self.assertEqual(skill.stat().st_mtime_ns, mtime)

    def test_stale_skill_is_replaced(self):
        self.install_cli("claude")
        skill = self.home / ".claude" / "skills" / "architect" / "SKILL.md"
        skill.parent.mkdir(parents=True)
        skill.write_text("old")
        code, out, _ = self.integrate("claude")
        self.assertEqual(code, 0)
        self.assertEqual(skill.read_text(), SKILL)
        self.assertIn("Updated skill", out)

    def test_claude_config_dir_selects_the_skills_directory(self):
        self.install_cli("claude")
        self.env["CLAUDE_CONFIG_DIR"] = str(self.home / "alt")
        self.assertEqual(self.integrate("claude")[0], 0)
        self.assertTrue((self.home / "alt" / "skills" / "architect" / "SKILL.md").is_file())
        self.assertFalse((self.home / ".claude").exists())

    def test_existing_codex_entry_is_left_alone(self):
        self.install_cli("codex")
        (self.state / "codex").touch()
        code, out, _ = self.integrate("codex")
        self.assertEqual(code, 0)
        self.assertEqual(self.calls(), ["mcp get architect"])
        self.assertIn("left unchanged", out)
        self.assertTrue((self.home / ".agents" / "skills" / "architect" / "SKILL.md").is_file())

    def test_missing_codex_entry_is_added(self):
        self.install_cli("codex")
        self.assertEqual(self.integrate("codex")[0], 0)
        self.assertEqual(self.calls(), ["mcp get architect", "mcp add architect -- architect-mcp"])

    def test_default_target_skips_agents_that_are_not_installed(self):
        self.install_cli("claude")
        code, out, _ = self.integrate()
        self.assertEqual(code, 0)
        self.assertIn("Skipped codex", out)
        self.assertFalse((self.home / ".agents").exists())

    def test_named_agent_that_is_not_installed_fails(self):
        code, _, err = self.integrate("codex")
        self.assertEqual(code, 1)
        self.assertIn("codex is not on PATH", err)

    def test_no_agents_at_all_fails(self):
        code, _, err = self.integrate()
        self.assertEqual(code, 1)
        self.assertIn("Neither claude nor codex", err)

    def test_missing_helper_names_the_remedy(self):
        self.install_cli("claude")
        (self.bin / integration.MCP_COMMAND).unlink()
        code, _, err = self.integrate("claude")
        self.assertEqual(code, 1)
        self.assertIn("--mcp-path", err)
        self.assertEqual(self.calls(), [])

    def test_explicit_helper_path_is_registered_absolute(self):
        self.install_cli("claude")
        helper = self.bin / "elsewhere-mcp"
        helper.write_text("#!/bin/sh\n")
        helper.chmod(0o755)
        (self.bin / integration.MCP_COMMAND).unlink()
        self.assertEqual(self.integrate("claude", "--mcp-path", str(helper))[0], 0)
        self.assertEqual(self.calls(), [f"mcp add --scope user architect -- {helper}"])

    def test_registration_failure_is_reported_and_skips_the_skill(self):
        broken = self.bin / "claude"
        broken.write_text("#!/bin/sh\necho 'boom' >&2\nexit 3\n")
        broken.chmod(0o755)
        code, _, err = self.integrate("claude")
        self.assertEqual(code, 1)
        self.assertIn("boom", err)
        self.assertFalse((self.home / ".claude").exists())

    def test_unknown_argument_prints_usage(self):
        code, _, err = self.integrate("gemini")
        self.assertEqual(code, 1)
        self.assertIn("Usage: architect integrate", err)


class SkillTests(unittest.TestCase):
    def test_frontmatter_names_the_skill_and_describes_when_to_use_it(self):
        lines = SKILL.splitlines()
        self.assertEqual(lines[0], "---")
        closing = lines.index("---", 1)
        fields = dict(line.split(": ", 1) for line in lines[1:closing])
        self.assertEqual(fields["name"], integration.SKILL_NAME)
        self.assertIn("Architect", fields["description"])

    def test_text_survives_embedding_in_a_raw_string(self):
        self.assertNotIn("'''", SKILL)
        self.assertFalse(SKILL.endswith("\\"))


if __name__ == "__main__":
    unittest.main()
