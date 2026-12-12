//! The MCP tool catalog: one tool per control operation, in `control.Op`
//! order. The schemas describe what `control.parseArguments` accepts and
//! what the app's handlers return; the helper never interprets them.

const control = @import("control");

pub const Tool = struct {
    op: control.Op,
    title: []const u8,
    description: []const u8,
    input_schema: []const u8,
    output_schema: []const u8,
    /// The tool changes nothing in Architect or its terminals.
    read_only: bool = false,
    /// The tool can close terminals or end programs.
    destructive: bool = false,
    /// Repeating the call with the same arguments has no further effect.
    idempotent: bool = false,
    /// The tool can start programs or feed input to them, and those can reach
    /// beyond Architect, such as files outside the app and network services.
    open_world: bool = false,
};

const instance_id_schema =
    \\{"type":"string","description":"Architect instance that owns the session, as returned by spawn_session, list_sessions, or get_state. Session ids are only unique within one instance."}
;

const app_instance_id_schema =
    \\{"type":"string","description":"Architect instance to act on, as returned by get_state or list_sessions."}
;

const optional_instance_id_schema =
    \\{"type":"string","description":"Optional Architect instance; defaults to the newest running instance."}
;

const session_id_schema =
    \\{"type":"integer","minimum":0,"description":"Architect session id returned by spawn_session or list_sessions."}
;

const agent_state_schema =
    \\{"type":"string","enum":["unknown","working","awaiting_approval","idle","exited"]}
;

const view_mode_schema =
    \\{"type":"string","enum":["grid","full"]}
;

const overlay_schema =
    \\{"type":"string","enum":["diff","reader","story","metrics"]}
;

const overlays_schema =
    \\{"type":"object","properties":{"diff":{"type":"boolean"},"reader":{"type":"boolean"},"story":{"type":"boolean"},"metrics":{"type":"boolean"}}}
;

const size_schema =
    \\{"type":"object","properties":{"cols":{"type":"integer"},"rows":{"type":"integer"}}}
;

/// Failures share the success schema's `status` field, so every output schema
/// also allows the error fields.
const error_properties =
    \\"code":{"type":"string"},"message":{"type":"string"}
;

/// Tool schemas are written into a single JSON-RPC line, so the multiline
/// literals used for readability must not contribute newlines.
fn oneLine(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var buf: [text.len]u8 = undefined;
        var len: usize = 0;
        for (text) |byte| {
            if (byte == '\n') continue;
            buf[len] = byte;
            len += 1;
        }
        const final = buf[0..len].*;
        return &final;
    }
}

/// Input schema of a tool that takes a session reference and `extra`
/// properties (a JSON fragment starting with a comma, or empty).
fn sessionInput(comptime extra_required: []const u8, comptime extra_properties: []const u8) []const u8 {
    return oneLine("{\"type\":\"object\",\"additionalProperties\":false,\"required\":[\"instance_id\",\"session_id\"" ++
        extra_required ++ "],\"properties\":{\"instance_id\":" ++ instance_id_schema ++
        ",\"session_id\":" ++ session_id_schema ++ extra_properties ++ "}}");
}

/// Input schema of a tool that acts on the app and requires its instance id.
fn appInput(comptime extra_required: []const u8, comptime extra_properties: []const u8) []const u8 {
    return oneLine("{\"type\":\"object\",\"additionalProperties\":false,\"required\":[\"instance_id\"" ++
        extra_required ++ "],\"properties\":{\"instance_id\":" ++ app_instance_id_schema ++ extra_properties ++ "}}");
}

/// Output schema with `status`, `instance_id`, the error fields, and `extra`
/// properties (a JSON fragment ending with a comma, or empty).
fn output(comptime extra_properties: []const u8) []const u8 {
    return oneLine("{\"type\":\"object\",\"required\":[\"status\"],\"properties\":{\"status\":{\"type\":\"string\"}," ++
        "\"instance_id\":{\"type\":\"string\"}," ++ extra_properties ++ error_properties ++ "}}");
}

pub const all = [_]Tool{
    .{
        .op = .spawn_session,
        .title = "Spawn session",
        .description = "Ask the running Architect app to create a terminal session in a working directory.",
        .input_schema = oneLine(
            \\{"type":"object","additionalProperties":false,"required":["cwd"],"properties":{
            \\"cwd":{"type":"string","description":"Absolute working directory for the new Architect terminal session."},
            \\"command":{"type":"string","maxLength":1023,"description":"Optional command text typed into the new shell; Architect appends a newline. At most 1023 bytes, the terminal line limit; put longer commands in a script."},
            \\"display_name":{"type":"string","description":"Optional single-line grid tile label (up to 512 bytes)."},
            \\"focus":{"type":"boolean","default":true,"description":"Give the new session keyboard focus. Set false to keep typing in the current view."},
            \\"instance_id":{"type":"string","description":"Optional Architect instance to spawn in; defaults to the newest running instance."}}}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"slot_index":{"type":"integer"},
        ),
        .destructive = true,
        .open_world = true,
    },
    .{
        .op = .list_sessions,
        .title = "List sessions",
        .description = "List the running Architect terminal sessions with their working directory, terminal size, focus, " ++
            "whether a program is running, the foreground agent, and the agent state (driven by the agent hooks " ++
            "installed with `architect hook`).",
        .input_schema = oneLine(
            \\{"type":"object","additionalProperties":false,"properties":{"instance_id":
        ++ optional_instance_id_schema ++ "}}"),
        .output_schema = output(
            \\"sessions":{"type":"array","items":{"type":"object","properties":{
            \\"session_id":{"type":"integer"},"slot_index":{"type":"integer"},
            \\"cwd":{"type":["string","null"]},"display_name":{"type":["string","null"]},"foreground_agent":{"type":["string","null"]},
            \\"agent_state":
        ++ agent_state_schema ++
            \\,"state_seq":{"type":"integer"},"focused":{"type":"boolean"},
            \\"has_foreground_process":{"type":"boolean"},"cols":{"type":"integer"},"rows":{"type":"integer"}}}},
        ),
        .read_only = true,
    },
    .{
        .op = .send_mail,
        .title = "Send mailbox message",
        .description = "Append a message to a live session's FIFO mailbox without touching its terminal or starting a turn. " ++
            "Optionally identify the sending session in the same instance. A full mailbox rejects the send.",
        .input_schema = sessionInput(",\"body\"",
            \\,"body":{"type":"string","minLength":1,"maxLength":4096,"description":"Message, up to 4096 UTF-8 bytes."},"from_session_id":{"type":"integer","minimum":0}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"seq":{"type":"integer"},
        ),
    },
    .{
        .op = .read_mailbox,
        .title = "Read session mailbox",
        .description = "Read all pending messages oldest first. Repeated reads show the same messages until ack_mail.",
        .input_schema = sessionInput("", ""),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"messages":{"type":"array","items":{"type":"object","properties":{
            \\"seq":{"type":"integer"},"from_session_id":{"type":["integer","null"]},"body":{"type":"string"}}}},
        ),
        .read_only = true,
        .idempotent = true,
    },
    .{
        .op = .ack_mail,
        .title = "Acknowledge mailbox messages",
        .description = "Remove messages up to and including a sequence received from read_mailbox. May be retried.",
        .input_schema = sessionInput(",\"through\"",
            \\,"through":{"type":"integer","minimum":0}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"through":{"type":"integer"},
        ),
        .destructive = true,
        .idempotent = true,
    },
    .{
        .op = .send_input,
        .title = "Send text",
        .description = "Type text into an Architect session as a paste, then press Enter unless submit is false. " ++
            "Use require_idle to deliver only when the agent finished its turn; the check and the write are atomic. " ++
            "Use send_keys for key presses such as Escape, arrows, or Ctrl+C.",
        .input_schema = sessionInput(
            \\,"text"
        ,
            \\,"text":{"type":"string","minLength":1,"description":"Text to paste. Control characters are stripped like a user paste."},
            \\"submit":{"type":"boolean","default":true,"description":"Press Enter after the text."},
            \\"require_idle":{"type":"boolean","default":false,"description":"Fail with session_busy unless the agent state is idle."}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"state_seq":{"type":"integer"},"bracketed_paste":{"type":"boolean"},
        ),
        .destructive = true,
        .open_world = true,
    },
    .{
        .op = .wait_for_session,
        .title = "Wait for agent state",
        .description = "Block until an Architect session's agent state is one of `until` with a state_seq greater than " ++
            "after_seq, the session exits, or timeout_ms passes. timeout_ms 0 returns the current state. " ++
            "The helper answers one call at a time, so run one helper per concurrent waiter.",
        .input_schema = sessionInput(
            \\,"until"
        ,
            \\,"until":{"type":"array","minItems":1,"items":
        ++ agent_state_schema ++
            \\},"after_seq":{"type":"integer","minimum":0,"default":0,"description":"Only states recorded after this sequence number match."},
            \\"timeout_ms":{"type":"integer","minimum":0,"maximum":600000,"default":30000}
        ),
        .output_schema = oneLine(
            \\{"type":"object","required":["status"],"properties":{"status":{"type":"string","enum":["matched","exited","timed_out","error"]},
            \\"instance_id":{"type":"string"},"session_id":{"type":"integer"},"agent_state":
        ++ agent_state_schema ++
            \\,"state_seq":{"type":"integer"},
        ++ error_properties ++ "}}"),
        .read_only = true,
    },
    .{
        .op = .terminate_session,
        .title = "Close session",
        .description = "Close an Architect terminal session like closing its tile: the shell is terminated and the agent receives SIGHUP.",
        .input_schema = sessionInput("", ""),
        .output_schema = output(
            \\"session_id":{"type":"integer"},
        ),
        .destructive = true,
    },
    .{
        .op = .get_state,
        .title = "Get app state",
        .description = "Report what the Architect window shows: grid or full view, the focused session, grid dimensions, " ++
            "window and terminal size, font size, and which overlays are open. Also returns the instance_id that the " ++
            "other tools need.",
        .input_schema = oneLine(
            \\{"type":"object","additionalProperties":false,"properties":{"instance_id":
        ++ optional_instance_id_schema ++ "}}"),
        .output_schema = output(
            \\"version":{"type":"string"},"view_mode":
        ++ view_mode_schema ++
            \\,"transitioning":{"type":"boolean","description":"A view animation is running; view_mode is the mode it ends in."},
            \\"focused_session_id":{"type":["integer","null"]},"focused_slot":{"type":"integer"},"session_count":{"type":"integer"},
            \\"grid":
        ++ size_schema ++
            \\,"window":{"type":"object","description":"Render target size in pixels.","properties":{"width":{"type":"integer"},"height":{"type":"integer"}}},
            \\"terminal":
        ++ size_schema ++
            \\,"font_size":{"type":"integer"},"overlays":
        ++ overlays_schema ++ ","),
        .read_only = true,
    },
    .{
        .op = .read_session,
        .title = "Read terminal",
        .description = "Read the text in a session's terminal. scope \"screen\" (default) returns the active screen row by " ++
            "row, as displayed; \"history\" returns the scrollback followed by the screen, with soft-wrapped lines " ++
            "joined. At most 64 KiB is returned: the end of the text is kept and truncated is set. Also works after " ++
            "the session's process exited, until the session is closed.",
        .input_schema = sessionInput("",
            \\,"scope":{"type":"string","enum":["screen","history"],"default":"screen"},
            \\"max_lines":{"type":"integer","minimum":1,"maximum":10000,"description":"Return only this many trailing lines."}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"scope":{"type":"string","enum":["screen","history"]},"text":{"type":"string"},
            \\"truncated":{"type":"boolean"},"cols":{"type":"integer"},"rows":{"type":"integer"},
            \\"cursor":{"type":"object","description":"Zero-based cursor position on the active screen.","properties":{"row":{"type":"integer"},"col":{"type":"integer"}}},
            \\"alternate_screen":{"type":"boolean","description":"A full-screen program (an editor, a TUI) owns the screen."},
            \\"has_foreground_process":{"type":"boolean","description":"A program other than the shell is running."},
            \\"agent_state":
        ++ agent_state_schema ++
            \\,"state_seq":{"type":"integer"},
        ),
        .read_only = true,
    },
    .{
        .op = .send_keys,
        .title = "Press keys",
        .description = "Press keys in a session, one tap each, encoded for the terminal's current keyboard mode. A key is a " ++
            "name (enter, tab, escape, backspace, space, up, down, left, right, home, end, pageup, pagedown, insert, " ++
            "delete, f1-f12) or a single character, optionally prefixed with ctrl+, alt+, shift+, or cmd+ modifiers. " ++
            "Use it to answer prompts and drive TUIs, for example [\"down\",\"enter\"], [\"y\"], or [\"ctrl+c\"]. " ++
            "Nothing is sent when one of the keys cannot be encoded. Use send_input to type text.",
        .input_schema = sessionInput(
            \\,"keys"
        ,
            \\,"keys":{"type":"array","minItems":1,"maxItems":64,"items":{"type":"string","minLength":1,"maxLength":32},
            \\"description":"Key chords in the order to press them, such as \"enter\", \"shift+tab\", or \"ctrl+c\"."}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"keys_sent":{"type":"integer"},
        ),
        .destructive = true,
        .open_world = true,
    },
    .{
        .op = .clear_session,
        .title = "Clear terminal",
        .description = "Clear a session's screen and scrollback and ask the shell to redraw its prompt, like the Cmd+K " ++
            "shortcut. Fails with session_busy while a full-screen program owns the terminal.",
        .input_schema = sessionInput("", ""),
        .output_schema = output(
            \\"session_id":{"type":"integer"},
        ),
        .destructive = true,
        .idempotent = true,
    },
    .{
        .op = .restart_session,
        .title = "Restart session",
        .description = "Start a new shell in the tile of a session whose process exited, in the directory it was in. The " ++
            "restarted terminal is a new session: use the returned session_id from then on. Fails with " ++
            "session_not_exited while the process is still running.",
        .input_schema = sessionInput("", ""),
        .output_schema = output(
            \\"session_id":{"type":"integer","description":"Id of the restarted session."},
            \\"previous_session_id":{"type":"integer"},"slot_index":{"type":"integer"},
        ),
    },
    .{
        .op = .change_directory,
        .title = "Change directory",
        .description = "Change the working directory of a session's shell by typing a cd command at its prompt, like picking " ++
            "a recent folder. Fails with session_busy while a program is running in the session.",
        .input_schema = sessionInput(
            \\,"path"
        ,
            \\,"path":{"type":"string","description":"Absolute existing directory."}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"path":{"type":"string"},
        ),
    },
    .{
        .op = .notify_session,
        .title = "Report agent signal",
        .description = "Report an agent lifecycle signal for a session, exactly like the hooks installed with `architect hook`: " ++
            "ready (the agent started), start (a turn began), awaiting_approval (the agent waits for a human), done " ++
            "(the turn ended). It updates the agent state that wait_for_session watches and the tile's highlight. " ++
            "Use it for agents that have no hooks.",
        .input_schema = sessionInput(
            \\,"signal"
        ,
            \\,"signal":{"type":"string","enum":["ready","start","awaiting_approval","done"]}
        ),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"applied":{"type":"boolean","description":"False when the agent state ignored the signal."},
            \\"agent_state":
        ++ agent_state_schema ++
            \\,"state_seq":{"type":"integer"},
        ),
    },
    .{
        .op = .focus_session,
        .title = "Focus session",
        .description = "Give a session the keyboard focus: in grid view the selection moves to its tile, in full view it " ++
            "becomes the displayed terminal. Pass view to also switch to full view (the session fills the window) or " ++
            "grid view (all sessions visible).",
        .input_schema = sessionInput("",
            \\,"view":
        ++ view_mode_schema),
        .output_schema = output(
            \\"session_id":{"type":"integer"},"slot_index":{"type":"integer"},"view_mode":
        ++ view_mode_schema ++ ","),
        .idempotent = true,
    },
    .{
        .op = .set_view_mode,
        .title = "Set view mode",
        .description = "Switch the Architect window between grid view (all sessions as tiles) and full view (the focused " ++
            "session fills the window). Grid view needs more than one session.",
        .input_schema = appInput(
            \\,"mode"
        ,
            \\,"mode":
        ++ view_mode_schema),
        .output_schema = output(
            \\"view_mode":
        ++ view_mode_schema ++
            \\,"focused_session_id":{"type":["integer","null"]},
        ),
        .idempotent = true,
    },
    .{
        .op = .set_font_size,
        .title = "Set font size",
        .description = "Set the terminal font size in points. Terminals are resized to the new cell size and the size is " ++
            "saved for the next launch.",
        .input_schema = appInput(
            \\,"size"
        ,
            \\,"size":{"type":"integer","minimum":8,"maximum":96}
        ),
        .output_schema = output(
            \\"font_size":{"type":"integer"},"terminal":
        ++ size_schema ++ ","),
        .idempotent = true,
    },
    .{
        .op = .show_overlay,
        .title = "Show overlay",
        .description = "Open one of Architect's overlays for the user: diff (the git diff of a session's repository), reader " ++
            "(a markdown view of a session's terminal history), story (a story file rendered with prose and diffs; " ++
            "needs path), or metrics (the performance HUD). diff and reader use the focused session unless " ++
            "session_id is given; reader moves the focus to that session. Fails with overlay_unavailable when there " ++
            "is nothing to show.",
        .input_schema = appInput(
            \\,"overlay"
        ,
            \\,"overlay":
        ++ overlay_schema ++
            \\,"session_id":{"type":"integer","minimum":0,"description":"Session for the diff or reader overlay; defaults to the focused session."},
            \\"path":{"type":"string","description":"Absolute path of the story file; required for and only valid with the story overlay."}
        ),
        .output_schema = output("\"overlays\":" ++ overlays_schema ++ ","),
    },
    .{
        .op = .hide_overlay,
        .title = "Hide overlay",
        .description = "Close an open overlay, or every overlay when overlay is omitted.",
        .input_schema = appInput("",
            \\,"overlay":
        ++ overlay_schema),
        .output_schema = output("\"overlays\":" ++ overlays_schema ++ ","),
        .idempotent = true,
    },
    .{
        .op = .show_toast,
        .title = "Show toast",
        .description = "Show a short one-line message to the user at the top of the Architect window for a few seconds.",
        .input_schema = oneLine(
            \\{"type":"object","additionalProperties":false,"required":["message"],"properties":{
            \\"message":{"type":"string","minLength":1,"maxLength":255,"description":"One line of text, without control characters."},
            \\"instance_id":
        ++ optional_instance_id_schema ++ "}}"),
        .output_schema = output(""),
    },
    .{
        .op = .pick,
        .title = "Pick a choice",
        .description = "Open a searchable picker in the named Architect window and wait for the user's choice. Returns selected with the original id, or cancelled with id null.",
        .input_schema = oneLine(
            \\{"type":"object","additionalProperties":false,"required":["prompt","choices"],"properties":{
            \\"prompt":{"type":"string","minLength":1,"maxLength":256},
            \\"choices":{"type":"array","minItems":1,"maxItems":256,"items":{"type":"object","additionalProperties":false,"required":["id","label"],"properties":{"id":{"type":"string","minLength":1,"maxLength":128},"label":{"type":"string","minLength":1,"maxLength":512}}}},
            \\"instance_id":
        ++ optional_instance_id_schema ++ "}}"),
        .output_schema = output("\"id\":{\"type\":[\"string\",\"null\"]},"),
    },
    .{
        .op = .quit_app,
        .title = "Quit Architect",
        .description = "Quit the Architect app like a confirmed Cmd+Q: running agents are asked to exit and their sessions " ++
            "are saved for the next launch. Fails with processes_running while programs are running in a terminal, " ++
            "unless force is true.",
        .input_schema = appInput("",
            \\,"force":{"type":"boolean","default":false,"description":"Quit even though programs are running."}
        ),
        .output_schema = output(""),
        .destructive = true,
    },
};
