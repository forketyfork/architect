"""Included in Architect's generated shell helper: `architect integrate`."""

import os
import shutil
import subprocess
import sys

MCP_SERVER_NAME = "architect"
MCP_COMMAND = "architect-mcp"
SKILL_NAME = "architect"
AGENTS = ("claude", "codex")
INTEGRATE_USAGE = "Usage: architect integrate [claude|codex|all] [--mcp-path PATH]"


class IntegrationError(Exception):
    pass


def run_agent_cli(argv):
    result = subprocess.run(argv, capture_output=True, text=True)
    return result.returncode, (result.stdout + result.stderr).strip()


def resolve_mcp_command(explicit_path):
    if explicit_path:
        path = os.path.abspath(os.path.expanduser(explicit_path))
        if not (os.path.isfile(path) and os.access(path, os.X_OK)):
            raise IntegrationError(f"{path} is not an executable file")
        return path
    if shutil.which(MCP_COMMAND) is None:
        raise IntegrationError(
            f"{MCP_COMMAND} is not on PATH; pass --mcp-path to the copy inside Architect.app "
            "(Contents/MacOS/architect-mcp)"
        )
    # The bare name keeps working across Homebrew upgrades.
    return MCP_COMMAND


def register_claude_mcp(command):
    code, output = run_agent_cli(["claude", "mcp", "add", "--scope", "user", MCP_SERVER_NAME, "--", command])
    if code == 0:
        return f"Registered the {MCP_SERVER_NAME} MCP server with Claude Code (user scope)."
    if "already exists" in output:
        return f"The {MCP_SERVER_NAME} MCP server is already registered with Claude Code (user scope)."
    raise IntegrationError(f"claude mcp add failed: {output}")


def register_codex_mcp(command):
    # `codex mcp add` replaces an existing entry and rewrites config.toml, so
    # an entry the user already has is left alone.
    code, _ = run_agent_cli(["codex", "mcp", "get", MCP_SERVER_NAME])
    if code == 0:
        return f"The {MCP_SERVER_NAME} MCP server is already configured in Codex; left unchanged."
    code, output = run_agent_cli(["codex", "mcp", "add", MCP_SERVER_NAME, "--", command])
    if code != 0:
        raise IntegrationError(f"codex mcp add failed: {output}")
    return f"Registered the {MCP_SERVER_NAME} MCP server with Codex."


def claude_skills_dir():
    config_dir = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")
    return os.path.join(config_dir, "skills")


def codex_skills_dir():
    return os.path.expanduser("~/.agents/skills")


def install_skill(skills_dir, skill_text):
    path = os.path.join(skills_dir, SKILL_NAME, "SKILL.md")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            existing = handle.read()
    except FileNotFoundError:
        existing = None
    if existing == skill_text:
        return f"Skill already up to date: {path}"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(skill_text)
    return f"{'Installed' if existing is None else 'Updated'} skill: {path}"


def integrate_agent(agent, command, skill_text):
    if agent == "claude":
        return [register_claude_mcp(command), install_skill(claude_skills_dir(), skill_text)]
    return [register_codex_mcp(command), install_skill(codex_skills_dir(), skill_text)]


def parse_integrate_args(args):
    targets = []
    mcp_path = None
    index = 0
    while index < len(args):
        arg = args[index]
        if arg == "--mcp-path" and index + 1 < len(args):
            mcp_path = args[index + 1]
            index += 2
        elif arg in AGENTS or arg == "all":
            targets.append(arg)
            index += 1
        else:
            raise IntegrationError(INTEGRATE_USAGE)
    return targets, mcp_path


def run_integrate(args, skill_text):
    try:
        targets, mcp_path = parse_integrate_args(args)
        explicit = bool(targets) and "all" not in targets
        agents = [a for a in AGENTS if not targets or "all" in targets or a in targets]
        command = resolve_mcp_command(mcp_path)
        installed = 0
        for agent in agents:
            if shutil.which(agent) is None:
                if explicit:
                    raise IntegrationError(f"{agent} is not on PATH")
                print(f"Skipped {agent}: not on PATH.")
                continue
            for line in integrate_agent(agent, command, skill_text):
                print(line)
            installed += 1
        if installed == 0:
            raise IntegrationError("Neither claude nor codex is on PATH.")
        print("Restart running agent sessions to load the Architect tools.")
        return 0
    except IntegrationError as exc:
        print(str(exc), file=sys.stderr)
        return 1
