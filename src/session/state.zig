const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");
const clock = @import("../clock.zig");
const env = @import("../env.zig");
const xev = @import("xev");
const ghostty_vt = @import("ghostty-vt");
const shell_mod = @import("../shell.zig");
const pty_mod = @import("../pty.zig");
const colors_mod = @import("../colors.zig");
const metrics_mod = @import("../metrics.zig");
const fs = std.fs;
const cwd_mod = if (builtin.target.os.tag == .macos) @import("../cwd.zig") else struct {};
const vt_stream = @import("../vt_stream.zig");
const pty_reader_mod = @import("pty_reader.zig");
const posix_util = @import("../posix_util.zig");
const mac = if (builtin.target.os.tag == .macos)
    @import("c_sysctl")
else
    struct {};

pub const AgentKind = enum {
    claude,
    codex,
    gemini,

    pub fn fromComm(comm: []const u8) ?AgentKind {
        if (std.mem.eql(u8, comm, "claude")) return .claude;
        if (std.mem.eql(u8, comm, "codex")) return .codex;
        if (std.mem.eql(u8, comm, "gemini")) return .gemini;
        return null;
    }

    pub fn fromString(s: []const u8) ?AgentKind {
        return fromComm(s);
    }

    /// Returns the agent kind if any known agent name appears as a complete
    /// path component in path.
    pub fn fromPath(path: []const u8) ?AgentKind {
        var start: usize = 0;
        var i: usize = 0;
        while (i <= path.len) : (i += 1) {
            if (i == path.len or path[i] == '/') {
                const component = path[start..i];
                if (fromComm(component)) |kind| return kind;
                start = i + 1;
            }
        }
        return null;
    }

    pub fn name(self: AgentKind) []const u8 {
        return switch (self) {
            .claude => "claude",
            .codex => "codex",
            .gemini => "gemini",
        };
    }

    /// Control-byte sequence that triggers graceful exit.
    pub fn exitControlSequence(self: AgentKind) []const u8 {
        return switch (self) {
            .claude, .codex, .gemini => "\x03\x03",
        };
    }
};

const log = std.log.scoped(.session_state);

extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
extern "c" fn ptsname(fd: posix.fd_t) ?[*:0]const u8;
/// Returns the full executable path for the given pid; available on macOS via libproc.
extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;

const pending_write_shrink_threshold: usize = 64 * 1024;
const session_id_buf_len: usize = 32;
const synchronized_output_timeout_ms: i64 = 1000;
pub const synchronized_output_quiet_ms: i64 = 100;
const synchronized_output_max_timeout_ms: i64 = 5000;
var next_session_id = std.atomic.Value(usize).init(0);

/// True if any field of a packed struct of bools is set. Used for ghostty's
/// `Terminal.Dirty` and `Screen.Dirty`, whose field lists may grow with
/// ghostty upgrades; sizing from the type keeps this correct.
pub fn anyDirtyBit(dirty: anytype) bool {
    const T = @TypeOf(dirty);
    const IntType = @Int(.unsigned, @bitSizeOf(T));
    return @as(IntType, @bitCast(dirty)) != 0;
}

const RowRegion = enum { active, viewport };

fn anyDirtyRow(screen: *ghostty_vt.Screen, region: RowRegion) bool {
    const origin: ghostty_vt.point.Point = switch (region) {
        .active => .{ .active = .{} },
        .viewport => .{ .viewport = .{} },
    };
    var it = screen.pages.rowIterator(.right_down, origin, null);
    while (it.next()) |pin| {
        if (pin.isDirty()) return true;
    }
    return false;
}

/// The non-cell state that affects what the renderer draws. Rows and cells
/// are covered by ghostty's own dirty bits; this covers everything else.
pub const VisibleSnapshot = struct {
    cursor_x: u16,
    cursor_y: u16,
    cursor_style: ghostty_vt.Screen.CursorStyle,
    cursor_visible: bool,
    active_screen: @TypeOf(@as(ghostty_vt.Terminal, undefined).screens.active_key),
    viewport_node: ?*const anyopaque,
    viewport_y: u32,
    background: ?ghostty_vt.color.RGB,
    foreground: ?ghostty_vt.color.RGB,
    cursor_color: ?ghostty_vt.color.RGB,
};

pub fn captureVisibleSnapshot(terminal: *const ghostty_vt.Terminal) VisibleSnapshot {
    const screen = terminal.screens.active;
    const viewport_pin = screen.pages.pin(.{ .viewport = .{} });
    return .{
        .cursor_x = screen.cursor.x,
        .cursor_y = screen.cursor.y,
        .cursor_style = screen.cursor.cursor_style,
        .cursor_visible = terminal.modes.get(.cursor_visible),
        .active_screen = terminal.screens.active_key,
        .viewport_node = if (viewport_pin) |p| @ptrCast(p.node) else null,
        .viewport_y = if (viewport_pin) |p| p.y else 0,
        .background = terminal.colors.background.get(),
        .foreground = terminal.colors.foreground.get(),
        .cursor_color = terminal.colors.cursor.get(),
    };
}

/// Mirrors ghostty's own renderer rule (src/terminal/render.zig): a redraw is
/// needed when any terminal- or screen-wide dirty flag is set, the viewport
/// moved, or any row in the viewport/active area is dirty. Cursor position,
/// visibility, style, and dynamic colors are compared explicitly because
/// ghostty does not mark rows dirty for them. False positives are fine;
/// a false negative would leave a stale frame on screen.
pub fn terminalVisibleStateChanged(terminal: *ghostty_vt.Terminal, before: VisibleSnapshot) bool {
    if (anyDirtyBit(terminal.flags.dirty)) return true;
    if (anyDirtyBit(terminal.screens.active.dirty)) return true;
    if (!std.meta.eql(before, captureVisibleSnapshot(terminal))) return true;
    if (anyDirtyRow(terminal.screens.active, .viewport)) return true;
    if (anyDirtyRow(terminal.screens.active, .active)) return true;
    return false;
}

fn clearTerminalRenderDirty(terminal: *ghostty_vt.Terminal) void {
    terminal.flags.dirty = .{};
    const screen = terminal.screens.active;
    screen.dirty = .{};
    inline for (.{ RowRegion.viewport, RowRegion.active }) |region| {
        const origin: ghostty_vt.point.Point = switch (region) {
            .active => .{ .active = .{} },
            .viewport => .{ .viewport = .{} },
        };
        var it = screen.pages.rowIterator(.right_down, origin, null);
        while (it.next()) |pin| {
            pin.node.page().dirty = false;
            pin.rowAndCell().row.dirty = false;
        }
    }
}

fn clearTerminalRenderDirtyRows(terminal: *ghostty_vt.Terminal) void {
    const screen = terminal.screens.active;
    inline for (.{ RowRegion.viewport, RowRegion.active }) |region| {
        const origin: ghostty_vt.point.Point = switch (region) {
            .active => .{ .active = .{} },
            .viewport => .{ .viewport = .{} },
        };
        var it = screen.pages.rowIterator(.right_down, origin, null);
        while (it.next()) |pin| {
            pin.rowAndCell().row.dirty = false;
        }
    }
}

pub const SessionState = struct {
    slot_index: usize,
    id: usize,
    shell: ?shell_mod.Shell,
    terminal: ?ghostty_vt.Terminal,
    stream: ?vt_stream.StreamType,
    output_buf: [65536]u8,
    /// Reader thread this session registers its PTY with.
    pty_reader: ?*pty_reader_mod.PtyReader,
    /// Ring buffer the reader thread fills and processOutput consumes.
    pty_buffer: ?*pty_reader_mod.PtyOutputBuffer,
    render_epoch: u64 = 1,
    spawned: bool = false,
    dead: bool = false,
    shell_path: []const u8,
    pty_size: pty_mod.Winsize,
    session_id_z: [session_id_buf_len:0]u8,
    mailbox: @import("mailbox.zig").Mailbox = .{},
    control_endpoint: ?shell_mod.Shell.ControlEndpoint = null,
    notify_sock_z: [:0]const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
    theme: colors_mod.Theme,
    display_name: ?[]const u8 = null,
    cwd_path: ?[]const u8 = null,
    /// Subslice of cwd_path pointing to the basename. Always points within cwd_path's memory.
    /// When cwd_path is freed, this becomes invalid and must not be used.
    cwd_basename: ?[]const u8 = null,
    cwd_last_check: i64 = 0,
    /// Set to true once updateCwd observes a non-root directory. Prevents the transient `/`
    /// that the shell briefly reports during startup from polluting recent_folders.
    cwd_settled: bool = false,
    pending_write: std.ArrayList(u8) = .empty,
    /// Process watcher for event-driven exit detection.
    process_watcher: ?xev.Process = null,
    /// Context for disambiguating process exit callbacks. Includes its own completion struct
    /// so each process watcher has an independent completion that won't be corrupted on relaunch.
    process_wait_ctx: ?*WaitContext = null,
    /// Incremented whenever a new watcher is armed to ignore stale completions.
    process_generation: usize = 0,
    /// Last AI agent that set the terminal icon (OSC 1) during this session.
    /// Updated continuously by processOutput; used as a reliable fallback for agent detection
    /// when KERN_PROCARGS2 is restricted by the OS (macOS Sequoia and later).
    agent_icon: ?AgentKind = null,
    /// Agent type detected at quit time (macOS only). Set transiently before persistence save.
    agent_kind: ?AgentKind = null,
    /// Agent session UUID extracted from terminal output at quit time. Owned; freed in deinit.
    agent_session_id: ?[]const u8 = null,
    /// True only when agent_kind/agent_session_id were captured during the current run's quit flow.
    /// Restored metadata is used for startup resume injection, but must not be re-persisted as fresh data.
    agent_metadata_captured: bool = false,
    /// Raw PTY output captured after quit teardown starts. Used to avoid extracting
    /// stale UUIDs from earlier scrollback.
    quit_capture: std.ArrayList(u8) = .empty,
    quit_capture_active: bool = false,
    synchronized_output_started_ms: i64 = 0,
    synchronized_output_last_output_ms: i64 = 0,

    const WaitContext = struct {
        session: *SessionState,
        generation: usize,
        pid: posix.pid_t,
        /// Each WaitContext has its own completion to avoid corruption when relaunching.
        completion: xev.Completion = .{},
    };

    pub const InitError = shell_mod.Shell.SpawnError || MakeNonBlockingError || error{
        DivisionByZero,
        InvalidValue,
        GraphemeAllocOutOfMemory,
        GraphemeMapOutOfMemory,
        HyperlinkMapOutOfMemory,
        HyperlinkSetNeedsRehash,
        HyperlinkSetOutOfMemory,
        NeedsRehash,
        OutOfMemory,
        StringAllocOutOfMemory,
        StyleSetNeedsRehash,
        StyleSetOutOfMemory,
        SystemResources,
        SystemFdQuotaExceeded,
        InvalidArgument,
    };

    const WaitContextCleanup = enum {
        destroy_immediately,
        defer_if_active,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        slot_index: usize,
        shell_path: []const u8,
        size: pty_mod.Winsize,
        notify_sock: [:0]const u8,
        theme: colors_mod.Theme,
        reader: ?*pty_reader_mod.PtyReader,
    ) InitError!SessionState {
        const session_id_buf: [session_id_buf_len:0]u8 = @splat(0);

        return SessionState{
            .slot_index = slot_index,
            .id = 0,
            .shell = null,
            .terminal = null,
            .stream = null,
            .output_buf = undefined,
            .pty_reader = reader,
            .pty_buffer = null,
            .spawned = false,
            .shell_path = shell_path,
            .pty_size = size,
            .session_id_z = session_id_buf,
            .notify_sock_z = notify_sock,
            .allocator = allocator,
            .io = io,
            .theme = theme,
        };
    }

    pub fn ensureSpawned(self: *SessionState) InitError!void {
        return self.ensureSpawnedWithDir(null, null);
    }

    pub fn ensureSpawnedWithLoop(self: *SessionState, loop: *xev.Loop) InitError!void {
        return self.ensureSpawnedWithDir(null, loop);
    }

    pub fn ensureSpawnedWithDir(self: *SessionState, working_dir: ?[:0]const u8, loop_opt: ?*xev.Loop) InitError!void {
        if (self.spawned) return;

        // Bump generation to invalidate any stale callbacks from a previous shell; wrapping is intentional.
        self.process_generation +%= 1;
        self.assignNewSessionId();

        const shell = try shell_mod.Shell.spawn(
            self.io,
            self.shell_path,
            self.pty_size,
            &self.session_id_z,
            self.notify_sock_z,
            self.control_endpoint,
            working_dir,
        );
        var shell_owned = true;
        errdefer {
            if (shell_owned) {
                var s = shell;
                s.deinit();
            }
        }

        var colors = try terminalColorsFromTheme(self.allocator, self.theme);
        // The terminal takes ownership of the palette only when init succeeds.
        var colors_owned = true;
        errdefer {
            if (colors_owned) colors.palette.deinit(self.allocator);
        }
        var terminal = try ghostty_vt.Terminal.init(self.io, self.allocator, .{
            .cols = self.pty_size.ws_col,
            .rows = self.pty_size.ws_row,
            .max_scrollback_bytes = 10_000_000,
            .default_modes = .{ .grapheme_cluster = true },
            .colors = colors,
        });
        colors_owned = false;
        var terminal_owned = true;
        errdefer {
            if (terminal_owned) terminal.deinit(self.allocator);
        }

        try makeNonBlocking(shell.pty.master);

        var state_transferred = false;
        errdefer {
            if (state_transferred) self.teardown(self.allocator, .destroy_immediately);
        }

        self.shell = shell;
        self.terminal = terminal;
        self.spawned = true;
        shell_owned = false;
        terminal_owned = false;
        state_transferred = true;
        const stream = vt_stream.initStream(
            self.allocator,
            &self.terminal.?,
            &self.shell.?,
        );
        self.stream = stream;
        self.markDirty();

        const buffer = try pty_reader_mod.PtyOutputBuffer.create(self.allocator, self.io);
        self.pty_buffer = buffer;
        if (self.pty_reader) |reader| reader.register(shell.pty.master, buffer);

        if (loop_opt) |loop| {
            var process = try xev.Process.init(shell.child_pid);
            errdefer process.deinit();

            const wait_ctx = try self.allocator.create(WaitContext);
            errdefer self.allocator.destroy(wait_ctx);
            wait_ctx.* = .{
                .session = self,
                .generation = self.process_generation,
                .pid = shell.child_pid,
            };
            self.process_wait_ctx = wait_ctx;

            process.wait(
                loop,
                &wait_ctx.completion,
                WaitContext,
                wait_ctx,
                processExitCallback,
            );

            self.process_watcher = process;
        }

        log.debug("spawned session {d}", .{self.id});

        self.processOutput() catch |err| {
            log.warn("session {d}: initial output processing failed: {}", .{ self.id, err });
        };

        self.seedCwd(working_dir) catch |err| {
            log.warn("failed to record cwd for session {d}: {}", .{ self.id, err });
        };
    }

    fn assignNewSessionId(self: *SessionState) void {
        const new_id = next_session_id.fetchAdd(1, .seq_cst);
        self.id = new_id;
        const written = std.fmt.bufPrint(&self.session_id_z, "{d}", .{new_id}) catch |err| {
            log.warn("failed to format session id {d}: {}", .{ new_id, err });
            self.session_id_z[0] = 0;
            return;
        };
        self.session_id_z[written.len] = 0;
    }

    pub fn deinit(self: *SessionState, allocator: std.mem.Allocator) void {
        self.teardown(allocator, .destroy_immediately);
    }

    /// Runtime close path used while the event loop is still active.
    /// Keeps active process wait callbacks valid by deferring context destruction.
    pub fn despawn(self: *SessionState, allocator: std.mem.Allocator) void {
        self.teardown(allocator, .defer_if_active);
    }

    fn teardown(self: *SessionState, allocator: std.mem.Allocator, wait_ctx_cleanup: WaitContextCleanup) void {
        self.mailbox.deinit(allocator);
        self.pending_write.deinit(allocator);
        self.pending_write = .empty;
        self.quit_capture.deinit(allocator);
        self.quit_capture = .empty;
        self.quit_capture_active = false;
        self.resetSynchronizedOutputTracking();

        if (self.agent_session_id) |sid| {
            allocator.free(sid);
            self.agent_session_id = null;
        }
        self.agent_kind = null;
        self.agent_metadata_captured = false;

        if (self.display_name) |name| allocator.free(name);
        self.display_name = null;
        if (self.cwd_path) |path| {
            allocator.free(path);
            self.cwd_path = null;
            self.cwd_basename = null;
        }

        if (self.process_watcher) |*watcher| {
            watcher.deinit();
            self.process_watcher = null;
        }
        if (self.process_wait_ctx) |ctx| {
            switch (wait_ctx_cleanup) {
                .destroy_immediately => {
                    allocator.destroy(ctx);
                },
                .defer_if_active => {
                    if (ctx.completion.state() == .dead) {
                        allocator.destroy(ctx);
                    }
                },
            }
        }
        self.process_wait_ctx = null;
        // Wrap intentionally: process_generation is a bounded counter and may overflow.
        self.process_generation +%= 1;

        self.releasePtyBuffer(allocator);

        if (self.shell) |*shell| {
            if (self.spawned and !self.dead) {
                _ = std.c.kill(shell.child_pid, std.c.SIG.TERM);
            }
            shell.deinit();
            self.shell = null;
        }
        if (self.stream) |*stream| {
            stream.deinit();
            self.stream = null;
        }
        if (self.terminal) |*terminal| {
            terminal.deinit(allocator);
            self.terminal = null;
        }

        self.spawned = false;
        self.dead = false;
        self.cwd_settled = false;
    }

    fn releasePtyBuffer(self: *SessionState, allocator: std.mem.Allocator) void {
        if (self.pty_buffer) |buffer| {
            if (self.pty_reader) |reader| {
                if (self.shell) |shell| reader.retire(shell.pty.master);
            }
            buffer.destroy(allocator);
            self.pty_buffer = null;
        }
    }

    pub const ProcessOutputError = posix.ReadError || std.Io.File.Writer.Error || error{
        DivisionByZero,
        GraphemeAllocOutOfMemory,
        GraphemeMapOutOfMemory,
        NeedsRehash,
        OutOfMemory,
        OutOfSpace,
        StringAllocOutOfMemory,
        StyleSetNeedsRehash,
        StyleSetOutOfMemory,
        VtSemanticFailure,
    };

    fn processExitCallback(
        ctx_opt: ?*WaitContext,
        _: *xev.Loop,
        _: *xev.Completion,
        r: xev.Process.WaitError!u32,
    ) xev.CallbackAction {
        const ctx = ctx_opt orelse return .disarm;
        const self = ctx.session;

        // Ignore completions from stale watchers (after despawn/restart) or mismatched PID.
        const shell = self.shell orelse {
            const is_current = self.process_wait_ctx == ctx;
            self.allocator.destroy(ctx);
            if (is_current) self.process_wait_ctx = null;
            return .disarm;
        };
        if (ctx.generation != self.process_generation or ctx.pid != shell.child_pid) {
            const is_current = self.process_wait_ctx == ctx;
            self.allocator.destroy(ctx);
            if (is_current) self.process_wait_ctx = null;
            return .disarm;
        }

        const exit_code = r catch |err| {
            log.err("process wait error for session {d}: {}", .{ self.id, err });
            const is_current = self.process_wait_ctx == ctx;
            self.allocator.destroy(ctx);
            if (is_current) self.process_wait_ctx = null;
            return .disarm;
        };

        self.dead = true;
        self.markDirty();
        log.info("session {d} process exited with code {d}", .{ self.id, exit_code });

        const is_current = self.process_wait_ctx == ctx;
        self.allocator.destroy(ctx);
        if (is_current) self.process_wait_ctx = null;

        return .disarm;
    }

    /// Polling fallback for exit detection. Sessions spawned with an xev loop
    /// (the common case) get event-driven exit detection from `processExitCallback`
    /// via `process_watcher`, so this is a no-op for them. Sessions spawned without
    /// a loop (e.g. `restart()`, which calls `ensureSpawned()` with no loop) have no
    /// watcher and rely on this per-frame `waitpid(WNOHANG)` poll instead.
    pub fn checkAlive(self: *SessionState) void {
        if (!self.spawned or self.dead) return;
        if (self.process_watcher != null) return;

        if (self.shell) |shell| {
            var status: c_int = 0;
            const result = std.c.waitpid(shell.child_pid, &status, std.c.W.NOHANG);
            if (result > 0) {
                self.dead = true;
                self.markDirty();
                log.info("session {d} process exited", .{self.id});
            }
        }
    }

    pub fn restart(self: *SessionState) InitError!void {
        if (self.spawned and !self.dead) return;

        self.resetForRespawn();
        try self.ensureSpawned();
    }

    pub fn relaunch(self: *SessionState, working_dir: ?[:0]const u8, loop_opt: ?*xev.Loop) InitError!void {
        self.resetForRespawn();
        try self.ensureSpawnedWithDir(working_dir, loop_opt);
    }

    pub fn relaunchWithDir(self: *SessionState, working_dir: [:0]const u8, loop_opt: ?*xev.Loop) InitError!void {
        return self.relaunch(working_dir, loop_opt);
    }

    fn resetForRespawn(self: *SessionState) void {
        self.mailbox.deinit(self.allocator);
        self.clearTerminalSelection();
        self.pending_write.clearAndFree(self.allocator);
        self.quit_capture.clearAndFree(self.allocator);
        self.quit_capture_active = false;
        self.resetSynchronizedOutputTracking();
        if (self.process_watcher) |*watcher| {
            watcher.deinit();
            self.process_watcher = null;
        }
        if (self.process_wait_ctx) |ctx| {
            if (ctx.completion.state() == .dead) {
                self.allocator.destroy(ctx);
            }
        }
        self.process_wait_ctx = null;
        // Wrap intentionally: generation just invalidates prior watchers.
        self.process_generation +%= 1;
        self.releasePtyBuffer(self.allocator);
        if (self.stream) |*stream| {
            stream.deinit();
            self.stream = null;
        }
        if (self.terminal) |*terminal| {
            terminal.deinit(self.allocator);
            self.terminal = null;
        }
        if (self.shell) |*shell| {
            shell.deinit();
            self.shell = null;
        }

        if (self.display_name) |name| self.allocator.free(name);
        self.display_name = null;
        if (self.agent_session_id) |sid| {
            self.allocator.free(sid);
            self.agent_session_id = null;
        }
        self.agent_kind = null;
        self.agent_metadata_captured = false;

        self.spawned = false;
        self.dead = false;
        self.cwd_settled = false;
    }

    pub fn markDirty(self: *SessionState) void {
        self.render_epoch +%= 1;
    }

    /// Called by the renderer after it has redrawn the whole session texture.
    pub fn clearRenderDirty(self: *SessionState) void {
        if (self.terminal) |*terminal| clearTerminalRenderDirty(terminal);
    }

    /// Called by the renderer after it has redrawn the dirty session rows.
    pub fn clearRenderDirtyRows(self: *SessionState) void {
        if (self.terminal) |*terminal| clearTerminalRenderDirtyRows(terminal);
    }

    pub fn synchronizedOutputActive(self: *const SessionState) bool {
        if (!self.spawned or self.dead) return false;
        if (self.terminal) |*terminal| {
            return terminal.modes.get(.synchronized_output);
        }
        return false;
    }

    pub fn resetSynchronizedOutputTracking(self: *SessionState) void {
        self.synchronized_output_started_ms = 0;
        self.synchronized_output_last_output_ms = 0;
    }

    pub fn expireSynchronizedOutput(self: *SessionState, current_time_ms: i64) bool {
        if (!self.spawned or self.dead) {
            self.resetSynchronizedOutputTracking();
            return false;
        }

        const terminal = if (self.terminal) |*terminal| terminal else {
            self.resetSynchronizedOutputTracking();
            return false;
        };

        if (!terminal.modes.get(.synchronized_output)) {
            self.resetSynchronizedOutputTracking();
            return false;
        }

        if (self.synchronized_output_started_ms == 0 or current_time_ms < self.synchronized_output_started_ms) {
            self.synchronized_output_started_ms = current_time_ms;
            self.synchronized_output_last_output_ms = current_time_ms;
            return false;
        }

        const active_ms = current_time_ms - self.synchronized_output_started_ms;
        const quiet_ms = quietDurationMs(
            current_time_ms,
            self.synchronized_output_started_ms,
            self.synchronized_output_last_output_ms,
        );
        if (active_ms < synchronized_output_timeout_ms) return false;
        if (active_ms < synchronized_output_max_timeout_ms and quiet_ms < synchronized_output_quiet_ms) return false;

        terminal.modes.set(.synchronized_output, false);
        self.resetSynchronizedOutputTracking();
        self.markDirty();
        return true;
    }

    fn updateSynchronizedOutputState(self: *SessionState, was_active: bool, current_time_ms: i64) void {
        const terminal = if (self.terminal) |*terminal| terminal else {
            self.resetSynchronizedOutputTracking();
            return;
        };

        const is_active = terminal.modes.get(.synchronized_output);
        if (is_active) {
            if (!was_active or self.synchronized_output_started_ms == 0) {
                self.synchronized_output_started_ms = current_time_ms;
            }
            self.synchronized_output_last_output_ms = current_time_ms;
        } else {
            self.resetSynchronizedOutputTracking();
        }
    }

    fn quietDurationMs(current_time_ms: i64, started_ms: i64, last_output_ms: i64) i64 {
        const quiet_started_ms = if (last_output_ms == 0) started_ms else last_output_ms;
        if (current_time_ms <= quiet_started_ms) return 0;
        return current_time_ms - quiet_started_ms;
    }

    fn clearTerminalSelection(self: *SessionState) void {
        if (!self.spawned) return;
        if (self.terminal) |*terminal| {
            terminal.screens.active.clearSelection();
            self.markDirty();
        }
    }

    /// Per-call cap on bytes consumed from the reader ring. Kernel-side PTY
    /// draining happens on the reader thread, while this cap keeps VT parsing
    /// from holding the frame loop hostage when a producer emits a burst.
    const max_process_output_bytes_per_call: usize = 1 << 20;

    pub fn processOutput(self: *SessionState) ProcessOutputError!void {
        if (!shouldProcessOutput(self.spawned, self.dead, self.quit_capture_active)) return;

        const buffer = self.pty_buffer orelse return;
        const stream = &(self.stream orelse return);

        var bytes_consumed: usize = 0;
        while (shouldContinueDraining(bytes_consumed, max_process_output_bytes_per_call)) {
            const icon_before = self.agent_icon;
            const read_len = cappedReadLen(self.output_buf.len, bytes_consumed, max_process_output_bytes_per_call);
            const n = buffer.consume(self.output_buf[0..read_len]);
            if (n == 0) {
                if (buffer.takePendingReadError()) |err| return err;
                return;
            }
            bytes_consumed += n;

            if (scanOsc1Agent(self.output_buf[0..n])) |kind| {
                self.agent_icon = kind;
            }
            if (self.quit_capture_active) {
                self.quit_capture.appendSlice(self.allocator, self.output_buf[0..n]) catch |err| {
                    log.warn("session {d}: quit capture append failed: {}", .{ self.id, err });
                };
            }
            const was_synchronized_output = self.synchronizedOutputActive();
            const before = if (self.terminal) |*terminal| captureVisibleSnapshot(terminal) else null;
            stream.nextSlice(self.output_buf[0..n]);
            if (stream.handler.hasSemanticFailure()) return error.VtSemanticFailure;
            const processed_at_ms = clock.nowMillis(self.io);
            self.updateSynchronizedOutputState(was_synchronized_output, processed_at_ms);

            const changed = blk: {
                if (self.agent_icon != icon_before) break :blk true;
                const terminal = &(self.terminal orelse break :blk true);
                const snapshot = before orelse break :blk true;
                break :blk terminalVisibleStateChanged(terminal, snapshot);
            };
            if (changed) {
                self.markDirty();
            } else {
                metrics_mod.increment(.epoch_bumps_skipped);
            }

            // Keep draining until the PTY would block (or the byte budget is
            // hit) to avoid frame-bounded throttling of bursty output (e.g.
            // startup logos).
        }
    }

    fn shouldProcessOutput(spawned: bool, dead: bool, quit_capture_active: bool) bool {
        if (!spawned) return false;
        if (!dead) return true;
        return quit_capture_active;
    }

    /// True when the drain loop in processOutput should attempt another read.
    /// Extracted for testability; see max_process_output_bytes_per_call for why
    /// the budget exists.
    fn shouldContinueDraining(bytes_consumed: usize, budget: usize) bool {
        return bytes_consumed < budget;
    }

    /// Length for the next drain read: the full buffer, or the remaining byte
    /// budget when that is smaller, so the final read of a processOutput call
    /// cannot overshoot the per-call cap. Callers must ensure
    /// `bytes_consumed < budget` (the drain loop condition guarantees it).
    fn cappedReadLen(buf_len: usize, bytes_consumed: usize, budget: usize) usize {
        return @min(buf_len, budget - bytes_consumed);
    }

    /// Mark the session as failed after an unrecoverable output-processing error
    /// (e.g. ghostty-vt resource exhaustion like `StyleSetOutOfMemory`). Sends
    /// SIGTERM to the still-running child so it stops consuming resources behind a
    /// "[Process completed]" UI, drops queued stdin so `flushPendingWrites` does
    /// not retry every frame, then flips `dead` and bumps the render epoch. The
    /// shell/terminal/stream wrappers stay alive so scrollback remains visible and
    /// the session can be restarted through the existing dead-state UI path.
    pub fn failAndTerminate(self: *SessionState) void {
        if (self.shell) |shell| {
            if (self.spawned and !self.dead) {
                _ = std.c.kill(shell.child_pid, std.c.SIG.TERM);
            }
        }
        self.pending_write.clearAndFree(self.allocator);
        self.dead = true;
        self.markDirty();
    }

    /// Try to flush any queued stdin data; preserves ordering relative to new input.
    pub fn flushPendingWrites(self: *SessionState) !void {
        if (self.pending_write.items.len == 0) return;
        const shell = &(self.shell orelse return);
        const buf = self.pending_write.items[0..self.pending_write.items.len];
        const wrote = shell.write(buf) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => return err,
        };
        if (wrote == buf.len) {
            self.pending_write.clearRetainingCapacity();
            maybeShrinkPendingWrite(&self.pending_write, self.allocator);
            return;
        }
        if (wrote > 0) {
            const remaining = buf[wrote..];
            std.mem.copyForwards(u8, self.pending_write.items[0..remaining.len], remaining);
            self.pending_write.items.len = remaining.len;
        }
        // If wrote == 0 and WouldBlock, keep buffer as-is for next frame.
    }

    pub fn sendInput(self: *SessionState, data: []const u8) !void {
        if (!self.spawned or self.dead) return;
        try self.flushPendingWrites();
        const shell = &(self.shell orelse return);
        const wrote = shell.write(data) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => return err,
        };
        if (wrote < data.len) {
            try self.pending_write.appendSlice(self.allocator, data[wrote..]);
        }
    }

    pub fn updateCwd(self: *SessionState, current_time: i64) void {
        if (builtin.target.os.tag != .macos) return;

        if (!self.spawned or self.dead) return;

        const shell = self.shell orelse return;

        const check_interval_ms: i64 = 1000;
        if (current_time - self.cwd_last_check < check_interval_ms) return;
        self.cwd_last_check = current_time;

        const new_path = cwd_mod.getCwd(self.allocator, shell.child_pid) catch {
            return;
        };

        if (self.cwd_path) |old_path| {
            if (std.mem.eql(u8, old_path, new_path)) {
                self.allocator.free(new_path);
                return;
            }
            self.allocator.free(old_path);
        }

        if (!self.cwd_settled and !std.mem.eql(u8, new_path, "/")) {
            self.cwd_settled = true;
        }
        self.cwd_path = new_path;
        self.cwd_basename = basenameForDisplay(new_path);
        self.markDirty();
    }

    pub fn recordCwd(self: *SessionState, path: []const u8) !void {
        try self.replaceCwdPath(path);
    }

    fn seedCwd(self: *SessionState, working_dir: ?[:0]const u8) !void {
        if (working_dir) |dir| {
            try self.replaceCwdPath(sliceToZ(dir));
            return;
        }

        if (env.get("HOME")) |home_z| {
            try self.replaceCwdPath(std.mem.sliceTo(home_z, 0));
        }
    }

    fn replaceCwdPath(self: *SessionState, path: []const u8) !void {
        if (self.cwd_path) |old| {
            self.allocator.free(old);
        }

        self.cwd_path = try self.allocator.dupe(u8, path);
        self.cwd_basename = basenameForDisplay(self.cwd_path.?);
        self.markDirty();
    }

    /// Returns true when something other than the shell is running in the
    /// terminal: a child in the foreground process group, or a program that
    /// replaced the shell through `exec` and so keeps its PID and group.
    pub fn hasForegroundProcess(self: *const SessionState) bool {
        if (!self.spawned or self.dead) return false;
        return self.foregroundProgramPid() != null;
    }

    pub fn shellPid(self: *const SessionState) ?posix.pid_t {
        if (!self.spawned or self.dead) return null;
        const shell = self.shell orelse return null;
        return shell.child_pid;
    }

    pub fn ptyMasterFd(self: *const SessionState) ?posix.fd_t {
        if (!self.spawned or self.dead) return null;
        const shell = self.shell orelse return null;
        return shell.pty.master;
    }

    /// The PID to inspect for the program that owns the terminal, or null while
    /// the shell itself does.
    fn foregroundProgramPid(self: *const SessionState) ?posix.pid_t {
        const shell = self.shell orelse return null;
        const fg_pgrp = self.foregroundPgrp() orelse return null;
        if (fg_pgrp != shell.child_pid) return fg_pgrp;
        return if (shellImageReplaced(shell.child_pid, self.shell_path)) shell.child_pid else null;
    }

    fn foregroundPgrp(self: *const SessionState) ?posix.pid_t {
        const shell = self.shell orelse return null;
        if (getForegroundPgrp(shell.child_pid)) |fg| return fg;

        // Linux answers for the slave through the master. Asking the slave
        // itself fails there with ENOTTY, because it is not this process's
        // controlling terminal.
        if (builtin.target.os.tag == .linux) {
            const fg_pgrp = tcgetpgrp(shell.pty.master);
            return if (fg_pgrp > 0) @intCast(fg_pgrp) else null;
        }

        const slave_path_z = ptsname(shell.pty.master) orelse return null;
        const fd = while (true) {
            const open_fd = std.c.open(slave_path_z, .{ .ACCMODE = .RDONLY, .NOCTTY = true }, @as(std.c.mode_t, 0));
            switch (std.c.errno(open_fd)) {
                .SUCCESS => break open_fd,
                .INTR => continue,
                else => return null,
            }
        };
        defer _ = std.c.close(fd);
        const fg_pgrp = tcgetpgrp(fd);
        if (fg_pgrp <= 0) return null;
        return @intCast(fg_pgrp);
    }

    pub fn startQuitCapture(self: *SessionState) void {
        self.quit_capture_active = true;
        self.quit_capture.clearRetainingCapacity();
    }

    pub fn stopQuitCapture(self: *SessionState) void {
        self.quit_capture_active = false;
    }

    pub fn quitCaptureBytes(self: *const SessionState) []const u8 {
        return self.quit_capture.items;
    }

    /// Copies the PTY slave path into `dest` and returns a sentinel-terminated slice.
    /// Returns null when no shell is available or when `dest` is too small.
    pub fn copyPtySlavePath(self: *const SessionState, dest: []u8) ?[:0]const u8 {
        if (!self.spawned or self.dead) return null;
        const shell = self.shell orelse return null;
        const slave_path_z = ptsname(shell.pty.master) orelse return null;
        const slave_path = std.mem.sliceTo(slave_path_z, 0);
        if (slave_path.len + 1 > dest.len) return null;
        @memcpy(dest[0..slave_path.len], slave_path);
        dest[slave_path.len] = 0;
        return dest[0..slave_path.len :0];
    }

    /// Returns the AgentKind of the foreground process if it is a known AI agent.
    /// macOS only; always returns null on other platforms.
    pub fn detectForegroundAgent(self: *const SessionState) ?AgentKind {
        if (builtin.target.os.tag != .macos) return null;
        if (!self.spawned or self.dead) return null;

        const fg_pgrp = self.foregroundProgramPid() orelse {
            log.debug("detectForegroundAgent: shell is foreground, no agent", .{});
            return null;
        };
        log.debug("detectForegroundAgent: fg_pid={d}", .{fg_pgrp});

        if (detectAgentByPid(fg_pgrp)) |kind| {
            log.debug("detectForegroundAgent: fg_pgrp={d} result={s} (process inspection)", .{ fg_pgrp, kind.name() });
            return kind;
        }

        // KERN_PROCARGS2 may be restricted on macOS Sequoia (returns zeroed data without
        // a special entitlement). Fall back to the icon set by the agent via OSC 1, but
        // only for foreground processes that still look like Node.js wrappers. This avoids
        // stale icon state classifying unrelated tools as AI agents.
        if (self.agent_icon) |kind| {
            if (oscFallbackEligible(fg_pgrp)) {
                log.debug("detectForegroundAgent: fg_pgrp={d} result={s} (OSC 1 icon fallback)", .{ fg_pgrp, kind.name() });
                return kind;
            }
            log.debug("detectForegroundAgent: fg_pgrp={d} ignored OSC 1 fallback for non-wrapper process", .{fg_pgrp});
        }

        log.debug("detectForegroundAgent: fg_pgrp={d} result=null", .{fg_pgrp});
        return null;
    }
};

fn terminalColorsFromTheme(allocator: std.mem.Allocator, theme: colors_mod.Theme) std.mem.Allocator.Error!ghostty_vt.Terminal.Colors {
    var palette = ghostty_vt.color.default;
    for (theme.palette, 0..) |entry, idx| {
        palette[idx] = .{
            .r = entry.r,
            .g = entry.g,
            .b = entry.b,
        };
    }

    return .{
        .background = .init(.{
            .r = theme.background.r,
            .g = theme.background.g,
            .b = theme.background.b,
        }),
        .foreground = .init(.{
            .r = theme.foreground.r,
            .g = theme.foreground.g,
            .b = theme.foreground.b,
        }),
        .cursor = .unset,
        .palette = try .init(allocator, palette),
    };
}

/// Returns the AgentKind for a given PID by inspecting its process name via sysctl.
/// Falls back to KERN_PROCARGS2 for Node.js wrappers.
fn detectAgentByPid(pid: posix.pid_t) ?AgentKind {
    if (builtin.target.os.tag != .macos) return null;
    var comm_buf: [32]u8 = undefined;
    const comm = readProcessComm(pid, &comm_buf) orelse {
        log.debug("detectAgentByPid: failed to read p_comm for pid={d}", .{pid});
        return null;
    };
    log.debug("detectAgentByPid: pid={d} p_comm={s}", .{ pid, comm });

    if (AgentKind.fromComm(comm)) |kind| return kind;

    // Try proc_pidpath for the full executable path. More reliable than KERN_PROCARGS2 on
    // macOS Sequoia, where KERN_PROCARGS2 may return zeroed data without a special entitlement.
    // This covers bundled runtimes like claude, whose p_comm is a version string ("2.1.50")
    // but whose exec path contains "claude".
    var path_buf: [posix.PATH_MAX]u8 = undefined;
    const path_len = proc_pidpath(@intCast(pid), &path_buf, path_buf.len);
    if (path_len > 0) {
        const exec_path = path_buf[0..@intCast(path_len)];
        log.debug("detectAgentByPid: proc_pidpath={s}", .{exec_path});
        if (AgentKind.fromPath(exec_path)) |kind| return kind;
    }

    // Fall back to KERN_PROCARGS2 for argv[1] (Node.js wrappers where the exec path is
    // just "node" but argv[1] names the agent script). This may return zeroed data on
    // Sequoia; if so, the OSC 1 icon set by the agent is used as a fallback at the call site.
    const result = detectAgentFromArgv(pid);
    log.debug("detectAgentByPid: argv scan for p_comm={s} result={?}", .{ comm, result });
    return result;
}

/// `exec <program>` swaps the shell's image without changing its PID or
/// process group, so the shell stays "foreground" by PID. The process name
/// still tells: it follows the executable, not the original shell.
fn shellImageReplaced(pid: posix.pid_t, shell_path: []const u8) bool {
    if (builtin.target.os.tag != .macos) return false;
    var comm_buf: [32]u8 = undefined;
    const comm = readProcessComm(pid, &comm_buf) orelse return false;
    return !commNamesShell(comm, shell_path);
}

/// The kernel keeps at most 16 bytes of an executable's name in `p_comm`.
const max_comm_len = 16;

fn commNamesShell(comm: []const u8, shell_path: []const u8) bool {
    const base = std.fs.path.basename(shell_path);
    return std.mem.eql(u8, comm, base[0..@min(base.len, max_comm_len)]);
}

fn oscFallbackEligible(pid: posix.pid_t) bool {
    if (builtin.target.os.tag != .macos) return false;
    var comm_buf: [32]u8 = undefined;
    const comm = readProcessComm(pid, &comm_buf) orelse return false;
    return std.mem.eql(u8, comm, "node");
}

fn readProcessComm(pid: posix.pid_t, dest: []u8) ?[]const u8 {
    if (builtin.target.os.tag != .macos) return null;
    const mib = [_]c_int{ mac.CTL_KERN, mac.KERN_PROC, mac.KERN_PROC_PID, pid };
    var info: mac.kinfo_proc = undefined;
    var size: usize = @sizeOf(mac.kinfo_proc);
    if (mac.sysctl(@constCast(&mib), mib.len, &info, &size, null, 0) != 0) return null;
    if (size < @sizeOf(mac.kinfo_proc)) return null;

    const comm = std.mem.sliceTo(&info.kp_proc.p_comm, 0);
    if (comm.len > dest.len) return null;
    @memcpy(dest[0..comm.len], comm);
    return dest[0..comm.len];
}

/// Reads KERN_PROCARGS2 for a process and delegates to parseArgv.
fn detectAgentFromArgv(pid: posix.pid_t) ?AgentKind {
    if (builtin.target.os.tag != .macos) return null;
    const mib = [_]c_int{ mac.CTL_KERN, mac.KERN_PROCARGS2, pid };
    var buf: [4096]u8 = undefined;
    var size: usize = buf.len;
    if (mac.sysctl(@constCast(&mib), mib.len, &buf, &size, null, 0) != 0) return null;
    return parseArgv(buf[0..size], size);
}

/// Scans raw PTY output bytes for an OSC 1 sequence naming a known AI agent.
/// Pattern: ESC ] 1 ; <name> BEL  or  ESC ] 1 ; <name> ST (ESC \)
/// Returns the first matching AgentKind found, or null if none.
fn scanOsc1Agent(data: []const u8) ?AgentKind {
    var i: usize = 0;
    while (i + 3 < data.len) : (i += 1) {
        if (data[i] != 0x1b or data[i + 1] != ']' or data[i + 2] != '1' or data[i + 3] != ';') continue;
        i += 4;
        const name_start = i;
        while (i < data.len and data[i] != 0x07) : (i += 1) {
            // Also stop at ST (ESC \)
            if (data[i] == 0x1b and i + 1 < data.len and data[i + 1] == '\\') break;
        }
        const icon = data[name_start..i];
        if (AgentKind.fromComm(icon)) |kind| return kind;
    }
    return null;
}

fn basenameForDisplay(path: []const u8) []const u8 {
    if (builtin.target.os.tag == .macos) {
        return cwd_mod.getBasename(path);
    }
    return fs.path.basename(path);
}

fn sliceToZ(input: [:0]const u8) []const u8 {
    return std.mem.sliceTo(input, 0);
}

fn getForegroundPgrp(child_pid: posix.pid_t) ?posix.pid_t {
    if (builtin.target.os.tag != .macos) return null;
    const mib = [_]c_int{ mac.CTL_KERN, mac.KERN_PROC, mac.KERN_PROC_PID, child_pid };
    var info: mac.kinfo_proc = undefined;
    var size: usize = @sizeOf(mac.kinfo_proc);
    if (mac.sysctl(@constCast(&mib), mib.len, &info, &size, null, 0) != 0) return null;
    if (size < @sizeOf(mac.kinfo_proc)) return null;
    return info.kp_eproc.e_tpgid;
}

pub const MakeNonBlockingError = posix_util.FcntlError;

test "synchronized output timeout clears stuck terminal mode" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.synchronized_output_started_ms = 100;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 5,
    });
    defer session.terminal.?.deinit(allocator);

    session.terminal.?.modes.set(.synchronized_output, true);
    try std.testing.expect(session.synchronizedOutputActive());
    try std.testing.expect(!session.expireSynchronizedOutput(1099));
    try std.testing.expect(session.synchronizedOutputActive());
    try std.testing.expect(session.expireSynchronizedOutput(1100));
    try std.testing.expect(!session.synchronizedOutputActive());
    try std.testing.expectEqual(@as(u64, 2), session.render_epoch);
}

test "synchronized output timeout resets when mode is already clear" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.synchronized_output_started_ms = 100;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 5,
    });
    defer session.terminal.?.deinit(allocator);

    try std.testing.expect(!session.expireSynchronizedOutput(2000));
    try std.testing.expectEqual(@as(i64, 0), session.synchronized_output_started_ms);
    try std.testing.expectEqual(@as(u64, 1), session.render_epoch);
}

test "synchronized output timeout waits for output to go quiet" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.synchronized_output_started_ms = 100;
    session.synchronized_output_last_output_ms = 1050;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 5,
    });
    defer session.terminal.?.deinit(allocator);

    session.terminal.?.modes.set(.synchronized_output, true);
    try std.testing.expect(!session.expireSynchronizedOutput(1100));
    try std.testing.expect(session.synchronizedOutputActive());
    try std.testing.expect(session.expireSynchronizedOutput(1150));
    try std.testing.expect(!session.synchronizedOutputActive());
}

test "synchronized output keeps future last-output sample" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.synchronized_output_started_ms = 100;
    session.synchronized_output_last_output_ms = 1101;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 5,
    });
    defer session.terminal.?.deinit(allocator);

    session.terminal.?.modes.set(.synchronized_output, true);
    try std.testing.expect(!session.expireSynchronizedOutput(1100));
    try std.testing.expect(session.synchronizedOutputActive());
    try std.testing.expectEqual(@as(i64, 1101), session.synchronized_output_last_output_ms);
}

test "synchronized output hard timeout clears chatty sessions" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.synchronized_output_started_ms = 100;
    session.synchronized_output_last_output_ms = 5099;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 5,
    });
    defer session.terminal.?.deinit(allocator);

    session.terminal.?.modes.set(.synchronized_output, true);
    try std.testing.expect(session.expireSynchronizedOutput(5100));
    try std.testing.expect(!session.synchronizedOutputActive());
}

test "visible state change: printing marks a change, mode-only chunks do not" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = 0 });
    defer terminal.deinit(allocator);

    // Fresh terminal: nothing has been drawn, so the first print is a change.
    var before = captureVisibleSnapshot(&terminal);
    try terminal.printString("hi");
    try std.testing.expect(terminalVisibleStateChanged(&terminal, before));

    clearTerminalRenderDirty(&terminal);
    before = captureVisibleSnapshot(&terminal);
    // Toggling synchronized output and cursor visibility back and forth
    // leaves the picture identical.
    terminal.modes.set(.synchronized_output, true);
    terminal.modes.set(.synchronized_output, false);
    terminal.modes.set(.cursor_visible, false);
    terminal.modes.set(.cursor_visible, true);
    try std.testing.expect(!terminalVisibleStateChanged(&terminal, before));

    // Cursor visibility that stays flipped is a change.
    terminal.modes.set(.cursor_visible, false);
    try std.testing.expect(terminalVisibleStateChanged(&terminal, before));
}

test "visible state change: cursor movement, palette, scroll, and screen switch are changes" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = 1024 });
    defer terminal.deinit(allocator);
    try terminal.printString("abc");
    clearTerminalRenderDirty(&terminal);

    var before = captureVisibleSnapshot(&terminal);
    terminal.setCursorPos(1, 1);
    try std.testing.expect(terminalVisibleStateChanged(&terminal, before));

    clearTerminalRenderDirty(&terminal);
    before = captureVisibleSnapshot(&terminal);
    terminal.flags.dirty.palette = true;
    try std.testing.expect(terminalVisibleStateChanged(&terminal, before));

    clearTerminalRenderDirty(&terminal);
    before = captureVisibleSnapshot(&terminal);
    try terminal.printString("\n\n\n\n");
    try std.testing.expect(terminalVisibleStateChanged(&terminal, before));

    clearTerminalRenderDirty(&terminal);
    before = captureVisibleSnapshot(&terminal);
    _ = try terminal.switchScreen(.alternate);
    try std.testing.expect(terminalVisibleStateChanged(&terminal, before));
}

test "clearTerminalRenderDirty resets every dirty source" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = 0 });
    defer terminal.deinit(allocator);
    try terminal.printString("x\n\n\n");
    terminal.flags.dirty.clear = true;
    terminal.screens.active.dirty.selection = true;

    clearTerminalRenderDirty(&terminal);

    try std.testing.expect(!anyDirtyBit(terminal.flags.dirty));
    try std.testing.expect(!anyDirtyBit(terminal.screens.active.dirty));
    try std.testing.expect(!anyDirtyRow(terminal.screens.active, .active));
    try std.testing.expect(!anyDirtyRow(terminal.screens.active, .viewport));
}

test "clearRenderDirtyRows keeps terminal, screen, and page dirty bits" {
    const allocator = std.testing.allocator;
    const size = pty_mod.Winsize{
        .ws_row = 3,
        .ws_col = 10,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    const notify_sock: [:0]const u8 = "sock";

    var session = try SessionState.init(allocator, std.testing.io, 0, "/bin/zsh", size, notify_sock, colors_mod.Theme.default(), null);
    defer session.deinit(allocator);
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 10, .rows = 3, .max_scrollback_bytes = 0 });
    session.spawned = true;

    const terminal = &session.terminal.?;
    try terminal.printString("x");
    terminal.flags.dirty.clear = true;
    terminal.screens.active.dirty.selection = true;
    const pin = terminal.screens.active.pages.pin(.{ .active = .{} }) orelse return error.TestUnexpectedResult;
    pin.node.page().dirty = true;

    session.clearRenderDirtyRows();

    try std.testing.expect(anyDirtyBit(terminal.flags.dirty));
    try std.testing.expect(anyDirtyBit(terminal.screens.active.dirty));
    try std.testing.expect(pin.node.page().dirty);
    try std.testing.expect(!pin.rowAndCell().row.dirty);
}

test "SessionState assigns incrementing ids" {
    const allocator = std.testing.allocator;
    next_session_id.store(0, .seq_cst);
    const theme = colors_mod.Theme.default();

    const size = pty_mod.Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    const notify_sock: [:0]const u8 = "sock";

    var first = try SessionState.init(allocator, std.testing.io, 0, "/bin/zsh", size, notify_sock, theme, null);
    defer first.deinit(allocator);
    first.assignNewSessionId();
    try std.testing.expectEqual(@as(usize, 0), first.id);
    try std.testing.expectEqualStrings("0", std.mem.sliceTo(first.session_id_z[0..], 0));

    var second = try SessionState.init(allocator, std.testing.io, 1, "/bin/zsh", size, notify_sock, theme, null);
    defer second.deinit(allocator);
    second.assignNewSessionId();
    try std.testing.expectEqual(@as(usize, 1), second.id);
    try std.testing.expectEqualStrings("1", std.mem.sliceTo(second.session_id_z[0..], 0));
}

test "checkAlive skips waitpid polling when a process watcher owns exit detection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const theme = colors_mod.Theme.default();
    const size = pty_mod.Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    const notify_sock: [:0]const u8 = "sock";

    const pid = try posix_util.fork();
    if (pid == 0) {
        std.c._exit(0);
    }
    defer _ = std.c.waitpid(pid, null, 0);
    // Give the forked child a moment to exit and become reapable.
    clock.sleepNanos(io, 50 * std.time.ns_per_ms);

    var pipe_fds: [2]std.posix.fd_t = undefined;
    try posix_util.pipe(&pipe_fds);
    // pty.deinit() only closes the master fd; close the slave ourselves.
    defer _ = std.c.close(pipe_fds[0]);

    var session = try SessionState.init(allocator, io, 0, "/bin/zsh", size, notify_sock, theme, null);
    // Closes pipe_fds[1] (master) via shell.deinit() -> pty.deinit().
    defer session.deinit(allocator);

    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.shell = shell_mod.Shell{
        .io = io,
        .pty = .{ .master = pipe_fds[1], .slave = pipe_fds[0] },
        .child_pid = pid,
    };

    session.process_watcher = try xev.Process.init(pid);
    session.checkAlive();
    try std.testing.expect(!session.dead);
    try std.testing.expectEqual(@as(u64, 1), session.render_epoch);

    session.process_watcher.?.deinit();
    session.process_watcher = null;

    session.checkAlive();
    try std.testing.expect(session.dead);
    try std.testing.expectEqual(@as(u64, 2), session.render_epoch);

    // Prevent teardown from re-killing/re-reaping the already-exited child.
    session.spawned = false;
    if (session.shell) |*shell| shell.child_pid = -1;
}

test "despawn keeps active wait context alive until callback reclaims it" {
    const allocator = std.testing.allocator;
    const theme = colors_mod.Theme.default();
    const size = pty_mod.Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    const notify_sock: [:0]const u8 = "sock";

    var session = try SessionState.init(allocator, std.testing.io, 0, "/bin/zsh", size, notify_sock, theme, null);
    defer session.deinit(allocator);

    const wait_ctx = try allocator.create(SessionState.WaitContext);
    wait_ctx.* = .{
        .session = &session,
        .generation = 0,
        .pid = 1,
        .completion = .{},
    };
    wait_ctx.completion.flags.state = @fromBackingInt(@intCast(1));

    session.process_wait_ctx = wait_ctx;
    session.despawn(allocator);
    try std.testing.expect(session.process_wait_ctx == null);

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var completion: xev.Completion = .{};
    const action = SessionState.processExitCallback(wait_ctx, &loop, &completion, 0);
    try std.testing.expectEqual(xev.CallbackAction.disarm, action);
}

test "resetForRespawn clears the display name and agent metadata" {
    const allocator = std.testing.allocator;
    const theme = colors_mod.Theme.default();
    const size = pty_mod.Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    const notify_sock: [:0]const u8 = "sock";

    var session = try SessionState.init(allocator, std.testing.io, 0, "/bin/zsh", size, notify_sock, theme, null);
    defer session.deinit(allocator);

    session.display_name = try allocator.dupe(u8, "Reviewer");
    session.agent_kind = .codex;
    session.agent_session_id = try allocator.dupe(u8, "sid-42");
    session.agent_metadata_captured = true;

    session.resetForRespawn();

    try std.testing.expect(session.display_name == null);
    try std.testing.expect(session.agent_kind == null);
    try std.testing.expect(session.agent_session_id == null);
    try std.testing.expect(!session.agent_metadata_captured);
}

fn makeNonBlocking(fd: posix.fd_t) MakeNonBlockingError!void {
    const flags = try posix_util.fcntl(fd, posix.F.GETFL, 0);
    var o_flags: posix.O = @bitCast(@as(u32, @intCast(flags)));
    o_flags.NONBLOCK = true;
    _ = try posix_util.fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(o_flags)));
}

fn maybeShrinkPendingWrite(buf: *std.ArrayList(u8), allocator: std.mem.Allocator) void {
    if (buf.items.len == 0 and buf.capacity > pending_write_shrink_threshold) {
        buf.shrinkAndFree(allocator, 0);
    }
}

test "resetForRespawn gives the replacement session an empty mailbox" {
    const allocator = std.testing.allocator;
    var session = try SessionState.init(allocator, std.testing.io, 0, "/bin/zsh", .{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    }, "sock", colors_mod.Theme.default(), null);
    defer session.deinit(allocator);
    _ = try session.mailbox.send(allocator, null, "previous session");
    session.resetForRespawn();
    try std.testing.expectEqual(@as(usize, 0), session.mailbox.messages.items.len);
    try std.testing.expectEqual(@as(u64, 1), try session.mailbox.send(allocator, null, "new session"));
}

test "pending write shrinks when empty and over threshold" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.ensureTotalCapacity(allocator, pending_write_shrink_threshold + 10);
    buf.items.len = pending_write_shrink_threshold + 10;
    buf.clearRetainingCapacity();

    const before = buf.capacity;
    try std.testing.expect(before > pending_write_shrink_threshold);

    maybeShrinkPendingWrite(&buf, allocator);
    try std.testing.expect(buf.capacity <= pending_write_shrink_threshold);
}

test "shouldProcessOutput drains dead sessions only during quit capture" {
    try std.testing.expect(!SessionState.shouldProcessOutput(false, false, false));
    try std.testing.expect(!SessionState.shouldProcessOutput(false, true, false));
    try std.testing.expect(SessionState.shouldProcessOutput(true, false, false));
    try std.testing.expect(!SessionState.shouldProcessOutput(true, true, false));
    try std.testing.expect(SessionState.shouldProcessOutput(true, true, true));
}

test "shouldContinueDraining stops once the byte budget is reached" {
    try std.testing.expect(SessionState.shouldContinueDraining(0, 1024));
    try std.testing.expect(SessionState.shouldContinueDraining(1023, 1024));
    try std.testing.expect(!SessionState.shouldContinueDraining(1024, 1024));
    try std.testing.expect(!SessionState.shouldContinueDraining(2048, 1024));
    try std.testing.expect(!SessionState.shouldContinueDraining(0, 0));
}

test "cappedReadLen limits the final read to the remaining byte budget" {
    try std.testing.expectEqual(@as(usize, 512), SessionState.cappedReadLen(512, 0, 1024));
    try std.testing.expectEqual(@as(usize, 512), SessionState.cappedReadLen(512, 512, 1024));
    try std.testing.expectEqual(@as(usize, 100), SessionState.cappedReadLen(512, 924, 1024));
    try std.testing.expectEqual(@as(usize, 1), SessionState.cappedReadLen(512, 1023, 1024));
}

test "processOutput consumes a chunked 2026-wrapped frame from the ring buffer in one call" {
    const allocator = std.testing.allocator;
    const size = pty_mod.Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    const notify_sock: [:0]const u8 = "sock";

    var session = try SessionState.init(allocator, std.testing.io, 0, "/bin/zsh", size, notify_sock, colors_mod.Theme.default(), null);
    defer session.deinit(allocator);

    var pipe_fds: [2]std.posix.fd_t = undefined;
    try posix_util.pipe(&pipe_fds);
    defer _ = std.c.close(pipe_fds[1]);
    try makeNonBlocking(pipe_fds[0]);

    session.shell = .{
        .io = session.io,
        .pty = .{ .master = pipe_fds[0], .slave = pipe_fds[1] },
        .child_pid = 0,
    };
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    if (session.terminal) |*terminal| {
        if (session.shell) |*shell| {
            session.stream = vt_stream.initStream(allocator, terminal, shell);
        } else return error.TestUnexpectedResult;
    } else return error.TestUnexpectedResult;
    session.pty_buffer = try pty_reader_mod.PtyOutputBuffer.create(allocator, session.io);
    session.spawned = true;
    session.dead = true;
    session.quit_capture_active = true;

    _ = try posix_util.write(pipe_fds[1], "\x1b[?2026h\x1b[H");
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        _ = try posix_util.write(pipe_fds[1], "chunk-of-a-frame ");
    }
    _ = try posix_util.write(pipe_fds[1], "\x1b[?2026l");

    try std.testing.expectEqual(
        pty_reader_mod.PumpOutcome.progressed,
        session.pty_buffer.?.pumpFd(pipe_fds[0]),
    );
    try session.processOutput();

    if (session.terminal) |*terminal| {
        try std.testing.expect(!terminal.modes.get(.synchronized_output));
    } else return error.TestUnexpectedResult;

    if (session.stream) |*stream| {
        stream.handler.readonly.semantic_failure = true;
    } else return error.TestUnexpectedResult;
    _ = try posix_util.write(pipe_fds[1], "x");
    try std.testing.expectEqual(
        pty_reader_mod.PumpOutcome.progressed,
        session.pty_buffer.?.pumpFd(pipe_fds[0]),
    );
    try std.testing.expectError(error.VtSemanticFailure, session.processOutput());
}

test "failAndTerminate marks dead, bumps render epoch, and drops pending writes" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.shell = null;
    session.spawned = false;
    session.dead = false;
    session.render_epoch = 4;
    session.allocator = allocator;
    session.pending_write = .empty;
    try session.pending_write.appendSlice(allocator, "queued");
    defer session.pending_write.deinit(allocator);

    session.failAndTerminate();

    try std.testing.expect(session.dead);
    try std.testing.expectEqual(@as(u64, 5), session.render_epoch);
    try std.testing.expectEqual(@as(usize, 0), session.pending_write.items.len);
    try std.testing.expectEqual(@as(usize, 0), session.pending_write.capacity);
}

test "AgentKind.fromComm recognises known agent names" {
    try std.testing.expectEqual(AgentKind.claude, AgentKind.fromComm("claude").?);
    try std.testing.expectEqual(AgentKind.codex, AgentKind.fromComm("codex").?);
    try std.testing.expectEqual(AgentKind.gemini, AgentKind.fromComm("gemini").?);
    try std.testing.expect(AgentKind.fromComm("node") == null);
    try std.testing.expect(AgentKind.fromComm("") == null);
    try std.testing.expect(AgentKind.fromComm("python") == null);
}

test "AgentKind.fromString round-trips through name()" {
    inline for (.{ AgentKind.claude, AgentKind.codex, AgentKind.gemini }) |kind| {
        const s = kind.name();
        try std.testing.expectEqual(kind, AgentKind.fromString(s).?);
    }
}

test "AgentKind.fromPath matches complete components only" {
    try std.testing.expectEqual(AgentKind.claude, AgentKind.fromPath("/Users/me/.local/share/claude/versions/2.1.50").?);
    try std.testing.expectEqual(AgentKind.codex, AgentKind.fromPath("/opt/tools/codex/bin/cli").?);
    try std.testing.expectEqual(AgentKind.gemini, AgentKind.fromPath("/usr/local/gemini/run").?);
    try std.testing.expect(AgentKind.fromPath("/Users/claudette/bin/python") == null);
    try std.testing.expect(AgentKind.fromPath("/opt/codex-unrelated/node") == null);
    try std.testing.expect(AgentKind.fromPath("/usr/local/gemini-proxy/server") == null);
}

test "AgentKind.exitControlSequence uses double ctrl-c for all agents" {
    try std.testing.expectEqualStrings("\x03\x03", AgentKind.claude.exitControlSequence());
    try std.testing.expectEqualStrings("\x03\x03", AgentKind.codex.exitControlSequence());
    try std.testing.expectEqualStrings("\x03\x03", AgentKind.gemini.exitControlSequence());
}

test "parseArgv matches agent name in argv[1] (Node.js wrapper)" {
    // Layout: [argc i32][exec_path\0][argv0\0][argv1\0]
    const build = struct {
        fn blob(argc: i32, exec: []const u8, argv0: []const u8, argv1: []const u8) [512]u8 {
            var buf: [512]u8 = @splat(0);
            std.mem.writeInt(i32, buf[0..4], argc, .little);
            var pos: usize = 4;
            @memcpy(buf[pos..][0..exec.len], exec);
            pos += exec.len;
            pos += 1; // null after exec_path
            @memcpy(buf[pos..][0..argv0.len], argv0);
            pos += argv0.len;
            pos += 1; // null after argv0
            @memcpy(buf[pos..][0..argv1.len], argv1);
            return buf;
        }
    };

    const claude_blob = build.blob(3, "/usr/local/bin/node", "node", "/usr/local/lib/node_modules/@anthropic/claude/bin/claude");
    try std.testing.expectEqual(AgentKind.claude, parseArgv(&claude_blob, claude_blob.len).?);

    const codex_blob = build.blob(2, "/usr/local/bin/node", "node", "/home/user/.npm/bin/codex");
    try std.testing.expectEqual(AgentKind.codex, parseArgv(&codex_blob, codex_blob.len).?);

    const gemini_blob = build.blob(2, "/usr/local/bin/node", "node", "/usr/local/bin/gemini-cli");
    try std.testing.expectEqual(AgentKind.gemini, parseArgv(&gemini_blob, gemini_blob.len).?);

    const unknown_blob = build.blob(2, "/usr/local/bin/node", "node", "/usr/local/bin/some-other-tool");
    try std.testing.expect(parseArgv(&unknown_blob, unknown_blob.len) == null);

    const no_argv1_blob = build.blob(1, "/usr/local/bin/node", "node", "");
    try std.testing.expect(parseArgv(&no_argv1_blob, no_argv1_blob.len) == null);
}

test "parseArgv matches agent name in exec_path (bundled runtime)" {
    // Covers bundled CLIs whose p_comm is a version string (e.g. "2.1.50") and the
    // agent name only appears in the full executable path, not in argv[1].
    const build = struct {
        fn blob(argc: i32, exec: []const u8, argv0: []const u8) [512]u8 {
            var buf: [512]u8 = @splat(0);
            std.mem.writeInt(i32, buf[0..4], argc, .little);
            var pos: usize = 4;
            @memcpy(buf[pos..][0..exec.len], exec);
            pos += exec.len;
            pos += 1;
            @memcpy(buf[pos..][0..argv0.len], argv0);
            return buf;
        }
    };

    const claude_bundled = build.blob(1, "/Users/me/.local/share/claude/2.1.50", "2.1.50");
    try std.testing.expectEqual(AgentKind.claude, parseArgv(&claude_bundled, claude_bundled.len).?);

    const codex_bundled = build.blob(1, "/Users/me/.npm-global/lib/node_modules/codex/dist/cli", "cli");
    try std.testing.expectEqual(AgentKind.codex, parseArgv(&codex_bundled, codex_bundled.len).?);

    const gemini_bundled = build.blob(1, "/Users/me/.local/bin/gemini", "gemini");
    try std.testing.expectEqual(AgentKind.gemini, parseArgv(&gemini_bundled, gemini_bundled.len).?);

    const unknown_bundled = build.blob(1, "/usr/local/bin/python3", "python3");
    try std.testing.expect(parseArgv(&unknown_bundled, unknown_bundled.len) == null);
}

/// Pure parsing logic for KERN_PROCARGS2 blobs, extracted for testability.
/// Checks exec_path first (covers bundled runtimes whose binary path names the agent),
/// then argv[1] (covers Node.js wrappers where the script path names the agent).
fn parseArgv(buf: []const u8, size: usize) ?AgentKind {
    if (size < 4) return null;
    const argc = std.mem.readInt(i32, buf[0..4], .little);
    log.debug("parseArgv: argc={d} size={d} buf[4..12]={any}", .{ argc, size, buf[4..@min(12, size)] });

    var pos: usize = 4;

    // exec_path: full path to the executable
    const exec_start = pos;
    while (pos < size and buf[pos] != 0) : (pos += 1) {}
    const exec_path = buf[exec_start..pos];
    if (pos >= size) return null;
    pos += 1;

    log.debug("parseArgv: exec_path={s}", .{exec_path});

    if (std.mem.indexOf(u8, exec_path, "claude") != null) return .claude;
    if (std.mem.indexOf(u8, exec_path, "codex") != null) return .codex;
    if (std.mem.indexOf(u8, exec_path, "gemini") != null) return .gemini;

    if (argc < 2) return null;

    // skip padding nulls after exec_path
    while (pos < size and buf[pos] == 0) : (pos += 1) {}
    // skip argv[0] (process name)
    while (pos < size and buf[pos] != 0) : (pos += 1) {}
    if (pos >= size) return null;
    pos += 1;
    if (pos >= size) return null;

    // argv[1]: script path for Node.js wrappers
    const argv1_start = pos;
    while (pos < size and buf[pos] != 0) : (pos += 1) {}
    const argv1 = buf[argv1_start..pos];

    log.debug("parseArgv: argv[1]={s}", .{argv1});

    if (std.mem.indexOf(u8, argv1, "claude") != null) return .claude;
    if (std.mem.indexOf(u8, argv1, "codex") != null) return .codex;
    if (std.mem.indexOf(u8, argv1, "gemini") != null) return .gemini;
    return null;
}

test "scanOsc1Agent finds known icon with BEL terminator" {
    const data = [_]u8{
        'x',  'x',
        0x1b, ']',
        '1',  ';',
        'c',  'o',
        'd',  'e',
        'x',  0x07,
        'y',
    };
    try std.testing.expectEqual(AgentKind.codex, scanOsc1Agent(&data).?);
}

test "scanOsc1Agent finds known icon with ST terminator" {
    const data = [_]u8{
        0x1b, ']', '1', ';', 'g', 'e', 'm', 'i', 'n', 'i', 0x1b, '\\',
    };
    try std.testing.expectEqual(AgentKind.gemini, scanOsc1Agent(&data).?);
}

test "scanOsc1Agent returns first matching known icon" {
    const data = [_]u8{
        0x1b, ']', '1', ';', 'u', 'n', 'k', 'n', 'o',  'w', 'n',  0x07,
        0x1b, ']', '1', ';', 'c', 'l', 'a', 'u', 'd',  'e', 0x07, 0x1b,
        ']',  '1', ';', 'c', 'o', 'd', 'e', 'x', 0x07,
    };
    try std.testing.expectEqual(AgentKind.claude, scanOsc1Agent(&data).?);
}

test "scanOsc1Agent returns null for unknown icon name" {
    const data = [_]u8{
        0x1b, ']', '1', ';', 'r', 'a', 'n', 'd', 'o', 'm', 0x07,
    };
    try std.testing.expect(scanOsc1Agent(&data) == null);
}

test "scanOsc1Agent handles malformed and incomplete sequences" {
    const data = [_]u8{
        0x1b, ']', '1', ';', 'n', 'o', 't', // incomplete
        0x1b, ']', '2', ';', 'c', 'o', 'd', 'e', 'x', 0x07, // wrong OSC selector
        0x1b, ']', '1', ';', 'x', 0x1b, '\\', // unknown icon with ST
    };
    try std.testing.expect(scanOsc1Agent(&data) == null);
}

test "commNamesShell compares the executable name, truncated like p_comm" {
    try std.testing.expect(commNamesShell("zsh", "/bin/zsh"));
    try std.testing.expect(commNamesShell("zsh", "/opt/homebrew/bin/zsh"));
    try std.testing.expect(!commNamesShell("claude", "/bin/zsh"));
    try std.testing.expect(!commNamesShell("zsh", "/bin/bash"));
    try std.testing.expect(commNamesShell("a-very-long-shel", "/usr/bin/a-very-long-shell-name"));
}

test "a program that replaced the shell through exec counts as a foreground process" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const size = pty_mod.Winsize{ .ws_row = 24, .ws_col = 80, .ws_xpixel = 0, .ws_ypixel = 0 };
    var session = try SessionState.init(allocator, std.testing.io, 0, "/bin/sh", size, "sock", colors_mod.Theme.default(), null);
    defer session.deinit(allocator);
    try session.ensureSpawned();
    const shell = session.shell orelse return error.TestUnexpectedResult;
    const shell_pid = shell.child_pid;

    // The tty buffers the line until the login shell finishes its startup files.
    const exec_line = "exec sleep 30\n";
    try std.testing.expectEqual(@as(isize, exec_line.len), std.c.write(shell.pty.master, exec_line.ptr, exec_line.len));
    try waitForProcessName(shell_pid, "sleep");

    try std.testing.expectEqual(@as(?posix.pid_t, shell_pid), session.foregroundPgrp());
    try std.testing.expect(session.hasForegroundProcess());
}

fn waitForProcessName(pid: posix.pid_t, name: []const u8) !void {
    var attempts: usize = 0;
    while (attempts < 400) : (attempts += 1) {
        var buf: [32]u8 = undefined;
        if (readProcessComm(pid, &buf)) |comm| {
            if (std.mem.eql(u8, comm, name)) return;
        }
        clock.sleepNanos(std.testing.io, 25 * std.time.ns_per_ms);
    }
    return error.TestUnexpectedResult;
}
