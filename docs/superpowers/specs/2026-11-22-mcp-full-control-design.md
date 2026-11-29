# Design: full control of Architect over MCP

**Date:** 2026-11-22
**Status:** Implemented. Tool reference: [`docs/ai-integration.md`](../../ai-integration.md). Builds on [MCP tools for driving interactive agents](2026-11-04-mcp-agent-control-design.md).

## Goal

The first five tools let an orchestrator start an agent, deliver messages, wait
for turns, and close the session. Everything else still needed a person at the
keyboard: answering a permission prompt, seeing what a terminal shows, pressing
Ctrl+C, restarting a dead shell, choosing which session is on screen.

The goal here is that an MCP client can do what a keyboard user can do with
sessions and the window, and can observe enough to decide what to do next.

## Scope

| Area | Tools | Keyboard or UI equivalent |
| --- | --- | --- |
| Terminal input | `send_keys` (new), `send_input` | Key presses; paste |
| Terminal output | `read_session` | Looking at the screen, scrolling back |
| Session lifecycle | `restart_session`, `clear_session`, `change_directory`, `spawn_session`, `terminate_session` | Restart button, ⌘K, ⌘O, ⌘N, ⌘W |
| Agent state | `notify_session`, `wait_for_session` | The agent hooks |
| Window | `get_state`, `focus_session`, `set_view_mode`, `set_font_size` | ⌘1–⌘0 and ⌘arrows, ⌘↵ and Esc-hold, ⌘+/⌘− |
| Overlays and messages | `show_overlay`, `hide_overlay`, `show_toast` | ⌘D, ⌘R, `architect story`, ⌘⇧M |
| App | `quit_app` | ⌘Q |

Left out on purpose:

- **Worktree, recent-folder, and pull-request pickers.** They are UIs for
  composing a shell command. A client has the shell: `send_input` with
  `git worktree add …` or `gh pr checkout …`, and `change_directory`.
- **Interaction inside an overlay** (scrolling, search, diff comments, the
  selection-agent dialog). These are reading and annotation tools for the
  person at the screen. A client reads terminals with `read_session`.
- **Mouse input, text selection, the clipboard.** `read_session` covers what
  selection and copy are used for, and the system clipboard belongs to the user.
- **Window geometry.** Position and size are the window manager's and the
  user's; `get_state` reports the size.

## Decisions

### Every request is answered in the frame that handles it

The control listener blocks on a request's completion, so a handler that waits
(for an animation, for output) would stall every other client, parked waits
included. All new operations therefore finish within one frame, like the
existing ones.

This matters for view changes, which animate for 300 ms. Three options:

- **Chosen: end the running animation, then apply.** `focus_session`,
  `set_view_mode`, and the reader overlay call `settleViewTransition`, which
  moves the view to the mode the animation was heading to, and then start
  their own transition through the same `AnimationState` changes the keyboard
  shortcuts make. The result reports the mode the new transition ends in, and
  `get_state` reports `transitioning` for clients that care. A scripted
  sequence (`spawn_session`, `focus_session`, `set_view_mode`) never waits and
  never fails because of timing. The cost is a visible jump when a request
  lands mid-animation.
- **Rejected: fail with a retryable error while animating.** Simple, but every
  client would need a retry loop for a condition that says nothing about its
  request.
- **Rejected: hold the request until the animation ends.** Needs requests that
  live across frames and blocks the listener for up to 300 ms.

### Key presses are encoded by the terminal's key encoder

`send_keys` takes chords (`enter`, `shift+tab`, `ctrl+c`) rather than raw
bytes. The bytes for a key depend on the terminal's state: cursor-key mode,
modifyOtherKeys, the Kitty keyboard protocol and whether the program asked for
release events. A client cannot know that state; the app does. Chords are
parsed in `key_spec.zig` (pure, shared with the helper for validation) and
encoded in `input_keys.encodeChord` through the same `input/mapper.zig` path
as physical keys, plus a release event when the program requested them.

One difference from the keyboard: SDL delivers the text of a printable key in
a separate text-input event, so the key-press path skips those keys. A control
request has no such event, so `encodeTypedKeyEvent` lets the press carry its
text. This also makes `alt+b` work as Alt+B.

All chords of a request are encoded before any byte is written. A chord with
no encoding in the current mode (`cmd+c` outside the Kitty protocol) fails the
request with `unsupported_key` and sends nothing, instead of sending a
different key.

`send_keys` does not change the agent state. Only a submitted `send_input`
starts a turn; a key press may answer a prompt, cancel, or scroll, and marking
the agent `working` on a key that starts no turn would leave it busy forever.

### Reading the terminal

The first design left out "reading agent replies": scraping a TUI for the
final answer is fragile and agent-specific, and agents have better reply
channels. That still holds, and `read_session` is not a reply extractor. It
returns what the terminal shows, which is what a client needs to read a
permission prompt before answering it, to see a command's output, or to check
that a program started.

- `scope: "screen"` is the active screen row by row, as displayed, so a TUI's
  layout survives. `scope: "history"` is scrollback plus screen with
  soft-wrapped rows joined, so a long line reads as the line the program
  printed.
- A reply is one JSON line of at most 512 KiB, and JSON spends six bytes on a
  control character, so the text is capped at 64 KiB. The end is kept, cut at a
  line boundary, and `truncated` says so. `max_lines` asks for less.
- Terminal cells can hold bytes that are not valid UTF-8; they are replaced
  with U+FFFD so the reply stays valid JSON.
- A session whose process exited is still readable until it is closed or
  restarted: the last output of a crashed agent is often what the client wants.

### Operations on the window name the instance

Session operations already require `instance_id`, because session ids are
only unique per app. The window operations require it for the same reason
with higher stakes: `quit_app` or `set_view_mode` reaching the newest app
instead of the intended one acts on the wrong window. `get_state` and
`list_sessions` stay addressable without it and return it, so a client always
has a first call to make. `show_toast` also stays optional: it only shows a
message.

### No confirmation dialogs

Where the keyboard shortcut would ask for confirmation, the tool fails with a
specific code unless the caller states the intent: `quit_app` returns
`processes_running` without `force`. A dialog would block on a person who may
not be there, and the caller is already explicit. `change_directory` refuses
with `session_busy` while a program runs, because the `cd` would be typed into
that program.

A handler answers with a failure before it changes anything. For example,
`show_overlay` closes the other overlays only after the requested one opened,
and an overlay that is already open keeps its content when the replacement
(a clean or non-repository diff, an unreadable or empty story) cannot be loaded.

### Restart yields a new session id

`restart_session` starts a new shell in the same tile and directory. Session
ids are never reused, so the result carries the new id and the old one reports
`exited`. Clients that hold the old id get a clear answer instead of silently
talking to a different process.

## Protocol

`architect-mcp` now negotiates the protocol version (`2024-11-05` to
`2025-11-25`), returns usage `instructions` from `initialize`, and lists each
tool with a `title` and `readOnlyHint` / `destructiveHint` / `idempotentHint` /
`openWorldHint` annotations. Tools that start or drive programs
(`spawn_session`, `send_input`, `send_keys`) are destructive and open-world.
The tool catalog moved to `src/mcp/tools.zig`. A test checks it
against the control schema in both directions: every operation has a tool, and
every property a tool's input schema lists is a field the argument parser
knows.

## Verification

- Unit tests cover the argument parsers, chord parsing and encoding (legacy,
  application cursor keys, Kitty with release events), reading and tailing
  terminal text, and the focus, view-mode, and notify handlers including
  requests that arrive mid-animation.
- `scripts/mcp_smoke.py` calls every tool through `architect-mcp` against a
  running app and checks the effects, including what the shells print. It was
  run against an isolated instance on Linux with SDL's dummy video driver and a
  software renderer (a local build with the Metal requirement and the macOS
  font lookup patched out), with animations on and off, ending in a clean
  `quit_app`.
- Not verified on macOS: the Metal renderer path, and the look of the
  transitions the new handlers start. They reuse the existing transition code;
  the smoke script is the quickest check on a real window.

## Follow-ups

- **Waiting for output.** A command without agent hooks is followed by polling
  `read_session` (`has_foreground_process`, the text). Each poll wakes the main
  loop. A parked wait on "foreground process ended" or "output went quiet",
  answered by the listener like `wait_for_session`, would need the main thread
  to publish per-session activity to the board without waking the listener on
  every frame of output.
- **Graceful terminate** and **re-attach after restart** remain open from the
  first design.
- **Resources.** Sessions could also be exposed as MCP resources
  (`architect://session/<id>/screen`) for clients that prefer reading
  resources to calling tools.
