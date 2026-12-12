"""Exercise the Claude hook with the control socket protocol used by the app."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import unittest
from unittest.mock import MagicMock, patch


module_path = Path(__file__).resolve().parents[1] / "src" / "claude_mailbox.py"
spec = importlib.util.spec_from_file_location("claude_mailbox", module_path)
mailbox = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mailbox)


class HookTests(unittest.TestCase):
    def deliver(self, messages):
        requests = []
        output = io.StringIO()

        path = "/run/architect-test.sock"
        connection = MagicMock()

        def request_received(payload):
            request = json.loads(payload)
            requests.append(request)
            if request["op"] == "ack_mail":
                self.assertTrue(output.getvalue(), "ack must follow hook output")

        connection.sendall.side_effect = request_received
        response = json.dumps({"ok": True, "result": {"messages": messages}}).encode() + b"\n"
        connection.makefile.side_effect = lambda _: io.BytesIO(response)
        env = {"ARCHITECT_CONTROL_SOCK": path, "ARCHITECT_INSTANCE_ID": "1-ab", "ARCHITECT_SESSION_ID": "0"}
        with patch.object(mailbox.socket, "socket") as create, patch.dict(os.environ, env), contextlib.redirect_stdout(output):
            create.return_value.__enter__.return_value = connection
            mailbox.deliver_claude_mail("PostToolUse")
        for call in connection.connect.call_args_list:
            self.assertEqual(call.args, (path,))
        return requests, output.getvalue()

    def test_delivery_is_scoped_and_acknowledges_only_returned_note(self):
        message = {"seq": 5, "from_session_id": 7, "body": "Review line 42\nSecond line"}
        requests, output = self.deliver([message, {**message, "seq": 6}])
        target = {"instance_id": "1-ab", "session_id": 0}
        self.assertEqual(requests, [
            {"op": "read_mailbox", "arguments": target},
            {"op": "ack_mail", "arguments": {**target, "through": 5}},
        ])
        hook = json.loads(output)["hookSpecificOutput"]
        self.assertEqual(hook["hookEventName"], "PostToolUse")
        self.assertEqual(json.loads(hook["additionalContext"].split("\n", 1)[1]), message)

    def test_empty_mailbox_produces_no_hook_output_or_ack(self):
        requests, output = self.deliver([])
        self.assertEqual([request["op"] for request in requests], ["read_mailbox"])
        self.assertEqual(output, "")

    def test_hook_outside_architect_is_quiet(self):
        with patch.dict(os.environ, {}, clear=True), contextlib.redirect_stdout(io.StringIO()) as output:
            mailbox.deliver_claude_mail("UserPromptSubmit")
        self.assertEqual(output.getvalue(), "")
