//! Main-thread handlers for the control operations that read or write
//! terminal sessions on behalf of external clients (`list_sessions`,
//! `send_input`, `send_keys`, `read_session`, `clear_session`), plus the glue
//! that feeds session liveness and agent-hook signals into the agent-state
//! board read by the control listener.

const std = @import("std");
const ghostty_vt = @import("ghostty-vt");
const app_state = @import("app_state.zig");
const control = @import("control.zig");
const agent_state = @import("agent_state.zig");
const input_keys = @import("input_keys.zig");
const session_state = @import("../session/state.zig");
const terminal_actions = @import("terminal_actions.zig");

const SessionState = session_state.SessionState;
const log = std.log.scoped(.agent_control);

pub fn hookSignal(status: app_state.SessionStatus) ?agent_state.HookSignal {
    return switch (status) {
        .running => .start,
        .awaiting_approval => .awaiting_approval,
        .done => .done,
        .idle => .ready,
    };
}

/// Feeds the current session liveness into the board. `scratch` is reused
/// across frames so steady-state reconciliation does not allocate.
pub fn reconcileBoard(
    allocator: std.mem.Allocator,
    io: std.Io,
    board: *agent_state.Board,
    sessions: []const *SessionState,
    scratch: *std.ArrayList(agent_state.LiveSession),
) void {
    scratch.clearRetainingCapacity();
    for (sessions) |session| {
        if (!session.spawned) continue;
        scratch.append(allocator, .{ .session_id = session.id, .alive = !session.dead }) catch |err| {
            log.warn("failed to collect live sessions for the agent board: {}", .{err});
            return;
        };
    }
    board.reconcile(allocator, io, scratch.items) catch |err| {
        log.warn("failed to reconcile the agent board: {}", .{err});
    };
}

pub fn listSessions(
    allocator: std.mem.Allocator,
    io: std.Io,
    instance_id: []const u8,
    sessions: []const *SessionState,
    focused_slot: usize,
    board: *agent_state.Board,
    completion: *control.Completion,
) void {
    var infos: std.ArrayList(control.SessionInfo) = .empty;
    defer infos.deinit(allocator);

    for (sessions) |session| {
        if (!session.spawned) continue;
        const record = trackedRecord(allocator, io, board, session.id) orelse {
            completion.fail(io, .internal_error, "failed to track the session's agent state");
            return;
        };
        const agent = session.detectForegroundAgent();
        infos.append(allocator, .{
            .session_id = session.id,
            .slot_index = session.slot_index,
            .cwd = session.cwd_path,
            .display_name = session.display_name,
            .foreground_agent = if (agent) |kind| kind.name() else null,
            .agent_state = record.state,
            .state_seq = record.seq,
            .focused = session.slot_index == focused_slot,
            .has_foreground_process = session.hasForegroundProcess(),
            .cols = if (session.terminal) |*terminal| terminal.cols else 0,
            .rows = if (session.terminal) |*terminal| terminal.rows else 0,
        }) catch |err| {
            log.warn("failed to collect session info: {}", .{err});
            completion.fail(io, .internal_error, "out of memory while listing sessions");
            return;
        };
    }

    completion.succeed(allocator, io, control.ListResult, .{ .instance_id = instance_id, .sessions = infos.items });
}

/// Writes the request's text into the session and completes the request.
/// Returns the slot index of the session that received input.
pub fn sendInput(
    allocator: std.mem.Allocator,
    io: std.Io,
    sessions: []const *SessionState,
    board: *agent_state.Board,
    request: control.SendInputRequest,
    completion: *control.Completion,
) ?usize {
    const session = resolveLiveSession(io, sessions, board, request.session_id, completion) orelse return null;

    const record = trackedRecord(allocator, io, board, session.id) orelse {
        completion.fail(io, .internal_error, "failed to track the session's agent state");
        return null;
    };
    if (request.require_idle and record.state != .idle) {
        completion.fail(io, .session_busy, "the agent is not idle");
        return null;
    }

    const payload = terminal_actions.buildInputPayload(allocator, session, request.text, request.submit) catch |err| {
        switch (err) {
            error.BracketedPasteUnavailable => completion.fail(
                io,
                .input_not_ready,
                "the terminal has not enabled bracketed paste, so only a single line of at most 1023 bytes can be delivered safely",
            ),
            error.NoShell, error.NoTerminal => completion.fail(io, .input_not_ready, "the terminal is not ready for input"),
            error.OutOfMemory => completion.fail(io, .internal_error, "out of memory while encoding the input"),
        }
        return null;
    };
    defer allocator.free(payload.bytes);

    session.sendInput(payload.bytes) catch |err| {
        log.warn("failed to send input to session {d}: {}", .{ session.id, err });
        completion.fail(io, .input_failed, "failed to write to the terminal");
        return null;
    };

    // Only a submitted delivery starts a turn. An unsubmitted draft produces no
    // completion hook, so marking it working would leave the agent busy forever.
    const seq = if (request.submit) board.markDelivered(io, session.id) orelse {
        completion.fail(io, .internal_error, "the session's agent state disappeared during delivery");
        return null;
    } else record.seq;
    completion.succeed(allocator, io, control.SendResult, .{
        .instance_id = request.instance_id.slice(),
        .session_id = session.id,
        .state_seq = seq,
        .bracketed_paste = payload.bracketed,
    });
    return session.slot_index;
}

/// Types key chords into the session, one tap each, and completes the
/// request. Returns the slot index of the session that received them.
pub fn sendKeys(
    allocator: std.mem.Allocator,
    io: std.Io,
    sessions: []const *SessionState,
    board: *agent_state.Board,
    request: control.SendKeysRequest,
    completion: *control.Completion,
) ?usize {
    const session = resolveLiveSession(io, sessions, board, request.session_id, completion) orelse return null;

    // Encode every chord before writing any, so a chord the terminal cannot
    // represent does not leave the program with half of the sequence.
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    for (request.keys) |chord| {
        var buf: [input_keys.max_chord_bytes]u8 = undefined;
        const bytes = input_keys.encodeChord(session, chord, &buf) catch |err| {
            switch (err) {
                error.UnsupportedKey => completion.fail(
                    io,
                    .unsupported_key,
                    "a key chord cannot be represented in the terminal's current key encoding; nothing was sent",
                ),
                error.NotReady => completion.fail(io, .input_not_ready, "the terminal is not ready for input"),
            }
            return null;
        };
        payload.appendSlice(allocator, bytes) catch |err| {
            log.warn("failed to encode keys for session {d}: {}", .{ session.id, err });
            completion.fail(io, .internal_error, "out of memory while encoding the keys");
            return null;
        };
    }

    session.sendInput(payload.items) catch |err| {
        log.warn("failed to send keys to session {d}: {}", .{ session.id, err });
        completion.fail(io, .input_failed, "failed to write to the terminal");
        return null;
    };

    completion.succeed(allocator, io, control.SendKeysResult, .{
        .instance_id = request.instance_id.slice(),
        .session_id = session.id,
        .keys_sent = request.keys.len,
    });
    return session.slot_index;
}

/// Returns the session's terminal text. Works for a session whose process
/// exited, as long as its tile is still there.
pub fn readSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    sessions: []const *SessionState,
    board: *agent_state.Board,
    request: control.ReadRequest,
    completion: *control.Completion,
) void {
    const session = resolveSession(io, sessions, board, request.session_id, completion) orelse return;
    const terminal = if (session.terminal) |*terminal| terminal else {
        completion.fail(io, .internal_error, "the session has no terminal");
        return;
    };
    const record = trackedRecord(allocator, io, board, session.id) orelse {
        completion.fail(io, .internal_error, "failed to track the session's agent state");
        return;
    };

    const screen = terminal.screens.active;
    // The active screen is returned row by row, as displayed; history joins
    // soft-wrapped rows back into the lines the program printed.
    const dumped = (switch (request.scope) {
        .screen => screen.dumpStringAlloc(allocator, .{ .active = .{} }),
        .history => dumpHistoryTail(allocator, screen, terminal.rows, request.max_lines, control.max_read_text_bytes),
    }) catch |err| {
        log.warn("failed to read session {d}: {}", .{ session.id, err });
        completion.fail(io, .internal_error, "failed to read the terminal contents");
        return;
    };
    defer allocator.free(dumped);

    const tail = textTail(dumped, request.max_lines, control.max_read_text_bytes);
    // Terminal cells can hold bytes that are not valid UTF-8, which would make
    // the reply invalid JSON.
    const text = allocator.print("{f}", .{std.unicode.fmtUtf8(tail.text)}) catch |err| {
        log.warn("failed to copy the contents of session {d}: {}", .{ session.id, err });
        completion.fail(io, .internal_error, "out of memory while reading the terminal contents");
        return;
    };
    defer allocator.free(text);

    completion.succeed(allocator, io, control.ReadResult, .{
        .instance_id = request.instance_id.slice(),
        .session_id = session.id,
        .scope = request.scope,
        .text = text,
        .truncated = tail.truncated,
        .cols = terminal.cols,
        .rows = terminal.rows,
        .cursor = .{ .row = screen.cursor.y, .col = screen.cursor.x },
        .alternate_screen = terminal.screens.active_key == .alternate,
        .has_foreground_process = session.hasForegroundProcess(),
        .agent_state = record.state,
        .state_seq = record.seq,
    });
}

/// Rows of history to try first when no line limit narrows the read.
const default_history_window_rows: usize = 256;

/// The unwrapped history and screen, starting late enough that the part
/// `textTail` keeps is always inside. Sessions keep megabytes of scrollback and
/// a read runs on the main loop, so the dump grows backwards from the bottom
/// instead of copying all of it to discard most. The caller frees the result.
fn dumpHistoryTail(
    allocator: std.mem.Allocator,
    screen: *const ghostty_vt.Screen,
    screen_rows: usize,
    max_lines: ?u32,
    max_bytes: usize,
) ![]const u8 {
    const bottom = screen.pages.getBottomRight(.screen) orelse return error.UnknownPoint;
    const total_rows = screen.pages.total_rows;
    // The blank rows under the last printed line do not count toward the limits.
    var window: usize = (max_lines orelse default_history_window_rows) + screen_rows;

    while (true) {
        var start_row = total_rows -| window;
        // A soft-wrapped line continues across rows; start at its first row so
        // the oldest line returned is whole.
        while (start_row > 0) {
            const pin = screen.pages.pin(.{ .screen = .{ .y = @intCast(start_row) } }) orelse return error.UnknownPoint;
            if (!pin.rowAndCell().row.wrap_continuation) break;
            start_row -= 1;
        }
        const top = screen.pages.pin(.{ .screen = .{ .y = @intCast(start_row) } }) orelse return error.UnknownPoint;

        var builder: std.Io.Writer.Allocating = .init(allocator);
        defer builder.deinit();
        try screen.dumpString(&builder.writer, .{ .tl = top, .br = bottom, .unwrap = true });
        const dumped = builder.written();

        // The window was big enough once the limits cut into it.
        if (start_row == 0 or textTail(dumped, max_lines, max_bytes).truncated) return try builder.toOwnedSlice();
        window *|= 2;
    }
}

pub const TextTail = struct {
    text: []const u8,
    truncated: bool,
};

/// The end of `text` that fits `max_lines` and `max_bytes`, without the blank
/// rows below the last printed line. A cut never lands inside a line unless
/// that line alone exceeds `max_bytes`, and never inside a UTF-8 sequence.
pub fn textTail(text: []const u8, max_lines: ?u32, max_bytes: usize) TextTail {
    const trimmed = std.mem.trimEnd(u8, text, " \t\r\n");
    var start: usize = 0;

    if (max_lines) |limit| {
        var newlines_seen: u32 = 0;
        var idx = trimmed.len;
        while (idx > 0) {
            idx -= 1;
            if (trimmed[idx] != '\n') continue;
            newlines_seen += 1;
            if (newlines_seen == limit) {
                start = idx + 1;
                break;
            }
        }
    }

    if (trimmed.len - start > max_bytes) {
        start = trimmed.len - max_bytes;
        if (trimmed[start - 1] != '\n') {
            if (std.mem.indexOfScalarPos(u8, trimmed, start, '\n')) |newline| {
                start = newline + 1;
            } else {
                while (start < trimmed.len and (trimmed[start] & 0xC0) == 0x80) start += 1;
            }
        }
    }

    return .{ .text = trimmed[start..], .truncated = start > 0 };
}

/// Clears the session's screen and scrollback like the clear shortcut.
/// Returns the slot index of the cleared session.
pub fn clearSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    sessions: []const *SessionState,
    board: *agent_state.Board,
    request: control.SessionRequest,
    completion: *control.Completion,
) ?usize {
    const session = resolveLiveSession(io, sessions, board, request.session_id, completion) orelse return null;
    // A full-screen program repaints its own screen and has no scrollback;
    // the clear shortcut leaves it alone too.
    if (session.terminal) |*terminal| {
        if (terminal.screens.active_key == .alternate) {
            completion.fail(io, .session_busy, "a full-screen program owns the terminal; there is nothing to clear");
            return null;
        }
    }
    terminal_actions.clearTerminal(session);
    completion.succeed(allocator, io, control.ClearResult, .{
        .instance_id = request.instance_id.slice(),
        .session_id = session.id,
    });
    return session.slot_index;
}

pub fn findSpawnedSession(sessions: []const *SessionState, session_id: usize) ?*SessionState {
    for (sessions) |session| {
        if (session.spawned and session.id == session_id) return session;
    }
    return null;
}

/// Finds the session a request names, failing the request when there is no
/// such tile. A session whose process exited still resolves.
pub fn resolveSession(
    io: std.Io,
    sessions: []const *SessionState,
    board: *agent_state.Board,
    session_id: usize,
    completion: *control.Completion,
) ?*SessionState {
    if (findSpawnedSession(sessions, session_id)) |session| return session;
    if (board.get(io, session_id)) |record| {
        if (record.state == .exited) {
            completion.fail(io, .session_exited, "the session has exited");
            return null;
        }
    }
    completion.fail(io, .session_not_found, "no Architect session has this id");
    return null;
}

/// Like `resolveSession`, and also fails the request when the session's
/// process exited.
pub fn resolveLiveSession(
    io: std.Io,
    sessions: []const *SessionState,
    board: *agent_state.Board,
    session_id: usize,
    completion: *control.Completion,
) ?*SessionState {
    const session = resolveSession(io, sessions, board, session_id, completion) orelse return null;
    if (session.dead) {
        completion.fail(io, .session_exited, "the session has exited");
        return null;
    }
    return session;
}

/// Sessions spawned earlier in the current frame are not reconciled yet;
/// track them on demand so their first request sees a record.
pub fn trackedRecord(allocator: std.mem.Allocator, io: std.Io, board: *agent_state.Board, session_id: usize) ?agent_state.Record {
    if (board.get(io, session_id)) |record| return record;
    board.track(allocator, io, session_id) catch |err| {
        log.warn("failed to track session {d}: {}", .{ session_id, err });
        return null;
    };
    return board.get(io, session_id);
}

const test_instance = control.InstanceId{
    .buf = ("1-ab" ++ @as([control.max_instance_id_bytes - 4]u8, @splat(0))).*,
    .len = 4,
};

const TestSession = struct {
    const posix_util = @import("../posix_util.zig");
    const shell_mod = @import("../shell.zig");

    session: SessionState,
    pipe_fds: [2]std.posix.fd_t,

    /// A pipe stands in for the PTY so the test can read exactly what was
    /// written; the terminal only decides whether bracketed paste is on.
    fn init(self: *TestSession, id: usize, bracketed_paste: bool) !void {
        const allocator = std.testing.allocator;
        try posix_util.pipe(&self.pipe_fds);
        self.session = undefined;
        self.session.id = id;
        self.session.slot_index = 0;
        self.session.spawned = true;
        self.session.dead = false;
        self.session.cwd_path = null;
        self.session.display_name = null;
        self.session.shell = shell_mod.Shell{
            .io = std.testing.io,
            .pty = .{ .master = self.pipe_fds[1], .slave = self.pipe_fds[0] },
            .child_pid = -1,
        };
        self.session.pending_write = .empty;
        self.session.allocator = allocator;
        self.session.io = std.testing.io;
        var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 20, .rows = 4 });
        terminal.modes.set(.bracketed_paste, bracketed_paste);
        self.session.terminal = terminal;
    }

    fn deinit(self: *TestSession) void {
        if (self.session.terminal) |*terminal| terminal.deinit(std.testing.allocator);
        self.session.pending_write.deinit(std.testing.allocator);
        _ = std.c.close(self.pipe_fds[0]);
        _ = std.c.close(self.pipe_fds[1]);
    }

    fn readWritten(self: *TestSession, buf: []u8) ![]u8 {
        const n = try std.posix.read(self.pipe_fds[0], buf);
        return buf[0..n];
    }

    fn expectNothingWritten(self: *TestSession) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.pipe_fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
        try std.testing.expectEqual(@as(usize, 0), self.session.pending_write.items.len);
    }
};

fn expectFailure(completion: *control.Completion, code: control.ErrorCode) !void {
    const reply = completion.wait(std.testing.io);
    switch (reply) {
        .failure => |failure| try std.testing.expectEqual(code, failure.code),
        .success => |payload| {
            std.testing.allocator.free(payload);
            return error.TestUnexpectedResult;
        },
    }
}

test "sendInput pastes and submits text, then marks the agent working" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(3, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 3);
    _ = board.applyHook(io, 3, .done);
    const idle_seq = (board.get(io, 3) orelse return error.TestUnexpectedResult).seq;

    var completion = control.Completion{};
    const slot = sendInput(allocator, io, &sessions, &board, .{
        .instance_id = test_instance,
        .session_id = 3,
        .text = "review this\nplease",
        .require_idle = true,
    }, &completion);
    try std.testing.expectEqual(@as(?usize, 0), slot);

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~review this\nplease\x1b[201~\r", try test_session.readWritten(&buf));

    const record = board.get(io, 3) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(agent_state.AgentState.working, record.state);
    try std.testing.expect(record.seq > idle_seq);

    const reply = completion.wait(io);
    defer allocator.free(reply.success);
    try std.testing.expect(std.mem.indexOf(u8, reply.success, "\"bracketed_paste\":true") != null);
}

test "sendInput with require_idle refuses a working agent and writes nothing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(4, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 4);
    _ = board.markDelivered(io, 4);

    var completion = control.Completion{};
    try std.testing.expectEqual(@as(?usize, null), sendInput(allocator, io, &sessions, &board, .{
        .instance_id = test_instance,
        .session_id = 4,
        .text = "second message",
        .require_idle = true,
    }, &completion));
    try expectFailure(&completion, .session_busy);
    try std.testing.expectEqual(@as(usize, 0), test_session.session.pending_write.items.len);
}

test "a second require_idle send right after a delivery is refused without any hook event" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(8, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 8);
    _ = board.applyHook(io, 8, .ready);

    var first = control.Completion{};
    try std.testing.expect(sendInput(allocator, io, &sessions, &board, .{
        .instance_id = test_instance,
        .session_id = 8,
        .text = "first",
        .require_idle = true,
    }, &first) != null);
    const first_reply = first.wait(io);
    defer allocator.free(first_reply.success);

    var second = control.Completion{};
    try std.testing.expectEqual(@as(?usize, null), sendInput(allocator, io, &sessions, &board, .{
        .instance_id = test_instance,
        .session_id = 8,
        .text = "second",
        .require_idle = true,
    }, &second));
    try expectFailure(&second, .session_busy);

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~first\x1b[201~\r", try test_session.readWritten(&buf));
}

test "sendInput without submit leaves the agent idle so the next delivery is accepted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(9, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 9);
    _ = board.applyHook(io, 9, .done);
    const idle = board.get(io, 9) orelse return error.TestUnexpectedResult;

    var draft = control.Completion{};
    try std.testing.expect(sendInput(allocator, io, &sessions, &board, .{
        .instance_id = test_instance,
        .session_id = 9,
        .text = "draft",
        .submit = false,
        .require_idle = true,
    }, &draft) != null);
    const draft_reply = draft.wait(io);
    defer allocator.free(draft_reply.success);
    try std.testing.expectEqual(idle, board.get(io, 9) orelse return error.TestUnexpectedResult);

    var submitted = control.Completion{};
    try std.testing.expect(sendInput(allocator, io, &sessions, &board, .{
        .instance_id = test_instance,
        .session_id = 9,
        .text = " done",
        .require_idle = true,
    }, &submitted) != null);
    const submitted_reply = submitted.wait(io);
    defer allocator.free(submitted_reply.success);

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\x1b[200~draft\x1b[201~\x1b[200~ done\x1b[201~\r",
        try test_session.readWritten(&buf),
    );
}

test "sendInput refuses carriage returns without bracketed paste and writes nothing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(10, false);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 10);
    _ = board.applyHook(io, 10, .done);
    const idle = board.get(io, 10) orelse return error.TestUnexpectedResult;

    for ([_]bool{ false, true }) |submit| {
        var completion = control.Completion{};
        try std.testing.expectEqual(@as(?usize, null), sendInput(allocator, io, &sessions, &board, .{
            .instance_id = test_instance,
            .session_id = 10,
            .text = "echo one\recho two",
            .submit = submit,
        }, &completion));
        try expectFailure(&completion, .input_not_ready);
    }
    try test_session.expectNothingWritten();
    try std.testing.expectEqual(idle, board.get(io, 10) orelse return error.TestUnexpectedResult);
}

test "sendInput reports missing, exited, and not-ready sessions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(5, false);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);

    var not_ready = control.Completion{};
    _ = sendInput(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 5, .text = "one\ntwo" }, &not_ready);
    try expectFailure(&not_ready, .input_not_ready);

    var missing = control.Completion{};
    _ = sendInput(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 99, .text = "hi" }, &missing);
    try expectFailure(&missing, .session_not_found);

    try board.track(allocator, io, 42);
    board.markExited(io, 42);
    var gone = control.Completion{};
    _ = sendInput(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 42, .text = "hi" }, &gone);
    try expectFailure(&gone, .session_exited);

    test_session.session.dead = true;
    var dead = control.Completion{};
    _ = sendInput(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 5, .text = "hi" }, &dead);
    try expectFailure(&dead, .session_exited);
}

test "reconcileBoard marks dead sessions exited" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(6, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    var scratch: std.ArrayList(agent_state.LiveSession) = .empty;
    defer scratch.deinit(allocator);

    reconcileBoard(allocator, io, &board, &sessions, &scratch);
    try std.testing.expectEqual(agent_state.AgentState.unknown, board.get(io, 6).?.state);

    test_session.session.dead = true;
    reconcileBoard(allocator, io, &board, &sessions, &scratch);
    try std.testing.expectEqual(agent_state.AgentState.exited, board.get(io, 6).?.state);
}

test "hookSignal maps notification states to agent hook signals" {
    try std.testing.expectEqual(agent_state.HookSignal.start, hookSignal(.running).?);
    try std.testing.expectEqual(agent_state.HookSignal.awaiting_approval, hookSignal(.awaiting_approval).?);
    try std.testing.expectEqual(agent_state.HookSignal.done, hookSignal(.done).?);
    try std.testing.expectEqual(agent_state.HookSignal.ready, hookSignal(.idle).?);
}

/// Feeds program output into the test session's terminal.
fn writeTerminal(session: *SessionState, bytes: []const u8) void {
    if (session.terminal) |*terminal| {
        var stream = terminal.vtStream();
        defer stream.deinit();
        stream.nextSlice(bytes);
    }
}

/// The `result` object of a parsed success reply.
fn resultObject(parsed: std.json.Parsed(std.json.Value)) !std.json.ObjectMap {
    const result = parsed.value.object.get("result") orelse return error.TestUnexpectedResult;
    return result.object;
}

fn resultField(parsed: std.json.Parsed(std.json.Value), name: []const u8) !std.json.Value {
    return (try resultObject(parsed)).get(name) orelse error.TestUnexpectedResult;
}

fn expectSuccess(completion: *control.Completion) !std.json.Parsed(std.json.Value) {
    const reply = completion.wait(std.testing.io);
    switch (reply) {
        .failure => |failure| {
            std.debug.print("unexpected failure: {s}: {s}\n", .{ @tagName(failure.code), failure.message });
            return error.TestUnexpectedResult;
        },
        .success => |payload| {
            defer std.testing.allocator.free(payload);
            return std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
        },
    }
}

test "textTail trims blank rows and keeps whole trailing lines" {
    const whole = textTail("one\ntwo\nthree\n\n  \n", null, 100);
    try std.testing.expectEqualStrings("one\ntwo\nthree", whole.text);
    try std.testing.expect(!whole.truncated);

    const last_two = textTail("one\ntwo\nthree\n", 2, 100);
    try std.testing.expectEqualStrings("two\nthree", last_two.text);
    try std.testing.expect(last_two.truncated);

    const enough_lines = textTail("one\ntwo", 2, 100);
    try std.testing.expectEqualStrings("one\ntwo", enough_lines.text);
    try std.testing.expect(!enough_lines.truncated);

    // The byte limit drops the line it cuts into...
    const by_bytes = textTail("first line\nsecond\nthird", 14, 14);
    try std.testing.expectEqualStrings("second\nthird", by_bytes.text);
    try std.testing.expect(by_bytes.truncated);

    // ...but keeps a line that starts exactly at the cut.
    const at_boundary = textTail("first line\nsecond\nthird", null, 12);
    try std.testing.expectEqualStrings("second\nthird", at_boundary.text);
    try std.testing.expect(at_boundary.truncated);

    // A single line longer than the limit is cut at a character boundary.
    const long_line = textTail("abc\xc3\xa9\xc3\xa9", null, 3);
    try std.testing.expectEqualStrings("\xc3\xa9", long_line.text);
    try std.testing.expect(long_line.truncated);

    const empty = textTail("\n\n", null, 10);
    try std.testing.expectEqualStrings("", empty.text);
    try std.testing.expect(!empty.truncated);
}

test "readSession returns the screen as displayed and the history with wrapped lines joined" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(11, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 11);

    // The terminal is 20x4: six lines scroll two of them into the scrollback,
    // and the 26-character line wraps onto a second row.
    writeTerminal(&test_session.session, "l1\r\nl2\r\nl3\r\nabcdefghijklmnopqrstuvwxyz\r\nl5 \"q\"");

    var screen_read = control.Completion{};
    readSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 11 }, &screen_read);
    var screen = try expectSuccess(&screen_read);
    defer screen.deinit();
    const screen_result = try resultObject(screen);
    try std.testing.expectEqualStrings("l3\nabcdefghijklmnopqrst\nuvwxyz\nl5 \"q\"", screen_result.get("text").?.string);
    try std.testing.expectEqualStrings("screen", screen_result.get("scope").?.string);
    try std.testing.expect(!screen_result.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 20), screen_result.get("cols").?.integer);
    try std.testing.expectEqual(@as(i64, 4), screen_result.get("rows").?.integer);
    try std.testing.expectEqual(@as(i64, 3), screen_result.get("cursor").?.object.get("row").?.integer);
    try std.testing.expectEqual(@as(i64, 6), screen_result.get("cursor").?.object.get("col").?.integer);
    try std.testing.expect(!screen_result.get("alternate_screen").?.bool);
    try std.testing.expect(!screen_result.get("has_foreground_process").?.bool);
    try std.testing.expectEqualStrings("unknown", screen_result.get("agent_state").?.string);

    var history_read = control.Completion{};
    readSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 11, .scope = .history }, &history_read);
    var history = try expectSuccess(&history_read);
    defer history.deinit();
    try std.testing.expectEqualStrings(
        "l1\nl2\nl3\nabcdefghijklmnopqrstuvwxyz\nl5 \"q\"",
        (try resultField(history, "text")).string,
    );

    var tail_read = control.Completion{};
    readSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 11, .scope = .history, .max_lines = 2 }, &tail_read);
    var tail = try expectSuccess(&tail_read);
    defer tail.deinit();
    const tail_result = try resultObject(tail);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz\nl5 \"q\"", tail_result.get("text").?.string);
    try std.testing.expect(tail_result.get("truncated").?.bool);
}

test "readSession reads a session whose process exited and reports the alternate screen" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(12, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 12);

    writeTerminal(&test_session.session, "shell output\x1b[?1049hTUI");
    test_session.session.dead = true;

    var read = control.Completion{};
    readSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 12 }, &read);
    var parsed = try expectSuccess(&read);
    defer parsed.deinit();
    const result = try resultObject(parsed);
    try std.testing.expectEqualStrings("TUI", std.mem.trim(u8, result.get("text").?.string, " \n"));
    try std.testing.expect(result.get("alternate_screen").?.bool);

    var missing = control.Completion{};
    readSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 99 }, &missing);
    try expectFailure(&missing, .session_not_found);
}

test "sendKeys writes every chord in order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(13, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 13);
    _ = board.applyHook(io, 13, .done);
    const idle = board.get(io, 13) orelse return error.TestUnexpectedResult;

    const keys = [_]control.key_spec.Chord{
        try control.key_spec.parse("down"),
        try control.key_spec.parse("y"),
        try control.key_spec.parse("enter"),
        try control.key_spec.parse("ctrl+c"),
    };
    var completion = control.Completion{};
    const slot = sendKeys(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 13, .keys = &keys }, &completion);
    try std.testing.expectEqual(@as(?usize, 0), slot);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[By\r\x03", try test_session.readWritten(&buf));

    var parsed = try expectSuccess(&completion);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 4), (try resultField(parsed, "keys_sent")).integer);
    // Key presses answer prompts; they do not start a turn.
    try std.testing.expectEqual(idle, board.get(io, 13) orelse return error.TestUnexpectedResult);
}

test "sendKeys sends nothing when one chord cannot be encoded or the session exited" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(14, true);
    defer test_session.deinit();
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 14);

    const keys = [_]control.key_spec.Chord{
        try control.key_spec.parse("enter"),
        try control.key_spec.parse("cmd+c"),
    };
    var unsupported = control.Completion{};
    try std.testing.expectEqual(@as(?usize, null), sendKeys(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 14, .keys = &keys }, &unsupported));
    try expectFailure(&unsupported, .unsupported_key);
    try test_session.expectNothingWritten();

    test_session.session.dead = true;
    var dead = control.Completion{};
    try std.testing.expectEqual(@as(?usize, null), sendKeys(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 14, .keys = keys[0..1] }, &dead));
    try expectFailure(&dead, .session_exited);
    try test_session.expectNothingWritten();
}

test "clearSession erases the screen and scrollback and asks the shell to redraw" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var test_session: TestSession = undefined;
    try test_session.init(15, true);
    defer test_session.deinit();
    test_session.session.render_epoch = 1;
    const sessions = [_]*SessionState{&test_session.session};

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 15);

    writeTerminal(&test_session.session, "l1\r\nl2\r\nl3\r\nl4\r\nl5\r\nl6");

    var completion = control.Completion{};
    try std.testing.expectEqual(@as(?usize, 0), clearSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 15 }, &completion));
    var parsed = try expectSuccess(&completion);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("cleared", (try resultField(parsed, "status")).string);

    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("\x0c", try test_session.readWritten(&buf));

    var read = control.Completion{};
    readSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 15, .scope = .history }, &read);
    var history = try expectSuccess(&read);
    defer history.deinit();
    try std.testing.expectEqualStrings("", (try resultField(history, "text")).string);

    // A full-screen program is left alone, and the caller is told so.
    writeTerminal(&test_session.session, "\x1b[?1049hTUI");
    var busy = control.Completion{};
    try std.testing.expectEqual(@as(?usize, null), clearSession(allocator, io, &sessions, &board, .{ .instance_id = test_instance, .session_id = 15 }, &busy));
    try expectFailure(&busy, .session_busy);
    try test_session.expectNothingWritten();
}

test "listSessions reports the focused session and terminal size" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var first: TestSession = undefined;
    try first.init(20, true);
    defer first.deinit();
    var second: TestSession = undefined;
    try second.init(21, true);
    defer second.deinit();
    second.session.display_name = "Reviewer";
    second.session.slot_index = 1;
    const sessions = [_]*SessionState{ &first.session, &second.session };

    var board = agent_state.Board{};
    defer board.deinit(allocator);

    var completion = control.Completion{};
    listSessions(allocator, io, "1-ab", &sessions, 1, &board, &completion);
    var parsed = try expectSuccess(&completion);
    defer parsed.deinit();
    const listed = (try resultField(parsed, "sessions")).array.items;
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expect(listed[0].object.get("display_name").? == .null);
    try std.testing.expectEqualStrings("Reviewer", listed[1].object.get("display_name").?.string);
    try std.testing.expect(!listed[0].object.get("focused").?.bool);
    try std.testing.expect(listed[1].object.get("focused").?.bool);
    try std.testing.expectEqual(@as(i64, 20), listed[1].object.get("cols").?.integer);
    try std.testing.expectEqual(@as(i64, 4), listed[1].object.get("rows").?.integer);
    try std.testing.expect(!listed[1].object.get("has_foreground_process").?.bool);
}

test "the history read dumps only the tail it returns, whole lines included" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 20,
        .rows = 4,
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer terminal.deinit(allocator);

    var stream = terminal.vtStream();
    defer stream.deinit();
    var line_buf: [80]u8 = undefined;
    for (0..3000) |index| {
        // Every seventh line wraps over three rows, so some window edges land inside one.
        const filler = if (index % 7 == 0) "-wrapped-wrapped-wrapped-wrapped-wrapped" else "";
        stream.nextSlice(try std.fmt.bufPrint(&line_buf, "line {d}{s}\r\n", .{ index, filler }));
    }

    const screen = terminal.screens.active;
    const whole = try screen.dumpStringAllocUnwrapped(allocator, .{ .screen = .{} });
    defer allocator.free(whole);

    const limits = [_]struct { max_lines: ?u32, max_bytes: usize }{
        .{ .max_lines = 1, .max_bytes = 64 * 1024 },
        .{ .max_lines = 5, .max_bytes = 64 * 1024 },
        .{ .max_lines = 40, .max_bytes = 64 * 1024 },
        .{ .max_lines = null, .max_bytes = 64 * 1024 },
        .{ .max_lines = null, .max_bytes = 300 },
        .{ .max_lines = 10_000, .max_bytes = 64 * 1024 },
    };
    for (limits) |limit| {
        const bounded = try dumpHistoryTail(allocator, screen, terminal.rows, limit.max_lines, limit.max_bytes);
        defer allocator.free(bounded);

        const expected = textTail(whole, limit.max_lines, limit.max_bytes);
        const actual = textTail(bounded, limit.max_lines, limit.max_bytes);
        try std.testing.expectEqualStrings(expected.text, actual.text);
        try std.testing.expectEqual(expected.truncated, actual.truncated);
        if (limit.max_lines != null and limit.max_lines.? <= 40 or limit.max_bytes == 300) {
            try std.testing.expect(bounded.len < whole.len / 4);
        }
    }
}
