"""Included in Architect's generated shell helper."""

import json
import os
import socket
import sys


def mailbox_call(path, target, operation, **fields):
    request = {"op": operation, "arguments": {**target, **fields}}
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(2)
        conn.connect(path)
        conn.sendall((json.dumps(request) + "\n").encode())
        with conn.makefile("rb") as stream:
            reply = json.loads(stream.readline(512 * 1024 + 1))
    if not reply["ok"]:
        raise ValueError(reply.get("code", "mailbox failed"))
    return reply["result"]


def deliver_claude_mail(event):
    path = os.environ.get("ARCHITECT_CONTROL_SOCK")
    instance = os.environ.get("ARCHITECT_INSTANCE_ID")
    session = os.environ.get("ARCHITECT_SESSION_ID")
    if not (path and instance and session) or event not in ("UserPromptSubmit", "PostToolUse"):
        return
    try:
        target = {"instance_id": instance, "session_id": int(session)}
        messages = mailbox_call(path, target, "read_mailbox")["messages"]
        if not messages:
            return
        # Give Claude one complete review note per event to bound hook output.
        message = messages[0]
        context = "Architect peer feedback:\n" + json.dumps(message, ensure_ascii=False)
        print(json.dumps({"hookSpecificOutput": {"hookEventName": event, "additionalContext": context}}), flush=True)
        mailbox_call(path, target, "ack_mail", through=message["seq"])
    except (OSError, ValueError, KeyError) as exc:
        # Keep the user's prompt/tool result usable if Architect is busy or closing.
        print(f"Architect mailbox: {exc}", file=sys.stderr)
