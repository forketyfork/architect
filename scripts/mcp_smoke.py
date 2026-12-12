#!/usr/bin/env python3
"""Drive every architect-mcp tool against a running Architect instance.

Usage:
    mcp_smoke.py [--mcp PATH] [--quit]

The script talks to `architect-mcp` over stdio like any MCP client. It spawns
its own sessions in temporary directories, closes them again, and restores the
font size, so it can run against an instance that is in use. Pass --quit to
finish with `quit_app` (use that only with a throwaway instance).

The helper finds the app through the same environment the app was started
with: XDG_RUNTIME_DIR when set, otherwise HOME. The app and architect-mcp must
come from the same build: an older installed app rejects the newer operations.
To check a checkout without touching a running app, start its build under a
short throwaway HOME and run this script with the same HOME:

    HOME=/tmp/arch-smoke zig-out/bin/architect &
    HOME=/tmp/arch-smoke python3 scripts/mcp_smoke.py --quit
"""
import argparse
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time


class ToolError(Exception):
    def __init__(self, code, message):
        super().__init__(f"{code}: {message}")
        self.code = code


class McpClient:
    def __init__(self, path):
        self.proc = subprocess.Popen(
            [path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        )
        self.next_id = 0

    def request(self, method, params=None):
        self.next_id += 1
        message = {"jsonrpc": "2.0", "id": self.next_id, "method": method}
        if params is not None:
            message["params"] = params
        self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError(f"architect-mcp closed its output during {method}")
        reply = json.loads(line)
        if reply.get("id") != self.next_id:
            raise RuntimeError(f"reply id mismatch for {method}: {line.strip()}")
        if "error" in reply:
            raise RuntimeError(f"{method} failed: {reply['error']}")
        return reply["result"]

    def call(self, name, **arguments):
        result = self.request("tools/call", {"name": name, "arguments": arguments})
        structured = result["structuredContent"]
        text = result["content"][0]["text"]
        if result["isError"]:
            raise ToolError(structured["code"], structured["message"])
        # The text block carries the same JSON for clients without
        # structured-content support.
        if json.loads(text) != structured:
            raise RuntimeError(f"{name}: text content differs from structuredContent")
        return structured

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise RuntimeError("architect-mcp did not exit after its input closed")


def check(condition, description):
    if not condition:
        raise AssertionError(description)
    print(f"  ok  {description}")


def expect_error(code, description, call):
    try:
        call()
    except ToolError as err:
        check(err.code == code, f"{description} -> {code}")
        return
    raise AssertionError(f"{description}: expected {code}, but the call succeeded")


def poll(description, probe, timeout=15.0):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = probe()
        if last:
            print(f"  ok  {description}")
            return last
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for: {description} (last: {last!r})")


class Cleanup:
    """What the checks changed in the app, so a failed run can undo it."""

    def __init__(self):
        self.instance = None
        self.sessions = set()
        self.font_size = None

    def track(self, session_id):
        self.sessions.add(session_id)
        return session_id

    def run(self, client):
        problems = []
        if self.font_size is not None:
            try:
                client.call("set_font_size", instance_id=self.instance, size=self.font_size)
            except (ToolError, RuntimeError, OSError) as err:
                problems.append(f"could not restore the font size: {err}")
        for session_id in sorted(self.sessions):
            try:
                client.call("terminate_session", instance_id=self.instance, session_id=session_id)
            except ToolError as err:
                if err.code != "session_not_found":
                    problems.append(f"could not close session {session_id}: {err}")
            except (RuntimeError, OSError) as err:
                problems.append(f"could not close session {session_id}: {err}")
        for problem in problems:
            print(f"cleanup: {problem}", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--mcp", default="zig-out/bin/architect-mcp")
    parser.add_argument("--quit", action="store_true", help="finish with quit_app")
    args = parser.parse_args()

    client = McpClient(args.mcp)
    workdir = os.path.realpath(tempfile.mkdtemp(prefix="architect-smoke-"))
    cleanup = Cleanup()
    try:
        run_checks(client, args, workdir, cleanup)
    finally:
        # The app may be gone already (a failed run, or --quit); then there is
        # nothing left to undo, and the reason is reported above.
        cleanup.run(client)
        shutil.rmtree(workdir, ignore_errors=True)
        try:
            client.close()
        except (OSError, RuntimeError) as err:
            print(f"cleanup: {err}", file=sys.stderr)
    print("all checks passed")


def run_checks(client, args, workdir, cleanup):
    other_dir = os.path.join(workdir, "other dir")
    os.mkdir(other_dir)
    story_path = os.path.join(workdir, "story.md")
    with open(story_path, "w", encoding="utf-8") as story:
        story.write("# Smoke story\n\nA paragraph of prose.\n")

    print("protocol")
    init = client.request(
        "initialize",
        {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "mcp_smoke", "version": "0"},
        },
    )
    check(init["protocolVersion"] == "2025-06-18", "initialize echoes a supported version")
    check(init["serverInfo"]["name"] == "architect-mcp", "server identifies itself")
    check(len(init["instructions"]) > 0, "initialize returns instructions")
    tools = client.request("tools/list")["tools"]
    names = [tool["name"] for tool in tools]
    check(len(names) == len(set(names)), "tools/list has unique names")

    print("app state")
    try:
        state = client.call("get_state")
    except ToolError as err:
        if err.code == "invalid_request" and "not a supported operation" in str(err):
            raise AssertionError(
                "the running Architect app does not know get_state, so it is older than this "
                "architect-mcp build; start the app built from the same checkout (see the usage "
                "note) or point HOME / XDG_RUNTIME_DIR at an instance that is"
            ) from err
        raise
    instance = state["instance_id"]
    expect_error(
        "invalid_request", "empty picker choices",
        lambda: client.call("pick", instance_id=instance, prompt="Review a PR", choices=[]),
    )
    cleanup.instance = instance
    original_font_size = state["font_size"]
    check(state["status"] == "ok" and state["session_count"] >= 1, "get_state reports the app")
    check(state["view_mode"] in ("grid", "full"), f"view mode is {state['view_mode']}")

    def session_info(session_id):
        sessions = client.call("list_sessions", instance_id=instance)["sessions"]
        return next((s for s in sessions if s["session_id"] == session_id), None)

    def screen(session_id, **extra):
        return client.call("read_session", instance_id=instance, session_id=session_id, **extra)

    def run(session_id, command, marker):
        client.call("send_input", instance_id=instance, session_id=session_id, text=command)
        poll(f"output of `{command}`", lambda: marker in screen(session_id)["text"])

    print("spawn and terminal I/O")
    first = cleanup.track(client.call("spawn_session", cwd=workdir, instance_id=instance)["session_id"])
    info = session_info(first)
    check(info is not None and info["focused"], "the spawned session is listed and focused")
    check(info["display_name"] is None, "unnamed sessions use the directory label")
    check(info["cols"] > 0 and info["rows"] > 0, f"terminal is {info['cols']}x{info['rows']}")
    poll("the shell prints a prompt", lambda: screen(first)["text"].strip())

    run(first, "echo smoke-$((40+2))", "smoke-42")
    snapshot = screen(first)
    check(snapshot["scope"] == "screen" and not snapshot["alternate_screen"], "read_session reads the screen")
    check(snapshot["cursor"]["row"] < snapshot["rows"], "cursor is inside the screen")
    history = screen(first, scope="history", max_lines=2)
    check(len(history["text"].splitlines()) <= 2, "max_lines limits the returned history")

    keys = ["e", "c", "h", "o", "space", "K", "e", "y", "-", "o", "k", "enter"]
    sent = client.call("send_keys", instance_id=instance, session_id=first, keys=keys)
    check(sent["keys_sent"] == len(keys), "send_keys reports every key")
    poll("typed keys reach the shell", lambda: "Key-ok" in screen(first)["text"])

    client.call("send_input", instance_id=instance, session_id=first, text="sleep 300")
    poll("a foreground program is reported", lambda: session_info(first)["has_foreground_process"])
    expect_error(
        "session_busy",
        "change_directory while a program runs",
        lambda: client.call("change_directory", instance_id=instance, session_id=first, path=other_dir),
    )
    client.call("send_keys", instance_id=instance, session_id=first, keys=["ctrl+c"])
    poll("ctrl+c ends the program", lambda: not session_info(first)["has_foreground_process"])

    changed = client.call("change_directory", instance_id=instance, session_id=first, path=other_dir)
    check(changed["status"] == "changed", "change_directory is accepted at the prompt")
    run(first, "basename \"$PWD\" | tr a-z A-Z", "OTHER DIR")

    expect_error(
        "invalid_request",
        "send_keys with an unknown key",
        lambda: client.call("send_keys", instance_id=instance, session_id=first, keys=["hyper+x"]),
    )
    expect_error(
        "session_not_found",
        "read_session for an unknown session",
        lambda: screen(987654),
    )

    print("agent state")
    # The submitted send_input calls above left the agent state at `working`.
    done = client.call("notify_session", instance_id=instance, session_id=first, signal="done")
    check(done["applied"] and done["agent_state"] == "idle", "done ends the turn")
    waited = client.call(
        "wait_for_session", instance_id=instance, session_id=first, until=["idle"], timeout_ms=0
    )
    check(waited["status"] == "matched", "wait_for_session sees the reported state")
    started = client.call("notify_session", instance_id=instance, session_id=first, signal="start")
    check(started["agent_state"] == "working" and started["state_seq"] > done["state_seq"], "start begins a turn")
    late_ready = client.call("notify_session", instance_id=instance, session_id=first, signal="ready")
    check(not late_ready["applied"] and late_ready["agent_state"] == "working", "ready is ignored mid-turn")
    client.call("notify_session", instance_id=instance, session_id=first, signal="done")

    print("layout")
    focused = client.call("focus_session", instance_id=instance, session_id=first, view="full")
    check(focused["view_mode"] == "full", "focus_session with view=full expands the session")
    second = cleanup.track(client.call(
        "spawn_session", cwd=workdir, instance_id=instance, focus=False,
        display_name="Review auth changes", command="echo background-$((40+2))",
    )["session_id"])
    info = session_info(second)
    check(not info["focused"] and info["display_name"] == "Review auth changes", "the background tile has its label")
    state = client.call("get_state", instance_id=instance)
    check(state["view_mode"] == "full" and state["focused_session_id"] == first, "background spawn preserves full view and focus")
    poll("the background command runs", lambda: "background-42" in screen(second)["text"])
    ready = client.call("notify_session", instance_id=instance, session_id=second, signal="ready")
    check(ready["applied"] and ready["agent_state"] == "idle", "ready makes a fresh agent idle")
    poll("the second shell prints a prompt", lambda: screen(second)["text"].strip())
    grid = client.call("set_view_mode", instance_id=instance, mode="grid")
    check(grid["view_mode"] == "grid", "set_view_mode switches to grid")
    poll(
        "the grid transition settles",
        lambda: not client.call("get_state", instance_id=instance)["transitioning"],
    )
    client.call("focus_session", instance_id=instance, session_id=second)
    state = client.call("get_state", instance_id=instance)
    check(state["view_mode"] == "grid" and state["focused_session_id"] == second, "focus moves within the grid")
    full = client.call("set_view_mode", instance_id=instance, mode="full")
    check(full["view_mode"] == "full" and full["focused_session_id"] == second, "set_view_mode expands the focused session")
    run(second, "echo full-$((1+1))", "full-2")

    print("session mailboxes")
    target = {"instance_id": instance, "session_id": second}
    body = "smoke-review-note"
    before = session_info(second)["state_seq"]
    sent = client.call("send_mail", **target, from_session_id=first, body=body)
    message = {"seq": sent["seq"], "body": body, "from_session_id": first}
    check(client.call("read_mailbox", **target)["messages"] == [message], "mail appears in the target mailbox")
    check(body not in screen(second)["text"], "sending mail leaves the terminal composer alone")
    check(before == session_info(second)["state_seq"], "sending mail leaves agent state alone")
    # Run the installed receiver the way Claude does, with this shell's session identity.
    # The hook prints one long JSON line that a narrow terminal wraps mid-body; grep -o isolates the body, and the bracket keeps the typed command from matching.
    run(second, "architect mailbox-hook UserPromptSubmit | grep -o 'smoke-review-[n]ote'", body)
    poll("hook acknowledges delivered feedback", lambda: not client.call("read_mailbox", **target)["messages"])
    client.call("ack_mail", **target, through=sent["seq"])
    expect_error("invalid_request", "future acknowledgement", lambda: client.call("ack_mail", **target, through=sent["seq"] + 1))

    print("font size, toast, overlays")
    target_size = original_font_size + 1 if original_font_size < 96 else original_font_size - 1
    cleanup.font_size = original_font_size
    resized = client.call("set_font_size", instance_id=instance, size=target_size)
    check(resized["font_size"] == target_size, f"font size becomes {target_size}")
    restored = client.call("set_font_size", instance_id=instance, size=original_font_size)
    check(restored["font_size"] == original_font_size, "font size is restored")
    cleanup.font_size = None
    expect_error(
        "invalid_request",
        "set_font_size out of range",
        lambda: client.call("set_font_size", instance_id=instance, size=500),
    )
    long_toast = "MCP smoke test \U0001F680 " + "wrapping unicode text \u00e9\u00e8\u4e2d\u6587 \U0001F600 " * 6
    check(client.call("show_toast", message=long_toast)["status"] == "shown", "show_toast accepts long Unicode text")

    reader = client.call("show_overlay", instance_id=instance, overlay="reader", session_id=first)
    check(reader["overlays"]["reader"], "reader overlay opens")
    check(
        client.call("get_state", instance_id=instance)["focused_session_id"] == first,
        "the reader's session takes the focus",
    )
    story = client.call("show_overlay", instance_id=instance, overlay="story", path=story_path)
    check(story["overlays"]["story"] and not story["overlays"]["reader"], "story overlay replaces the reader")
    hidden = client.call("hide_overlay", instance_id=instance)
    check(not any(hidden["overlays"].values()), "hide_overlay closes every overlay")
    expect_error(
        "overlay_unavailable",
        "diff overlay outside a git repository",
        lambda: client.call("show_overlay", instance_id=instance, overlay="diff", session_id=first),
    )
    expect_error(
        "overlay_unavailable",
        "story overlay with a missing file",
        lambda: client.call("show_overlay", instance_id=instance, overlay="story", path=story_path + ".missing"),
    )

    client.call("send_input", instance_id=instance, session_id=first, text=f"architect review {shlex.quote(story_path)}")
    poll("the shell helper opens a document review", lambda: client.call("get_state", instance_id=instance)["overlays"]["diff"])
    client.call("hide_overlay", instance_id=instance, overlay="diff")

    print("clear, restart, terminate")
    client.call("clear_session", instance_id=instance, session_id=first)
    poll("clear_session empties the terminal", lambda: "smoke-42" not in screen(first, scope="history")["text"])

    expect_error(
        "session_not_exited",
        "restart_session on a running session",
        lambda: client.call("restart_session", instance_id=instance, session_id=second),
    )
    client.call("send_input", instance_id=instance, session_id=second, text="exit")
    exited = client.call(
        "wait_for_session", instance_id=instance, session_id=second, until=["exited"], timeout_ms=15000
    )
    check(exited["status"] == "matched", "the session exits")
    check("full-2" in screen(second, scope="history")["text"], "an exited session can still be read")
    restarted = client.call("restart_session", instance_id=instance, session_id=second)
    check(
        restarted["previous_session_id"] == second and restarted["session_id"] != second,
        "restart_session returns a new session id",
    )
    cleanup.sessions.discard(second)
    second = cleanup.track(restarted["session_id"])
    poll("the restarted shell prints a prompt", lambda: screen(second)["text"].strip())

    for session_id in (second, first):
        closed = client.call("terminate_session", instance_id=instance, session_id=session_id)
        check(closed["status"] == "terminated", f"session {session_id} is closed")
        cleanup.sessions.discard(session_id)
    check(session_info(first) is None and session_info(second) is None, "closed sessions are no longer listed")

    if args.quit:
        print("quit")
        check(client.call("quit_app", instance_id=instance, force=True)["status"] == "quitting", "quit_app is accepted")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, RuntimeError, ToolError) as failure:
        print(f"FAILED: {failure}", file=sys.stderr)
        sys.exit(1)
