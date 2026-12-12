# AI Assistant Integration

Architect exposes a Unix domain socket to let external tools (Claude Code, Codex, Gemini CLI, etc.) signal UI states.

Architect also ships `architect-mcp`, a separate stdio MCP helper that lets local MCP clients and orchestrators control the running app: create and close terminal sessions, type text and press keys in them, read what they show, wait for agent turns to end, and drive the window (focus, grid or full view, font size, overlays, toasts, quit).

## Socket Protocol

- Socket: `${XDG_RUNTIME_DIR:-/tmp}/architect_notify_<pid>.sock`
- Per-shell env vars: `ARCHITECT_SESSION_ID` (0-based) and `ARCHITECT_NOTIFY_SOCK` (socket path)
- Payload: send a single-line JSON object

Examples:
```json
{"session": 0, "state": "start"}
{"session": 0, "state": "awaiting_approval"}
{"session": 0, "state": "done"}
{"session": 0, "state": "ready"}
```

## MCP tools

`architect-mcp` is launched by an MCP client as a stdio server and forwards each tool call to the running Architect app through a local Unix-domain control socket. The helper is not a daemon and does not launch the GUI app if Architect is not already running. It answers one call at a time, so a client that waits on several sessions concurrently runs one helper per waiter.

The running app writes a per-instance discovery file named `architect_control_<uid>_<pid>.json` under `XDG_RUNTIME_DIR` when that is set. Otherwise it uses a stable per-user runtime directory: `~/Library/Caches/Architect/runtime` on macOS, or `~/.cache/architect/runtime` on other platforms. The app logs the full discovery file path together with the socket path. Each running app also has an `instance_id`, published in its discovery file and returned by every tool. Session ids restart at 0 in every app, so a session is identified by the pair (`instance_id`, `session_id`). A call that supplies `instance_id` only reaches that instance and fails with `instance_not_found` if it is no longer running. This holds across separate `architect-mcp` processes too. `spawn_session`, `list_sessions`, `get_state`, `show_toast`, and `pick` accept an optional `instance_id` and default to the newest reachable instance. All other tools require it. Call `get_state` or `list_sessions` first to learn the `instance_id`.

Helper paths:

- Source builds: `zig-out/bin/architect-mcp`
- Release app bundle: `Architect.app/Contents/MacOS/architect-mcp`
- Homebrew: `architect-mcp` on `PATH`, with the app-bundle path under `$(brew --prefix)/Cellar/architect/<version>/Architect.app/Contents/MacOS/architect-mcp` as a fallback

### Claude Code: automatic, per session

Every shell Architect spawns has `CLAUDE_CODE_PLUGIN_DIRS` set (Claude Code 2.1.280 or newer; an existing value is kept and Architect's directory is put in front of it). Claude Code loads each listed directory as a plugin for that process only, so a Claude Code session started in an Architect terminal gets the `architect` skill and the tools above without any setup, and a session started anywhere else gets neither. Nothing is written to `~/.claude` or to any Claude Code settings.

On every launch Architect rewrites the plugin into its cache directory (`<runtime or cache dir>/architect/claude-plugin`): a manifest, the skill (`skills/architect/SKILL.md`), and an `.mcp.json` whose command is the absolute path of the `architect-mcp` next to the running executable, so the plugin always matches the running version. Without a sibling `architect-mcp`, Architect logs a warning and offers no plugin. Claude Code drops a plugin MCP server whose command is identical to one already registered; if you registered `architect-mcp` yourself with the same path, you simply keep that registration. Managed Claude Code settings can disable `CLAUDE_CODE_PLUGIN_DIRS`.

The skill tells an agent how to open and drive neighboring terminals and the etiquette to follow: act only on sessions it spawned, start background work with `focus: false`, close what it opened. The server's `initialize` instructions carry the same guidance: inside a session they name the agent's own `instance_id` and `session_id` (the server inherits `ARCHITECT_SESSION_ID` and `ARCHITECT_INSTANCE_ID` from the agent), and without them they ask the agent to check `ARCHITECT_SESSION_ID` in its shell.

### Codex

Codex has no per-session mechanism for skills or MCP servers, so register the server once yourself (`codex mcp add architect -- architect-mcp`). Codex forwards only the variables a server entry lists in `env_vars` to the server, so add this line to the `[mcp_servers.architect]` table in `~/.codex/config.toml`; without it the server cannot find the running app:

```toml
env_vars = ["ARCHITECT_SESSION_ID", "ARCHITECT_INSTANCE_ID", "XDG_RUNTIME_DIR"]
```

A global registration adds the tool list to agents outside Architect as well, but the server's instructions tell them not to use it unless asked.

To register by hand instead (Claude Code, one project only by default):

```bash
claude mcp add architect -- architect-mcp
```

`tools/list` returns the exact JSON schemas, a title, and behavior hints (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) for every tool (`spawn_session`, `send_input`, and `send_keys` are marked destructive and open-world, because the programs they start or drive can do anything); `initialize` returns usage instructions (adapted to whether the client runs inside an Architect session) and accepts protocol versions `2024-11-05` through `2025-11-25`. All results are MCP structured content with a `status` field (the same JSON is repeated as text for clients without structured-content support); failures are tool errors (`isError: true`) with `status: "error"`, a stable `code`, and a `message`.

| Tool | Purpose |
| --- | --- |
| [`spawn_session`](#spawn_session) | Create a terminal session |
| [`list_sessions`](#list_sessions) | List sessions with their state |
| [`send_mail` / `read_mailbox` / `ack_mail`](#session-mailboxes) | Exchange peer feedback outside the terminal |
| [`send_input`](#send_input) | Type text (a paste), optionally pressing Enter |
| [`send_keys`](#send_keys) | Press keys: Enter, Escape, arrows, Ctrl+C, … |
| [`read_session`](#read_session) | Read the terminal's screen or history |
| [`wait_for_session`](#wait_for_session) | Block until the agent state changes |
| [`notify_session`](#notify_session) | Report an agent signal, like the hooks do |
| [`clear_session`](#clear_session) | Clear screen and scrollback |
| [`restart_session`](#restart_session) | Restart a session whose process exited |
| [`change_directory`](#change_directory) | `cd` the session's shell |
| [`terminate_session`](#terminate_session) | Close a session |
| [`get_state`](#get_state) | Read the window state |
| [`focus_session`](#focus_session) | Move the keyboard focus, optionally changing the view |
| [`set_view_mode`](#set_view_mode) | Switch between grid and full view |
| [`set_font_size`](#set_font_size) | Change the terminal font size |
| [`show_overlay`](#show_overlay--hide_overlay) / [`hide_overlay`](#show_overlay--hide_overlay) | Open or close the diff, reader, story, and metrics overlays |
| [`show_toast`](#show_toast) | Show a short message to the user |
| [`pick`](#pick) | Show a searchable list and return the selected ID |
| [`quit_app`](#quit_app) | Quit Architect |

What the tools do not cover: the worktree, recent-folder, and pull-request pickers are conveniences for typing shell commands, which a client sends itself with `send_input` (`git worktree add …`, `gh pr checkout …`) or `change_directory`. Interaction inside an open overlay (scrolling, search, diff comments) stays with the user.

### Session mailboxes

Use a mailbox to send review feedback to a running agent while its terminal stays available for typing. Each address is an `instance_id` and a live `session_id`. These tools never modify the PTY, keyboard focus or agent-turn state.

| Tool | Arguments in addition to the recipient address | Result |
| --- | --- | --- |
| `send_mail` | `body` (1–4096 UTF-8 bytes, no NUL), optional `from_session_id` in the same instance | `queued` and a recipient-local, increasing `seq` |
| `read_mailbox` | None | `ok` and all pending `messages` in arrival order, each with `seq`, `from_session_id` or null, and `body` |
| `ack_mail` | `through` (the last sequence processed) | `acknowledged`; removes messages up to and including that sequence |

For example, after listing sessions in one instance, a reviewer in session 7 can call `send_mail` with `{"instance_id":"1-ab","session_id":3,"from_session_id":7,"body":"The retry path drops the original error in fetch.zig:83."}`. Session 3 can call `read_mailbox` with its address, process the finding, and call `ack_mail` with the same address and the finding's `seq`. Both ends can learn their own address from `ARCHITECT_INSTANCE_ID` and `ARCHITECT_SESSION_ID`. Sender attribution is supplied by the caller.

Re-run `architect hook claude` to install the Claude Code receiver. It returns the oldest pending message as `additionalContext` on `UserPromptSubmit` or `PostToolUse`, then acknowledges that message after flushing the hook output. An idle agent sees mail at the next hook event. Agents with MCP access can also read during an ongoing turn. Choose one receiver per session: concurrent readers may see the same message, as can a hook retry after a failed acknowledgement. Use `seq` to recognize duplicates. See the [Claude Code hooks reference](https://code.claude.com/docs/en/hooks).

Each session holds up to 16 unread messages. A full inbox returns `mailbox_full` and keeps existing mail. Reads can be repeated until acknowledged. An acknowledgement can be retried and leaves later arrivals queued; a sequence beyond the last message yields `invalid_request`. Each send appends a new message, so retrying a send after losing its reply can duplicate it. Mail is held in memory for the session lifetime and discarded on close, restart, or app quit. Addressing an exited session fails.

### Agent state

Each session has an `agent_state` and a `state_seq`. `state_seq` comes from one app-wide counter that increases on every change, so "a change after the one I saw" is `state_seq > after_seq`.

| `agent_state` | Meaning |
| --- | --- |
| `unknown` | No agent signal since the session started |
| `working` | `send_input` delivered text, or a hook reported `start` |
| `awaiting_approval` | A hook reported that the agent waits for a human (for example a permission prompt) |
| `idle` | A hook reported `done` (the turn is over), or `ready` while the state was `unknown` (the agent started and waits for its first prompt) |
| `exited` | The shell process died or the session was closed |

A submitted `send_input` itself moves the state to `working` for every agent (and shows the tile as running, as a `start` hook does). The other transitions come from the hooks below (`architect hook claude|codex|gemini`) or from `notify_session`; without them a session never becomes `idle`. For Claude Code the installer adds `SessionStart` → `ready`, `UserPromptSubmit` → `start`, `Stop` → `done`, and `Notification` → `awaiting_approval`; run `architect hook claude` again to add the first two to an existing setup. `ready` only matters while the state is `unknown`, because `SessionStart` also fires on `/clear` and compaction. Claude Code's `Notification` hook also fires as an idle reminder about a minute after a turn ends; Architect ignores `awaiting_approval` while the agent is `idle`, so the reminder does not make an idle agent look blocked: the agent state stays `idle`, while the tile still shows the reminder's attention highlight, as it always has. Any other hook the agent state ignores (for example `ready` arriving mid-turn after a compaction) leaves the tile unchanged too. The Codex and Gemini installers do not add `ready` or `start` yet, so a fresh Codex or Gemini session stays `unknown` until its first `done`: start it with its first message on the command line instead of delivering it with `send_input`.

`send_keys` never changes the agent state. After a client answers a permission prompt with it, the state stays `awaiting_approval` until the agent's next hook; wait with `after_seq` for the `idle` that follows.

### `spawn_session`

| Argument | Type | Notes |
| --- | --- | --- |
| `cwd` | string, required | Absolute existing directory |
| `command` | string, at most 1023 bytes | Typed into the new shell; Architect appends a newline when needed. The shell may still be in canonical mode when the text arrives, and macOS keeps only 1024 bytes per line there, so longer commands are rejected: put them in a script and spawn `exec /path/to/script` |
| `focus` | boolean, default `true` | Set to `false` to run the new session in the background while keeping the current keyboard focus and view |
| `display_name` | string | Optional single-line label (up to 512 bytes) shown in the grid tile in place of its working directory |

Result: `status: "spawned"`, `instance_id`, `session_id`, `slot_index`. Store `instance_id` with the `session_id`; both are needed for every later call. `session_id` is also exported to the shell as `ARCHITECT_SESSION_ID`, and ids are never reused while the app runs. For example, `{"cwd":"/path/to/repo","command":"git status","display_name":"Review auth changes","focus":false}` runs the command in a labeled tile while you keep typing in the current terminal.

To drive an agent, start it with `exec` (for example `exec claude --session-id <uuid>`): the agent then replaces the shell, so when it exits the session exits too and waiters see `exited`. `list_sessions` and `read_session` report such a session as having a foreground process, and `list_sessions` names the agent in `foreground_agent` the same way as for an agent started as a job of the shell.

### `list_sessions`

Optional `instance_id`. Result: `status: "ok"`, `instance_id`, and `sessions`, each with `session_id`, `slot_index`, `cwd`, `display_name` (or `null`), `foreground_agent` (`claude`, `codex`, `gemini`, or `null`), `agent_state`, `state_seq`, `focused` (the session the keyboard goes to), `has_foreground_process` (a program other than the shell owns the terminal), and the terminal size in cells as `cols` and `rows`.

### `send_input`

| Argument | Type | Notes |
| --- | --- | --- |
| `instance_id` | string, required | From `spawn_session` or `list_sessions` |
| `session_id` | integer, required | |
| `text` | string, required | Up to 256 KiB, no NUL bytes |
| `submit` | boolean, default `true` | Press Enter after the text |
| `require_idle` | boolean, default `false` | Deliver only when `agent_state` is `idle` |

The text is encoded like a user paste: control characters that could end a bracketed paste early are replaced, and the text is wrapped in bracketed-paste markers when the terminal enabled them. With `require_idle`, the state check and the write are atomic, so two clients cannot both deliver into the same idle turn. With `submit: false` the text is typed as a draft and the state does not change. Without bracketed paste only one line (no CR or LF) of at most 1023 bytes is accepted, in both submit modes, because the program may still be in canonical mode, where macOS keeps 1024 bytes per line. Result: `status: "sent"`, `instance_id`, `session_id`, `state_seq` (the `working` state a submitted delivery recorded, or the unchanged state for a draft), and `bracketed_paste`.

### `send_keys`

| Argument | Type | Notes |
| --- | --- | --- |
| `instance_id` | string, required | |
| `session_id` | integer, required | |
| `keys` | array of 1 to 64 strings, required | Key chords, pressed in order |

A chord is a key, optionally prefixed with modifiers joined by `+`: `enter`, `shift+tab`, `ctrl+c`, `alt+b`, `cmd+left`.

- Keys: `enter` (`return`), `tab`, `escape` (`esc`), `backspace`, `space`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `insert`, `delete` (`del`), `f1`–`f12`, or one printable ASCII character.
- Modifiers: `ctrl` (`control`), `alt` (`option`, `opt`, `meta`), `shift`, `cmd` (`command`, `super`).
- Names are case-insensitive. A character is typed as written (`Y` is a capital Y); next to `ctrl`, `alt`, or `cmd` its case does not matter (`ctrl+C` is Ctrl+C). `shift` with a digit or punctuation key types what a US keyboard types (`shift+1` is `!`, `shift+/` is `?`).

Each chord is one tap, encoded exactly like the same physical keys: the bytes follow the terminal's cursor-key mode and keyboard protocol (legacy, modifyOtherKeys, Kitty), including a release event when the program asked for those. Use it to answer prompts and drive TUIs (`["down", "enter"]`, `["y"]`, `["escape"]`, `["ctrl+c"]`); use `send_input` for text.

All chords are encoded before any is written: when one cannot be represented in the terminal's current encoding (for example `cmd+c` outside the Kitty protocol), the call fails with `unsupported_key` and nothing is sent. Result: `status: "sent"`, `instance_id`, `session_id`, `keys_sent`.

### `read_session`

| Argument | Type | Notes |
| --- | --- | --- |
| `instance_id` | string, required | |
| `session_id` | integer, required | |
| `scope` | `screen` (default) or `history` | `screen` is the active screen, row by row as displayed. `history` is the scrollback followed by the screen, with soft-wrapped rows joined into the lines the program printed |
| `max_lines` | integer, 1 to 10000 | Return only this many trailing lines |

Result: `status: "ok"`, `instance_id`, `session_id`, `scope`, `text`, `truncated`, `cols`, `rows`, `cursor` (`row` and `col`, zero-based on the active screen), `alternate_screen` (a full-screen program owns the screen), `has_foreground_process`, `agent_state`, and `state_seq`.

`text` is plain text without colors or escape sequences, with the blank rows below the last line removed. At most 64 KiB is returned: the end of the text is kept, cut at a line boundary, and `truncated` is `true` when lines were dropped for this limit or for `max_lines`. A session whose process exited can still be read until it is closed or restarted. The scrollback holds about 10 MB per session.

Reading goes through the app's main loop. To follow a command that has no agent hooks, poll `read_session` a few times per second and watch `has_foreground_process` or the text; for agents, prefer `wait_for_session`, which costs the app nothing while it waits.

### `wait_for_session`

| Argument | Type | Notes |
| --- | --- | --- |
| `instance_id` | string, required | From `spawn_session` or `list_sessions` |
| `session_id` | integer, required | |
| `until` | array of `agent_state` values, required | |
| `after_seq` | integer, default `0` | Only states with a larger `state_seq` match |
| `timeout_ms` | integer, default `30000`, max `600000` | `0` returns the current state immediately |

Result: `status` is `matched`, `exited` (the session ended and `until` does not contain `exited`), or `timed_out`, plus `instance_id`, `session_id`, `agent_state`, and `state_seq`. A timeout is a normal result. Waits are held by the app's control listener and cost the app nothing while they are pending; make sure the MCP client's own tool-call timeout is longer than `timeout_ms`.

### `notify_session`

`instance_id`, `session_id`, and `signal` (`ready`, `start`, `awaiting_approval`, or `done`) are required. The signal is applied exactly as if the agent's hook had sent it over the notification socket: it updates the agent state (see the table above) and the tile's highlight. Use it for agents that have no hooks, or from a wrapper that knows when a turn ends. Result: `status: "ok"`, `instance_id`, `session_id`, `applied` (`false` when the agent state ignored the signal, for example `ready` in the middle of a turn), `agent_state`, and `state_seq`.

### `clear_session`

`instance_id` and `session_id` are required. Clears the screen and the scrollback and sends Ctrl+L so the shell redraws its prompt, like ⌘K. Fails with `session_busy` while a full-screen program owns the terminal. Result: `status: "cleared"`, `instance_id`, `session_id`.

### `restart_session`

`instance_id` and `session_id` are required. Starts a new shell in the tile of a session whose process exited, in the directory the session was in, like the tile's restart button. The restarted terminal is a new session: the result carries its new `session_id` together with `previous_session_id` and `slot_index`, and the old id reports `exited` from then on. Fails with `session_not_exited` while the process is still running; close a running session with `terminate_session`. Result: `status: "restarted"`.

### `change_directory`

`instance_id`, `session_id`, and `path` (an absolute existing directory) are required. Types `cd -- <path>` at the session's shell prompt, like picking a recent folder with ⌘O. Fails with `session_busy` while a program is running in the session (the command would be typed into that program) and with `invalid_cwd` when `path` is not an absolute existing directory. Result: `status: "changed"`, `instance_id`, `session_id`, `path`.

### `terminate_session`

`instance_id` and `session_id` are required. The session closes like closing its tile: the shell gets SIGTERM, the PTY closes, and the agent receives SIGHUP. Result: `status: "terminated"`, `instance_id`, `session_id`.

### `get_state`

Optional `instance_id`. Result: `status: "ok"`, `instance_id`, `version`, and

| Field | Meaning |
| --- | --- |
| `view_mode` | `grid` (all sessions as tiles) or `full` (the focused session fills the window) |
| `transitioning` | A view animation is running; `view_mode` is the mode it ends in |
| `focused_session_id`, `focused_slot` | The session the keyboard goes to (`null` when the focused grid slot is empty) and its slot |
| `session_count` | Number of sessions |
| `grid` | `cols` and `rows` of the tile grid |
| `window` | `width` and `height` of the render target in pixels |
| `terminal` | `cols` and `rows` of a terminal shown in full view |
| `font_size` | Terminal font size in points |
| `overlays` | `diff`, `reader`, `story`, `metrics`: which overlays are open |

### `focus_session`

| Argument | Type | Notes |
| --- | --- | --- |
| `instance_id` | string, required | |
| `session_id` | integer, required | |
| `view` | `grid` or `full` | Also switch the view mode |

Gives the session the keyboard focus. In grid view the selection moves to its tile; in full view it becomes the displayed terminal, which also clears its attention highlight, as when the user switches to it. With `view: "full"` the session fills the window; with `view: "grid"` the window returns to the grid with the session selected. Result: `status: "focused"`, `instance_id`, `session_id`, `slot_index`, `view_mode`.

### `set_view_mode`

`instance_id` and `mode` (`grid` or `full`) are required. `full` expands the focused session; `grid` collapses back to the tile grid and fails with `view_unavailable` when there is only one terminal, which always fills the window. Asking for the current mode succeeds without changing anything. Result: `status: "ok"`, `instance_id`, `view_mode`, `focused_session_id`.

View changes animate when animations are enabled. `focus_session`, `set_view_mode`, and the reader overlay end a view animation that is still running before they apply, so a sequence of calls never has to wait; the result reports the mode the new animation ends in.

### `set_font_size`

`instance_id` and `size` (integer points, 8 to 96) are required. Terminals are resized to the new cell size and the size is saved to `persistence.toml`, like the ⌘+/⌘− shortcuts. Result: `status: "ok"`, `instance_id`, `font_size`, and `terminal` (`cols` and `rows` in full view).

### `show_overlay` / `hide_overlay`

| Argument | Type | Notes |
| --- | --- | --- |
| `instance_id` | string, required | |
| `overlay` | `diff`, `reader`, `story`, or `metrics` | Required for `show_overlay`; `hide_overlay` closes every overlay without it |
| `session_id` | integer | `show_overlay` with `diff` or `reader` only; defaults to the focused session |
| `path` | string | `show_overlay` with `story` only, and required there: the story file |

- `diff`: the git diff (staged, unstaged, untracked) of the repository the session is in, like ⌘D. Fails with `overlay_unavailable` outside a git repository and when the working tree is clean.
- `reader`: reader mode on a fresh snapshot of the session's history, like ⌘R. The reader always shows the focused session, so the session takes the focus.
- `story`: the story viewer for a file, like `architect story <file>`. Fails with `overlay_unavailable` when the file cannot be read or is empty.
- `metrics`: the performance HUD. Fails with `overlay_unavailable` unless `[metrics] enabled = true` is set in `config.toml`.

The diff, reader, and story overlays share the window, so showing one closes the others; showing an overlay that is already open reloads it. Result of both tools: `status` (`shown` or `hidden`), `instance_id`, and `overlays` with the resulting state of all four.

### `show_toast`

`message` is required: one line of at most 255 bytes without control characters. Optional `instance_id`. Shows the message at the top of the window for about 2.5 seconds; a new toast replaces the one on screen. A message wider than the window wraps onto more lines, and emoji are drawn at the text size. Result: `status: "shown"`, `instance_id`.

### `pick`

Supply a single-line `prompt` and an ordered `choices` array of objects with single-line `id` and `label` strings. IDs must be unique. Pass `instance_id` to target a particular window. Without it, the helper selects the newest reachable instance. Each picker accepts 1–256 choices. The UTF-8 limits are 256 bytes for the prompt, 128 for an ID, and 512 for a label.

Type to filter labels by substring (ASCII case-insensitive), use the arrow keys to navigate, and press Return or click a row to choose. The result contains `status: "selected"`, the original `id`, and `instance_id`. Escape, ⌘W, or clicking outside returns `status: "cancelled"` and `id: null`. A second simultaneous request for the same window returns `picker_busy`. The control listener continues to serve other clients while the user decides. Terminating the helper closes its connection and dismisses its picker. Raw socket clients must keep both sides of the connection open until the reply.

Shell scripts can pipe the same JSON argument object into `architect-mcp pick`. It prints the selected ID on stdout and exits 0. Cancellation exits 1 with empty stdout. Invalid input and connection failures report a diagnostic on stderr and exit 2. This example uses `gh` and `jq` to select one of your open pull requests across repositories and display it.

```bash
choices=$(gh search prs --author @me --state open --limit 100 --json url,title,repository |
  jq 'map({id: .url, label: (.repository.nameWithOwner + " — " + .title)})') || exit 2
if [ "$choices" = '[]' ]; then exit 0; fi
url=$(jq -nc --argjson choices "$choices" '{prompt:"Review a pull request", choices:$choices}' |
  architect-mcp pick) || exit $?
gh pr view "$url"
```

### `quit_app`

`instance_id` is required; `force` defaults to `false`. Quits like a confirmed ⌘Q: running agents are asked to exit and their sessions are saved so they resume on the next launch. Without `force` the call fails with `processes_running` while a program is running in any terminal, where ⌘Q would ask for confirmation. Result: `status: "quitting"`, `instance_id`; the app exits shortly after replying.

### Driving an agent turn by turn

```text
spawn_session(cwd, command: "exec claude --session-id <uuid>")             -> instance I, session N
wait_for_session(I, N, until: ["idle"], timeout_ms: 60000)                -> idle (ready), seq S
send_input(I, N, text: "<first message>", require_idle: true)             -> sent, seq D
wait_for_session(I, N, until: ["idle", "awaiting_approval"], after_seq: D) -> idle: turn over
send_input(I, N, text: "<next message>", require_idle: true)              -> sent, seq E
wait_for_session(I, N, until: ["idle", "awaiting_approval"], after_seq: E) -> awaiting_approval, seq A
read_session(I, N)                                                         -> the permission prompt
send_keys(I, N, keys: ["enter"])                                           -> approve
wait_for_session(I, N, until: ["idle", "awaiting_approval"], after_seq: A) -> idle: turn over
terminate_session(I, N)
```

On `session_busy`, wait for `idle` again and retry. `awaiting_approval` means the agent waits for a decision: show it to the user (`focus_session` with `view: "full"`, `show_toast`), or read the prompt and answer it with `send_keys`. Use one session per agent conversation: an interactive agent keeps one model context per process, and resuming with the agent's own session id (`claude --resume`, `codex resume`) restores a conversation in a new session.

### Running a shell command

```text
spawn_session(cwd)                                    -> instance I, session N
send_input(I, N, text: "make test")                   -> sent
read_session(I, N)                                    -> has_foreground_process: true ... poll
read_session(I, N, scope: "history", max_lines: 40)   -> has_foreground_process: false, the output
```

### Error codes

- `invalid_request`: the arguments do not match the schema
- `app_not_running`: no running Architect app accepted the local control request, or it is shutting down
- `full_grid`: every Architect terminal slot is already in use
- `invalid_cwd`: `cwd` or `path` is not an absolute existing directory; for `change_directory` also a `path` with control characters or one that does not fit a single 1023-byte shell line once quoted
- `spawn_failed`: Architect accepted the request but could not create or initialize the terminal session
- `session_not_found`: no session has this id
- `instance_not_found`: the Architect instance named by `instance_id` is not running, or the request reached a different instance
- `session_exited`: the session's process exited or the session was closed
- `session_not_exited`: `restart_session` named a session whose process is still running
- `session_busy`: the session cannot take the operation now: `require_idle` was set and the agent is not `idle`, a program is running where `change_directory` needs the shell prompt, or a full-screen program owns the terminal `clear_session` would clear
- `input_not_ready`: the terminal cannot take the input yet, for example multi-line or over-long text before the program enabled bracketed paste
- `input_failed`: writing to the terminal failed
- `unsupported_key`: a `send_keys` chord has no encoding in the terminal's current keyboard mode; nothing was sent
- `view_unavailable`: the requested view mode cannot be shown, for example grid view with a single terminal
- `overlay_unavailable`: the overlay has nothing to show (no repository, clean tree, unreadable story file, metrics disabled)
- `picker_busy`: another picker is waiting for a decision in this window
- `processes_running`: `quit_app` without `force` while programs are running
- `too_many_waiters`: more than 64 `wait_for_session` calls are pending
- `internal_error`: Architect failed while handling the request

### Smoke test

`scripts/mcp_smoke.py` drives every tool through `architect-mcp` against a running instance and checks the results: `python3 scripts/mcp_smoke.py --mcp zig-out/bin/architect-mcp`. It spawns its own sessions in a temporary directory, closes them, and restores the font size, so it can run against an instance in use; `--quit` ends with `quit_app` and is meant for a throwaway instance.

## Built-in Command (inside Architect terminals)

Architect injects a small `architect` command into each shell's `PATH`. It reads the
session id and socket path from the environment, so hooks can simply call:

```bash
architect notify start
architect notify awaiting_approval
architect notify done
```

To ask for inline review of a plan or draft, run `architect review path/to/plan.md` from the agent's session. The helper resolves the path relative to its working directory. Comments refer to the displayed file snapshot, using one-based, inclusive source ranges such as `plan.md:12-14`. The user chooses when to submit them. Keep the receiving session available until the review finishes.

On macOS zsh login shells, `/etc/zprofile` resets `PATH` via `path_helper`. Architect
adds wrapper files at `~/.cache/architect/zsh/.zshenv`, `.zprofile`, `.zshrc`, and `.zlogin`
that source your original dotfiles, prepend the Architect command directory, and install
a small guard so `PATH` keeps the Architect entry after directory changes.

If your hook runs outside an Architect terminal, use the Python helper scripts below.
Replace `architect notify ...` in the examples with `python3 ~/.<tool>/architect_notify.py ...` when using those scripts.

## Hook Installer

From inside an Architect terminal, you can install hooks automatically:

```bash
architect hook claude
architect hook codex
architect hook gemini
```

If you upgrade Architect, restart existing terminals so the bundled `architect` script refreshes.
The installer writes timestamped backups before updating configs (for example:
`settings.json.architect.bak.20260127T153045Z`).

## Claude Code Hooks

1. (Optional) Copy the helper script if the hook runs outside Architect:
   ```bash
   cp scripts/architect_notify.py ~/.claude/architect_notify.py
   chmod +x ~/.claude/architect_notify.py
   ```

2. For status reporting alone, add these hooks to `~/.claude/settings.json`. To also receive mailbox feedback, run `architect hook claude` as described above.
   ```json
   {
     "hooks": {
       "SessionStart": [
         {
           "hooks": [
             {
               "type": "command",
               "command": "architect notify ready || true"
             }
           ]
         }
       ],
       "UserPromptSubmit": [
         {
           "hooks": [
             {
               "type": "command",
               "command": "architect notify start || true"
             }
           ]
         }
       ],
       "Stop": [
         {
           "hooks": [
             {
               "type": "command",
               "command": "architect notify done || true"
             }
           ]
         }
       ],
       "Notification": [
         {
           "hooks": [
             {
               "type": "command",
               "command": "architect notify awaiting_approval || true"
             }
           ]
         }
       ]
     }
   }
   ```

## Codex Hooks

1. (Optional) Copy the helper script if the hook runs outside Architect:
   ```bash
   cp scripts/architect_notify.py ~/.codex/architect_notify.py
   chmod +x ~/.codex/architect_notify.py
   ```

2. Add the `notify` setting to `~/.codex/config.toml`:
   ```toml
   notify = ["architect", "notify"]
   ```

Codex reports finished turns only through this `notify` program, so `wait_for_session` needs it to run `architect notify` directly. A wrapper that relays to the previous `notify` program (for example the Codex Computer Use client with `--previous-notify`) did not deliver turn-complete notifications in testing.

If you already have `notify` configured, `architect hook codex` overwrites it,
prints a warning, and prints the backup file name.

## Gemini CLI Hooks

Gemini hooks must emit JSON to stdout, so keep using the wrapper script even inside
Architect terminals (it can call `architect notify` under the hood).

1. Copy the notification scripts (the `architect hook gemini` installer assumes they exist):
   ```bash
   cp scripts/architect_notify.py ~/.gemini/architect_notify.py
   cp scripts/architect_hook_gemini.py ~/.gemini/architect_hook.py
   chmod +x ~/.gemini/architect_notify.py ~/.gemini/architect_hook.py
   ```

2. Add hooks to `~/.gemini/settings.json`:
   ```json
   {
     "hooks": {
       "AfterAgent": [
         {
           "matcher": "*",
           "hooks": [
             {
               "name": "architect-completion",
               "type": "command",
               "command": "python3 ~/.gemini/architect_hook.py done",
               "description": "Notify Architect when task completes"
             }
           ]
         }
       ],
       "Notification": [
         {
           "matcher": "*",
           "hooks": [
             {
               "name": "architect-approval",
               "type": "command",
               "command": "python3 ~/.gemini/architect_hook.py awaiting_approval",
               "description": "Notify Architect when waiting for approval"
             }
           ]
         }
       ]
     },
     "tools": {
       "enableHooks": true
     }
   }
   ```
