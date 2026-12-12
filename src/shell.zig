// Shell process wrapper: spawns a login shell connected to a PTY and provides
// minimal read/write/wait helpers for the main event loop.
const std = @import("std");
const builtin = @import("builtin");
const assets = @import("assets");
const posix = std.posix;
const claude_plugin = @import("claude_plugin.zig");
const clock = @import("clock.zig");
const env = @import("env.zig");
const proc = @import("proc.zig");
const pty_mod = @import("pty.zig");
const posix_util = @import("posix_util.zig");
const libc = @import("c_stdlib");

const log = std.log.scoped(.shell);

// POSIX wait status macros (not available in std.c)
fn wifexited(status: c_int) bool {
    return (status & 0x7f) == 0;
}

fn wexitstatus(status: c_int) u8 {
    return @intCast((status >> 8) & 0xff);
}

var warned_env_defaults: bool = false;
var terminfo_setup_done: bool = false;
var terminfo_available: bool = false;
var terminfo_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var terminfo_dir_z: ?[:0]const u8 = null;
var tic_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var architect_command_base_buf: [std.fs.max_path_bytes]u8 = undefined;
var architect_command_base_z: ?[:0]const u8 = null;
var architect_command_setup_done: bool = false;
var architect_command_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var architect_command_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var architect_command_dir_z: ?[:0]const u8 = null;
var claude_plugin_dirs_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
var claude_plugin_dirs_z: ?[:0]const u8 = null;
var test_home_z: ?[:0]const u8 = null;
var architect_zsh_profile_setup_done: bool = false;
var architect_zsh_profile_ready: bool = false;

const fallback_term = "xterm-256color";
const architect_term = "xterm-ghostty";
const default_colorterm = "truecolor";
const default_lang = "en_US.UTF-8";
const default_term_program = "Architect";

// Architect terminfo: xterm-256color base + 24-bit truecolor + kitty keyboard protocol
const architect_terminfo_src = assets.xterm_ghostty;
const architect_command_script =
    \\#!/usr/bin/env python3
    \\"""
    \\Architect shell helper for sending UI notifications and installing hooks.
    \\
    \\Usage:
    \\    architect notify <state|json>
    \\    architect notify   (reads stdin)
    \\    architect hook claude|codex|gemini
    \\"""
++ "\n" ++ @embedFile("claude_mailbox.py") ++ "\n" ++
    \\import datetime
    \\import shutil
    \\
    \\try:
    \\    import tomllib
    \\except ImportError:
    \\    tomllib = None
    \\
    \\VALID_STATES = {"ready", "start", "awaiting_approval", "done"}
    \\
    \\CLAUDE_READY = "architect notify ready || true"
    \\CLAUDE_START = "architect notify start || true"
    \\CLAUDE_DONE = "architect notify done || true"
    \\CLAUDE_APPROVAL = "architect notify awaiting_approval || true"
    \\CLAUDE_NEEDLES = ("architect notify", "architect_notify.py")
    \\
    \\GEMINI_DONE = "python3 ~/.gemini/architect_hook.py done"
    \\GEMINI_APPROVAL = "python3 ~/.gemini/architect_hook.py awaiting_approval"
    \\GEMINI_NEEDLES = ("architect_hook.py", "architect notify")
    \\
    \\CODEX_NOTIFY = ["architect", "notify"]
    \\
    \\def notify_architect(state: str) -> None:
    \\    session_id = os.environ.get("ARCHITECT_SESSION_ID")
    \\    sock_path = os.environ.get("ARCHITECT_NOTIFY_SOCK")
    \\
    \\    if not session_id or not sock_path:
    \\        return
    \\
    \\    try:
    \\        message = json.dumps({
    \\            "session": int(session_id),
    \\            "state": state
    \\        }) + "\n"
    \\
    \\        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    \\        sock.connect(sock_path)
    \\        sock.sendall(message.encode())
    \\        sock.close()
    \\    except Exception:
    \\        pass
    \\
    \\def state_from_notification(raw: str) -> str | None:
    \\    raw = raw.strip()
    \\    if not raw:
    \\        return None
    \\
    \\    if raw in VALID_STATES:
    \\        return raw
    \\
    \\    try:
    \\        payload = json.loads(raw)
    \\    except json.JSONDecodeError:
    \\        return None
    \\
    \\    if not isinstance(payload, dict):
    \\        return None
    \\
    \\    state_field = payload.get("state")
    \\    if isinstance(state_field, str) and state_field in VALID_STATES:
    \\        return state_field
    \\
    \\    status = payload.get("status")
    \\    if isinstance(status, str):
    \\        lowered = status.lower()
    \\        if lowered in VALID_STATES:
    \\            return lowered
    \\        if lowered in ("complete", "completed", "finished", "success"):
    \\            return "done"
    \\        if "approval" in lowered or "permission" in lowered:
    \\            return "awaiting_approval"
    \\
    \\    ntype = str(payload.get("type") or "").lower()
    \\    if ntype:
    \\        if ntype in VALID_STATES:
    \\            return ntype
    \\        if "approval" in ntype or "permission" in ntype or (
    \\            "input" in ntype and "await" in ntype
    \\        ):
    \\            return "awaiting_approval"
    \\        if "complete" in ntype or ntype.endswith("-done"):
    \\            return "done"
    \\        if "start" in ntype or "begin" in ntype:
    \\            return "start"
    \\
    \\    return None
    \\
    \\def warn_unmapped(raw: str) -> None:
    \\    if sys.stderr.isatty():
    \\        print(f"Ignoring unmapped notification: {raw}", file=sys.stderr)
    \\
    \\def print_usage() -> None:
    \\    if sys.stderr.isatty():
    \\        print("Usage: architect notify <state|json>", file=sys.stderr)
    \\        print("       architect notify  (reads stdin)", file=sys.stderr)
    \\        print("       architect hook claude|codex|gemini", file=sys.stderr)
    \\        print("       architect story|review <filename>", file=sys.stderr)
    \\
    \\def timestamp_suffix() -> str:
    \\    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    \\
    \\def backup_path(path: str) -> str:
    \\    return f"{path}.architect.bak.{timestamp_suffix()}"
    \\
    \\def backup_file(path: str) -> str | None:
    \\    try:
    \\        if os.path.exists(path):
    \\            backup = backup_path(path)
    \\            shutil.copy2(path, backup)
    \\            return backup
    \\    except OSError:
    \\        return None
    \\    return None
    \\
    \\def read_text(path: str) -> str | None:
    \\    try:
    \\        with open(path, "r", encoding="utf-8") as handle:
    \\            return handle.read()
    \\    except FileNotFoundError:
    \\        return None
    \\
    \\def write_text(path: str, text: str) -> None:
    \\    with open(path, "w", encoding="utf-8") as handle:
    \\        handle.write(text)
    \\
    \\def load_json(path: str) -> dict | None:
    \\    text = read_text(path)
    \\    if text is None:
    \\        return None
    \\    try:
    \\        return json.loads(text)
    \\    except json.JSONDecodeError:
    \\        return None
    \\
    \\def write_json(path: str, data: dict) -> None:
    \\    write_text(path, json.dumps(data, indent=2, sort_keys=False) + "\n")
    \\
    \\def command_has_needle(command: str, needles: tuple[str, ...]) -> bool:
    \\    return any(needle in command for needle in needles)
    \\
    \\def hooks_have_needles(groups, needles: tuple[str, ...]) -> bool:
    \\    if not isinstance(groups, list):
    \\        return False
    \\    for group in groups:
    \\        hooks = group.get("hooks") if isinstance(group, dict) else None
    \\        if not isinstance(hooks, list):
    \\            continue
    \\        for hook in hooks:
    \\            if not isinstance(hook, dict):
    \\                continue
    \\            cmd = hook.get("command")
    \\            if isinstance(cmd, str) and command_has_needle(cmd, needles):
    \\                return True
    \\    return False
    \\
    \\def normalize_notify(value) -> list[str] | None:
    \\    if not isinstance(value, list):
    \\        return None
    \\    if not all(isinstance(item, str) for item in value):
    \\        return None
    \\    return value
    \\
    \\def is_architect_notify(command: list[str]) -> bool:
    \\    if command == CODEX_NOTIFY:
    \\        return True
    \\    for item in command:
    \\        if "architect_notify.py" in item:
    \\            return True
    \\    return False
    \\
    \\def parse_notify_from_text(text: str) -> list[str] | None:
    \\    for line in text.splitlines():
    \\        stripped = line.strip()
    \\        if not stripped or stripped.startswith("#"):
    \\            continue
    \\        if stripped.startswith("notify"):
    \\            parts = stripped.split("=", 1)
    \\            if len(parts) != 2:
    \\                return None
    \\            value = parts[1].split("#", 1)[0].strip()
    \\            if not value.startswith("[") or not value.endswith("]"):
    \\                return None
    \\            try:
    \\                parsed = json.loads(value)
    \\            except json.JSONDecodeError:
    \\                return None
    \\            return normalize_notify(parsed)
    \\    return None
    \\
    \\def has_notify_line(text: str) -> bool:
    \\    for line in text.splitlines():
    \\        stripped = line.strip()
    \\        if not stripped or stripped.startswith("#"):
    \\            continue
    \\        if stripped.startswith("notify"):
    \\            return True
    \\    return False
    \\
    \\def read_codex_notify(text: str) -> list[str] | None:
    \\    if tomllib is not None:
    \\        try:
    \\            data = tomllib.loads(text)
    \\            value = data.get("notify")
    \\            parsed = normalize_notify(value)
    \\            if parsed is not None:
    \\                return parsed
    \\        except tomllib.TOMLDecodeError:
    \\            return None
    \\    return parse_notify_from_text(text)
    \\
    \\def is_unfiltered_group(group) -> bool:
    \\    if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
    \\        return False
    \\    return group.get("matcher") in (None, "", "*")
    \\
    \\def ensure_unfiltered_group(groups):
    \\    for group in groups:
    \\        if is_unfiltered_group(group):
    \\            return group
    \\    group = {"hooks": []}
    \\    groups.append(group)
    \\    return group
    \\
    \\def ensure_matcher_group(groups):
    \\    if not groups:
    \\        group = {"matcher": "*", "hooks": []}
    \\        groups.append(group)
    \\        return group
    \\    for group in groups:
    \\        if isinstance(group, dict) and group.get("matcher") == "*":
    \\            if not isinstance(group.get("hooks"), list):
    \\                group["hooks"] = []
    \\            return group
    \\    group = {"matcher": "*", "hooks": []}
    \\    groups.append(group)
    \\    return group
    \\
    \\def ensure_claude_hooks(data: dict) -> bool:
    \\    hooks = data.setdefault("hooks", {})
    \\    if not isinstance(hooks, dict):
    \\        hooks = {}
    \\        data["hooks"] = hooks
    \\    changed = False
    \\    for event, command in (
    \\        ("SessionStart", CLAUDE_READY),
    \\        ("UserPromptSubmit", CLAUDE_START),
    \\        ("Stop", CLAUDE_DONE),
    \\        ("Notification", CLAUDE_APPROVAL),
    \\    ):
    \\        groups = hooks.setdefault(event, [])
    \\        if not isinstance(groups, list):
    \\            groups = []
    \\            hooks[event] = groups
    \\        # A group with a matcher (for example SessionStart limited to
    \\        # "resume") would not fire for every event, so only unfiltered
    \\        # groups count as installed, and ours go into an unfiltered group.
    \\        unfiltered = [group for group in groups if is_unfiltered_group(group)]
    \\        if not hooks_have_needles(unfiltered, CLAUDE_NEEDLES):
    \\            group = ensure_unfiltered_group(groups)
    \\            group["hooks"].append({"type": "command", "command": command})
    \\            changed = True
    \\
    \\    for event in ("UserPromptSubmit", "PostToolUse"):
    \\        groups = hooks.setdefault(event, [])
    \\        if not isinstance(groups, list):
    \\            groups = hooks[event] = []
    \\        command = f'if [ -n "$ARCHITECT_CONTROL_SOCK" ]; then architect mailbox-hook {event}; fi'
    \\        if not hooks_have_needles([g for g in groups if is_unfiltered_group(g)], (command,)):
    \\            ensure_unfiltered_group(groups)["hooks"].append({"type": "command", "command": command})
    \\            changed = True
    \\
    \\    return changed
    \\
    \\def ensure_gemini_hooks(data: dict) -> bool:
    \\    hooks = data.setdefault("hooks", {})
    \\    if not isinstance(hooks, dict):
    \\        hooks = {}
    \\        data["hooks"] = hooks
    \\    after_groups = hooks.setdefault("AfterAgent", [])
    \\    notification_groups = hooks.setdefault("Notification", [])
    \\    changed = False
    \\
    \\    if not hooks_have_needles(after_groups, GEMINI_NEEDLES):
    \\        group = ensure_matcher_group(after_groups)
    \\        group["hooks"].append({
    \\            "name": "architect-completion",
    \\            "type": "command",
    \\            "command": GEMINI_DONE,
    \\            "description": "Notify Architect when task completes",
    \\        })
    \\        changed = True
    \\
    \\    if not hooks_have_needles(notification_groups, GEMINI_NEEDLES):
    \\        group = ensure_matcher_group(notification_groups)
    \\        group["hooks"].append({
    \\            "name": "architect-approval",
    \\            "type": "command",
    \\            "command": GEMINI_APPROVAL,
    \\            "description": "Notify Architect when waiting for approval",
    \\        })
    \\        changed = True
    \\
    \\    tools = data.setdefault("tools", {})
    \\    if not isinstance(tools, dict):
    \\        tools = {}
    \\        data["tools"] = tools
    \\    if tools.get("enableHooks") is not True:
    \\        tools["enableHooks"] = True
    \\        changed = True
    \\
    \\    return changed
    \\
    \\
    \\def upsert_notify_line(text: str, line: str) -> str:
    \\    lines = text.splitlines()
    \\    filtered = []
    \\    for existing in lines:
    \\        stripped = existing.strip()
    \\        if stripped.startswith("notify") and not stripped.startswith("#"):
    \\            continue
    \\        filtered.append(existing)
    \\    lines = filtered
    \\    insert_idx = None
    \\    for i, existing in enumerate(lines):
    \\        stripped = existing.strip()
    \\        if not stripped or stripped.startswith("#"):
    \\            continue
    \\        if stripped.startswith("["):
    \\            insert_idx = i
    \\            break
    \\    if insert_idx is None:
    \\        if lines and lines[-1].strip() != "":
    \\            lines.append("")
    \\        lines.append(line)
    \\    else:
    \\        lines.insert(insert_idx, line)
    \\    return "\n".join(lines) + "\n"
    \\
    \\def install_claude() -> int:
    \\    path = os.path.expanduser("~/.claude/settings.json")
    \\    data = load_json(path)
    \\    if data is None:
    \\        print(f"Failed to read {path}", file=sys.stderr)
    \\        return 1
    \\    if ensure_claude_hooks(data):
    \\        backup = backup_file(path)
    \\        if backup:
    \\            print(f"Wrote backup to {backup}")
    \\        write_json(path, data)
    \\        print("Installed Claude hooks.")
    \\    else:
    \\        print("Claude hooks already installed.")
    \\    return 0
    \\
    \\def install_gemini() -> int:
    \\    path = os.path.expanduser("~/.gemini/settings.json")
    \\    data = load_json(path)
    \\    if data is None:
    \\        print(f"Failed to read {path}", file=sys.stderr)
    \\        return 1
    \\    if ensure_gemini_hooks(data):
    \\        backup = backup_file(path)
    \\        if backup:
    \\            print(f"Wrote backup to {backup}")
    \\        write_json(path, data)
    \\        print("Installed Gemini hooks.")
    \\    else:
    \\        print("Gemini hooks already installed.")
    \\    return 0
    \\
    \\def install_codex() -> int:
    \\    path = os.path.expanduser("~/.codex/config.toml")
    \\    text = read_text(path)
    \\    if text is None:
    \\        print(f"Failed to read {path}", file=sys.stderr)
    \\        return 1
    \\    existing = read_codex_notify(text)
    \\    if existing is not None and is_architect_notify(existing):
    \\        print("Codex hooks already installed.")
    \\        return 0
    \\    if existing is not None or has_notify_line(text):
    \\        print("Warning: replacing existing Codex notify configuration.", file=sys.stderr)
    \\    notify_line = f"notify = {json.dumps(CODEX_NOTIFY)}"
    \\    new_text = upsert_notify_line(text, notify_line)
    \\    backup = backup_file(path)
    \\    if backup:
    \\        print(f"Wrote backup to {backup}")
    \\    write_text(path, new_text)
    \\    print("Installed Codex hooks.")
    \\    return 0
    \\
    \\def main() -> int:
    \\    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help", "help"):
    \\        print_usage()
    \\        return 1
    \\
    \\    cmd = sys.argv[1]
    \\    if cmd == "mailbox-hook" and len(sys.argv) == 3:
    \\        deliver_claude_mail(sys.argv[2])
    \\        return 0
    \\    if cmd == "notify":
    \\        raw_arg = sys.argv[2] if len(sys.argv) >= 3 else sys.stdin.read()
    \\        if not raw_arg.strip():
    \\            print_usage()
    \\            return 1
    \\        state = state_from_notification(raw_arg)
    \\        if state is None:
    \\            warn_unmapped(raw_arg)
    \\            return 0
    \\        notify_architect(state)
    \\        return 0
    \\    if cmd == "hook":
    \\        if len(sys.argv) < 3:
    \\            print_usage()
    \\            return 1
    \\        sub = sys.argv[2]
    \\        if sub == "claude":
    \\            return install_claude()
    \\        if sub == "codex":
    \\            return install_codex()
    \\        if sub == "gemini":
    \\            return install_gemini()
    \\        print_usage()
    \\        return 1
    \\    if cmd in ("story", "review"):
    \\        if len(sys.argv) < 3:
    \\            print(f"Usage: architect {cmd} <filename>", file=sys.stderr)
    \\            return 1
    \\        path = os.path.abspath(sys.argv[2])
    \\        if not os.path.isfile(path):
    \\            print(f"File not found: {path}", file=sys.stderr)
    \\            return 1
    \\        session_id = os.environ.get("ARCHITECT_SESSION_ID")
    \\        sock_path = os.environ.get("ARCHITECT_NOTIFY_SOCK")
    \\        if not session_id or not sock_path:
    \\            print("Not running inside Architect", file=sys.stderr)
    \\            return 1
    \\        message = json.dumps({
    \\            "session": int(session_id),
    \\            "type": cmd,
    \\            "path": path
    \\        }) + "\n"
    \\        try:
    \\            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    \\            sock.connect(sock_path)
    \\            sock.sendall(message.encode())
    \\            sock.close()
    \\        except Exception as e:
    \\            print(f"Failed to notify Architect: {e}", file=sys.stderr)
    \\            return 1
    \\        return 0
    \\
    \\    print_usage()
    \\    return 1
    \\
    \\if __name__ == "__main__":
    \\    raise SystemExit(main())
    \\
;

const architect_zsh_env_script =
    \\# Generated by Architect to preserve ZDOTDIR startup files.
    \\orig="${ARCHITECT_ZDOTDIR_ORIG:-}"
    \\wrapper="${ARCHITECT_ZDOTDIR_WRAPPER:-}"
    \\source_dir="$orig"
    \\if [ -z "$source_dir" ]; then
    \\  source_dir="$HOME"
    \\fi
    \\if [ -n "$source_dir" ] && [ -f "$source_dir/.zshenv" ]; then
    \\  ZDOTDIR="$source_dir"
    \\  export ZDOTDIR
    \\  . "$source_dir/.zshenv"
    \\fi
    \\if [ -n "$wrapper" ]; then
    \\  ZDOTDIR="$wrapper"
    \\  export ZDOTDIR
    \\else
    \\  unset ZDOTDIR
    \\fi
    \\unset orig
    \\unset wrapper
    \\unset source_dir
    \\
;

const architect_zsh_profile_script =
    \\# Generated by Architect to preserve PATH injection in login shells.
    \\orig="${ARCHITECT_ZDOTDIR_ORIG:-}"
    \\wrapper="${ARCHITECT_ZDOTDIR_WRAPPER:-}"
    \\source_dir="$orig"
    \\if [ -z "$source_dir" ]; then
    \\  source_dir="$HOME"
    \\fi
    \\if [ -n "$source_dir" ] && [ -f "$source_dir/.zprofile" ]; then
    \\  ZDOTDIR="$source_dir"
    \\  export ZDOTDIR
    \\  . "$source_dir/.zprofile"
    \\fi
    \\if [ -n "$wrapper" ]; then
    \\  ZDOTDIR="$wrapper"
    \\  export ZDOTDIR
    \\else
    \\  unset ZDOTDIR
    \\fi
    \\if [ -n "${ARCHITECT_COMMAND_DIR:-}" ]; then
    \\  case ":$PATH:" in
    \\    *":$ARCHITECT_COMMAND_DIR:"*) ;;
    \\    *) PATH="$ARCHITECT_COMMAND_DIR:$PATH" ;;
    \\  esac
    \\  export PATH
    \\fi
    \\unset orig
    \\unset wrapper
    \\unset source_dir
    \\
;

const architect_zsh_rc_script =
    \\# Generated by Architect to preserve PATH injection for interactive shells.
    \\orig="${ARCHITECT_ZDOTDIR_ORIG:-}"
    \\wrapper="${ARCHITECT_ZDOTDIR_WRAPPER:-}"
    \\source_dir="$orig"
    \\if [ -z "$source_dir" ]; then
    \\  source_dir="$HOME"
    \\fi
    \\if [ -n "$source_dir" ] && [ -f "$source_dir/.zshrc" ]; then
    \\  ZDOTDIR="$source_dir"
    \\  export ZDOTDIR
    \\  . "$source_dir/.zshrc"
    \\fi
    \\if [ -n "$wrapper" ]; then
    \\  ZDOTDIR="$wrapper"
    \\  export ZDOTDIR
    \\else
    \\  unset ZDOTDIR
    \\fi
    \\architect_path_guard() {
    \\  if [ -n "${ARCHITECT_COMMAND_DIR:-}" ]; then
    \\    case ":$PATH:" in
    \\      *":$ARCHITECT_COMMAND_DIR:"*) ;;
    \\      *) PATH="$ARCHITECT_COMMAND_DIR:$PATH" ;;
    \\    esac
    \\    export PATH
    \\  fi
    \\}
    \\if typeset -p precmd_functions >/dev/null 2>&1; then
    \\  case " ${precmd_functions[@]} " in
    \\    *" architect_path_guard "*) ;;
    \\    *) precmd_functions+=(architect_path_guard) ;;
    \\  esac
    \\else
    \\  precmd_functions=(architect_path_guard)
    \\fi
    \\if typeset -p chpwd_functions >/dev/null 2>&1; then
    \\  case " ${chpwd_functions[@]} " in
    \\    *" architect_path_guard "*) ;;
    \\    *) chpwd_functions+=(architect_path_guard) ;;
    \\  esac
    \\else
    \\  chpwd_functions=(architect_path_guard)
    \\fi
    \\architect_path_guard
    \\if [ -n "$orig" ]; then
    \\  ZDOTDIR="$orig"
    \\  export ZDOTDIR
    \\else
    \\  unset ZDOTDIR
    \\fi
    \\unset orig
    \\unset wrapper
    \\unset source_dir
    \\
;

const architect_zsh_login_script =
    \\# Generated by Architect to preserve ZDOTDIR startup files.
    \\orig="${ARCHITECT_ZDOTDIR_ORIG:-}"
    \\wrapper="${ARCHITECT_ZDOTDIR_WRAPPER:-}"
    \\source_dir="$orig"
    \\if [ -z "$source_dir" ]; then
    \\  source_dir="$HOME"
    \\fi
    \\if [ -n "$source_dir" ] && [ -f "$source_dir/.zlogin" ]; then
    \\  ZDOTDIR="$source_dir"
    \\  export ZDOTDIR
    \\  . "$source_dir/.zlogin"
    \\fi
    \\if [ -n "$orig" ]; then
    \\  ZDOTDIR="$orig"
    \\  export ZDOTDIR
    \\else
    \\  unset ZDOTDIR
    \\fi
    \\unset orig
    \\unset wrapper
    \\unset source_dir
    \\
;

fn setDefaultEnv(name: [:0]const u8, value: [:0]const u8) void {
    if (env.get(name) != null) return;
    if (libc.setenv(name, value, 1) != 0) {
        std.c._exit(1);
    }
}

fn setEnv(name: [:0]const u8, value: [:0]const u8) void {
    if (libc.setenv(name, value, 1) != 0) {
        std.c._exit(1);
    }
}

/// Home directory under which Architect generates its shell support files
/// (terminfo, the `architect` helper, the Claude plugin). Tests spawn real
/// shells, so they get a directory of their own instead of the developer's
/// real ~/.cache/architect.
fn generatedHome(io: std.Io) ?[]const u8 {
    if (builtin.is_test) return testHome(io);
    return env.get("HOME");
}

fn generatedRuntimeDir() ?[]const u8 {
    if (builtin.is_test) return null;
    return env.get("XDG_RUNTIME_DIR");
}

fn testHome(io: std.Io) ?[:0]const u8 {
    if (test_home_z) |home| return home;
    const cwd = std.Io.Dir.cwd().realPathFileAlloc(io, ".", std.heap.c_allocator) catch |err| {
        log.warn("test home: cannot resolve the working directory: {}", .{err});
        return null;
    };
    defer std.heap.c_allocator.free(cwd);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/.zig-cache/architect-test-home", .{cwd}) catch |err| {
        log.warn("test home: path too long: {}", .{err});
        return null;
    };
    const home = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch |err| {
        log.warn("test home: out of memory: {}", .{err});
        return null;
    };
    std.Io.Dir.cwd().createDirPath(io, home) catch |err| {
        log.warn("test home: cannot create {s}: {}", .{ home, err });
        std.heap.c_allocator.free(home);
        return null;
    };
    test_home_z = home;
    return home;
}

/// Ensure xterm-ghostty terminfo is compiled and available.
/// Installs to ~/.cache/architect/terminfo. Must be called from parent process before fork.
pub fn ensureTerminfoSetup(io: std.Io) void {
    if (terminfo_setup_done) return;
    terminfo_setup_done = true;

    // Install to ~/.cache/architect/terminfo
    const home = generatedHome(io) orelse {
        log.warn("HOME not set, cannot install terminfo, falling back to {s}", .{fallback_term});
        return;
    };

    const cache_dir_z = std.fmt.bufPrintSentinel(&terminfo_dir_buf, "{s}/.cache/architect/terminfo", .{home}, 0) catch {
        log.warn("Failed to format terminfo cache path", .{});
        return;
    };
    const cache_dir = cache_dir_z[0..cache_dir_z.len];

    // Create cache directory structure (including parents)
    var parent_buf: [std.fs.max_path_bytes]u8 = undefined;

    // Create ~/.cache first if needed
    const dot_cache = std.fmt.bufPrint(&parent_buf, "{s}/.cache", .{home}) catch return;
    std.Io.Dir.createDirAbsolute(io, dot_cache, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("Failed to create .cache dir: {}", .{err});
            return;
        },
    };

    // Create ~/.cache/architect (parent of terminfo dir)
    var architect_buf: [std.fs.max_path_bytes]u8 = undefined;
    const architect_dir = std.fmt.bufPrint(&architect_buf, "{s}/.cache/architect", .{home}) catch return;
    std.Io.Dir.createDirAbsolute(io, architect_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("Failed to create architect cache dir: {}", .{err});
            return;
        },
    };

    // Create terminfo dir
    std.Io.Dir.createDirAbsolute(io, cache_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("Failed to create terminfo cache dir: {}", .{err});
            return;
        },
    };

    // Create x subdir for terminfo entries
    var x_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const x_dir = std.fmt.bufPrint(&x_dir_buf, "{s}/x", .{cache_dir}) catch return;
    std.Io.Dir.createDirAbsolute(io, x_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("Failed to create terminfo x dir: {}", .{err});
            return;
        },
    };

    // Write terminfo source to temp file (need null-terminated paths for execve)
    var src_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src_path_z = std.fmt.bufPrintSentinel(&src_path_buf, "{s}/xterm-ghostty.ti", .{cache_dir}, 0) catch return;

    const src_file = std.Io.Dir.createFileAbsolute(io, src_path_z, .{}) catch |err| {
        log.warn("Failed to create terminfo source file: {}", .{err});
        return;
    };
    defer src_file.close(io);
    src_file.writeStreamingAll(io, architect_terminfo_src) catch |err| {
        log.warn("Failed to write terminfo source: {}", .{err});
        return;
    };

    const tic_path = findExecutableInPath(io, "tic") orelse {
        log.warn("tic not found in PATH, falling back to {s}", .{fallback_term});
        return;
    };

    // Compile with tic
    const tic_argv = [_:null]?[*:0]const u8{
        tic_path.ptr,
        "-x",
        "-o",
        cache_dir_z.ptr,
        src_path_z.ptr,
        null,
    };

    const fork_result = posix_util.fork() catch |err| {
        log.warn("Failed to fork for tic ({}), falling back to {s}", .{ err, fallback_term });
        return;
    };
    if (fork_result == 0) {
        // Child: exec tic
        _ = std.c.execve(tic_path.ptr, &tic_argv, @ptrCast(std.c.environ));
        std.c._exit(1);
    } else {
        // Parent: wait for tic to complete
        var status: c_int = 0;
        _ = std.c.waitpid(fork_result, &status, 0);

        if (wifexited(status) and wexitstatus(status) == 0) {
            log.info("Successfully compiled {s} terminfo to {s}", .{ architect_term, cache_dir_z });
            terminfo_dir_z = cache_dir_z;
            terminfo_available = true;
        } else {
            log.warn("tic failed to compile terminfo (status={}), falling back to {s}", .{ status, fallback_term });
        }
    }
}

fn ensureArchitectCommandSetup(io: std.Io) void {
    if (architect_command_setup_done) return;
    architect_command_setup_done = true;

    const runtime_dir = generatedRuntimeDir();
    const home = generatedHome(io);
    const base_dir_z: [:0]const u8 = if (runtime_dir) |dir|
        std.fmt.bufPrintSentinel(&architect_command_base_buf, "{s}/architect", .{dir}, 0) catch |err| {
            log.warn("failed to format architect runtime path: {}", .{err});
            return;
        }
    else if (home) |home_dir|
        std.fmt.bufPrintSentinel(&architect_command_base_buf, "{s}/.cache/architect", .{home_dir}, 0) catch |err| {
            log.warn("failed to format architect cache path: {}", .{err});
            return;
        }
    else
        "/tmp/architect";

    architect_command_base_z = base_dir_z;
    const base_dir = std.mem.sliceTo(base_dir_z, 0);

    std.Io.Dir.createDirAbsolute(io, base_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("failed to create architect command base dir: {}", .{err});
            return;
        },
    };

    const bin_dir_z = std.fmt.bufPrintSentinel(&architect_command_dir_buf, "{s}/bin", .{base_dir}, 0) catch |err| {
        log.warn("failed to format architect bin path: {}", .{err});
        return;
    };
    const bin_dir = bin_dir_z[0..bin_dir_z.len];

    std.Io.Dir.createDirAbsolute(io, bin_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("failed to create architect bin dir: {}", .{err});
            return;
        },
    };

    const script_path_z = std.fmt.bufPrintSentinel(&architect_command_path_buf, "{s}/architect", .{bin_dir}, 0) catch |err| {
        log.warn("failed to format architect command path: {}", .{err});
        return;
    };

    const script_file = std.Io.Dir.createFileAbsolute(io, script_path_z, .{ .truncate = true }) catch |err| {
        log.warn("failed to create architect command: {}", .{err});
        return;
    };
    defer script_file.close(io);

    script_file.writeStreamingAll(io, architect_command_script) catch |err| {
        log.warn("failed to write architect command: {}", .{err});
        return;
    };

    const script_path = std.mem.sliceTo(script_path_z, 0);
    std.Io.Dir.cwd().setFilePermissions(io, script_path, .fromMode(0o755), .{}) catch |err| {
        log.warn("failed to chmod architect command: {}", .{err});
    };

    architect_command_dir_z = bin_dir_z;
    ensureClaudePlugin(io, base_dir);
}

/// Writes the Claude Code plugin next to the helper and prepares the value of
/// CLAUDE_CODE_PLUGIN_DIRS for the shells. Without a sibling `architect-mcp`
/// the skill would promise tools that do not exist, so nothing is offered.
fn ensureClaudePlugin(io: std.Io, base_dir: []const u8) void {
    var mcp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const mcp_path = claude_plugin.siblingMcpPath(io, &mcp_buf) orelse {
        log.warn("no architect-mcp next to the executable; Claude Code sessions will not get the Architect plugin", .{});
        return;
    };

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plugin_dir = std.fmt.bufPrint(&dir_buf, "{s}/{s}", .{ base_dir, claude_plugin.dir_name }) catch |err| {
        log.warn("failed to format the Claude plugin path: {}", .{err});
        return;
    };
    claude_plugin.write(std.heap.c_allocator, io, plugin_dir, mcp_path) catch |err| {
        log.warn("failed to write the Claude plugin to {s}: {}", .{ plugin_dir, err });
        return;
    };

    claude_plugin_dirs_z = claude_plugin.joinPluginDirs(&claude_plugin_dirs_buf, plugin_dir, env.get(claude_plugin.env_name)) catch |err| {
        log.warn("{s} does not fit the plugin directory list ({}); Claude Code sessions will not get the Architect plugin", .{ claude_plugin.env_name, err });
        return;
    };
}

fn isShellNamed(shell_path: []const u8, name: []const u8) bool {
    const base = std.fs.path.basename(shell_path);
    return std.mem.eql(u8, base, name);
}

fn ensureArchitectZshProfileSetup(io: std.Io) void {
    if (architect_zsh_profile_setup_done) return;
    architect_zsh_profile_setup_done = true;

    const base_dir_z = architect_command_base_z orelse return;
    const base_dir = std.mem.sliceTo(base_dir_z, 0);

    var zsh_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const zsh_dir_z = std.fmt.bufPrintSentinel(&zsh_dir_buf, "{s}/zsh", .{base_dir}, 0) catch |err| {
        log.warn("failed to format architect zsh dir: {}", .{err});
        return;
    };

    std.Io.Dir.createDirAbsolute(io, zsh_dir_z, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("failed to create architect zsh dir: {}", .{err});
            return;
        },
    };

    var env_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const env_path_z = std.fmt.bufPrintSentinel(&env_path_buf, "{s}/.zshenv", .{zsh_dir_z}, 0) catch |err| {
        log.warn("failed to format architect zsh env path: {}", .{err});
        return;
    };

    const env_file = std.Io.Dir.createFileAbsolute(io, env_path_z, .{ .truncate = true }) catch |err| {
        log.warn("failed to create architect zsh env: {}", .{err});
        return;
    };
    defer env_file.close(io);

    env_file.writeStreamingAll(io, architect_zsh_env_script) catch |err| {
        log.warn("failed to write architect zsh env: {}", .{err});
        return;
    };

    var profile_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const profile_path_z = std.fmt.bufPrintSentinel(&profile_path_buf, "{s}/.zprofile", .{zsh_dir_z}, 0) catch |err| {
        log.warn("failed to format architect zsh profile path: {}", .{err});
        return;
    };

    const profile_file = std.Io.Dir.createFileAbsolute(io, profile_path_z, .{ .truncate = true }) catch |err| {
        log.warn("failed to create architect zsh profile: {}", .{err});
        return;
    };
    defer profile_file.close(io);

    profile_file.writeStreamingAll(io, architect_zsh_profile_script) catch |err| {
        log.warn("failed to write architect zsh profile: {}", .{err});
        return;
    };

    var rc_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc_path_z = std.fmt.bufPrintSentinel(&rc_path_buf, "{s}/.zshrc", .{zsh_dir_z}, 0) catch |err| {
        log.warn("failed to format architect zsh rc path: {}", .{err});
        return;
    };

    const rc_file = std.Io.Dir.createFileAbsolute(io, rc_path_z, .{ .truncate = true }) catch |err| {
        log.warn("failed to create architect zsh rc: {}", .{err});
        return;
    };
    defer rc_file.close(io);

    rc_file.writeStreamingAll(io, architect_zsh_rc_script) catch |err| {
        log.warn("failed to write architect zsh rc: {}", .{err});
        return;
    };

    var login_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const login_path_z = std.fmt.bufPrintSentinel(&login_path_buf, "{s}/.zlogin", .{zsh_dir_z}, 0) catch |err| {
        log.warn("failed to format architect zsh login path: {}", .{err});
        return;
    };

    const login_file = std.Io.Dir.createFileAbsolute(io, login_path_z, .{ .truncate = true }) catch |err| {
        log.warn("failed to create architect zsh login: {}", .{err});
        return;
    };
    defer login_file.close(io);

    login_file.writeStreamingAll(io, architect_zsh_login_script) catch |err| {
        log.warn("failed to write architect zsh login: {}", .{err});
        return;
    };

    architect_zsh_profile_ready = true;
}

fn configureZshPathInjection(shell_path: []const u8) void {
    if (!isShellNamed(shell_path, "zsh")) return;
    if (!architect_zsh_profile_ready) return;

    const command_dir_z = architect_command_dir_z orelse return;
    setEnv("ARCHITECT_COMMAND_DIR", command_dir_z);

    const empty_zdotdir: [:0]const u8 = "";
    const original_zdotdir = env.get("ZDOTDIR") orelse empty_zdotdir;
    setEnv("ARCHITECT_ZDOTDIR_ORIG", original_zdotdir);

    const base_dir_z = architect_command_base_z orelse return;
    const base_dir = std.mem.sliceTo(base_dir_z, 0);

    var zsh_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const zsh_dir_z = std.fmt.bufPrintSentinel(&zsh_dir_buf, "{s}/zsh", .{base_dir}, 0) catch |err| {
        log.warn("failed to format architect zsh dir for env: {}", .{err});
        return;
    };

    setEnv("ARCHITECT_ZDOTDIR_WRAPPER", zsh_dir_z);
    setEnv("ZDOTDIR", zsh_dir_z);
}

fn pathContainsEntry(path: []const u8, entry: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, entry)) return true;
    }
    return false;
}

fn ensureArchitectCommandPath() void {
    const dir_z = architect_command_dir_z orelse return;
    const dir = std.mem.sliceTo(dir_z, 0);

    const path_env = env.get("PATH") orelse "";
    const path_slice = std.mem.sliceTo(path_env, 0);
    if (pathContainsEntry(path_slice, dir)) return;

    const needs_sep = path_slice.len > 0;
    const sep_len: usize = if (needs_sep) 1 else 0;
    const total_len = dir.len + sep_len + path_slice.len;
    const buf = std.heap.c_allocator.alloc(u8, total_len + 1) catch |err| {
        log.warn("failed to allocate PATH for architect command: {}", .{err});
        return;
    };
    defer std.heap.c_allocator.free(buf);

    var idx: usize = 0;
    std.mem.copyForwards(u8, buf[idx..][0..dir.len], dir);
    idx += dir.len;
    if (needs_sep) {
        buf[idx] = ':';
        idx += 1;
        std.mem.copyForwards(u8, buf[idx..][0..path_slice.len], path_slice);
        idx += path_slice.len;
    }
    buf[idx] = 0;

    const value_z: [:0]u8 = buf[0..idx :0];
    if (libc.setenv("PATH", value_z.ptr, 1) != 0) {
        log.warn("failed to set PATH for architect command", .{});
    }
}

fn findExecutableInPath(io: std.Io, name: []const u8) ?[:0]const u8 {
    const path_env = env.get("PATH") orelse return null;
    const path_env_slice = std.mem.sliceTo(path_env, 0);
    var it = std.mem.splitScalar(u8, path_env_slice, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fmt.bufPrintSentinel(&tic_path_buf, "{s}/{s}", .{ dir, name }, 0) catch |err| {
            log.warn("failed to format candidate path: {}", .{err});
            continue;
        };
        if (std.Io.Dir.cwd().statFile(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {}
    }
    return null;
}

pub const Shell = struct {
    io: std.Io,
    pty: pty_mod.Pty,
    child_pid: std.c.pid_t,

    pub const SpawnError = error{
        ForkFailed,
        ExecFailed,
    } || pty_mod.Pty.Error;

    const name_session: [:0]const u8 = "ARCHITECT_SESSION_ID\x00";
    const name_sock: [:0]const u8 = "ARCHITECT_NOTIFY_SOCK\x00";

    pub const ControlEndpoint = struct { socket: [:0]const u8, instance_id: [:0]const u8 };

    pub fn spawn(io: std.Io, shell_path: []const u8, size: pty_mod.Winsize, session_id: [:0]const u8, notify_sock: [:0]const u8, control_endpoint: ?ControlEndpoint, working_dir: ?[:0]const u8) SpawnError!Shell {
        // Ensure terminfo is set up (parent process, before fork)
        ensureTerminfoSetup(io);
        ensureArchitectCommandSetup(io);
        if (isShellNamed(shell_path, "zsh")) {
            ensureArchitectZshProfileSetup(io);
        }

        const pty_instance = try pty_mod.Pty.open(size);
        errdefer {
            var pty_copy = pty_instance;
            pty_copy.deinit();
        }

        const pid = posix_util.fork() catch return error.ForkFailed;

        if (pid == 0) {
            // Match ghostty's order: dup2 first so stdin/stdout/stderr point at the
            // slave before childPreExec rebinds the controlling terminal and closes
            // the original master/slave fds.
            posix_util.dup2(pty_instance.slave, posix.STDIN_FILENO) catch std.c._exit(1);
            posix_util.dup2(pty_instance.slave, posix.STDOUT_FILENO) catch std.c._exit(1);
            posix_util.dup2(pty_instance.slave, posix.STDERR_FILENO) catch std.c._exit(1);

            if (control_endpoint) |endpoint| {
                setEnv("ARCHITECT_CONTROL_SOCK", endpoint.socket);
                setEnv("ARCHITECT_INSTANCE_ID", endpoint.instance_id);
            }
            if (libc.setenv(name_session.ptr, session_id, 1) != 0) {
                std.c._exit(1);
            }
            if (libc.setenv(name_sock.ptr, notify_sock, 1) != 0) {
                std.c._exit(1);
            }

            // Finder launches provide a nearly empty environment; seed common
            // terminal vars so shells behave like real terminals (color, terminfo).
            // Use xterm-ghostty if terminfo is available for kitty keyboard protocol support.
            if (terminfo_available) {
                if (terminfo_dir_z) |dir| {
                    // We installed to cache, set TERMINFO to point there
                    setEnv("TERMINFO", dir);
                }
                setEnv("TERM", architect_term);
            } else {
                setEnv("TERM", fallback_term);
            }
            setDefaultEnv("COLORTERM", default_colorterm);
            setDefaultEnv("LANG", default_lang);
            setDefaultEnv("TERM_PROGRAM", default_term_program);
            configureZshPathInjection(shell_path);
            ensureArchitectCommandPath();
            if (claude_plugin_dirs_z) |dirs| setEnv(claude_plugin.env_name, dirs);

            // Change to specified directory or home directory before spawning shell.
            // Try working_dir first, fall back to HOME.
            const target_dir = working_dir orelse env.get("HOME");
            if (target_dir) |dir| {
                // Errors are intentionally ignored: we're in a forked child process where
                // logging is impractical, and chdir failure is non-fatal (shell starts in
                // the parent's cwd instead).
                _ = std.c.chdir(dir);
            }

            pty_instance.childPreExec() catch std.c._exit(1);

            const shell_path_z = @as([*:0]const u8, @ptrCast(shell_path.ptr));
            const login_flag = "-l\x00";
            const argv = [_:null]?[*:0]const u8{ shell_path_z, login_flag, null };

            _ = std.c.execve(shell_path_z, &argv, @ptrCast(std.c.environ));
            std.c._exit(1);
        }

        if (!warned_env_defaults) {
            warned_env_defaults = true;
            if (env.get("TERM") == null or env.get("LANG") == null) {
                log.warn("TERM/LANG missing in parent env; child shells will receive defaults ({s}, {s})", .{ fallback_term, default_lang });
            }
        }

        _ = std.c.close(pty_instance.slave);

        return .{
            .io = io,
            .pty = pty_instance,
            .child_pid = pid,
        };
    }

    pub fn deinit(self: *Shell) void {
        self.pty.deinit();
        self.* = undefined;
    }

    pub fn write(self: *Shell, data: []const u8) !usize {
        var written: usize = 0;
        var waited_ns: u64 = 0;
        const max_wait_ns: u64 = 50 * std.time.ns_per_ms;
        const backoff_ns: u64 = 1 * std.time.ns_per_ms;
        const pty_file: std.Io.File = .{ .handle = self.pty.master, .flags = .{ .nonblocking = true } };

        while (written < data.len) {
            const n = pty_file.writeStreaming(self.io, &.{}, &.{data[written..]}, 1) catch |err| switch (err) {
                error.WouldBlock => {
                    // PTY is full; retry for a short bounded window so pastes
                    // complete, but avoid indefinitely stalling the UI thread.
                    if (waited_ns >= max_wait_ns) {
                        return if (written > 0) written else err;
                    }
                    clock.sleepNanos(self.io, backoff_ns);
                    waited_ns += backoff_ns;
                    continue;
                },
                else => return err,
            };
            if (n == 0) return error.WouldBlock;
            written += n;
        }

        return data.len;
    }

    pub fn wait(self: *Shell) !void {
        _ = std.c.waitpid(self.child_pid, null, 0);
    }
};

test "pathContainsEntry" {
    try std.testing.expect(pathContainsEntry("/usr/bin:/opt/bin", "/usr/bin"));
    try std.testing.expect(pathContainsEntry("/usr/bin:/opt/bin", "/opt/bin"));
    try std.testing.expect(!pathContainsEntry("/usr/bin:/opt/bin", "/bin"));
    try std.testing.expect(pathContainsEntry("/usr/bin", "/usr/bin"));
    try std.testing.expect(!pathContainsEntry("", "/usr/bin"));
}

// Regression test for issue #318: the bundled terminfo source must compile to
// the legacy short-int format (magic 0x011a) so that macOS system tools linked
// against the old libncurses 5.4 in dyld_shared_cache (less, man, etc.) can read
// it. If `use=xterm-256color` inherits `pairs#0x10000` from a modern ncurses
// terminfo DB without an override, tic emits the extended-numbers format (magic
// 0x021e), which those tools cannot parse and they print "WARNING: terminal is
// not fully functional".
test "bundled terminfo compiles to legacy short-int format" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const src_path = try std.fs.path.join(allocator, &.{ tmp_path, "xterm-ghostty.terminfo" });
    defer allocator.free(src_path);

    {
        const src_file = try std.Io.Dir.createFileAbsolute(io, src_path, .{});
        defer src_file.close(io);
        try src_file.writeStreamingAll(io, architect_terminfo_src);
    }

    const tic_path = findExecutableInPath(io, "tic") orelse return error.SkipZigTest;

    const term = try proc.spawnDetached(io, &.{ tic_path, "-x", "-o", tmp_path, src_path });
    try testing.expectEqual(proc.Term{ .exited = 0 }, term);

    // tic stores the compiled entry in either `78/xterm-ghostty` (hashed,
    // modern ncurses default) or `x/xterm-ghostty` (legacy single-char), so try
    // both locations.
    const candidates = [_][]const u8{ "78/xterm-ghostty", "x/xterm-ghostty" };
    var magic: [2]u8 = undefined;
    var read_ok = false;
    for (candidates) |rel| {
        const full = try std.fs.path.join(allocator, &.{ tmp_path, rel });
        defer allocator.free(full);
        const file = std.Io.Dir.openFileAbsolute(io, full, .{}) catch continue;
        defer file.close(io);
        const n = try file.readStreaming(io, &.{&magic});
        if (n == magic.len) {
            read_ok = true;
            break;
        }
    }
    try testing.expect(read_ok);

    // Legacy short-int magic is 0x011a (little-endian on disk: 0x1a, 0x01).
    // Extended-numbers magic 0x021e (0x1e, 0x02) means the entry inherited a
    // numeric capability that overflows signed 16-bit and is unreadable by
    // macOS's bundled libncurses 5.4.
    try testing.expectEqual(@as(u8, 0x1a), magic[0]);
    try testing.expectEqual(@as(u8, 0x01), magic[1]);
}

test "architect hook claude installs lifecycle hooks into unfiltered groups, once" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    env.initForTest();

    const python = findExecutableInPath(io, "python3") orelse return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);

    const script_path = try std.fs.path.join(allocator, &.{ home, "architect" });
    defer allocator.free(script_path);
    {
        const script = try std.Io.Dir.createFileAbsolute(io, script_path, .{});
        defer script.close(io);
        try script.writeStreamingAll(io, architect_command_script);
    }

    // An existing SessionStart group limited to "resume" must not absorb the
    // ready hook: it would never fire on a normal startup.
    const claude_dir = try std.fs.path.join(allocator, &.{ home, ".claude" });
    defer allocator.free(claude_dir);
    try std.Io.Dir.createDirAbsolute(io, claude_dir, .default_dir);
    const settings_path = try std.fs.path.join(allocator, &.{ claude_dir, "settings.json" });
    defer allocator.free(settings_path);
    {
        const settings = try std.Io.Dir.createFileAbsolute(io, settings_path, .{});
        defer settings.close(io);
        try settings.writeStreamingAll(io,
            \\{"hooks":{"SessionStart":[{"matcher":"resume","hooks":[{"type":"command","command":"architect notify ready || true"}]}]}}
        );
    }

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try environ_map.put("HOME", home);
    try environ_map.put("PATH", env.get("PATH") orelse "/usr/bin:/bin");

    for (0..2) |_| {
        const result = try proc.run(allocator, io, .{
            .argv = &.{ python, script_path, "hook", "claude" },
            .environ_map = &environ_map,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try testing.expectEqual(proc.Term{ .exited = 0 }, result.term);
    }

    const settings_text = try std.Io.Dir.cwd().readFileAlloc(io, settings_path, allocator, .limited(64 * 1024));
    defer allocator.free(settings_text);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, settings_text, .{});
    defer parsed.deinit();
    const hooks = (parsed.value.object.get("hooks") orelse return error.TestUnexpectedResult).object;

    const expected = [_]struct { event: []const u8, command: []const u8 }{
        .{ .event = "SessionStart", .command = "architect notify ready || true" },
        .{ .event = "UserPromptSubmit", .command = "architect notify start || true" },
        .{ .event = "UserPromptSubmit", .command = "if [ -n \"$ARCHITECT_CONTROL_SOCK\" ]; then architect mailbox-hook UserPromptSubmit; fi" },
        .{ .event = "PostToolUse", .command = "if [ -n \"$ARCHITECT_CONTROL_SOCK\" ]; then architect mailbox-hook PostToolUse; fi" },
        .{ .event = "Stop", .command = "architect notify done || true" },
        .{ .event = "Notification", .command = "architect notify awaiting_approval || true" },
    };
    for (expected) |item| {
        const groups = (hooks.get(item.event) orelse return error.TestUnexpectedResult).array.items;
        var unfiltered_count: usize = 0;
        for (groups) |group| {
            if (group.object.get("matcher") != null) continue;
            const group_hooks = group.object.get("hooks") orelse return error.TestUnexpectedResult;
            for (group_hooks.array.items) |hook| {
                const command = hook.object.get("command") orelse return error.TestUnexpectedResult;
                if (std.mem.eql(u8, command.string, item.command)) unfiltered_count += 1;
            }
        }
        testing.expectEqual(@as(usize, 1), unfiltered_count) catch |err| {
            std.debug.print("event {s}: {d} unfiltered architect hooks\n", .{ item.event, unfiltered_count });
            return err;
        };
    }
}
