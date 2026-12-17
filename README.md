# Architect

[![Build status](https://github.com/forketyfork/architect/actions/workflows/build.yml/badge.svg)](https://github.com/forketyfork/architect/actions/workflows/build.yml)
[![MIT License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/language-Zig-orange.svg)](https://ziglang.org/)

https://github.com/user-attachments/assets/a4e28a63-557a-44f3-9bae-47b2fd0a5dc6

A terminal built for multi-agent AI coding workflows. Run Claude Code, Codex, or Gemini in parallel and see at a glance which agents need your attention. See more in [my article](https://forketyfork.github.io/blog/2026/01/21/running-4-ai-coding-agents-at-once-the-terminal-i-built-to-keep-up/).

Built on [ghostty-vt](https://github.com/ghostty-org/ghostty) for terminal emulation and SDL3 for rendering.

## Why Architect?

Running multiple AI coding agents is the new normal. But existing terminals weren't built for this:

- **Agents sit idle** waiting for approval while you're focused elsewhere
- **Context switching** between tmux panes or tabs kills your flow
- **No visibility** into which agent needs attention right now

Architect solves this with a grid view that keeps all your agents visible, with **status-aware highlighting** that shows you instantly when an agent is awaiting approval or has completed its task.

> [!WARNING]
> **This project is in the early stages of development. Use at your own risk.**
>
> The application is experimental and may have bugs, stability issues, or unexpected behavior.

## Features

### Agent-Focused
- **Status highlights** — agents glow when awaiting approval or done, so you never miss a prompt
- **Agent session persistence** — when you quit Architect, any running Claude, Codex, or Gemini agents are gracefully terminated and their session IDs saved; on next launch the agents resume automatically where they left off
- **Dynamic grid** — starts with a single terminal in full view; press ⌘N to add a terminal after the current one, and closing terminals compacts the grid forward
- **Grid view** — keep all agents visible simultaneously, expand any one to full screen
- **Focus and motion** — a tinted title bar and accent ring identify the active terminal. Shortcut panels open from their badges and accept typing immediately. Turn on Reduce Motion in macOS or set [`ui.enable_animations`](docs/configuration.md#ui-configuration) to `false`, then restart Architect for instant transitions. In the Quit and Delete Terminal dialogs, release the mouse on the same button to confirm or drag away to cancel the press.
- **Worktree picker** (⌘T) — quickly `cd` into git worktrees for parallel agent work on separate branches; new worktrees are created outside the repo tree (configurable via `[worktree]` in `config.toml`) with automatic post-create initialization
- **Recent folders** (⌘O) — quickly `cd` into recently visited directories with instant search filtering (start typing to narrow the list — the overlay takes the keyboard the instant it starts opening, so nothing you type is lost to the animation), substring highlighting, arrow key navigation, and ⌘1–⌘9 quick selection; its pill is hidden while the focused terminal runs a foreground process
- **Pull requests** (⌘P) — when the focused terminal is inside a GitHub-cloned repo, the ⌘P pill loads and shows the current branch's PR number (e.g. `#123`), scaled to fit the pill; expand it to list open PRs (via `gh pr list`) with search filtering and check out a branch with `gh pr checkout`; the pill is hidden while the focused terminal runs a foreground process
- **Diff review comments** — click diff lines in the ⌘D overlay to leave inline comments with multiline wrapping, then send them all to a running agent (or start one) with the "Send to agent" button
- **Document review** — run `architect review plan.md` in the terminal that should receive your feedback. Click a rendered paragraph, heading, table row, or code line to add or edit a comment. Enter saves a comment and Shift+Enter inserts a newline. **Send to agent** sends all saved notes to the originating terminal’s running agent with the file path and exact source line ranges. If Architect cannot detect an agent there, choose one in the context dialog to start a new session. The document is read-only and notes are in memory for the current review.
- **Selection-to-agent context** — release after selecting terminal text to reveal a narrow robot button anchored just outside the selection; the button follows the selection while scrolling; choose Claude, Codex, or Gemini in a centered modal with highlighted dropdown navigation, review the fully wrapped context in a scrollable field, enter wrapped multiline instructions, cancel if needed, or launch a new agent in the selected terminal's working directory with the selection submitted as its initial prompt without embedding large contexts in the shell command line
- **Story viewer** — run `architect story <filename>` to open a scrollable overlay that renders PR story files with prose text and diff-colored code blocks
- **Agent mailboxes** — a reviewer can send a finding directly to another session while you keep typing. The Claude hook delivers the feedback into its next prompt or tool result. [Session mailbox tools and example](docs/ai-integration.md#session-mailboxes)
- **MCP control** — run `architect-mcp` from an MCP client or orchestrator to drive the whole app: create, restart, and close terminal sessions, type text and press keys in them (answer prompts, drive TUIs, send Ctrl+C), read their screen and scrollback, wait for an agent's turn to end without polling, move the focus, switch between grid and full view, change the font size, open the diff, reader, and story overlays, show toasts, and quit
- **Reader mode** (⌘R) — open a centered markdown snapshot of the selected terminal's history (works in full view and grid); close and reopen it to capture newer output. Includes bottom pinning, incremental search (⌘F, Enter/Shift+Enter), markdown tables with inline cell styling (bold/italic/code/links/strikethrough), task checkboxes (emoji), clickable links, shared draggable scrollbar, and left-to-right gradient separators before command prompts (OSC 133 + fallback heuristics)

### Terminal Essentials
- Smooth animated transitions for grid expansion, contraction, and reflow (cells and borders move/resize together)
- Context-aware shortcut pills stay right-aligned with fixed spacing, compact when a pill is unavailable, and animate into their new positions; newly available pills enter after the existing row reflows to avoid overlapping hit targets and remain non-interactive until they reach a clear slot; the worktree, recent-folder, and pull-request pills are hidden while the focused terminal runs a foreground process and any open picker closes immediately
- Wakeable idle input handling keeps typing responsive after short idle periods instead of waiting on a fixed sleep window
- Keyboard navigation: ⌘+Return to expand, ⌘1–⌘0 to switch grid slots, ⌘Arrow to move focus in grid view (shows one brief wavy focus border on the destination tile), ⌘N to add, ⌘W to close a terminal (restarts if it's the only terminal), ⌘T for worktrees, ⌘O for recent folders, ⌘D for repo-wide git diff (staged + unstaged + untracked), ⌘R for reader mode, ⌘/ for shortcuts; quit with ⌘Q or the window close button
- Every text field (recent-folder and reader/story search, worktree name, diff comments, selection-agent instructions) behaves like a macOS text field: a blinking caret, Backspace deletes one character, ⌥Backspace the previous word, ⌘Backspace the whole field, ⌘A selects everything (the next keystroke or paste replaces it), and ⌘C/⌘V copy and paste. The selection-agent field accepts multiline instructions with ⇧↩; plain ↩ launches, while Escape or Cancel dismisses it. Pasting multi-line text into a one-line field drops the newlines, and text longer than the field fades out at its edge instead of spilling past it. Emoji are scaled to the surrounding line height wherever they appear (search fields, comments, reader mode, stories, selection-agent instructions)
- Keyboard navigation: ⌘+Return to expand, ⌘1–⌘0 to switch grid slots, ⌘Arrow to move focus in grid view (shows one brief wavy focus border on the destination tile), ⌘N to add, ⌘W to close a terminal (restarts if it's the only terminal), ⌘T for worktrees, ⌘O for recent folders, ⌘P for pull requests (GitHub repos), ⌘D for repo-wide git diff (staged + unstaged + untracked), ⌘R for reader mode, ⌘/ for shortcuts; quit with ⌘Q or the window close button
- Git diff overlay title shows the repo root folder being diffed
- Per-cell cwd bar in grid view reserves space; clipped parent paths marquee only while the Architect window has input focus, and terminal dimensions track grid/full mode so content wraps inside the visible area
- Scrollback with trackpad/wheel support and an auto-hiding draggable scrollbar in terminal views
- OSC 8 hyperlinks and plain-text URLs open with Cmd+Click (Cmd+hover underlines them), including inside TUIs that capture the mouse such as Claude Code's fullscreen mode and Codex; Architect keeps that click instead of reporting it to the app, because mouse reports cannot carry the Cmd key
- Replies to XTVERSION with `Architect <version>`
- Replies to OSC 4/10/11 color queries using the live terminal palette/default colors so Codex and similar CLIs do not stall on startup probes
- Apps that enable xterm focus reporting (mode 1004) can tell when you switch tiles or leave the Architect window. This lets tools such as Codex decide when to notify you about background work.
- VT-compatible 80/132-column mode handling for applications that use DECCOLM
- Modified arrows, Home/End, Insert/Delete, PageUp/PageDown, and F1-F12 carry their modifiers to terminal applications; combined Shift/Ctrl/Option/Command keys remain distinct from plain keys. macOS menu shortcuts such as ⌃⌘F (full screen) never reach the terminal, and a Command chord that the active terminal encoding cannot represent is not sent as a different key
- Kitty keyboard protocol for enhanced key handling, including distinct modified Enter, Tab, Backspace, and Escape keys and negotiated press/repeat/release reporting for functional and control keys; legacy Shift+Enter uses the xterm modified-key sequence
- Font shortcuts use Command+Shift+Equals or Command+keypad Plus to increase, and Command+Minus or Command+keypad Minus to decrease; additional Shift on Minus or keypad keys passes through to terminal input
- Persistent window state and font size across sessions

## Installation

### Download Pre-built Binary (macOS)

Download the latest release from the [releases page](https://github.com/forketyfork/architect/releases).

Architect supports Apple Silicon Macs only. Intel Macs are not supported: releases up to v0.73.0 include an Intel build, and later releases do not.

```bash
curl -LO https://github.com/forketyfork/architect/releases/latest/download/architect-macos-arm64.tar.gz
tar -xzf architect-macos-arm64.tar.gz
open Architect.app
```

**Note**:

* The release workflow signs `Architect.app` with Developer ID and attaches Apple's notarization ticket. macOS may ask you to confirm the first launch.
* The archive contains `Architect.app`. You can launch it with `open Architect.app` or run `./Architect.app/Contents/MacOS/architect` from the terminal. The MCP helper is bundled at `./Architect.app/Contents/MacOS/architect-mcp`. Keep the bundle contents intact.

### Homebrew (macOS)

Homebrew installs the same Developer ID signed and notarized `Architect.app` as the release download, into `/Applications`:
```bash
# Tap the repository (requires the full repo URL because the cask lives in the main repo)
brew tap forketyfork/architect https://github.com/forketyfork/architect

# Install Architect
brew install --cask forketyfork/architect/architect

# MCP clients can use the helper on PATH
architect-mcp
```

Update with `brew upgrade --cask architect`. Homebrew verifies the archive's checksum before installing.

**Upgrading from the source-building formula.** Earlier versions of this tap built Architect from source with a formula. `brew update` migrates that install on its own: it unlinks the formula and installs the cask. Afterwards, remove the old formula:
```bash
brew uninstall --formula architect
```
If you copied `Architect.app` to `/Applications` yourself, as the old instructions said, Homebrew refuses to replace that copy and the migration stops with "already an App". Replace the copy with the notarized build:
```bash
brew install --cask --force architect
```
Do not use `--adopt`: it keeps your existing, locally built copy instead of installing the notarized one.

### Build from Source

See [`docs/development.md`](docs/development.md) for the full development setup. Quick start:
```bash
nix develop
just build
```

Source builds install both executables under `zig-out/bin/`: `architect` and `architect-mcp`.

## Hooks

To add hooks for Claude Code, Codex or Gemini, use the `architect` command available in the terminal:
```bash
architect hook claude
architect hook codex
architect hook gemini
```
On first launch, Architect shows a faint in-terminal hint with the core shortcuts and the `architect hook` setup command. The hint is shown once and is not sent to the shell.

## MCP

`architect-mcp` is a stdio MCP server for local clients and orchestrators. It forwards each tool call to the running Architect app and does not launch Architect by itself. Claude Code sessions started inside an Architect terminal get these tools and a skill that teaches them to use Architect automatically, through a per-session plugin (nothing is installed globally); see [docs/ai-integration.md](docs/ai-integration.md). Other clients register it themselves, for example `claude mcp add architect -- architect-mcp`.

| Tool | What it does |
| --- | --- |
| `spawn_session` | Create a terminal in `cwd`, optionally running a `command`. Set `focus: false` to keep typing in the current terminal and `display_name` to label the new grid tile |
| `list_sessions` | List sessions with `cwd`, `display_name`, terminal size, focus, foreground agent, `agent_state`, and `state_seq` |
| `send_input` | Paste `text` into a session and press Enter; `require_idle` delivers only when the agent finished its turn |
| `send_keys` | Press keys such as `enter`, `escape`, `down`, `shift+tab`, or `ctrl+c`, encoded for the terminal's keyboard mode |
| `read_session` | Read the terminal's screen, or its scrollback history, as plain text |
| `wait_for_session` | Block until a session's `agent_state` is one of `until` (for example `idle`), the session exits, or `timeout_ms` passes |
| `notify_session` | Report an agent signal (`ready`, `start`, `awaiting_approval`, `done`) for agents without hooks |
| `clear_session` | Clear the screen and scrollback, like ⌘K |
| `restart_session` | Start a new shell in the tile of a session whose process exited |
| `change_directory` | `cd` the session's shell, like the recent-folders picker |
| `terminate_session` | Close a session like closing its tile |
| `get_state` | Report the view mode, focused session, grid, window and terminal size, font size, and open overlays |
| `focus_session` | Move the keyboard focus to a session, optionally switching to full or grid view |
| `set_view_mode` | Switch between grid view and full view |
| `set_font_size` | Set the terminal font size |
| `show_overlay` / `hide_overlay` | Open or close the diff, reader, story, and metrics overlays |
| `show_toast` | Show a short message to the user |
| `pick` | Ask the user to select a labeled choice and return its ID. Shell scripts can pipe the same JSON arguments into `architect-mcp pick`. |
| `quit_app` | Quit Architect like a confirmed ⌘Q |

`agent_state` comes from the agent hooks installed with `architect hook claude|codex|gemini` (or from `notify_session`), so install them in agents you want to drive. Tool failures are MCP tool errors with a stable `code` and `message`. See [`docs/ai-integration.md`](docs/ai-integration.md) for the full contracts.

For release downloads, use:
```bash
./Architect.app/Contents/MacOS/architect-mcp
```

For Homebrew installs, `architect-mcp` is also symlinked onto `PATH`; the app-bundle path is:
```bash
/Applications/Architect.app/Contents/MacOS/architect-mcp
```

## Configuration

Architect stores configuration in `~/.config/architect/`:

* `config.toml`: read-only user preferences (edit via `⌘,`).
* `persistence.toml`: runtime state (window position/size, font size, terminal cwds), managed automatically. If a saved window position is no longer usable after a display change, Architect starts with the platform's default placement instead.

Common settings include font family, theme colors, grid font scale, and logging minimum severity (`[logging].min_level`). On macOS, structured app logs are written to `~/Library/Logs/Architect/` with size-based rotation at 10 MiB, including startup/shutdown markers and grid/full view transition events at `INFO`. The grid size is dynamic and adapts to the number of terminals. Remove the files to reset to the default values.

## Troubleshooting

* **App won't open (Gatekeeper)**: check the extracted app with `spctl --assess --type execute --verbose Architect.app`. If macOS rejects it, download the latest archive from [GitHub Releases](https://github.com/forketyfork/architect/releases) and report any repeat failure.
* **Font not found**: ensure the font is installed and set `font.family` in `config.toml`. The app falls back to `SFNSMono` on macOS. Architect keeps using the font it opened during startup even if a system update replaces the installed file. Restart Architect to pick up the replacement.
* **A shortcut panel could not open**: Architect shows a notification if it can't prepare the panel. Check the Architect log for details.
* **Missing symbol glyphs**: fallbacks try the bundled Symbols Nerd Font, then `Arial Unicode MS`, then `STIXTwoMath` (if available) before emoji.
* **Emoji alignment**: single-codepoint emoji are centered using glyph metrics; if they appear off, try a different primary font or font size.
* **Pull request list says to install `gh`**: Architect checks the inherited `PATH` and the standard Homebrew locations `/opt/homebrew/bin/gh` and `/usr/local/bin/gh`. If `gh` is installed elsewhere, make its executable path available to the app or use a standard Homebrew installation.
* **Reset configuration**: delete `~/.config/architect/config.toml` and `~/.config/architect/persistence.toml`.
* **Crash after closing a terminal**: update to the latest build; older builds could crash after terminal close events on macOS.
* **Known limitations**: emoji fallback is macOS-only; keybindings are currently fixed.

## Documentation

* [`docs/ai-integration.md`](docs/ai-integration.md): set up Claude Code, Codex, and Gemini CLI hooks for status notifications, plus the reference for the `architect-mcp` tools that control sessions and the window.
* [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): architecture overview and system boundaries.
* [`docs/configuration.md`](docs/configuration.md): detailed configuration reference for `config.toml` and `persistence.toml`.
* [`docs/development.md`](docs/development.md): build, test, and release process.
* [`CLAUDE.md`](CLAUDE.md): agent guidelines for code assistants.

## Related Tools

Architect is part of a suite of tools I'm building for AI-assisted development:

- [**Stepcat**](https://github.com/forketyfork/stepcat) — Multi-step agent orchestration with Claude Code and Codex
- [**Marx**](https://github.com/forketyfork/marx) — Run Claude, Codex, and Gemini in parallel for PR code review
- [**Claude Nein**](https://github.com/forketyfork/claude-nein) — macOS menu bar app to monitor Claude Code spending

## License

MIT
