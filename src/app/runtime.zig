// Main application entry: wires SDL3 rendering, ghostty-vt terminals, PTY-backed
// shells, and the grid/animation system that drives the 3×3 terminal wall UI.
const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const posix = std.posix;
const clock = @import("../clock.zig");
const env = @import("../env.zig");
const proc = @import("../proc.zig");
const app_state = @import("app_state.zig");
const frame_schedule = @import("frame_schedule.zig");
const grid_layout = @import("grid_layout.zig");
const grid_nav = @import("grid_nav.zig");
const input_keys = @import("input_keys.zig");
const input_text = @import("input_text.zig");
const layout = @import("layout.zig");
const terminal_actions = @import("terminal_actions.zig");
const ui_host = @import("ui_host.zig");
const worktree = @import("worktree.zig");
const control = @import("control.zig");
const agent_state = @import("agent_state.zig");
const agent_control = @import("agent_control.zig");
const posix_util = @import("../posix_util.zig");
const notify = @import("../session/notify.zig");
const pty_reader = @import("../session/pty_reader.zig");
const wake_pipe = @import("../wake_pipe.zig");
const session_state = @import("../session/state.zig");
const view_state = @import("../ui/session_view_state.zig");
const platform = @import("../platform/sdl.zig");
const macos_input = @import("../platform/macos_input_source.zig");
const sdl_mouse_workaround = @import("../platform/sdl_mouse_workaround.zig");
const input = @import("../input/mapper.zig");
const renderer_mod = @import("../render/renderer.zig");
const pty_mod = @import("../pty.zig");
const font_mod = @import("../font.zig");
const font_paths_mod = @import("../font_paths.zig");
const config_mod = @import("../config.zig");
const logging_mod = @import("../logging.zig");
const colors_mod = @import("../colors.zig");
const ui_mod = @import("../ui/mod.zig");
const ui_types = @import("../ui/types.zig");
const font_cache_mod = @import("../font_cache.zig");
const c = @import("../c.zig");
const dpi = @import("../dpi.zig");
const metrics_mod = @import("../metrics.zig");
const open_url = @import("../os/open.zig");
const terminal_history = @import("terminal_history.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.runtime);
extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;

const initial_window_width = 1200;
const initial_window_height = 900;
const default_font_size: c_int = 14;
const min_font_size: c_int = control.min_font_size;
const max_font_size: c_int = control.max_font_size;
const font_step: c_int = 1;
const ui_font_size: c_int = 18;
const foreground_process_cache_ms: i64 = 150;
const Rect = app_state.Rect;
const AnimationState = app_state.AnimationState;
const NotificationQueue = notify.NotificationQueue;
const ControlQueue = control.RequestQueue;
const SessionState = session_state.SessionState;
const SessionViewState = view_state.SessionViewState;
const GridLayout = grid_layout.GridLayout;
const SessionMove = grid_layout.SessionMove;

const PendingSessionSendKind = enum {
    selection_agent,
    diff_comments,
};

const PendingSessionSend = struct {
    session_id: usize,
    text: []const u8,
    expected_agent: session_state.AgentKind,
    deadline_ms: i64,
    kind: PendingSessionSendKind,
    review: ?struct {
        overlay: *ui_mod.diff_overlay.DiffOverlayComponent,
        id: u64,
    } = null,
};

const pending_session_send_timeout_ms: i64 = 10_000;

const SpawnSessionContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sessions: []const *SessionState,
    grid: *GridLayout,
    anim_state: *AnimationState,
    session_interaction_component: *ui_mod.SessionInteractionComponent,
    loop: *xev.Loop,
    animations_enabled: bool,
    now: i64,
    render_width: c_int,
    render_height: c_int,
    ui_scale: f32,
    font: *font_mod.Font,
    grid_font_scale: f32,
    full_cols: *u16,
    full_rows: *u16,
    cell_width_pixels: *c_int,
    cell_height_pixels: *c_int,
    agent_board: *agent_state.Board,
    /// This app's control instance id, reported with every session reference.
    instance_id: []const u8,
};

const ForegroundProcessCache = struct {
    session_idx: ?usize = null,
    last_check_ms: i64 = 0,
    value: bool = false,

    fn get(self: *ForegroundProcessCache, now_ms: i64, focused_session: usize, sessions: []const *SessionState) bool {
        if (self.session_idx != focused_session) {
            self.session_idx = focused_session;
            self.last_check_ms = 0;
        }
        if (self.last_check_ms == 0 or now_ms < self.last_check_ms or
            now_ms - self.last_check_ms >= foreground_process_cache_ms)
        {
            self.value = sessions[focused_session].hasForegroundProcess();
            self.last_check_ms = now_ms;
        }
        return self.value;
    }
};

fn countForegroundProcesses(sessions: []const *SessionState) usize {
    var total: usize = 0;
    for (sessions) |session| {
        if (session.hasForegroundProcess()) {
            total += 1;
        }
    }
    return total;
}

fn countSpawnedSessions(sessions: []const *SessionState) usize {
    var count: usize = 0;
    for (sessions) |session| {
        if (session.spawned) count += 1;
    }
    return count;
}

/// Rendering is suppressed while the window is fully occluded: macOS stops
/// compositing covered windows and `CAMetalLayer` stops handing out
/// drawables, so any render attempt blocks the main thread for the full
/// ~1s `nextDrawable` timeout — freezing input handling and PTY processing
/// with it. PTY output keeps being consumed while occluded; the
/// `SDL_EVENT_WINDOW_EXPOSED` event that fires on un-covering counts as a
/// processed event and triggers an immediate repaint.
fn shouldRenderFrame(window_occluded: bool, wants_render: bool) bool {
    return wants_render and !window_occluded;
}

/// Waits for the next frame using the same interruptible SDL wait mechanism
/// for both idle and active pacing, so a key press or PTY-watcher wake event
/// during active-frame pacing is observed immediately instead of waiting out
/// a fixed, uninterruptible sleep.
fn waitForNextFrame(timeout_ms: ?c_int) ?c.SDL_Event {
    return platform.waitEventTimeout(timeout_ms orelse return null);
}

fn writeRuntimeEvent(message: []const u8, event_name: []const u8, extra_data: []const u8) void {
    logging_mod.writeEvent("runtime", message, event_name, extra_data) catch |err| {
        log.warn("failed to write runtime event {s}: {}", .{ event_name, err });
    };
}

fn agentLabel(session: *const SessionState) []const u8 {
    if (session.agent_icon) |kind| return kind.name();
    return "none";
}

/// Log a structured `session_failed` event plus a human-readable error line
/// when a session is terminated due to an unrecoverable runtime error. The
/// `source` argument names the failing call site (e.g. `process_output`) and
/// becomes the `source=` field on the event so a future investigation can
/// grep `event=session_failed source=process_output` and find every instance.
fn reportSessionFailure(session: *const SessionState, err: anyerror, source: []const u8) void {
    const agent = agentLabel(session);
    const cwd = session.cwd_path orelse "<unknown>";
    log.err(
        "session {d}: {s} failed, marking session dead: {} (agent={s} cwd={s})",
        .{ session.id, source, err, agent, cwd },
    );
    var extra_buf: [192]u8 = undefined;
    const extra = std.fmt.bufPrint(&extra_buf, "session={d} agent={s} error={s} source={s}", .{
        session.id, agent, @errorName(err), source,
    }) catch |fmt_err| {
        log.warn("failed to format session_failed event payload: {}", .{fmt_err});
        return;
    };
    writeRuntimeEvent("session terminated after unrecoverable error", "session_failed", extra);
}

fn emitViewModeTransitionEvents(
    previous_mode: app_state.ViewMode,
    next_mode: app_state.ViewMode,
    focused_session: usize,
    spawned_count: usize,
) void {
    if (previous_mode == next_mode) return;

    var extra_buf: [160]u8 = undefined;
    const extra_data = std.fmt.bufPrint(&extra_buf, "from={s} to={s} focused_session={d} spawned_count={d}", .{
        @tagName(previous_mode),
        @tagName(next_mode),
        focused_session,
        spawned_count,
    }) catch |err| {
        log.warn("failed to format runtime view event payload: {}", .{err});
        return;
    };

    if (previous_mode == .Grid and next_mode != .Grid) {
        writeRuntimeEvent("exiting grid view", "view_exit_grid", extra_data);
    }
    if (next_mode == .Grid and previous_mode != .Grid) {
        writeRuntimeEvent("entered grid view", "view_enter_grid", extra_data);
    }
    if (previous_mode == .Full and next_mode != .Full) {
        writeRuntimeEvent("exiting full view", "view_exit_full", extra_data);
    }
    if (next_mode == .Full and previous_mode != .Full) {
        writeRuntimeEvent("entered full view", "view_enter_full", extra_data);
    }
}

fn optionalStringEql(lhs: ?[]const u8, rhs: ?[]const u8) bool {
    if (lhs == null and rhs == null) return true;
    if (lhs == null or rhs == null) return false;
    return std.mem.eql(u8, lhs.?, rhs.?);
}

fn persistedAgentType(session: *const SessionState) ?[]const u8 {
    if (!session.agent_metadata_captured) return null;
    if (session.agent_kind == null or session.agent_session_id == null) return null;
    return session.agent_kind.?.name();
}

fn persistedAgentSessionId(session: *const SessionState, agent_type: ?[]const u8) ?[]const u8 {
    if (agent_type == null) return null;
    return session.agent_session_id;
}

fn seedSessionAgentMetadataFromEntry(
    session: *SessionState,
    entry: config_mod.Persistence.TerminalEntry,
    allocator: std.mem.Allocator,
) void {
    const agent_type_str = entry.agent_type orelse return;
    const session_id = entry.agent_session_id orelse return;
    if (session_id.len == 0) return;
    const agent_kind = session_state.AgentKind.fromString(agent_type_str) orelse return;

    session.agent_kind = agent_kind;
    if (session.agent_session_id) |sid| {
        allocator.free(sid);
        session.agent_session_id = null;
    }
    session.agent_session_id = allocator.dupe(u8, session_id) catch |err| {
        log.warn("failed to seed agent session id for restored session {d}: {}", .{ session.slot_index, err });
        return;
    };
    session.agent_metadata_captured = false;
}

fn terminalEntriesMatchSessions(
    persistence: *const config_mod.Persistence,
    sessions: []const *SessionState,
) bool {
    var entry_idx: usize = 0;
    for (sessions) |session| {
        if (!session.spawned or session.dead) continue;
        const path = session.cwd_path orelse continue;
        if (path.len == 0) continue;

        if (entry_idx >= persistence.terminal_entries.items.len) return false;
        const entry = persistence.terminal_entries.items[entry_idx];
        const agent_type = persistedAgentType(session);
        const agent_session_id = persistedAgentSessionId(session, agent_type);

        if (!std.mem.eql(u8, entry.path, path)) return false;
        if (!optionalStringEql(entry.agent_type, agent_type)) return false;
        if (!optionalStringEql(entry.agent_session_id, agent_session_id)) return false;

        entry_idx += 1;
    }
    return entry_idx == persistence.terminal_entries.items.len;
}

fn syncPersistenceTerminalEntriesFromSessions(
    persistence: *config_mod.Persistence,
    sessions: []const *SessionState,
    allocator: std.mem.Allocator,
) !bool {
    if (terminalEntriesMatchSessions(persistence, sessions)) return false;

    persistence.clearTerminalEntries(allocator);
    for (sessions) |session| {
        if (!session.spawned or session.dead) continue;
        const path = session.cwd_path orelse continue;
        if (path.len == 0) continue;

        const agent_type = persistedAgentType(session);
        const agent_session_id = persistedAgentSessionId(session, agent_type);
        try persistence.appendTerminalEntry(allocator, path, agent_type, agent_session_id);
    }
    return true;
}

const persistence_save_debounce_ms: i64 = 500;

/// Marks persistence dirty and records when it first became dirty.
/// `dirty_since_ms` is only set on the false->true transition, so repeated
/// calls during a burst of events (e.g. every tick of a window drag) keep the
/// oldest timestamp rather than pushing the debounce window forward. This
/// guarantees a save happens within `persistence_save_debounce_ms` of the
/// first change even under continuous activity.
fn markPersistenceDirty(dirty: *bool, dirty_since_ms: *i64, now_ms: i64) void {
    if (dirty.*) return;
    dirty.* = true;
    dirty_since_ms.* = now_ms;
}

/// Pure debounce decision: a dirty persistence state is due for saving once
/// it has been dirty for at least `persistence_save_debounce_ms`. Guards
/// against a backwards clock jump stalling the save indefinitely.
fn shouldSavePersistenceNow(dirty: bool, dirty_since_ms: i64, now_ms: i64) bool {
    if (!dirty) return false;
    if (now_ms < dirty_since_ms) return true;
    return now_ms - dirty_since_ms >= persistence_save_debounce_ms;
}

fn savePersistenceIfDirty(
    persistence: *config_mod.Persistence,
    allocator: std.mem.Allocator,
    io: std.Io,
    dirty: *bool,
    dirty_since_ms: *i64,
    now_ms: i64,
) void {
    if (!shouldSavePersistenceNow(dirty.*, dirty_since_ms.*, now_ms)) return;
    persistence.save(allocator, io) catch |err| {
        std.debug.print("Failed to save persistence: {}\n", .{err});
        return;
    };
    dirty.* = false;
    dirty_since_ms.* = 0;
}

fn nextTimerDeadlineNs(
    now_ms: i64,
    persistence_dirty: bool,
    persistence_dirty_since_ms: i64,
    sessions: []const *SessionState,
    pending_sends: []const PendingSessionSend,
) ?i128 {
    var deadline_ms: ?i64 = null;
    if (persistence_dirty) {
        deadline_ms = persistence_dirty_since_ms + persistence_save_debounce_ms;
    }
    for (sessions) |session| {
        if (session.synchronizedOutputActive()) {
            const next = now_ms + session_state.synchronized_output_quiet_ms;
            deadline_ms = if (deadline_ms) |d| @min(d, next) else next;
        }
    }
    for (pending_sends) |send| {
        deadline_ms = if (deadline_ms) |d| @min(d, send.deadline_ms) else send.deadline_ms;
    }
    const ms = deadline_ms orelse return null;
    return @as(i128, ms) * std.time.ns_per_ms;
}

fn highestSpawnedIndex(sessions: []const *SessionState) ?usize {
    var idx: usize = sessions.len;
    while (idx > 0) {
        idx -= 1;
        if (sessions[idx].spawned) return idx;
    }
    return null;
}

fn adjustedRenderHeightForMode(mode: app_state.ViewMode, render_height: c_int, ui_scale: f32, grid_rows: usize) c_int {
    return switch (mode) {
        .Grid => blk: {
            const cell_height = @divFloor(render_height, @as(c_int, @intCast(grid_rows)));
            const reserved_per_cell: c_int = if (cell_height >= ui_mod.cwd_bar.minCellHeight(ui_scale))
                ui_mod.cwd_bar.reservedHeight(ui_scale)
            else
                0;
            const reserved_total = reserved_per_cell * @as(c_int, @intCast(grid_rows));
            break :blk @max(0, render_height - reserved_total);
        },
        .Collapsing, .GridResizing, .Expanding, .Full, .PanningLeft, .PanningRight, .PanningUp, .PanningDown => render_height,
    };
}

/// Which sessions need full-window cell dimensions for the given view mode.
/// During Panning the previous session is still visible at full size on its way
/// off-screen, so it stays at full size until the pan completes.
fn fullSetForMode(mode: app_state.ViewMode, focused: usize, previous: usize) layout.FullSet {
    return switch (mode) {
        .Grid, .GridResizing => .{},
        .Full, .Expanding, .Collapsing => .{ .primary = focused },
        .PanningLeft, .PanningRight, .PanningUp, .PanningDown => .{ .primary = focused, .secondary = previous },
    };
}

fn applyTerminalLayout(
    sessions: []const *SessionState,
    allocator: std.mem.Allocator,
    font: *font_mod.Font,
    render_width: c_int,
    render_height: c_int,
    ui_scale: f32,
    anim_state: *const AnimationState,
    grid_cols: usize,
    grid_rows: usize,
    grid_font_scale: f32,
    full_cols: *u16,
    full_rows: *u16,
    session_interaction_component: *ui_mod.SessionInteractionComponent,
) void {
    const sizes = computeTerminalSizes(font, render_width, render_height, ui_scale, grid_cols, grid_rows, grid_font_scale);
    full_cols.* = sizes.full.cols;
    full_rows.* = sizes.full.rows;
    const full_set = fullSetForMode(anim_state.mode, anim_state.focused_session, anim_state.previous_session);
    _ = layout.applyTerminalResize(sessions, allocator, sizes, full_set);
    session_interaction_component.hideSelectionMenus();
}

fn applyTerminalLayoutIfSizeChanged(
    sessions: []const *SessionState,
    allocator: std.mem.Allocator,
    font: *font_mod.Font,
    render_width: c_int,
    render_height: c_int,
    ui_scale: f32,
    anim_state: *const AnimationState,
    grid_cols: usize,
    grid_rows: usize,
    grid_font_scale: f32,
    full_cols: *u16,
    full_rows: *u16,
    session_interaction_component: *ui_mod.SessionInteractionComponent,
) bool {
    const sizes = computeTerminalSizes(font, render_width, render_height, ui_scale, grid_cols, grid_rows, grid_font_scale);
    full_cols.* = sizes.full.cols;
    full_rows.* = sizes.full.rows;
    const full_set = fullSetForMode(anim_state.mode, anim_state.focused_session, anim_state.previous_session);
    const changed = layout.applyTerminalResize(sessions, allocator, sizes, full_set);
    if (changed) session_interaction_component.hideSelectionMenus();
    return changed;
}

/// Computes both terminal sizes from the raw render dimensions. grid_size
/// always uses the Grid-mode CWD-bar reservation so unfocused sessions stay at
/// stable dims across view-mode toggles; full_size uses the raw render height.
fn computeTerminalSizes(
    font: *font_mod.Font,
    render_width: c_int,
    render_height: c_int,
    ui_scale: f32,
    grid_cols: usize,
    grid_rows: usize,
    grid_font_scale: f32,
) layout.Sizes {
    const grid_render_height = adjustedRenderHeightForMode(.Grid, render_height, ui_scale, grid_rows);
    return layout.calculateTerminalSizes(font, render_width, grid_render_height, render_height, grid_font_scale, grid_cols, grid_rows, ui_scale);
}

const SessionIndexSnapshot = struct {
    session_id: usize,
    index: usize,
};

/// Collect indices for spawned sessions to preserve their pre-compaction positions.
fn collectSessionIndexSnapshots(
    sessions: []const *SessionState,
    allocator: std.mem.Allocator,
) !std.ArrayList(SessionIndexSnapshot) {
    var snapshots = std.ArrayList(SessionIndexSnapshot).empty;
    for (sessions, 0..) |session, idx| {
        if (session.spawned) {
            try snapshots.append(allocator, .{ .session_id = session.id, .index = idx });
        }
    }
    return snapshots;
}

fn findSnapshotIndex(snapshots: []const SessionIndexSnapshot, session_id: usize) ?usize {
    for (snapshots) |snapshot| {
        if (snapshot.session_id == session_id) return snapshot.index;
    }
    return null;
}

const SessionMoves = struct {
    list: std.ArrayList(SessionMove),
    moved: bool,
};

/// Collect session moves using the current indices as both old and new positions.
fn collectSessionMovesCurrent(
    sessions: []const *SessionState,
    allocator: std.mem.Allocator,
) !std.ArrayList(SessionMove) {
    var moves = std.ArrayList(SessionMove).empty;
    for (sessions, 0..) |session, idx| {
        if (session.spawned) {
            try moves.append(allocator, .{ .session_idx = idx, .old_index = idx });
        }
    }
    return moves;
}

/// Collect session moves using snapshot indices as old positions, returning whether any moved.
fn collectSessionMovesFromSnapshots(
    sessions: []const *SessionState,
    snapshots: []const SessionIndexSnapshot,
    allocator: std.mem.Allocator,
) !SessionMoves {
    var moves = std.ArrayList(SessionMove).empty;
    var moved = false;
    for (sessions, 0..) |session, idx| {
        if (!session.spawned) continue;
        const old_index = findSnapshotIndex(snapshots, session.id);
        if (old_index) |old_idx| {
            if (old_idx != idx) moved = true;
        } else {
            moved = true;
        }
        try moves.append(allocator, .{ .session_idx = idx, .old_index = old_index });
    }
    return .{ .list = moves, .moved = moved };
}

fn findNextFreeSlotAfter(
    sessions: []const *SessionState,
    grid_capacity: usize,
    start_idx: usize,
) ?usize {
    if (grid_capacity == 0) return null;

    var offset: usize = 1;
    while (offset <= grid_capacity) : (offset += 1) {
        const idx = (start_idx + offset) % grid_capacity;
        if (idx >= sessions.len) continue;
        if (!sessions[idx].spawned) {
            return idx;
        }
    }
    return null;
}

fn findSessionIndexById(sessions: []const *SessionState, session_id: usize) ?usize {
    for (sessions, 0..) |session, idx| {
        if (session.spawned and session.id == session_id) return idx;
    }
    return null;
}

fn pendingSendLabel(kind: PendingSessionSendKind) []const u8 {
    return switch (kind) {
        .selection_agent => "selection agent context",
        .diff_comments => "diff comments",
    };
}

fn pendingSendNeedsSubmittedPaste(pending: PendingSessionSend) bool {
    return pending.kind == .selection_agent and pending.expected_agent == .codex;
}

fn pendingSendReady(session: *const SessionState, pending: PendingSessionSend) bool {
    return !pendingSendNeedsSubmittedPaste(pending) or terminal_actions.isSubmittedPasteReady(session);
}

fn sendPendingSessionText(
    allocator: std.mem.Allocator,
    session: *SessionState,
    pending: PendingSessionSend,
) !void {
    if (!pendingSendNeedsSubmittedPaste(pending)) return session.sendInput(pending.text);

    const submitted_paste = try terminal_actions.buildSubmittedPaste(allocator, session, pending.text);
    defer allocator.free(submitted_paste);
    try session.sendInput(submitted_paste);
}

fn drainPendingSessionSends(
    allocator: std.mem.Allocator,
    pending_sends: *std.ArrayList(PendingSessionSend),
    sessions: []const *SessionState,
    now: i64,
    ui: *ui_mod.UiRoot,
) void {
    var idx: usize = 0;
    while (idx < pending_sends.items.len) {
        const pending = pending_sends.items[idx];
        const label = pendingSendLabel(pending.kind);
        var delivered = false;
        const session_idx = findSessionIndexById(sessions, pending.session_id);
        if (session_idx == null or sessions[session_idx.?].dead) {
            ui.showToast("The target terminal is no longer available", now);
            log.warn("dropping pending {s} for missing session id {d}", .{ label, pending.session_id });
        } else {
            const session = sessions[session_idx.?];
            const confirmed = session.detectForegroundAgent() == pending.expected_agent;
            const ready = pendingSendReady(session, pending);
            if ((!confirmed or !ready) and now < pending.deadline_ms) {
                idx += 1;
                continue;
            }

            if (!confirmed and pending.review != null) {
                ui.showToast("The selected agent did not become ready for the review", now);
            } else if (!ready) {
                ui.showToast("Codex did not become ready for the prompt", now);
            } else {
                if (!confirmed) log.warn("pending {s}: expected agent {s} not confirmed in session id {d} by deadline; sending anyway", .{ label, pending.expected_agent.name(), pending.session_id });
                if (sendPendingSessionText(allocator, session, pending)) {
                    delivered = true;
                } else |err| {
                    log.warn("failed to send pending {s}: {}", .{ label, err });
                    ui.showToast("Could not send the pending agent context", now);
                }
            }
        }

        if (pending.review) |review| review.overlay.finishReviewSend(review.id, delivered, now);
        allocator.free(pending.text);
        _ = pending_sends.orderedRemove(idx);
    }
}

fn compactSessions(
    sessions: []*SessionState,
    views: []SessionViewState,
    render_cache: *renderer_mod.RenderCache,
    anim_state: *AnimationState,
) void {
    const focused_id: ?usize = if (anim_state.focused_session < sessions.len and sessions[anim_state.focused_session].spawned)
        sessions[anim_state.focused_session].id
    else
        null;
    const previous_id: ?usize = if (anim_state.previous_session < sessions.len and sessions[anim_state.previous_session].spawned)
        sessions[anim_state.previous_session].id
    else
        null;

    var write_idx: usize = 0;
    var idx: usize = 0;
    while (idx < sessions.len) : (idx += 1) {
        if (!sessions[idx].spawned) continue;
        if (write_idx != idx) {
            std.mem.swap(*SessionState, &sessions[write_idx], &sessions[idx]);
            std.mem.swap(SessionViewState, &views[write_idx], &views[idx]);
            std.mem.swap(renderer_mod.RenderCache.Entry, &render_cache.entries[write_idx], &render_cache.entries[idx]);
        }
        write_idx += 1;
    }

    for (sessions, 0..) |session, slot_idx| {
        session.slot_index = slot_idx;
    }

    if (focused_id) |id| {
        if (findSessionIndexById(sessions, id)) |new_idx| {
            anim_state.focused_session = new_idx;
        }
    }
    if (previous_id) |id| {
        if (findSessionIndexById(sessions, id)) |new_idx| {
            anim_state.previous_session = new_idx;
        }
    }
}

const WorkingDir = struct {
    cwd_z: ?[:0]const u8,
    buf: ?[]u8,

    fn init(allocator: std.mem.Allocator, cwd_path: ?[]const u8) WorkingDir {
        var buf: ?[]u8 = null;
        const cwd_z: ?[:0]const u8 = if (cwd_path) |path| blk: {
            const owned = allocator.alloc(u8, path.len + 1) catch break :blk null;
            @memcpy(owned[0..path.len], path);
            owned[path.len] = 0;
            buf = owned;
            break :blk owned[0..path.len :0];
        } else null;

        return .{
            .cwd_z = cwd_z,
            .buf = buf,
        };
    }

    fn deinit(self: *WorkingDir, allocator: std.mem.Allocator) void {
        if (self.buf) |buf| allocator.free(buf);
    }
};

const ExternalSpawnPlan = struct {
    slot_index: usize,
    cols: usize,
    rows: usize,
    expands_grid: bool,
};

fn planExternalSpawnSlot(
    sessions: []const *SessionState,
    grid_cols: usize,
    grid_rows: usize,
    focused_session: usize,
    focus: bool,
) ?ExternalSpawnPlan {
    const focused_empty = focused_session < sessions.len and !sessions[focused_session].spawned;
    // A background job must leave even a selected empty tile available for typing.
    const occupied = countSpawnedSessions(sessions) + @intFromBool(!focus and focused_empty);
    if (occupied >= grid_layout.max_terminals) return null;

    const capacity = grid_cols * grid_rows;
    if (occupied >= capacity) {
        const new_dims = GridLayout.calculateDimensions(occupied + 1);
        const new_capacity = new_dims.cols * new_dims.rows;
        if (new_capacity > grid_layout.max_terminals) return null;
        const slot_index = findNextFreeSlotAfter(sessions, new_capacity, focused_session) orelse return null;
        return .{
            .slot_index = slot_index,
            .cols = new_dims.cols,
            .rows = new_dims.rows,
            .expands_grid = true,
        };
    }

    const slot_index = if (focus and focused_empty)
        focused_session
    else
        findNextFreeSlotAfter(sessions, capacity, focused_session) orelse return null;

    return .{
        .slot_index = slot_index,
        .cols = grid_cols,
        .rows = grid_rows,
        .expands_grid = false,
    };
}

fn validateExternalSpawnCwd(io: std.Io, cwd: []const u8) ?control.Failure {
    return validateDirectoryArgument(io, cwd, "cwd must be an absolute directory", "cwd must be an existing directory");
}

fn validateDirectoryArgument(
    io: std.Io,
    path: []const u8,
    comptime not_absolute: []const u8,
    comptime not_found: []const u8,
) ?control.Failure {
    if (!std.fs.path.isAbsolute(path)) {
        return .{ .code = .invalid_cwd, .message = not_absolute };
    }

    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch {
        return .{ .code = .invalid_cwd, .message = not_found };
    };
    dir.close(io);
    return null;
}

fn buildQueuedCommand(allocator: std.mem.Allocator, command: []const u8) ![]u8 {
    if (command.len == 0) return error.EmptyCommand;
    const needs_newline = command[command.len - 1] != '\n';
    const out_len = command.len + @as(usize, if (needs_newline) 1 else 0);
    const out = try allocator.alloc(u8, out_len);
    @memcpy(out[0..command.len], command);
    if (needs_newline) out[out.len - 1] = '\n';
    return out;
}

fn spawnSessionIntoGrid(
    context: *const SpawnSessionContext,
    preferred_session: usize,
    cwd_z: [:0]const u8,
    command_input: ?[]const u8,
    focus: bool,
) !*SessionState {
    const plan = planExternalSpawnSlot(
        context.sessions,
        context.grid.cols,
        context.grid.rows,
        preferred_session,
        focus,
    ) orelse return error.NoFreeSession;

    // A background spawn resizes the grid in place. Entering GridResizing
    // would pull the user out of full view and interrupt grid input.
    const animate_resize = plan.expands_grid and focus and context.animations_enabled;
    var moves = if (animate_resize)
        try collectSessionMovesCurrent(context.sessions, context.allocator)
    else
        std.ArrayList(SessionMove).empty;
    defer moves.deinit(context.allocator);

    const session = context.sessions[plan.slot_index];
    try session.ensureSpawnedWithDir(cwd_z, context.loop);
    errdefer session.despawn(context.allocator);
    if (command_input) |input_bytes| {
        try session.pending_write.appendSlice(context.allocator, input_bytes);
    }

    if (plan.expands_grid) {
        if (animate_resize) {
            context.grid.startResize(
                plan.cols,
                plan.rows,
                context.now,
                context.render_width,
                context.render_height,
                moves.items,
            ) catch |err| {
                log.warn("failed to start grid resize for new session: {}", .{err});
                context.grid.cols = plan.cols;
                context.grid.rows = plan.rows;
            };
            if (context.grid.is_resizing) context.anim_state.mode = .GridResizing;
        } else {
            if (!focus) settleViewTransition(context);
            context.grid.cols = plan.cols;
            context.grid.rows = plan.rows;
        }
    }

    context.session_interaction_component.setStatus(plan.slot_index, .running);
    context.session_interaction_component.setAttention(plan.slot_index, false, context.now);
    context.session_interaction_component.clearSelection(plan.slot_index);
    if (focus) {
        context.session_interaction_component.clearSelection(context.anim_state.focused_session);
        context.anim_state.previous_session = context.anim_state.focused_session;
        context.anim_state.focused_session = plan.slot_index;
    }

    context.cell_width_pixels.* = @divFloor(
        context.render_width,
        @as(c_int, @intCast(context.grid.cols)),
    );
    context.cell_height_pixels.* = @divFloor(
        context.render_height,
        @as(c_int, @intCast(context.grid.rows)),
    );
    applyTerminalLayout(
        context.sessions,
        context.allocator,
        context.font,
        context.render_width,
        context.render_height,
        context.ui_scale,
        context.anim_state,
        context.grid.cols,
        context.grid.rows,
        context.grid_font_scale,
        context.full_cols,
        context.full_rows,
        context.session_interaction_component,
    );

    return session;
}

/// Applies an agent-hook status notification to the agent board, then to the
/// tile. The tile follows the board, so a signal the board ignores (for
/// example `ready` arriving during a compaction mid-turn) leaves the tile
/// alone; the one exception is Claude's idle reminder, which keeps showing
/// that the agent wants attention while the board stays `idle`.
fn applyStatusNotification(
    io: std.Io,
    board: *agent_state.Board,
    interaction: *ui_mod.SessionInteractionComponent,
    sessions: []const *SessionState,
    anim_state: *const AnimationState,
    note: notify.StatusNotification,
    now: i64,
) agent_state.HookOutcome {
    const session_idx = findSessionIndexById(sessions, note.session) orelse return .ignored;
    var outcome: agent_state.HookOutcome = .accepted;
    if (agent_control.hookSignal(note.state)) |signal| {
        outcome = board.applyHook(io, note.session, signal);
        switch (outcome) {
            .accepted, .idle_reminder => {},
            .ignored => return outcome,
        }
    }
    interaction.setStatus(session_idx, note.state);
    const wants_attention = switch (note.state) {
        .awaiting_approval, .done => true,
        else => false,
    };
    const is_focused_full = anim_state.mode == .Full and anim_state.focused_session == session_idx;
    interaction.setAttention(session_idx, if (is_focused_full) false else wants_attention, now);
    std.debug.print("Session {d} (slot {d}) status -> {s}\n", .{ note.session, session_idx, @tagName(note.state) });
    return outcome;
}

/// Wakes the control listener so it re-evaluates parked waits.
fn signalWakePipe(context: ?*anyopaque) void {
    const ctx = context orelse return;
    const pipe: *const wake_pipe.WakePipe = @ptrCast(@alignCast(ctx));
    pipe.signal();
}

fn handleExternalSpawnRequest(
    context: *const SpawnSessionContext,
    request: *control.SpawnRequest,
    completion: *control.Completion,
) void {
    const allocator = context.allocator;
    const io = context.io;
    if (validateExternalSpawnCwd(io, request.cwd)) |failure| {
        completion.complete(io, .{ .failure = failure });
        return;
    }

    const command_input = if (request.command) |command| blk: {
        break :blk buildQueuedCommand(allocator, command) catch |err| {
            log.warn("failed to prepare external spawn command: {}", .{err});
            completion.fail(io, .spawn_failed, "failed to prepare command for the new session");
            return;
        };
    } else null;
    defer if (command_input) |input_bytes| allocator.free(input_bytes);

    const cwd_buf = allocZ(allocator, request.cwd) catch |err| {
        log.warn("failed to allocate external spawn cwd: {}", .{err});
        completion.fail(io, .spawn_failed, "failed to prepare working directory");
        return;
    };
    defer allocator.free(cwd_buf);
    const cwd_z: [:0]const u8 = cwd_buf[0..request.cwd.len :0];

    const session = spawnSessionIntoGrid(context, context.anim_state.focused_session, cwd_z, command_input, request.focus) catch |err| {
        log.warn("external spawn failed for cwd {s}: {}", .{ request.cwd, err });
        const message = if (err == error.NoFreeSession)
            "all Architect terminal slots are in use"
        else
            "failed to spawn terminal session";
        const code: control.ErrorCode = if (err == error.NoFreeSession) .full_grid else .spawn_failed;
        completion.fail(io, code, message);
        return;
    };

    session.display_name = request.display_name;
    request.display_name = null; // Ownership moves from the queued request to the session.

    // Track before replying so a wait issued right after the spawn finds the session.
    context.agent_board.track(allocator, io, session.id) catch |err| {
        log.warn("failed to track spawned session {d}: {}", .{ session.id, err });
    };
    completion.succeed(allocator, io, control.SpawnResult, .{
        .instance_id = context.instance_id,
        .session_id = session.id,
        .slot_index = session.slot_index,
    });
}

/// App state beyond the session grid that control requests read or change.
/// Built once per frame next to `SpawnSessionContext`.
const ControlHost = struct {
    picker: *ui_mod.Picker,
    pending_pick: *?control.PendingRequest,
    ui: *ui_mod.UiRoot,
    diff_overlay: *ui_mod.diff_overlay.DiffOverlayComponent,
    reader_overlay: *ui_mod.reader_overlay.ReaderOverlayComponent,
    story_overlay: *ui_mod.story_overlay.StoryOverlayComponent,
    metrics_overlay: *ui_mod.metrics_overlay.MetricsOverlayComponent,
    metrics_enabled: bool,
    window_focused: bool,
    session_ui_info: []ui_mod.SessionUiInfo,
    theme: *const colors_mod.Theme,
    renderer: *c.SDL_Renderer,
    font_cache: *font_cache_mod.FontCache,
    metrics: ?*metrics_mod.Metrics,
    font_size: *c_int,
    persistence: *config_mod.Persistence,
    persistence_dirty: *bool,
    persistence_dirty_since_ms: *i64,
    /// Set by `quit_app`; the frame loop starts the quit flow after the
    /// request has been answered.
    quit_requested: *bool,
};

fn settledViewMode(mode: app_state.ViewMode) control.ViewMode {
    return switch (mode) {
        .Grid, .Collapsing, .GridResizing => .grid,
        .Full, .Expanding, .PanningLeft, .PanningRight, .PanningUp, .PanningDown => .full,
    };
}

fn isViewTransition(mode: app_state.ViewMode) bool {
    return mode != .Grid and mode != .Full;
}

/// Ends a running view animation at once. A control request that changes the
/// view must be answered in the frame that handles it, so it cannot wait for
/// the animation; it starts from the mode the animation was heading to.
fn settleViewTransition(context: *const SpawnSessionContext) void {
    const anim_state = context.anim_state;
    switch (anim_state.mode) {
        .Grid, .Full => {},
        .Expanding, .PanningLeft, .PanningRight, .PanningUp, .PanningDown => anim_state.mode = .Full,
        .Collapsing => {
            anim_state.mode = .Grid;
            if (anim_state.focused_session < context.sessions.len) {
                context.sessions[anim_state.focused_session].markDirty();
            }
        },
        .GridResizing => {
            context.grid.cancelResize();
            anim_state.mode = .Grid;
            for (context.sessions) |session| session.markDirty();
        },
    }
}

fn gridCellRect(context: *const SpawnSessionContext, slot: usize) Rect {
    const grid_row: c_int = @intCast(slot / context.grid.cols);
    const grid_col: c_int = @intCast(slot % context.grid.cols);
    return .{
        .x = grid_col * context.cell_width_pixels.*,
        .y = grid_row * context.cell_height_pixels.*,
        .w = context.cell_width_pixels.*,
        .h = context.cell_height_pixels.*,
    };
}

/// Moves the keyboard focus to `slot`. In full view this switches the
/// displayed terminal; in grid view it moves the selection.
fn focusSlot(context: *const SpawnSessionContext, slot: usize) void {
    const anim_state = context.anim_state;
    const interaction = context.session_interaction_component;
    const previous = anim_state.focused_session;
    if (previous != slot) {
        interaction.clearSelection(previous);
        interaction.clearSelection(slot);
        anim_state.previous_session = previous;
        anim_state.focused_session = slot;
    }
    if (anim_state.mode == .Full) {
        // The terminal is on screen now, as when the user switches to it.
        interaction.setStatus(slot, .running);
        interaction.setAttention(slot, false, context.now);
    } else if (previous != slot) {
        interaction.triggerNavWave(slot, context.now);
    }
}

const ViewModeError = error{
    /// Grid view shows nothing but the one terminal, so the app stays in full view.
    SingleSession,
    /// The focused grid slot has no terminal to expand.
    EmptySlot,
};

/// Moves between grid and full view the way the keyboard shortcuts do. The
/// view must be settled (see `settleViewTransition`).
fn applyViewMode(context: *const SpawnSessionContext, target: control.ViewMode) ViewModeError!void {
    const anim_state = context.anim_state;
    const full_rect = Rect{ .x = 0, .y = 0, .w = context.render_width, .h = context.render_height };
    switch (target) {
        .full => {
            if (anim_state.mode == .Full) return;
            const slot = anim_state.focused_session;
            if (slot >= context.sessions.len or !context.sessions[slot].spawned) return error.EmptySlot;

            context.session_interaction_component.setStatus(slot, .running);
            context.session_interaction_component.setAttention(slot, false, context.now);
            anim_state.start_time = context.now;
            anim_state.target_rect = full_rect;
            if (context.animations_enabled) {
                anim_state.mode = .Expanding;
                anim_state.start_rect = gridCellRect(context, slot);
            } else {
                anim_state.mode = .Full;
                anim_state.start_rect = full_rect;
                anim_state.previous_session = slot;
            }
        },
        .grid => {
            if (anim_state.mode == .Grid) return;
            if (countSpawnedSessions(context.sessions) <= 1) return error.SingleSession;

            if (context.animations_enabled) {
                grid_nav.startCollapseToGrid(
                    anim_state,
                    context.now,
                    context.cell_width_pixels.*,
                    context.cell_height_pixels.*,
                    context.render_width,
                    context.render_height,
                    context.grid.cols,
                );
            } else {
                anim_state.mode = .Grid;
                anim_state.start_time = context.now;
                anim_state.start_rect = full_rect;
                anim_state.target_rect = gridCellRect(context, anim_state.focused_session);
            }
        },
    }
}

fn failViewMode(io: std.Io, completion: *control.Completion, err: ViewModeError) void {
    switch (err) {
        error.SingleSession => completion.fail(io, .view_unavailable, "grid view needs more than one terminal"),
        error.EmptySlot => completion.fail(io, .view_unavailable, "the focused grid slot has no terminal"),
    }
}

fn overlayState(host: *const ControlHost) control.OverlayState {
    return .{
        .diff = host.diff_overlay.isShown(),
        .reader = host.reader_overlay.isShown(),
        .story = host.story_overlay.isShown(),
        .metrics = host.metrics_overlay.isShown(),
    };
}

fn focusedSessionId(context: *const SpawnSessionContext) ?usize {
    const slot = context.anim_state.focused_session;
    if (slot >= context.sessions.len) return null;
    const session = context.sessions[slot];
    return if (session.spawned) session.id else null;
}

fn handleStateRequest(context: *const SpawnSessionContext, host: *const ControlHost, completion: *control.Completion) void {
    const mode = context.anim_state.mode;
    completion.succeed(context.allocator, context.io, control.StateResult, .{
        .instance_id = context.instance_id,
        .version = build_options.version,
        .view_mode = settledViewMode(mode),
        .transitioning = isViewTransition(mode),
        .focused_session_id = focusedSessionId(context),
        .focused_slot = context.anim_state.focused_session,
        .session_count = countSpawnedSessions(context.sessions),
        .grid = .{ .cols = context.grid.cols, .rows = context.grid.rows },
        .window = .{ .width = context.render_width, .height = context.render_height },
        .terminal = .{ .cols = context.full_cols.*, .rows = context.full_rows.* },
        .font_size = host.font_size.*,
        .overlays = overlayState(host),
    });
}

/// Restarts a session whose process exited, in the directory it was in. The
/// terminal in the slot is a new session with a new id.
fn handleRestartRequest(
    context: *const SpawnSessionContext,
    request: control.SessionRequest,
    completion: *control.Completion,
) void {
    const allocator = context.allocator;
    const io = context.io;
    const session = agent_control.resolveSession(io, context.sessions, context.agent_board, request.session_id, completion) orelse return;
    if (!session.dead) {
        completion.fail(io, .session_not_exited, "the session's process is still running; use terminate_session to close it");
        return;
    }

    const previous_id = session.id;
    var working_dir = WorkingDir.init(allocator, session.cwd_path);
    defer working_dir.deinit(allocator);
    session.relaunch(working_dir.cwd_z, context.loop) catch |err| {
        log.warn("control request failed to restart session {d}: {}", .{ previous_id, err });
        completion.fail(io, .spawn_failed, "failed to restart the terminal session");
        return;
    };

    const slot = session.slot_index;
    const interaction = context.session_interaction_component;
    interaction.resetView(slot);
    interaction.setStatus(slot, .running);
    interaction.setAttention(slot, false, context.now);
    session.markDirty();

    context.agent_board.markExited(io, previous_id);
    context.agent_board.track(allocator, io, session.id) catch |err| {
        log.warn("failed to track restarted session {d}: {}", .{ session.id, err });
    };
    completion.succeed(allocator, io, control.RestartResult, .{
        .instance_id = context.instance_id,
        .session_id = session.id,
        .previous_session_id = previous_id,
        .slot_index = slot,
    });
}

/// Sends `cd` to the session's shell, like picking a recent folder. A running
/// program would receive the command as input, so the shell must be at its prompt.
fn handleChangeDirectoryRequest(
    context: *const SpawnSessionContext,
    request: control.ChangeDirectoryRequest,
    completion: *control.Completion,
) void {
    const allocator = context.allocator;
    const io = context.io;
    const session = agent_control.resolveLiveSession(io, context.sessions, context.agent_board, request.session_id, completion) orelse return;
    if (validateDirectoryArgument(io, request.path, "path must be an absolute directory", "path must be an existing directory")) |failure| {
        completion.complete(io, .{ .failure = failure });
        return;
    }
    if (session.hasForegroundProcess()) {
        completion.fail(io, .session_busy, "a program is running in the session; the shell must be at its prompt to change directory");
        return;
    }

    worktree.changeSessionDirectory(session, allocator, request.path) catch |err| switch (err) {
        error.InvalidPath => {
            completion.fail(io, .invalid_cwd, "path must not contain control characters");
            return;
        },
        error.PathTooLong => {
            completion.fail(io, .invalid_cwd, "path is too long to type at a prompt; at most 1023 bytes once quoted");
            return;
        },
        else => {
            log.warn("control request failed to change directory of session {d}: {}", .{ session.id, err });
            completion.fail(io, .input_failed, "failed to send the directory change to the shell");
            return;
        },
    };
    context.session_interaction_component.setStatus(session.slot_index, .running);
    context.session_interaction_component.setAttention(session.slot_index, false, context.now);
    completion.succeed(allocator, io, control.ChangeDirectoryResult, .{
        .instance_id = context.instance_id,
        .session_id = session.id,
        .path = request.path,
    });
}

/// Applies an agent signal exactly as the notification socket would.
fn handleNotifyRequest(
    context: *const SpawnSessionContext,
    request: control.NotifyRequest,
    completion: *control.Completion,
) void {
    const allocator = context.allocator;
    const io = context.io;
    const board = context.agent_board;
    const session = agent_control.resolveLiveSession(io, context.sessions, board, request.session_id, completion) orelse return;
    if (agent_control.trackedRecord(allocator, io, board, session.id) == null) {
        completion.fail(io, .internal_error, "failed to track the session's agent state");
        return;
    }

    const status: app_state.SessionStatus = switch (request.signal) {
        .ready => .idle,
        .start => .running,
        .awaiting_approval => .awaiting_approval,
        .done => .done,
    };
    const outcome = applyStatusNotification(
        io,
        board,
        context.session_interaction_component,
        context.sessions,
        context.anim_state,
        .{ .session = session.id, .state = status },
        context.now,
    );
    const record = board.get(io, session.id) orelse {
        completion.fail(io, .internal_error, "the session's agent state disappeared");
        return;
    };
    completion.succeed(allocator, io, control.NotifyResult, .{
        .instance_id = context.instance_id,
        .session_id = session.id,
        .applied = outcome == .accepted,
        .agent_state = record.state,
        .state_seq = record.seq,
    });
}

fn handleFocusRequest(
    context: *const SpawnSessionContext,
    request: control.FocusRequest,
    completion: *control.Completion,
) void {
    const io = context.io;
    const session = agent_control.resolveSession(io, context.sessions, context.agent_board, request.session_id, completion) orelse return;

    settleViewTransition(context);
    if (request.view) |view| {
        // Checked before the focus moves, so a refused request changes nothing.
        if (view == .grid and context.anim_state.mode != .Grid and countSpawnedSessions(context.sessions) <= 1) {
            failViewMode(io, completion, error.SingleSession);
            return;
        }
    }
    focusSlot(context, session.slot_index);
    if (request.view) |view| {
        applyViewMode(context, view) catch |err| {
            failViewMode(io, completion, err);
            return;
        };
    }

    completion.succeed(context.allocator, io, control.FocusResult, .{
        .instance_id = context.instance_id,
        .session_id = session.id,
        .slot_index = session.slot_index,
        .view_mode = settledViewMode(context.anim_state.mode),
    });
}

fn handleViewModeRequest(
    context: *const SpawnSessionContext,
    request: control.ViewModeRequest,
    completion: *control.Completion,
) void {
    settleViewTransition(context);
    applyViewMode(context, request.mode) catch |err| {
        failViewMode(context.io, completion, err);
        return;
    };
    completion.succeed(context.allocator, context.io, control.ViewModeResult, .{
        .instance_id = context.instance_id,
        .view_mode = settledViewMode(context.anim_state.mode),
        .focused_session_id = focusedSessionId(context),
    });
}

fn handleFontSizeRequest(
    context: *const SpawnSessionContext,
    host: *const ControlHost,
    request: control.FontSizeRequest,
    completion: *control.Completion,
) void {
    const allocator = context.allocator;
    const io = context.io;
    const target: c_int = request.size;

    if (target != host.font_size.*) {
        const new_font = initSharedFont(allocator, host.renderer, host.font_cache, layout.scaledFontSize(target, context.ui_scale)) catch |err| {
            log.warn("control request failed to load the font at size {d}: {}", .{ target, err });
            completion.fail(io, .internal_error, "failed to load the font at the requested size");
            return;
        };
        context.font.deinit();
        context.font.* = new_font;
        context.font.metrics = host.metrics;
        host.font_size.* = target;

        applyTerminalLayout(
            context.sessions,
            allocator,
            context.font,
            context.render_width,
            context.render_height,
            context.ui_scale,
            context.anim_state,
            context.grid.cols,
            context.grid.rows,
            context.grid_font_scale,
            context.full_cols,
            context.full_rows,
            context.session_interaction_component,
        );
        host.persistence.font_size = target;
        markPersistenceDirty(host.persistence_dirty, host.persistence_dirty_since_ms, context.now);

        var toast_buf: [64]u8 = undefined;
        const toast = std.fmt.bufPrint(&toast_buf, "Font size: {d}pt", .{target}) catch |err| blk: {
            log.warn("failed to format font size toast: {}", .{err});
            break :blk "Font size changed";
        };
        host.ui.showToast(toast, context.now);
    }

    completion.succeed(allocator, io, control.FontSizeResult, .{
        .instance_id = context.instance_id,
        .font_size = host.font_size.*,
        .terminal = .{ .cols = context.full_cols.*, .rows = context.full_rows.* },
    });
}

/// Starts closing the fullscreen overlays that are open, except `keep`.
fn hideFullscreenOverlays(host: *const ControlHost, now: i64, keep: control.Overlay) void {
    if (keep != .diff and host.diff_overlay.isShown()) host.diff_overlay.hide(now);
    if (keep != .reader and host.reader_overlay.isShown()) host.reader_overlay.hide(now);
    if (keep != .story and host.story_overlay.isShown()) host.story_overlay.hide(now);
}

fn handleShowOverlayRequest(
    context: *const SpawnSessionContext,
    host: *const ControlHost,
    request: control.ShowOverlayRequest,
    completion: *control.Completion,
) void {
    const allocator = context.allocator;
    const io = context.io;
    const now = context.now;

    // Resolve the target first so a bad session id changes nothing.
    const target: ?*SessionState = if (request.session_id) |session_id|
        agent_control.resolveSession(io, context.sessions, context.agent_board, session_id, completion) orelse return
    else
        null;

    if (request.overlay != .metrics and host.diff_overlay.documentSessionId() != null and host.diff_overlay.reviewInProgress()) {
        completion.fail(io, .overlay_unavailable, "finish or close the open document review first");
        return;
    }

    switch (request.overlay) {
        .metrics => {
            if (!host.metrics_enabled) {
                completion.fail(io, .overlay_unavailable, "metrics are disabled in config.toml ([metrics] enabled)");
                return;
            }
            host.metrics_overlay.setShown(true);
        },
        .story => {
            const path = request.path orelse {
                completion.fail(io, .invalid_request, "path is required for the story overlay");
                return;
            };
            if (!host.story_overlay.show(path, now)) {
                completion.fail(io, .overlay_unavailable, "the story file could not be read or is empty");
                return;
            }
        },
        .diff => {
            const cwd = if (target) |session|
                session.cwd_path
            else if (context.anim_state.focused_session < context.sessions.len)
                context.sessions[context.anim_state.focused_session].cwd_path
            else
                null;
            switch (host.diff_overlay.show(cwd, now)) {
                .opened => {},
                .not_a_repo => {
                    completion.fail(io, .overlay_unavailable, "the session's directory is not inside a git repository");
                    return;
                },
                .clean => {
                    completion.fail(io, .overlay_unavailable, "the working tree is clean; there is no diff to show");
                    return;
                },
            }
        },
        .reader => {
            // The reader shows the focused terminal, so the target takes the focus.
            if (target) |session| {
                if (session.slot_index != context.anim_state.focused_session) {
                    settleViewTransition(context);
                    focusSlot(context, session.slot_index);
                }
            }
            const focused = context.anim_state.focused_session;
            const ui_snapshot = ui_host.makeUiHost(
                now,
                context.render_width,
                context.render_height,
                host.window_focused,
                context.ui_scale,
                context.cell_width_pixels.*,
                context.cell_height_pixels.*,
                context.grid.cols,
                context.grid.rows,
                context.full_cols.*,
                context.full_rows.*,
                context.anim_state,
                context.sessions,
                host.session_ui_info,
                context.session_interaction_component.viewSlice(),
                focused < context.sessions.len and context.sessions[focused].hasForegroundProcess(),
                host.theme,
            );
            switch (host.reader_overlay.show(&ui_snapshot, now)) {
                .opened => {},
                .closed, .unavailable => {
                    completion.fail(io, .overlay_unavailable, "reader mode needs a running terminal");
                    return;
                },
            }
        },
    }
    // The fullscreen overlays share the window: the one just shown replaces
    // the others. A refused request returned above, so it closes nothing.
    if (request.overlay != .metrics) hideFullscreenOverlays(host, now, request.overlay);

    completion.succeed(allocator, io, control.OverlayResult, .{
        .status = "shown",
        .instance_id = context.instance_id,
        .overlays = overlayState(host),
    });
}

fn handleHideOverlayRequest(
    context: *const SpawnSessionContext,
    host: *const ControlHost,
    request: control.HideOverlayRequest,
    completion: *control.Completion,
) void {
    const now = context.now;
    const all = request.overlay == null;
    if ((all or request.overlay == .diff) and host.diff_overlay.isShown()) host.diff_overlay.hide(now);
    if ((all or request.overlay == .reader) and host.reader_overlay.isShown()) host.reader_overlay.hide(now);
    if ((all or request.overlay == .story) and host.story_overlay.isShown()) host.story_overlay.hide(now);
    if (all or request.overlay == .metrics) host.metrics_overlay.setShown(false);

    completion.succeed(context.allocator, context.io, control.OverlayResult, .{
        .status = "hidden",
        .instance_id = context.instance_id,
        .overlays = overlayState(host),
    });
}

/// Quits like a confirmed ⌘Q. Without `force` it refuses while programs are
/// running, where the keyboard shortcut would ask for confirmation.
fn handleQuitControlRequest(
    context: *const SpawnSessionContext,
    host: *const ControlHost,
    request: control.QuitRequest,
    completion: *control.Completion,
) void {
    if (!request.force and countForegroundProcesses(context.sessions) > 0) {
        completion.fail(context.io, .processes_running, "programs are running in some terminals; pass force to quit anyway");
        return;
    }
    host.quit_requested.* = true;
    completion.succeed(context.allocator, context.io, control.QuitResult, .{ .instance_id = context.instance_id });
}

fn finishPick(allocator: std.mem.Allocator, io: std.Io, instance_id: []const u8, slot: *?control.PendingRequest, selected: ?usize) void {
    var pending = slot.* orelse return;
    slot.* = null;
    defer pending.request.deinit(allocator);
    const pick = &pending.request.pick;
    pending.completion.succeed(allocator, io, control.PickResult, .{
        .instance_id = instance_id,
        .id = if (selected) |i| pick.ids[i] else null,
        .status = if (selected != null) .selected else .cancelled,
    });
}

/// Runs the main-thread half of a control request. Terminations are deferred
/// to `terminations` so they run after this frame's UI actions, whose slot
/// indices a grid compaction would otherwise invalidate.
fn handleControlRequest(
    context: *const SpawnSessionContext,
    host: *const ControlHost,
    pending: *control.PendingRequest,
    terminations: *std.ArrayList(control.PendingRequest),
) void {
    const allocator = context.allocator;
    const io = context.io;
    const interaction = context.session_interaction_component;
    const completion = pending.completion;
    switch (pending.request) {
        .spawn_session => |*spawn| handleExternalSpawnRequest(context, spawn, completion),
        .list_sessions => agent_control.listSessions(
            allocator,
            io,
            context.instance_id,
            context.sessions,
            context.anim_state.focused_session,
            context.agent_board,
            completion,
        ),
        .send_mail => |mail| blk: {
            const session = agent_control.resolveLiveSession(io, context.sessions, context.agent_board, mail.session_id, completion) orelse break :blk;
            if (mail.from_session_id) |from| {
                _ = agent_control.resolveLiveSession(io, context.sessions, context.agent_board, from, completion) orelse break :blk;
            }
            const seq = session.mailbox.send(allocator, mail.from_session_id, mail.body) catch |err| {
                switch (err) {
                    error.MailboxFull => completion.fail(io, .mailbox_full, "recipient mailbox is full"),
                    error.OutOfMemory => completion.fail(io, .internal_error, "could not queue message"),
                }
                break :blk;
            };
            const result = .{ .status = "queued", .instance_id = context.instance_id, .session_id = session.id, .seq = seq };
            completion.succeed(allocator, io, @TypeOf(result), result);
        },
        .read_mailbox => |read| blk: {
            const session = agent_control.resolveLiveSession(io, context.sessions, context.agent_board, read.session_id, completion) orelse break :blk;
            const result = .{ .status = "ok", .instance_id = context.instance_id, .session_id = session.id, .messages = session.mailbox.messages.items };
            completion.succeed(allocator, io, @TypeOf(result), result);
        },
        .ack_mail => |ack| blk: {
            const session = agent_control.resolveLiveSession(io, context.sessions, context.agent_board, ack.session_id, completion) orelse break :blk;
            session.mailbox.acknowledge(allocator, ack.through) catch {
                completion.fail(io, .invalid_request, "through exceeds last issued message sequence");
                break :blk;
            };
            const result = .{ .status = "acknowledged", .instance_id = context.instance_id, .session_id = session.id, .through = ack.through };
            completion.succeed(allocator, io, @TypeOf(result), result);
        },
        .send_input => |send| {
            if (agent_control.sendInput(allocator, io, context.sessions, context.agent_board, send, completion)) |slot| {
                interaction.resetScrollIfNeeded(slot);
                // A submitted delivery starts a turn, like a `start` hook; agents
                // without that hook would otherwise keep the previous `done` look.
                if (send.submit) {
                    interaction.setStatus(slot, .running);
                    interaction.setAttention(slot, false, context.now);
                }
            }
        },
        .terminate_session => {
            terminations.append(allocator, pending.*) catch |err| {
                log.warn("failed to queue session termination: {}", .{err});
                completion.fail(io, .internal_error, "failed to queue the termination");
                pending.request.deinit(allocator);
            };
            return;
        },
        .wait_for_session => {
            log.warn("wait_for_session reached the main thread; the control listener answers it", .{});
            completion.fail(io, .internal_error, "wait_for_session is answered by the control listener");
        },
        .get_state => handleStateRequest(context, host, completion),
        .read_session => |read| agent_control.readSession(allocator, io, context.sessions, context.agent_board, read, completion),
        .send_keys => |send| {
            if (agent_control.sendKeys(allocator, io, context.sessions, context.agent_board, send, completion)) |slot| {
                interaction.resetScrollIfNeeded(slot);
            }
        },
        .clear_session => |clear| {
            if (agent_control.clearSession(allocator, io, context.sessions, context.agent_board, clear, completion)) |slot| {
                interaction.resetScrollIfNeeded(slot);
            }
        },
        .restart_session => |restart| handleRestartRequest(context, restart, completion),
        .change_directory => |change| handleChangeDirectoryRequest(context, change, completion),
        .notify_session => |note| handleNotifyRequest(context, note, completion),
        .focus_session => |focus| handleFocusRequest(context, focus, completion),
        .set_view_mode => |view| handleViewModeRequest(context, view, completion),
        .set_font_size => |font_size| handleFontSizeRequest(context, host, font_size, completion),
        .show_overlay => |show| handleShowOverlayRequest(context, host, show, completion),
        .hide_overlay => |hide| handleHideOverlayRequest(context, host, hide, completion),
        .pick => |pick| {
            if (host.pending_pick.* != null) {
                completion.fail(io, .picker_busy, "another picker is open");
            } else {
                host.picker.show(pick.prompt, pick.labels, context.now) catch |err| {
                    log.warn("failed to open picker: {}", .{err});
                    completion.fail(io, .internal_error, "failed to open picker");
                    pending.request.deinit(allocator);
                    return;
                };
                host.pending_pick.* = pending.*;
                return;
            }
        },
        .show_toast => |toast| {
            host.ui.showToast(toast.message, context.now);
            completion.succeed(allocator, io, control.ToastResult, .{ .instance_id = context.instance_id });
        },
        .quit_app => |quit| handleQuitControlRequest(context, host, quit, completion),
    }
    pending.request.deinit(allocator);
}

fn handleTerminations(
    context: *const SpawnSessionContext,
    sessions: []*SessionState,
    render_cache: *renderer_mod.RenderCache,
    terminations: *std.ArrayList(control.PendingRequest),
) void {
    const allocator = context.allocator;
    const io = context.io;
    for (terminations.items) |*pending| {
        const session_id = pending.request.terminate_session.session_id;
        if (findSessionIndexById(sessions, session_id)) |idx| {
            log.info("control request terminates session {d}", .{session_id});
            despawnSessionAt(context, sessions, render_cache, idx);
            context.agent_board.markExited(io, session_id);
            pending.completion.succeed(allocator, io, control.TerminateResult, .{
                .instance_id = context.instance_id,
                .session_id = session_id,
            });
        } else if (context.agent_board.get(io, session_id) != null) {
            pending.completion.fail(io, .session_exited, "the session was already closed");
        } else {
            pending.completion.fail(io, .session_not_found, "no Architect session has this id");
        }
        pending.request.deinit(allocator);
    }
    terminations.clearRetainingCapacity();
}

/// Answers requests that could not be handled, so the control listener
/// blocked on their completions is released.
fn failControlRequests(allocator: std.mem.Allocator, io: std.Io, requests: *std.ArrayList(control.PendingRequest)) void {
    for (requests.items) |*pending| {
        pending.completion.fail(io, .internal_error, "the request was interrupted");
        pending.request.deinit(allocator);
    }
    requests.deinit(allocator);
}

/// Closes the terminal at `idx` the same way closing its tile does: tears the
/// session down, compacts the grid, and shrinks or reflows it.
fn despawnSessionAt(
    context: *const SpawnSessionContext,
    sessions: []*SessionState,
    render_cache: *renderer_mod.RenderCache,
    idx: usize,
) void {
    const allocator = context.allocator;
    const anim_state = context.anim_state;
    const grid = context.grid;
    const now = context.now;
    const render_width = context.render_width;
    const render_height = context.render_height;
    const animations_enabled = context.animations_enabled;
    const session_interaction_component = context.session_interaction_component;
    const font = context.font;
    const ui_scale = context.ui_scale;
    const full_cols = context.full_cols;
    const full_rows = context.full_rows;
    const loop = context.loop;
    const cell_width_pixels = context.cell_width_pixels;
    const cell_height_pixels = context.cell_height_pixels;

    if (anim_state.mode == .Full and anim_state.focused_session == idx) {
        if (animations_enabled) {
            grid_nav.startCollapseToGrid(anim_state, now, cell_width_pixels.*, cell_height_pixels.*, render_width, render_height, grid.cols);
        } else {
            anim_state.mode = .Grid;
        }
    }
    log.info("despawn requested idx={d} mode={s} spawned_count={d}", .{
        idx,
        @tagName(anim_state.mode),
        countSpawnedSessions(sessions),
    });
    var old_positions: ?std.ArrayList(SessionIndexSnapshot) = null;
    defer if (old_positions) |*snapshots| {
        snapshots.deinit(allocator);
    };
    if (animations_enabled and anim_state.mode == .Grid) {
        old_positions = collectSessionIndexSnapshots(sessions, allocator) catch |err| blk: {
            std.debug.print("Failed to snapshot session positions: {}\n", .{err});
            break :blk null;
        };
    }
    sessions[idx].despawn(allocator);
    session_interaction_component.resetView(idx);
    sessions[idx].markDirty();
    compactSessions(sessions, session_interaction_component.viewSlice(), render_cache, anim_state);
    std.debug.print("Despawned session slot: {d}\n", .{idx});

    // Handle grid contraction
    const remaining_count = countSpawnedSessions(sessions);
    const max_spawned_idx = highestSpawnedIndex(sessions);
    const required_slots = if (max_spawned_idx) |max_idx| max_idx + 1 else 0;

    if (remaining_count == 0) {
        // Re-spawn a fresh terminal in slot 0
        sessions[0].ensureSpawnedWithLoop(loop) catch |err| {
            std.debug.print("Failed to respawn terminal: {}\n", .{err});
        };
        anim_state.focused_session = 0;
        grid.cols = 1;
        grid.rows = 1;
        cell_width_pixels.* = render_width;
        cell_height_pixels.* = render_height;
        anim_state.mode = .Full;
        applyTerminalLayout(sessions, allocator, font, render_width, render_height, ui_scale, anim_state, grid.cols, grid.rows, context.grid_font_scale, full_cols, full_rows, session_interaction_component);
    } else if (remaining_count == 1) {
        // Only 1 terminal remains - go directly to Full mode, no resize animation
        grid.cols = 1;
        grid.rows = 1;
        cell_width_pixels.* = render_width;
        cell_height_pixels.* = render_height;
        if (!sessions[anim_state.focused_session].spawned) {
            for (sessions, 0..) |s, i| {
                if (s.spawned) {
                    anim_state.focused_session = i;
                    break;
                }
            }
        }
        anim_state.mode = .Full;
        applyTerminalLayout(sessions, allocator, font, render_width, render_height, ui_scale, anim_state, grid.cols, grid.rows, context.grid_font_scale, full_cols, full_rows, session_interaction_component);
    } else {
        const new_dims = GridLayout.calculateDimensions(required_slots);
        const should_shrink = new_dims.cols < grid.cols or new_dims.rows < grid.rows;
        if (should_shrink) {
            const can_animate_reflow = animations_enabled and anim_state.mode == .Grid;
            const grid_will_resize = new_dims.cols != grid.cols or new_dims.rows != grid.rows;
            if (can_animate_reflow) {
                if (old_positions) |snapshots| {
                    var move_result: ?SessionMoves = collectSessionMovesFromSnapshots(sessions, snapshots.items, allocator) catch |err| blk: {
                        std.debug.print("Failed to collect session moves: {}\n", .{err});
                        break :blk null;
                    };
                    if (move_result) |*moves| {
                        defer moves.list.deinit(allocator);
                        if (grid_will_resize or moves.moved) {
                            grid.startResize(new_dims.cols, new_dims.rows, now, render_width, render_height, moves.list.items) catch |err| {
                                std.debug.print("Failed to start grid resize animation: {}\n", .{err});
                            };
                            anim_state.mode = .GridResizing;
                        } else {
                            grid.cols = new_dims.cols;
                            grid.rows = new_dims.rows;
                        }
                    } else {
                        grid.cols = new_dims.cols;
                        grid.rows = new_dims.rows;
                    }
                } else {
                    grid.cols = new_dims.cols;
                    grid.rows = new_dims.rows;
                }
            } else {
                grid.cols = new_dims.cols;
                grid.rows = new_dims.rows;
            }

            cell_width_pixels.* = @divFloor(render_width, @as(c_int, @intCast(grid.cols)));
            cell_height_pixels.* = @divFloor(render_height, @as(c_int, @intCast(grid.rows)));
            applyTerminalLayout(sessions, allocator, font, render_width, render_height, ui_scale, anim_state, grid.cols, grid.rows, context.grid_font_scale, full_cols, full_rows, session_interaction_component);

            if (!sessions[anim_state.focused_session].spawned) {
                var new_focus: usize = 0;
                for (sessions, 0..) |s, i| {
                    if (s.spawned) {
                        new_focus = i;
                        break;
                    }
                }
                anim_state.focused_session = new_focus;
            }
            std.debug.print("Grid shrunk to {d}x{d} with {d} terminals\n", .{ grid.cols, grid.rows, remaining_count });
        } else {
            const can_animate_reflow = animations_enabled and anim_state.mode == .Grid;
            if (can_animate_reflow) {
                if (old_positions) |snapshots| {
                    var move_result: ?SessionMoves = collectSessionMovesFromSnapshots(sessions, snapshots.items, allocator) catch |err| blk: {
                        std.debug.print("Failed to collect session moves: {}\n", .{err});
                        break :blk null;
                    };
                    if (move_result) |*moves| {
                        defer moves.list.deinit(allocator);
                        if (moves.moved) {
                            grid.startResize(grid.cols, grid.rows, now, render_width, render_height, moves.list.items) catch |err| {
                                std.debug.print("Failed to start grid reflow animation: {}\n", .{err});
                            };
                            anim_state.mode = .GridResizing;
                        }
                    }
                }
            }
            if (!sessions[anim_state.focused_session].spawned) {
                var new_focus: usize = 0;
                for (sessions, 0..) |s, i| {
                    if (s.spawned) {
                        new_focus = i;
                        break;
                    }
                }
                anim_state.focused_session = new_focus;
            }
        }
    }
}

fn handleLaunchAgentWithContext(
    context: *const SpawnSessionContext,
    action: ui_types.LaunchAgentWithContextAction,
    overlay: *ui_mod.diff_overlay.DiffOverlayComponent,
    pending_sends: *std.ArrayList(PendingSessionSend),
    ui: *ui_mod.UiRoot,
) void {
    const allocator = context.allocator;
    const sessions = context.sessions;
    const now = context.now;
    defer allocator.free(action.agent_command);
    if (action.document_review_id) |id| {
        if (!overlay.canSendReview(id)) {
            allocator.free(action.prompt);
            return;
        }
    }

    const agent = session_state.AgentKind.fromString(action.agent_command) orelse {
        allocator.free(action.prompt);
        log.warn("unknown selection agent command: {s}", .{action.agent_command});
        ui.showToast("The selected agent is not supported", now);
        return;
    };

    const source_idx = findSessionIndexById(sessions, action.session_id) orelse {
        allocator.free(action.prompt);
        ui.showToast("The source terminal is no longer available", now);
        return;
    };
    const source = sessions[source_idx];
    if (!source.spawned or source.dead) {
        allocator.free(action.prompt);
        ui.showToast("The source terminal is no longer running", now);
        return;
    }
    const cwd = source.cwd_path orelse {
        allocator.free(action.prompt);
        ui.showToast("Could not determine the source terminal directory", now);
        return;
    };

    var working_dir = WorkingDir.init(allocator, cwd);
    defer working_dir.deinit(allocator);
    const cwd_z = working_dir.cwd_z orelse {
        allocator.free(action.prompt);
        ui.showToast("Could not prepare the source terminal directory", now);
        return;
    };
    const command_input = buildQueuedCommand(allocator, action.agent_command) catch |err| {
        allocator.free(action.prompt);
        log.warn("failed to prepare selection agent command: {}", .{err});
        ui.showToast("Could not prepare the agent command", now);
        return;
    };
    defer allocator.free(command_input);

    const session = spawnSessionIntoGrid(context, source_idx, cwd_z, command_input, true) catch |err| {
        allocator.free(action.prompt);
        log.warn("selection agent terminal spawn failed for cwd {s}: {}", .{ cwd, err });
        const message = if (err == error.NoFreeSession)
            "All terminals in use"
        else
            "Could not create a terminal for the agent";
        ui.showToast(message, now);
        return;
    };

    pending_sends.append(allocator, .{
        .session_id = session.id,
        .text = action.prompt,
        .expected_agent = agent,
        .deadline_ms = now + pending_session_send_timeout_ms,
        .kind = .selection_agent,
        .review = if (action.document_review_id) |id| .{ .overlay = overlay, .id = id } else null,
    }) catch |err| {
        allocator.free(action.prompt);
        log.warn("failed to queue selection agent prompt: {}", .{err});
        ui.showToast("Could not queue the agent context", now);
        return;
    };

    if (action.document_review_id != null) {
        overlay.document_send_pending = true;
        ui.showToast("Waiting for the selected agent to receive the review", now);
    }
    context.session_interaction_component.clearSelection(source_idx);
}

fn initSharedFont(
    allocator: std.mem.Allocator,
    renderer: *c.SDL_Renderer,
    cache: *font_cache_mod.FontCache,
    size: c_int,
) font_mod.Font.InitError!font_mod.Font {
    const faces = cache.get(size) catch |err| switch (err) {
        error.FontUnavailable => return error.FontLoadFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return font_mod.Font.initFromFaces(allocator, renderer, .{
        .regular = faces.regular,
        .bold = faces.bold,
        .italic = faces.italic,
        .bold_italic = faces.bold_italic,
        .symbol_embedded = faces.symbol_embedded,
        .symbol = faces.symbol,
        .symbol_secondary = faces.symbol_secondary,
        .emoji = faces.emoji,
    });
}

fn markTeardownComplete(flag: *bool) bool {
    if (flag.*) return false;
    flag.* = true;
    return true;
}

fn swapTwoResources(
    comptime Resource: type,
    comptime Context: type,
    comptime InitError: type,
    first: *Resource,
    second: *Resource,
    ctx: *Context,
    init_first: *const fn (ctx: *Context) InitError!Resource,
    init_second: *const fn (ctx: *Context) InitError!Resource,
    deinit_resource: *const fn (resource: *Resource) void,
) InitError!void {
    var next_first = try init_first(ctx);
    errdefer deinit_resource(&next_first);

    var next_second = try init_second(ctx);
    errdefer deinit_resource(&next_second);

    deinit_resource(first);
    deinit_resource(second);
    first.* = next_first;
    second.* = next_second;
}

const FontReloadContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    renderer: *c.SDL_Renderer,
    shared_cache: *font_cache_mod.FontCache,
    ui_cache: *font_cache_mod.FontCache,
    font_size: c_int,
    ui_scale: f32,
};

fn initTerminalFontForReload(ctx: *FontReloadContext) font_mod.Font.InitError!font_mod.Font {
    return initSharedFont(
        ctx.allocator,
        ctx.renderer,
        ctx.shared_cache,
        layout.scaledFontSize(ctx.font_size, ctx.ui_scale),
    );
}

fn initUiFontForReload(ctx: *FontReloadContext) font_mod.Font.InitError!font_mod.Font {
    return initSharedFont(
        ctx.allocator,
        ctx.renderer,
        ctx.ui_cache,
        layout.scaledFontSize(ui_font_size, ctx.ui_scale),
    );
}

fn deinitFontResource(font: *font_mod.Font) void {
    font.deinit();
}

fn reloadFontsForScale(
    allocator: std.mem.Allocator,
    io: std.Io,
    renderer: *c.SDL_Renderer,
    shared_cache: *font_cache_mod.FontCache,
    ui_cache: *font_cache_mod.FontCache,
    font_size: c_int,
    ui_scale: f32,
    metrics_ptr: ?*metrics_mod.Metrics,
    font: *font_mod.Font,
    ui_font: *font_mod.Font,
) font_mod.Font.InitError!void {
    var ctx = FontReloadContext{
        .allocator = allocator,
        .io = io,
        .renderer = renderer,
        .shared_cache = shared_cache,
        .ui_cache = ui_cache,
        .font_size = font_size,
        .ui_scale = ui_scale,
    };
    try swapTwoResources(
        font_mod.Font,
        FontReloadContext,
        font_mod.Font.InitError,
        font,
        ui_font,
        &ctx,
        initTerminalFontForReload,
        initUiFontForReload,
        deinitFontResource,
    );
    font.metrics = metrics_ptr;
}

fn applyScaleChangeAndResize(
    comptime Context: type,
    comptime ReloadError: type,
    ctx: *Context,
    prev_scale: f32,
    next_scale: f32,
    reload_fn: *const fn (ctx: *Context) ReloadError!void,
    resize_fn: *const fn (ctx: *Context) void,
) ReloadError!void {
    if (next_scale != prev_scale) {
        try reload_fn(ctx);
    }
    resize_fn(ctx);
}

const RuntimeScaleChangeContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    renderer: *c.SDL_Renderer,
    shared_font_cache: *font_cache_mod.FontCache,
    ui_font_cache: *font_cache_mod.FontCache,
    font_size: c_int,
    ui_scale: f32,
    metrics_ptr: ?*metrics_mod.Metrics,
    font: *font_mod.Font,
    ui_font: *font_mod.Font,
    ui: *ui_mod.UiRoot,
    sessions: []const *SessionState,
    render_width: c_int,
    render_height: c_int,
    anim_state: *const AnimationState,
    grid_cols: usize,
    grid_rows: usize,
    grid_font_scale: f32,
    full_cols: *u16,
    full_rows: *u16,
    session_interaction_component: *ui_mod.SessionInteractionComponent,
};

fn reloadRuntimeFontsForScaleChange(ctx: *RuntimeScaleChangeContext) font_mod.Font.InitError!void {
    try reloadFontsForScale(
        ctx.allocator,
        ctx.io,
        ctx.renderer,
        ctx.shared_font_cache,
        ctx.ui_font_cache,
        ctx.font_size,
        ctx.ui_scale,
        ctx.metrics_ptr,
        ctx.font,
        ctx.ui_font,
    );
    ctx.ui.assets.ui_font = ctx.ui_font;
}

fn applyRuntimeResizeForScaleChange(ctx: *RuntimeScaleChangeContext) void {
    applyTerminalLayout(
        ctx.sessions,
        ctx.allocator,
        ctx.font,
        ctx.render_width,
        ctx.render_height,
        ctx.ui_scale,
        ctx.anim_state,
        ctx.grid_cols,
        ctx.grid_rows,
        ctx.grid_font_scale,
        ctx.full_cols,
        ctx.full_rows,
        ctx.session_interaction_component,
    );
}

fn handleQuitRequest(
    sessions: []const *SessionState,
    confirm: *ui_mod.quit_confirm.QuitConfirmComponent,
) bool {
    const running_processes = countForegroundProcesses(sessions);
    if (running_processes > 0) {
        confirm.show(running_processes);
        return false;
    }
    return true;
}

const quit_primary_wait_ms: u64 = 2500;
const quit_retry_wait_ms: u64 = 2500;
const quit_term_wait_ms: u64 = 500;
const quit_capture_drain_poll_ns: u64 = 20 * std.time.ns_per_ms;
const quit_capture_drain_quiet_ns: i128 = 250 * @as(i128, std.time.ns_per_ms);
const quit_capture_drain_max_ns: i128 = 2500 * @as(i128, std.time.ns_per_ms);

const QuitTeardownTask = struct {
    session_idx: usize,
    shell_pid: posix.pid_t,
    pty_master: posix.fd_t,
    agent_kind: session_state.AgentKind,
    slave_path_len: usize = 0,
    slave_path: [posix.PATH_MAX + 1]u8 = @splat(0),

    fn slavePathZ(self: *const QuitTeardownTask) [:0]const u8 {
        return self.slave_path[0..self.slave_path_len :0];
    }
};

const QuitTeardownWorker = struct {
    io: std.Io,
    tasks: []QuitTeardownTask,
    done: *std.atomic.Value(bool),

    fn run(self: *QuitTeardownWorker) void {
        defer self.done.store(true, .seq_cst);
        var threads: [grid_layout.max_terminals]?std.Thread = @splat(null);
        for (self.tasks, 0..) |*task, idx| {
            threads[idx] = std.Thread.spawn(.{}, runTask, .{ self.io, task }) catch |err| blk: {
                log.warn("quit teardown: failed to spawn parallel task for session {d}: {}", .{ task.session_idx, err });
                runTask(self.io, task);
                break :blk null;
            };
        }
        for (threads[0..self.tasks.len]) |thread_opt| {
            if (thread_opt) |thread| {
                thread.join();
            }
        }
    }

    fn runTask(io: std.Io, task: *QuitTeardownTask) void {
        log.info("quit teardown: session {d} has foreground agent {s}", .{ task.session_idx, task.agent_kind.name() });
        sendExitSequence(io, task.pty_master, task.agent_kind);
        clock.sleepNanos(io, quit_primary_wait_ms * std.time.ns_per_ms);

        var fg_pgrp = foregroundPgrp(task.slavePathZ(), task.shell_pid);
        if (fg_pgrp != null) {
            log.debug("quit teardown: session {d} agent {s} still foreground after primary quit, retrying with interrupt", .{ task.session_idx, task.agent_kind.name() });
            sendExitSequence(io, task.pty_master, task.agent_kind);
            clock.sleepNanos(io, quit_retry_wait_ms * std.time.ns_per_ms);
            fg_pgrp = foregroundPgrp(task.slavePathZ(), task.shell_pid);
        }

        if (fg_pgrp) |pgrp| {
            log.debug("quit teardown: session {d} agent {s} did not exit gracefully, sending SIGTERM", .{ task.session_idx, task.agent_kind.name() });
            _ = std.c.kill(-pgrp, std.c.SIG.TERM);
            clock.sleepNanos(io, quit_term_wait_ms * std.time.ns_per_ms);
        } else {
            log.debug("quit teardown: session {d} agent {s} exited gracefully", .{ task.session_idx, task.agent_kind.name() });
        }
    }
};

const QuitTeardownState = struct {
    active: bool = false,
    task_count: usize = 0,
    tasks: [grid_layout.max_terminals]QuitTeardownTask = undefined,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: QuitTeardownWorker = undefined,
    thread: ?std.Thread = null,

    fn start(self: *QuitTeardownState, io: std.Io, sessions: []*SessionState) !bool {
        if (self.active) return true;

        self.task_count = 0;
        for (sessions, 0..) |session, idx| {
            const agent_kind = session.detectForegroundAgent() orelse continue;
            const shell_pid = session.shellPid() orelse continue;
            const pty_master = session.ptyMasterFd() orelse continue;

            var task = QuitTeardownTask{
                .session_idx = idx,
                .shell_pid = shell_pid,
                .pty_master = pty_master,
                .agent_kind = agent_kind,
            };
            const copied_path = session.copyPtySlavePath(task.slave_path[0..]) orelse continue;
            task.slave_path_len = copied_path.len;

            session.startQuitCapture();
            self.tasks[self.task_count] = task;
            self.task_count += 1;
        }

        if (self.task_count == 0) return false;

        self.done.store(false, .seq_cst);
        self.worker = .{
            .io = io,
            .tasks = self.tasks[0..self.task_count],
            .done = &self.done,
        };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{&self.worker});
        self.active = true;
        return true;
    }

    fn isFinished(self: *const QuitTeardownState) bool {
        return self.active and self.done.load(.seq_cst);
    }

    fn join(self: *QuitTeardownState) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    fn workerMain(worker: *QuitTeardownWorker) void {
        worker.run();
    }
};

fn sendExitSequence(io: std.Io, master_fd: posix.fd_t, agent_kind: session_state.AgentKind) void {
    const sequence = agent_kind.exitControlSequence();
    for (sequence, 0..) |byte, idx| {
        const buf = [1]u8{byte};
        _ = posix_util.write(master_fd, &buf) catch |err| {
            log.warn("quit teardown: failed to send exit key sequence (step {d}) for {s}: {}", .{ idx + 1, agent_kind.name(), err });
            return;
        };
        if (idx + 1 < sequence.len) {
            clock.sleepNanos(io, 220 * std.time.ns_per_ms);
        }
    }
    log.debug("quit teardown: wrote exit command for agent {s}", .{agent_kind.name()});
}

fn foregroundPgrp(slave_path_z: [:0]const u8, shell_pid: posix.pid_t) ?posix.pid_t {
    const fd = while (true) {
        const open_fd = std.c.open(slave_path_z, .{ .ACCMODE = .RDONLY, .NOCTTY = true }, @as(std.c.mode_t, 0));
        switch (std.c.errno(open_fd)) {
            .SUCCESS => break open_fd,
            .INTR => continue,
            else => return null,
        }
    };
    defer _ = std.c.close(fd);
    const fg = tcgetpgrp(fd);
    if (fg <= 0) return null;
    const fg_pgrp: posix.pid_t = @intCast(fg);
    if (fg_pgrp == shell_pid) return null;
    return fg_pgrp;
}

fn drainQuitCaptureOutput(io: std.Io, tasks: []const QuitTeardownTask, sessions: []const *SessionState) void {
    if (tasks.len == 0) return;

    var last_capture_lengths: [grid_layout.max_terminals]usize = @splat(0);
    for (tasks, 0..) |task, idx| {
        last_capture_lengths[idx] = sessions[task.session_idx].quitCaptureBytes().len;
    }

    const start_ns = clock.nowNanos(io);
    var last_growth_ns = start_ns;

    while (true) {
        var saw_growth = false;
        for (tasks, 0..) |task, idx| {
            const session = sessions[task.session_idx];
            session.processOutput() catch |err| {
                log.warn("quit teardown: session {d} post-worker output drain failed: {}", .{ task.session_idx, err });
            };
            const new_len = session.quitCaptureBytes().len;
            if (new_len > last_capture_lengths[idx]) {
                saw_growth = true;
            }
            last_capture_lengths[idx] = new_len;
        }

        const now_ns = clock.nowNanos(io);
        if (saw_growth) {
            last_growth_ns = now_ns;
        }

        if (!shouldContinueQuitCaptureDrain(start_ns, last_growth_ns, now_ns)) break;
        clock.sleepNanos(io, quit_capture_drain_poll_ns);
    }
}

fn shouldContinueQuitCaptureDrain(start_ns: i128, last_growth_ns: i128, now_ns: i128) bool {
    const quiet_elapsed = now_ns - last_growth_ns;
    const total_elapsed = now_ns - start_ns;
    return quiet_elapsed < quit_capture_drain_quiet_ns and total_elapsed < quit_capture_drain_max_ns;
}

fn startQuitFlow(
    io: std.Io,
    quit_state: *QuitTeardownState,
    sessions: []*SessionState,
    overlay: *ui_mod.quit_blocking_overlay.QuitBlockingOverlayComponent,
) bool {
    if (builtin.target.os.tag != .macos) return true;
    if (quit_state.active) return false;
    const started = quit_state.start(io, sessions) catch |err| {
        log.warn("quit teardown: failed to start worker thread: {}", .{err});
        return true;
    };
    if (!started) return true;
    overlay.setActive(true);
    return false;
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, log_dir_override: ?[]const u8) !void {
    // Socket listener relays external "awaiting approval / done" signals from
    // shells (or other tools) into the UI thread without blocking rendering.
    var notify_queue = NotificationQueue{};
    defer notify_queue.deinit(allocator);

    var control_queue = ControlQueue{};
    defer control_queue.deinit(allocator);

    const notify_sock = try notify.getNotifySocketPath(allocator);
    defer allocator.free(notify_sock);

    const control_sock = try control.getControlSocketPath(allocator, io);
    defer allocator.free(control_sock);

    const control_discovery_path = try control.getControlDiscoveryPath(allocator, io);
    defer allocator.free(control_discovery_path);
    const control_instance_id = try control.InstanceId.generate(io);

    const instance_id_z = try allocator.dupeSentinel(u8, control_instance_id.slice(), 0);
    defer allocator.free(instance_id_z);

    var notify_stop = std.atomic.Value(bool).init(false);
    var control_stop = std.atomic.Value(bool).init(false);
    var pty_reader_stop = std.atomic.Value(bool).init(false);
    var pty_wake_pending = std.atomic.Value(bool).init(false);
    var notify_wake = try wake_pipe.WakePipe.init();
    defer notify_wake.deinit();
    var control_wake = try wake_pipe.WakePipe.init();
    defer control_wake.deinit();
    var agent_board = agent_state.Board{ .on_change = .{
        .context = &control_wake,
        .callback = signalWakePipe,
    } };
    defer agent_board.deinit(allocator);
    var agent_board_scratch: std.ArrayList(agent_state.LiveSession) = .empty;
    defer agent_board_scratch.deinit(allocator);
    var pty_reader_wake = try wake_pipe.WakePipe.init();
    defer pty_reader_wake.deinit();
    var pty_reader_state = pty_reader.PtyReader.init(io, &pty_reader_wake);

    var config = config_mod.Config.load(allocator, io) catch |err| blk: {
        if (err == error.ConfigNotFound) {
            std.debug.print("Config not found, creating default config file\n", .{});
            config_mod.Config.createDefaultConfigFile(allocator, io) catch |create_err| {
                std.debug.print("Failed to create default config: {}\n", .{create_err});
            };
        } else {
            std.debug.print("Failed to load config: {}, using defaults\n", .{err});
        }
        break :blk config_mod.Config{
            .font = .{ .size = default_font_size },
            .window = .{
                .width = initial_window_width,
                .height = initial_window_height,
            },
        };
    };
    defer config.deinit(allocator);

    var file_logging_enabled = false;
    logging_mod.init(allocator, io, .{
        .min_level = config.logging.getMinLevel(),
        .directory_override = log_dir_override,
    }) catch |err| {
        std.debug.print("Failed to initialize file logging: {}\n", .{err});
    };
    if (logging_mod.isInitialized()) {
        file_logging_enabled = true;
        logging_mod.writeStartupMarker() catch |err| {
            std.debug.print("Failed to write startup marker: {}\n", .{err});
        };
    }
    defer {
        if (file_logging_enabled) {
            logging_mod.writeShutdownMarker() catch |err| {
                std.debug.print("Failed to write shutdown marker: {}\n", .{err});
            };
        }
        logging_mod.deinit();
    }

    var persistence = config_mod.Persistence.load(allocator, io) catch |err| blk: {
        std.debug.print("Failed to load persistence: {}, using defaults\n", .{err});
        var fallback = config_mod.Persistence.init(allocator, io);
        fallback.font_size = config.font.size;
        fallback.window = config.window;
        break :blk fallback;
    };
    errdefer persistence.deinit(allocator);
    persistence.font_size = std.math.clamp(persistence.font_size, min_font_size, max_font_size);
    const show_onboarding = !persistence.onboarding_shown;

    // Initialize recent folders with home directory if empty
    if (persistence.recent_folders.items.len == 0) {
        if (env.get("HOME")) |home| {
            persistence.appendRecentFolder(allocator, home) catch |err| {
                log.warn("failed to initialize recent folders with home: {}", .{err});
            };
        }
    }

    const theme = colors_mod.Theme.fromConfig(config.theme);

    // Dynamic grid layout - starts with 1x1 and grows as terminals are added
    var grid = try GridLayout.init(allocator);
    defer grid.deinit();

    // Load persisted terminals to determine initial grid size
    const restored_entries = if (builtin.target.os.tag == .macos) persistence.terminal_entries.items else &[_]config_mod.Persistence.TerminalEntry{};
    const restored_limit = @min(restored_entries.len, grid_layout.max_terminals);
    const restored_slice = restored_entries[0..restored_limit];

    // Calculate initial grid size based on restored terminals
    const initial_terminal_count: usize = if (restored_slice.len > 0) restored_slice.len else 1;
    const initial_dims = GridLayout.calculateDimensions(initial_terminal_count);
    grid.cols = initial_dims.cols;
    grid.rows = initial_dims.rows;

    const window_pos = if (persistence.window.x >= 0 and persistence.window.y >= 0)
        platform.WindowPosition{ .x = persistence.window.x, .y = persistence.window.y }
    else
        null;

    var sdl = try platform.init(
        "ARCHITECT",
        persistence.window.width,
        persistence.window.height,
        window_pos,
        config.rendering.vsync,
    );
    defer platform.deinit(&sdl);
    const animations_enabled = config.ui.enable_animations and !try platform.reduceMotion();
    platform.startTextInput(sdl.window);
    defer platform.stopTextInput(sdl.window);
    const notify_thread = try notify.startNotifyThread(
        allocator,
        io,
        notify_sock,
        &notify_queue,
        &notify_stop,
        &notify_wake,
        .{
            .context = &sdl,
            .callback = platform.pushWakeEventFromOpaque,
        },
    );
    defer {
        notify_stop.store(true, .seq_cst);
        notify_wake.signal();
        notify_thread.join();
    }
    const control_thread = try control.startControlThread(
        allocator,
        io,
        control_sock,
        control_discovery_path,
        control_instance_id,
        &control_queue,
        &agent_board,
        &control_stop,
        &control_wake,
        .{
            .context = &sdl,
            .callback = platform.pushWakeEventFromOpaque,
        },
    );
    defer {
        control_stop.store(true, .seq_cst);
        control_wake.signal();
        control_queue.closeAndFail(allocator, io, .app_not_running, "Architect is shutting down");
        control_thread.join();
        control.cleanupControlFiles(io, control_sock, control_discovery_path);
    }
    const pty_reader_thread = try pty_reader.start(
        io,
        &pty_reader_state,
        &pty_reader_stop,
        &pty_wake_pending,
        .{
            .context = &sdl,
            .callback = platform.pushWakeEventFromOpaque,
        },
    );
    defer {
        pty_reader_stop.store(true, .seq_cst);
        pty_reader_wake.signal();
        pty_reader_thread.join();
    }
    var opener = open_url.Opener.init(allocator, io);
    defer opener.deinit();
    var text_input_active = true;
    var input_source_tracker = macos_input.InputSourceTracker.init();
    defer input_source_tracker.deinit();
    if (builtin.target.os.tag == .macos) {
        input_source_tracker.capture() catch |err| {
            log.warn("Failed to capture input source: {}", .{err});
        };
    }

    const window_position_repair = sdl_mouse_workaround.WindowPositionRepair.init(sdl.window);

    const renderer = sdl.renderer;

    var font_size: c_int = persistence.font_size;
    var window_width_points: c_int = sdl.window_w;
    var window_height_points: c_int = sdl.window_h;
    var render_width: c_int = sdl.render_w;
    var render_height: c_int = sdl.render_h;
    var scale_x = sdl.scale_x;
    var scale_y = sdl.scale_y;
    var ui_scale: f32 = @max(scale_x, scale_y);

    var font_paths = try font_paths_mod.FontPaths.init(allocator, io, config.font.family);
    defer font_paths.deinit();

    var shared_font_cache = font_cache_mod.FontCache.initWithFallbacks(allocator, false);
    defer shared_font_cache.deinit();
    shared_font_cache.setPaths(
        font_paths.regular,
        font_paths.bold,
        font_paths.italic,
        font_paths.bold_italic,
        font_paths.symbol_fallback,
        font_paths.symbol_fallback_secondary,
        font_paths.emoji_fallback,
    );

    var ui_font_cache = font_cache_mod.FontCache.initWithFallbacks(allocator, true);
    defer ui_font_cache.deinit();
    ui_font_cache.setPaths(
        font_paths.regular,
        font_paths.bold,
        font_paths.italic,
        font_paths.bold_italic,
        font_paths.symbol_fallback,
        font_paths.symbol_fallback_secondary,
        font_paths.emoji_fallback,
    );

    var metrics_storage: metrics_mod.Metrics = metrics_mod.Metrics.init();
    const metrics_ptr: ?*metrics_mod.Metrics = if (config.metrics.enabled) &metrics_storage else null;
    metrics_mod.global = metrics_ptr;

    var font = try initSharedFont(allocator, renderer, &shared_font_cache, layout.scaledFontSize(font_size, ui_scale));
    defer font.deinit();
    font.metrics = metrics_ptr;

    var ui_font = try initSharedFont(allocator, renderer, &ui_font_cache, layout.scaledFontSize(ui_font_size, ui_scale));
    defer ui_font.deinit();

    var ui = ui_mod.UiRoot.init(allocator);
    var ui_deinitialized = false;
    errdefer if (markTeardownComplete(&ui_deinitialized)) ui.deinit(renderer);
    ui.assets.ui_font = &ui_font;
    ui.assets.font_cache = &ui_font_cache;

    var window_x: c_int = persistence.window.x;
    var window_y: c_int = persistence.window.y;

    const initial_view_mode: app_state.ViewMode = if (initial_terminal_count == 1) .Full else .Grid;
    const initial_term_render_height = adjustedRenderHeightForMode(initial_view_mode, render_height, ui_scale, grid.rows);
    const initial_sizes = computeTerminalSizes(&font, render_width, render_height, ui_scale, grid.cols, grid.rows, config.grid.font_scale);
    var full_cols: u16 = initial_sizes.full.cols;
    var full_rows: u16 = initial_sizes.full.rows;

    std.debug.print("Grid cell terminal size: {d}x{d}; full size: {d}x{d}\n", .{ initial_sizes.grid.cols, initial_sizes.grid.rows, full_cols, full_rows });

    const shell_path = env.get("SHELL") orelse "/bin/zsh";
    std.debug.print("Starting with {d}x{d} grid: {s}\n", .{ grid.cols, grid.rows, shell_path });

    var cell_width_pixels = @divFloor(render_width, @as(c_int, @intCast(grid.cols)));
    var cell_height_pixels = @divFloor(render_height, @as(c_int, @intCast(grid.rows)));

    const terminal_padding = dpi.scale(renderer_mod.terminal_padding, ui_scale);
    const usable_width = @max(0, render_width - terminal_padding * 2);
    const usable_height = @max(0, initial_term_render_height - terminal_padding * 2);

    // All sessions seed at grid-cell size. The first applyTerminalLayoutIfSizeChanged
    // promotes the focused session to full size if the initial view is Full.
    const size = pty_mod.Winsize{
        .ws_row = initial_sizes.grid.rows,
        .ws_col = initial_sizes.grid.cols,
        .ws_xpixel = @intCast(usable_width),
        .ws_ypixel = @intCast(usable_height),
    };

    // Allocate max possible sessions to avoid reallocation
    const sessions_storage = try allocator.alloc(SessionState, grid_layout.max_terminals);
    const sessions = blk: {
        errdefer allocator.free(sessions_storage);
        break :blk try allocator.alloc(*SessionState, grid_layout.max_terminals);
    };
    var init_count: usize = 0;
    defer {
        var i: usize = 0;
        while (i < init_count) : (i += 1) {
            sessions_storage[i].deinit(allocator);
        }
        allocator.free(sessions_storage);
        allocator.free(sessions);
    }
    defer if (markTeardownComplete(&ui_deinitialized)) ui.deinit(renderer);

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    // Initialize all session slots
    for (0..grid_layout.max_terminals) |i| {
        sessions_storage[i] = try SessionState.init(allocator, io, i, shell_path, size, notify_sock, theme, &pty_reader_state);
        sessions_storage[i].control_endpoint = .{ .socket = control_sock, .instance_id = instance_id_z };
        sessions[i] = &sessions_storage[i];
        init_count += 1;
    }

    // Restore persisted terminals
    for (restored_slice, 0..) |entry, new_idx| {
        if (new_idx >= sessions.len or entry.path.len == 0) continue;
        const dir_buf = allocZ(allocator, entry.path) catch |err| blk: {
            std.debug.print("Failed to restore terminal {d}: {}\n", .{ new_idx, err });
            break :blk null;
        };
        defer if (dir_buf) |buf| allocator.free(buf);
        if (dir_buf) |buf| {
            const dir: [:0]const u8 = buf[0..entry.path.len :0];
            sessions[new_idx].ensureSpawnedWithDir(dir, &loop) catch |err| {
                std.debug.print("Failed to spawn restored terminal {d}: {}\n", .{ new_idx, err });
            };
            if (sessions[new_idx].spawned) {
                seedSessionAgentMetadataFromEntry(sessions[new_idx], entry, allocator);
            }

            queueResumeCommand: {
                if (!sessions[new_idx].spawned) break :queueResumeCommand;
                const agent_type_str = entry.agent_type orelse break :queueResumeCommand;
                const session_id = entry.agent_session_id orelse break :queueResumeCommand;
                if (session_id.len == 0) break :queueResumeCommand;
                const agent_kind = session_state.AgentKind.fromString(agent_type_str) orelse break :queueResumeCommand;
                const resume_cmd = terminal_history.buildResumeCommand(allocator, agent_kind, session_id) catch |err| {
                    log.warn("failed to build resume command for session {d}: {}", .{ new_idx, err });
                    break :queueResumeCommand;
                };
                defer allocator.free(resume_cmd);
                // Write to pending_write; PTY input queues until the shell reads it after startup.
                sessions[new_idx].pending_write.appendSlice(allocator, resume_cmd) catch |err| {
                    log.warn("failed to queue resume command for session {d}: {}", .{ new_idx, err });
                };
            }
        }
    }

    // Always spawn at least the first terminal
    try sessions[0].ensureSpawnedWithLoop(&loop);

    init_count = sessions.len;

    const session_ui_info = try allocator.alloc(ui_mod.SessionUiInfo, grid_layout.max_terminals);
    defer allocator.free(session_ui_info);

    var render_cache = try renderer_mod.RenderCache.init(allocator, grid_layout.max_terminals);
    defer render_cache.deinit();

    var foreground_cache = ForegroundProcessCache{};

    var running = true;
    var persistence_dirty = false;
    var persistence_dirty_since_ms: i64 = 0;
    var onboarding_displayed = false;
    var quit_teardown = QuitTeardownState{};
    defer quit_teardown.join();

    const initial_mode = initial_view_mode;
    var anim_state = AnimationState{
        .mode = initial_mode,
        .focused_session = 0,
        .previous_session = 0,
        .start_time = 0,
        .start_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .target_rect = Rect{ .x = 0, .y = 0, .w = 0, .h = 0 },
    };
    var ime_composition = input_text.ImeComposition{};
    var deferred_escape: input_keys.DeferredEscape = .{};
    var terminal_key_presses: input_keys.TerminalKeyPresses = .{};
    var last_focused_session: usize = anim_state.focused_session;
    var last_logged_mode = anim_state.mode;
    var relaunch_trace_frames: u8 = 0;
    var window_close_suppress_countdown: u8 = 0;

    var pending_sends = std.ArrayList(PendingSessionSend).empty;
    defer {
        for (pending_sends.items) |pending| allocator.free(pending.text);
        pending_sends.deinit(allocator);
    }

    const session_interaction_component = try ui_mod.SessionInteractionComponent.init(allocator, &opener, sessions, &font);
    try ui.register(session_interaction_component.asComponent());

    const worktree_comp_ptr = try allocator.create(ui_mod.worktree_overlay.WorktreeOverlayComponent);
    worktree_comp_ptr.* = .{ .allocator = allocator, .io = io };
    const worktree_component = ui_mod.UiComponent{
        .ptr = worktree_comp_ptr,
        .vtable = &ui_mod.worktree_overlay.WorktreeOverlayComponent.vtable,
        .z_index = 1000,
    };
    try ui.register(worktree_component);

    const recent_folders_comp_ptr = try allocator.create(ui_mod.recent_folders_overlay.RecentFoldersOverlayComponent);
    recent_folders_comp_ptr.* = .{ .allocator = allocator };
    const recent_folders_component = ui_mod.UiComponent{
        .ptr = recent_folders_comp_ptr,
        .vtable = &ui_mod.recent_folders_overlay.RecentFoldersOverlayComponent.vtable,
        .z_index = 1000,
    };
    try ui.register(recent_folders_component);
    recent_folders_comp_ptr.setFolders(persistence.getRecentFolders());

    var picker = ui_mod.Picker.init(allocator);
    defer picker.deinit();
    try ui.register(picker.component());
    var pending_pick: ?control.PendingRequest = null;
    defer finishPick(allocator, io, control_instance_id.slice(), &pending_pick, null);

    const help_comp_ptr = try allocator.create(ui_mod.help_overlay.HelpOverlayComponent);
    help_comp_ptr.* = .{ .allocator = allocator };
    const help_component = ui_mod.UiComponent{
        .ptr = help_comp_ptr,
        .vtable = &ui_mod.help_overlay.HelpOverlayComponent.vtable,
        .z_index = 1000,
    };
    try ui.register(help_component);

    const pr_dropdown_comp_ptr = try allocator.create(ui_mod.pr_dropdown.PRDropdownComponent);
    pr_dropdown_comp_ptr.* = .{ .allocator = allocator, .io = io };
    const pr_dropdown_component = ui_mod.UiComponent{
        .ptr = pr_dropdown_comp_ptr,
        .vtable = &ui_mod.pr_dropdown.PRDropdownComponent.vtable,
        .z_index = ui_mod.pr_dropdown.PRDropdownComponent.component_z_index,
    };
    try ui.register(pr_dropdown_component);

    const pill_group_component = try ui_mod.pill_group.PillGroupComponent.create(allocator, help_comp_ptr, recent_folders_comp_ptr, worktree_comp_ptr, pr_dropdown_comp_ptr);
    try ui.register(pill_group_component);
    const toast_component = try ui_mod.toast.ToastComponent.init(allocator);
    try ui.register(toast_component.asComponent());
    ui.toast_component = toast_component;
    const escape_component = try ui_mod.escape_hold.EscapeHoldComponent.init(allocator, &ui_font);
    try ui.register(escape_component.asComponent());
    const hotkey_component = try ui_mod.hotkey_indicator.HotkeyIndicatorComponent.init(allocator, &ui_font);
    try ui.register(hotkey_component.asComponent());
    ui.hotkey_component = hotkey_component;
    const restart_component = try ui_mod.restart_buttons.RestartButtonsComponent.init(allocator);
    try ui.register(restart_component.asComponent());
    const quit_confirm_component = try ui_mod.quit_confirm.QuitConfirmComponent.init(allocator);
    try ui.register(quit_confirm_component.asComponent());
    const quit_blocking_overlay_component = try ui_mod.quit_blocking_overlay.QuitBlockingOverlayComponent.init(allocator);
    try ui.register(quit_blocking_overlay_component.asComponent());
    const confirm_dialog_component = try ui_mod.confirm_dialog.ConfirmDialogComponent.init(allocator);
    try ui.register(confirm_dialog_component.asComponent());
    const global_shortcuts_component = try ui_mod.global_shortcuts.GlobalShortcutsComponent.create(allocator);
    try ui.register(global_shortcuts_component);
    const cwd_bar_component = try ui_mod.cwd_bar.CwdBarComponent.init(allocator);
    try ui.register(cwd_bar_component.asComponent());
    const metrics_overlay_component = try ui_mod.metrics_overlay.MetricsOverlayComponent.init(allocator);
    try ui.register(metrics_overlay_component.asComponent());
    const diff_overlay_component = try ui_mod.diff_overlay.DiffOverlayComponent.init(allocator, io);
    try ui.register(diff_overlay_component.asComponent());
    const reader_overlay_component = try ui_mod.reader_overlay.ReaderOverlayComponent.init(allocator, &opener, sessions);
    try ui.register(reader_overlay_component.asComponent());
    const story_overlay_component = try ui_mod.story_overlay.StoryOverlayComponent.init(allocator, io, &opener);
    try ui.register(story_overlay_component.asComponent());
    const selection_agent_overlay_component = try ui_mod.selection_agent_overlay.SelectionAgentOverlayComponent.init(allocator);
    try ui.register(selection_agent_overlay_component.asComponent());

    session_interaction_component.animations_enabled = animations_enabled;
    toast_component.animations_enabled = animations_enabled;
    cwd_bar_component.animations_enabled = animations_enabled;
    escape_component.animations_enabled = animations_enabled;
    quit_blocking_overlay_component.animations_enabled = animations_enabled;
    picker.animations_enabled = animations_enabled;
    inline for (.{ help_comp_ptr, recent_folders_comp_ptr, worktree_comp_ptr, pr_dropdown_comp_ptr, diff_overlay_component, reader_overlay_component, story_overlay_component }) |component| {
        component.overlay.animations_enabled = animations_enabled;
    }

    // Main loop: optionally wait for the next wake-worthy event, then handle SDL
    // input, feed PTY output into terminals, apply async notifications, drive
    // animations, and render at the current cadence.
    var last_render_ns: i128 = 0;
    var last_input_ns: i128 = 0;
    var next_wait_timeout_ms: ?c_int = null;
    var first_frame = true;
    var terminal_focus: input_keys.TerminalFocus = .{};
    var window_focused = (c.SDL_GetWindowFlags(sdl.window) & c.SDL_WINDOW_INPUT_FOCUS) != 0;
    while (running) {
        window_position_repair.check(sdl.window);
        var next_event = waitForNextFrame(next_wait_timeout_ms);
        const frame_start_ns: i128 = clock.nowNanos(io);
        const now = clock.nowMillis(io);
        const window_flags = c.SDL_GetWindowFlags(sdl.window);
        const window_occluded = (window_flags & c.SDL_WINDOW_OCCLUDED) != 0;
        metrics_mod.increment(.loop_iterations);
        if (relaunch_trace_frames > 0) {
            log.info("frame trace start mode={s} grid_resizing={} grid={d}x{d}", .{
                @tagName(anim_state.mode),
                grid.is_resizing,
                grid.cols,
                grid.rows,
            });
        }

        var event: c.SDL_Event = undefined;
        var processed_event = false;
        while (true) {
            if (next_event) |ready_event| {
                event = ready_event;
                next_event = null;
            } else if (!c.SDL_PollEvent(&event)) {
                break;
            }
            if (platform.isWakeEvent(&sdl, &event)) continue;
            // Preserve focus edges and their order relative to keystrokes
            // even when SDL delivers several events in the same frame.
            switch (event.type) {
                c.SDL_EVENT_WINDOW_FOCUS_GAINED => window_focused = true,
                c.SDL_EVENT_WINDOW_FOCUS_LOST => window_focused = false,
                else => {},
            }
            defer terminal_focus.update(sessions[anim_state.focused_session], window_focused);
            if (anim_state.focused_session != last_focused_session) {
                const previous_session = last_focused_session;
                input_text.clearImeComposition(sessions[previous_session], &ime_composition) catch |err| {
                    std.debug.print("Failed to clear IME composition: {}\n", .{err});
                };
                ime_composition.reset();
                last_focused_session = anim_state.focused_session;
            }
            processed_event = true;
            switch (event.type) {
                c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP, c.SDL_EVENT_TEXT_INPUT, c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP, c.SDL_EVENT_MOUSE_WHEEL, c.SDL_EVENT_MOUSE_MOTION => last_input_ns = frame_start_ns,
                else => {},
            }
            if (sdl_mouse_workaround.mayStaleWindowPosition(event.type)) window_position_repair.check(sdl.window);
            var scaled_event = layout.scaleEventToRender(&event, scale_x, scale_y);
            if (builtin.target.os.tag == .macos and scaled_event.type == c.SDL_EVENT_KEY_DOWN) {
                const key = scaled_event.key.key;
                const mod = scaled_event.key.mod;
                const has_gui = (mod & c.SDL_KMOD_GUI) != 0;
                const has_blocking_mod = (mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT)) != 0;
                if (has_gui and !has_blocking_mod and key == c.SDLK_W) {
                    // Use 2 frames to cover the delay between Cmd+W and SDL delivering a close request.
                    // A single frame is not always enough to suppress the close in the next loop.
                    window_close_suppress_countdown = 2;
                }
            }
            const focused_has_foreground_process = foreground_cache.get(now, anim_state.focused_session, sessions);
            const host_snapshot = ui_host.makeUiHost(
                now,
                render_width,
                render_height,
                window_focused,
                ui_scale,
                cell_width_pixels,
                cell_height_pixels,
                grid.cols,
                grid.rows,
                full_cols,
                full_rows,
                &anim_state,
                sessions,
                session_ui_info,
                session_interaction_component.viewSlice(),
                focused_has_foreground_process,
                &theme,
            );
            var event_ui_host = host_snapshot;
            ui_host.applyMouseContext(&ui, &event_ui_host, &scaled_event);

            if (scaled_event.type == c.SDL_EVENT_KEY_DOWN) {
                terminal_key_presses.beginPress(&scaled_event);
                deferred_escape.observePress(scaled_event.key.key, scaled_event.key.mod, scaled_event.key.repeat);
            }
            const ui_consumed = ui.handleEvent(&event_ui_host, &scaled_event);
            if (scaled_event.type == c.SDL_EVENT_KEY_UP) {
                if (terminal_key_presses.take(scaled_event.key.scancode)) |target| {
                    try input_keys.sendToTarget(sessions, target, scaled_event.key.mod, .release);
                    continue;
                }
                if (scaled_event.key.key == c.SDLK_ESCAPE and ui_consumed) _ = deferred_escape.take();
            }
            if (scaled_event.type == c.SDL_EVENT_KEY_DOWN and scaled_event.key.key == c.SDLK_ESCAPE and
                !scaled_event.key.repeat and
                (scaled_event.key.mod & (c.SDL_KMOD_SHIFT | c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT | c.SDL_KMOD_GUI)) == 0 and
                input.canHandleEscapePress(anim_state.mode) and (!ui_consumed or escape_component.gesture.active))
            {
                deferred_escape.arm(sessions[anim_state.focused_session]);
            }
            if (ui_consumed) continue;
            if (scaled_event.type == c.SDL_EVENT_KEY_DOWN and scaled_event.key.repeat) {
                if (try terminal_key_presses.handleRepeat(sessions, &scaled_event)) continue;
            }

            switch (scaled_event.type) {
                c.SDL_EVENT_QUIT => {
                    if (quit_teardown.active) continue;
                    if (handleQuitRequest(sessions[0..], quit_confirm_component)) {
                        if (startQuitFlow(io, &quit_teardown, sessions[0..], quit_blocking_overlay_component)) {
                            running = false;
                        }
                    }
                },
                c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => {
                    if (quit_teardown.active) continue;
                    if (builtin.target.os.tag == .macos and window_close_suppress_countdown > 0) {
                        // Reset immediately so we only suppress this close request.
                        window_close_suppress_countdown = 0;
                        continue;
                    }
                    if (handleQuitRequest(sessions[0..], quit_confirm_component)) {
                        if (startQuitFlow(io, &quit_teardown, sessions[0..], quit_blocking_overlay_component)) {
                            running = false;
                        }
                    }
                },
                c.SDL_EVENT_WINDOW_DESTROYED => {
                    running = false;
                },
                c.SDL_EVENT_WINDOW_MOVED => {
                    window_x = scaled_event.window.data1;
                    window_y = scaled_event.window.data2;

                    persistence.window.x = window_x;
                    persistence.window.y = window_y;
                    markPersistenceDirty(&persistence_dirty, &persistence_dirty_since_ms, now);
                },
                c.SDL_EVENT_WINDOW_RESIZED => {
                    layout.updateRenderSizes(sdl.window, &window_width_points, &window_height_points, &render_width, &render_height, &scale_x, &scale_y);
                    const prev_scale = ui_scale;
                    ui_scale = @max(scale_x, scale_y);
                    var scale_change_ctx = RuntimeScaleChangeContext{
                        .allocator = allocator,
                        .io = io,
                        .renderer = renderer,
                        .shared_font_cache = &shared_font_cache,
                        .ui_font_cache = &ui_font_cache,
                        .font_size = font_size,
                        .ui_scale = ui_scale,
                        .metrics_ptr = metrics_ptr,
                        .font = &font,
                        .ui_font = &ui_font,
                        .ui = &ui,
                        .sessions = sessions,
                        .render_width = render_width,
                        .render_height = render_height,
                        .anim_state = &anim_state,
                        .grid_cols = grid.cols,
                        .grid_rows = grid.rows,
                        .grid_font_scale = config.grid.font_scale,
                        .full_cols = &full_cols,
                        .full_rows = &full_rows,
                        .session_interaction_component = session_interaction_component,
                    };
                    try applyScaleChangeAndResize(
                        RuntimeScaleChangeContext,
                        font_mod.Font.InitError,
                        &scale_change_ctx,
                        prev_scale,
                        ui_scale,
                        reloadRuntimeFontsForScaleChange,
                        applyRuntimeResizeForScaleChange,
                    );
                    cell_width_pixels = @divFloor(render_width, @as(c_int, @intCast(grid.cols)));
                    cell_height_pixels = @divFloor(render_height, @as(c_int, @intCast(grid.rows)));

                    std.debug.print("Window resized to: {d}x{d} (render {d}x{d}), terminal size: {d}x{d}\n", .{ window_width_points, window_height_points, render_width, render_height, full_cols, full_rows });

                    persistence.window.width = window_width_points;
                    persistence.window.height = window_height_points;
                    persistence.window.x = window_x;
                    persistence.window.y = window_y;
                    markPersistenceDirty(&persistence_dirty, &persistence_dirty_since_ms, now);
                },
                c.SDL_EVENT_WINDOW_FOCUS_LOST => {
                    if (builtin.target.os.tag == .macos) {
                        if (text_input_active) {
                            platform.stopTextInput(sdl.window);
                            text_input_active = false;
                        }
                    }
                    ime_composition.reset();
                },
                c.SDL_EVENT_WINDOW_FOCUS_GAINED => {
                    if (builtin.target.os.tag == .macos) {
                        input_source_tracker.restore() catch |err| {
                            log.warn("Failed to restore input source: {}", .{err});
                        };
                        // Reset text input so macOS restores the per-document input source.
                        if (text_input_active) {
                            platform.stopTextInput(sdl.window);
                        }
                        platform.startTextInput(sdl.window);
                        text_input_active = true;
                    }
                },
                c.SDL_EVENT_KEYMAP_CHANGED => {
                    if (builtin.target.os.tag == .macos) {
                        input_source_tracker.capture() catch |err| {
                            log.warn("Failed to capture input source: {}", .{err});
                        };
                    }
                },
                c.SDL_EVENT_TEXT_INPUT => {
                    const focused = sessions[anim_state.focused_session];
                    input_text.handleTextInput(focused, &ime_composition, scaled_event.text.text, session_interaction_component) catch |err| {
                        std.debug.print("Text input failed: {}\n", .{err});
                    };
                    if (anim_state.mode == .Grid) {
                        session_interaction_component.setAttention(anim_state.focused_session, false, now);
                    }
                },
                c.SDL_EVENT_TEXT_EDITING => {
                    const focused = sessions[anim_state.focused_session];
                    input_text.handleTextEditing(
                        focused,
                        &ime_composition,
                        scaled_event.edit.text,
                        scaled_event.edit.start,
                        scaled_event.edit.length,
                        session_interaction_component,
                    ) catch |err| {
                        std.debug.print("Edit input failed: {}\n", .{err});
                    };
                },
                c.SDL_EVENT_DROP_FILE => {
                    const drop_path_ptr = scaled_event.drop.data;
                    if (drop_path_ptr == null) continue;
                    const drop_path = std.mem.span(drop_path_ptr.?);
                    if (drop_path.len == 0) continue;

                    const mouse_x: c_int = @intFromFloat(scaled_event.drop.x);
                    const mouse_y: c_int = @intFromFloat(scaled_event.drop.y);

                    const hovered_session = layout.calculateHoveredSession(
                        io,
                        mouse_x,
                        mouse_y,
                        &anim_state,
                        cell_width_pixels,
                        cell_height_pixels,
                        render_width,
                        render_height,
                        grid.cols,
                        grid.rows,
                    ) orelse continue;

                    var session = sessions[hovered_session];
                    try session.ensureSpawnedWithLoop(&loop);

                    const escaped = worktree.shellQuotePath(allocator, drop_path) catch |err| {
                        std.debug.print("Failed to escape dropped path: {}\n", .{err});
                        continue;
                    };
                    defer allocator.free(escaped);

                    terminal_actions.pasteText(session, allocator, escaped, session_interaction_component) catch |err| switch (err) {
                        error.NoTerminal => ui.showToast("No terminal to paste into", now),
                        error.NoShell => ui.showToast("Shell not available", now),
                        else => std.debug.print("Failed to paste dropped path: {}\n", .{err}),
                    };
                },
                c.SDL_EVENT_KEY_DOWN => {
                    const key = scaled_event.key.key;
                    const mod = scaled_event.key.mod;
                    const focused = sessions[anim_state.focused_session];

                    const has_gui = (mod & c.SDL_KMOD_GUI) != 0;
                    const has_blocking_mod = (mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT)) != 0;
                    const terminal_shortcut: ?usize = if (worktree_comp_ptr.overlay.state == .Closed)
                        input.terminalSwitchShortcut(key, mod, grid.cols * grid.rows)
                    else
                        null;

                    if (has_gui and !has_blocking_mod and key == c.SDLK_Q) {
                        if (quit_teardown.active) continue;
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘Q", now);
                        if (handleQuitRequest(sessions[0..], quit_confirm_component)) {
                            if (startQuitFlow(io, &quit_teardown, sessions[0..], quit_blocking_overlay_component)) {
                                running = false;
                            }
                        }
                        continue;
                    }

                    if (has_gui and !has_blocking_mod and key == c.SDLK_W) {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘W", now);
                        const session_idx = anim_state.focused_session;
                        const session = sessions[session_idx];

                        if (!session.spawned) {
                            log.info("close requested on unspawned session idx={d} mode={s}", .{ session_idx, @tagName(anim_state.mode) });
                            continue;
                        }

                        if (session.hasForegroundProcess()) {
                            confirm_dialog_component.show(
                                "Delete Terminal?",
                                "A process is running. Delete anyway?",
                                "Delete",
                                "Cancel",
                                .{ .DespawnSession = session_idx },
                            );
                        } else {
                            const spawned_count = countSpawnedSessions(sessions);
                            log.info("close requested idx={d} spawned_count={d} mode={s}", .{
                                session_idx,
                                spawned_count,
                                @tagName(anim_state.mode),
                            });
                            if (spawned_count == 1) {
                                var working_dir = WorkingDir.init(allocator, session.cwd_path);
                                defer working_dir.deinit(allocator);

                                log.info("relaunching last session idx={d} grid_resizing={}", .{
                                    session_idx,
                                    grid.is_resizing,
                                });
                                relaunch_trace_frames = 120;
                                try session.relaunch(working_dir.cwd_z, &loop);
                                session_interaction_component.resetView(session_idx);
                                session_interaction_component.setStatus(session_idx, .running);
                                session_interaction_component.setAttention(session_idx, false, now);
                                session.markDirty();
                                grid.cancelResize();
                                log.info("relaunch complete idx={d} spawned={} dead={}", .{
                                    session_idx,
                                    session.spawned,
                                    session.dead,
                                });
                                anim_state.mode = .Full;
                                continue;
                            }

                            // If in full view, collapse to grid first
                            if (anim_state.mode == .Full) {
                                if (animations_enabled) {
                                    grid_nav.startCollapseToGrid(&anim_state, now, cell_width_pixels, cell_height_pixels, render_width, render_height, grid.cols);
                                } else {
                                    anim_state.mode = .Grid;
                                }
                            }

                            var old_positions: ?std.ArrayList(SessionIndexSnapshot) = null;
                            defer if (old_positions) |*snapshots| {
                                snapshots.deinit(allocator);
                            };
                            if (animations_enabled and anim_state.mode == .Grid) {
                                old_positions = collectSessionIndexSnapshots(sessions, allocator) catch |err| blk: {
                                    std.debug.print("Failed to snapshot session positions: {}\n", .{err});
                                    break :blk null;
                                };
                            }

                            // Close the terminal
                            session.despawn(allocator);
                            session_interaction_component.resetView(session_idx);
                            session.markDirty();

                            compactSessions(sessions, session_interaction_component.viewSlice(), &render_cache, &anim_state);

                            // Count remaining spawned sessions after closing
                            const remaining_count = countSpawnedSessions(sessions);
                            const max_spawned_idx = highestSpawnedIndex(sessions);
                            const required_slots = if (max_spawned_idx) |max_idx| max_idx + 1 else 0;

                            // Don't shrink below 1 terminal
                            if (remaining_count == 0) {
                                // Re-spawn a fresh terminal in slot 0
                                try sessions[0].ensureSpawnedWithLoop(&loop);
                                anim_state.focused_session = 0;
                                grid.cols = 1;
                                grid.rows = 1;
                                cell_width_pixels = render_width;
                                cell_height_pixels = render_height;
                                anim_state.mode = .Full;
                                applyTerminalLayout(sessions, allocator, &font, render_width, render_height, ui_scale, &anim_state, grid.cols, grid.rows, config.grid.font_scale, &full_cols, &full_rows, session_interaction_component);
                            } else if (remaining_count == 1) {
                                // Only 1 terminal remains - go directly to Full mode, no resize animation
                                grid.cols = 1;
                                grid.rows = 1;
                                cell_width_pixels = render_width;
                                cell_height_pixels = render_height;
                                if (!sessions[anim_state.focused_session].spawned) {
                                    for (sessions, 0..) |s, idx| {
                                        if (s.spawned) {
                                            anim_state.focused_session = idx;
                                            break;
                                        }
                                    }
                                }
                                anim_state.mode = .Full;
                                applyTerminalLayout(sessions, allocator, &font, render_width, render_height, ui_scale, &anim_state, grid.cols, grid.rows, config.grid.font_scale, &full_cols, &full_rows, session_interaction_component);
                            } else {
                                const new_dims = GridLayout.calculateDimensions(required_slots);
                                const should_shrink = new_dims.cols < grid.cols or new_dims.rows < grid.rows;

                                if (should_shrink) {
                                    const can_animate_reflow = animations_enabled and anim_state.mode == .Grid;
                                    const grid_will_resize = new_dims.cols != grid.cols or new_dims.rows != grid.rows;
                                    if (can_animate_reflow) {
                                        if (old_positions) |snapshots| {
                                            var move_result: ?SessionMoves = collectSessionMovesFromSnapshots(sessions, snapshots.items, allocator) catch |err| blk: {
                                                std.debug.print("Failed to collect session moves: {}\n", .{err});
                                                break :blk null;
                                            };
                                            if (move_result) |*moves| {
                                                defer moves.list.deinit(allocator);
                                                if (grid_will_resize or moves.moved) {
                                                    grid.startResize(new_dims.cols, new_dims.rows, now, render_width, render_height, moves.list.items) catch |err| {
                                                        std.debug.print("Failed to start grid resize animation: {}\n", .{err});
                                                    };
                                                    anim_state.mode = .GridResizing;
                                                } else {
                                                    grid.cols = new_dims.cols;
                                                    grid.rows = new_dims.rows;
                                                }
                                            } else {
                                                grid.cols = new_dims.cols;
                                                grid.rows = new_dims.rows;
                                            }
                                        } else {
                                            grid.cols = new_dims.cols;
                                            grid.rows = new_dims.rows;
                                        }
                                    } else {
                                        grid.cols = new_dims.cols;
                                        grid.rows = new_dims.rows;
                                    }

                                    cell_width_pixels = @divFloor(render_width, @as(c_int, @intCast(grid.cols)));
                                    cell_height_pixels = @divFloor(render_height, @as(c_int, @intCast(grid.rows)));
                                    applyTerminalLayout(sessions, allocator, &font, render_width, render_height, ui_scale, &anim_state, grid.cols, grid.rows, config.grid.font_scale, &full_cols, &full_rows, session_interaction_component);

                                    // Update focus to a valid session
                                    if (!sessions[anim_state.focused_session].spawned) {
                                        var new_focus: usize = 0;
                                        for (sessions, 0..) |s, idx| {
                                            if (s.spawned) {
                                                new_focus = idx;
                                                break;
                                            }
                                        }
                                        anim_state.focused_session = new_focus;
                                    }

                                    std.debug.print("Grid shrunk to {d}x{d} with {d} terminals\n", .{ grid.cols, grid.rows, remaining_count });
                                } else {
                                    const can_animate_reflow = animations_enabled and anim_state.mode == .Grid;
                                    if (can_animate_reflow) {
                                        if (old_positions) |snapshots| {
                                            var move_result: ?SessionMoves = collectSessionMovesFromSnapshots(sessions, snapshots.items, allocator) catch |err| blk: {
                                                std.debug.print("Failed to collect session moves: {}\n", .{err});
                                                break :blk null;
                                            };
                                            if (move_result) |*moves| {
                                                defer moves.list.deinit(allocator);
                                                if (moves.moved) {
                                                    grid.startResize(grid.cols, grid.rows, now, render_width, render_height, moves.list.items) catch |err| {
                                                        std.debug.print("Failed to start grid reflow animation: {}\n", .{err});
                                                    };
                                                    anim_state.mode = .GridResizing;
                                                }
                                            }
                                        }
                                    }
                                    // Grid doesn't need to shrink, just update focus if needed
                                    if (!sessions[anim_state.focused_session].spawned) {
                                        // Find the next spawned session
                                        var new_focus: usize = 0;
                                        for (sessions, 0..) |s, idx| {
                                            if (s.spawned) {
                                                new_focus = idx;
                                                break;
                                            }
                                        }
                                        anim_state.focused_session = new_focus;
                                    }
                                }
                            }
                        }
                        continue;
                    }

                    if (key == c.SDLK_K and has_gui and !has_blocking_mod) {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘K", now);
                        terminal_actions.clearTerminal(focused);
                        ui.showToast("Cleared terminal", now);
                    } else if (key == c.SDLK_C and has_gui and !has_blocking_mod) {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘C", now);
                        terminal_actions.copySelectionToClipboard(focused, allocator, &ui, now) catch |err| {
                            std.debug.print("Copy failed: {}\n", .{err});
                        };
                    } else if (key == c.SDLK_V and has_gui and !has_blocking_mod) {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘V", now);
                        // Opt-in: if the clipboard holds an image, forward Ctrl+V so a
                        // CLI in the terminal inlines it; otherwise paste text as usual.
                        var handled_paste = false;
                        if (config.paste.image_passthrough) {
                            handled_paste = terminal_actions.tryPasteImagePassthrough(focused, allocator, &ui, now, session_interaction_component) catch |err| blk: {
                                std.debug.print("Image paste passthrough failed: {}\n", .{err});
                                break :blk false;
                            };
                        }
                        if (!handled_paste) {
                            terminal_actions.pasteClipboardIntoSession(focused, allocator, &ui, now, session_interaction_component) catch |err| {
                                std.debug.print("Paste failed: {}\n", .{err});
                            };
                        }
                    } else if (input.fontSizeShortcut(key, mod)) |direction| {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey(if (direction == .increase) "⌘+" else "⌘-", now);
                        const delta: c_int = if (direction == .increase) font_step else -font_step;
                        const target_size = std.math.clamp(font_size + delta, min_font_size, max_font_size);

                        if (target_size != font_size) {
                            const new_font = try initSharedFont(allocator, renderer, &shared_font_cache, layout.scaledFontSize(target_size, ui_scale));
                            font.deinit();
                            font = new_font;
                            font.metrics = metrics_ptr;
                            font_size = target_size;

                            applyTerminalLayout(sessions, allocator, &font, render_width, render_height, ui_scale, &anim_state, grid.cols, grid.rows, config.grid.font_scale, &full_cols, &full_rows, session_interaction_component);
                            std.debug.print("Font size -> {d}px, terminal size: {d}x{d}\n", .{ font_size, full_cols, full_rows });

                            persistence.font_size = font_size;
                            markPersistenceDirty(&persistence_dirty, &persistence_dirty_since_ms, now);
                        }

                        var notification_buf: [64]u8 = undefined;
                        const notification_msg = std.fmt.bufPrint(&notification_buf, "Font size: {d}pt", .{font_size}) catch |err| blk: {
                            log.warn("failed to format font size toast: {}", .{err});
                            break :blk "Font size changed";
                        };
                        ui.showToast(notification_msg, now);
                    } else if (key == c.SDLK_N and has_gui and !has_blocking_mod and (anim_state.mode == .Full or anim_state.mode == .Grid)) {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘N", now);

                        // Count currently spawned sessions
                        const spawned_count = countSpawnedSessions(sessions);

                        // Check if we need to expand the grid
                        if (grid.needsExpansion(spawned_count)) {
                            // Calculate new grid dimensions
                            const new_dims = GridLayout.calculateDimensions(spawned_count + 1);
                            if (new_dims.cols * new_dims.rows > grid_layout.max_terminals) {
                                ui.showToast("Maximum terminals reached", now);
                                continue;
                            }

                            // Get working directory from focused session
                            var working_dir = WorkingDir.init(allocator, focused.cwd_path);
                            defer working_dir.deinit(allocator);

                            const new_capacity = new_dims.cols * new_dims.rows;
                            const new_idx = findNextFreeSlotAfter(sessions, new_capacity, anim_state.focused_session) orelse {
                                ui.showToast("All terminals in use", now);
                                continue;
                            };

                            // Collect active sessions for animation
                            var moves = collectSessionMovesCurrent(sessions, allocator) catch |err| {
                                std.debug.print("Failed to collect session moves: {}\n", .{err});
                                continue;
                            };
                            defer moves.deinit(allocator);

                            // Update grid dimensions and start animation
                            if (animations_enabled) {
                                grid.startResize(new_dims.cols, new_dims.rows, now, render_width, render_height, moves.items) catch |err| {
                                    std.debug.print("Failed to start grid resize animation: {}\n", .{err});
                                };
                                anim_state.mode = .GridResizing;
                            } else {
                                grid.cols = new_dims.cols;
                                grid.rows = new_dims.rows;
                            }

                            // Spawn new terminal
                            try sessions[new_idx].ensureSpawnedWithDir(working_dir.cwd_z, &loop);
                            session_interaction_component.setStatus(new_idx, .running);
                            session_interaction_component.setAttention(new_idx, false, now);

                            // Update cell dimensions for new grid
                            cell_width_pixels = @divFloor(render_width, @as(c_int, @intCast(grid.cols)));
                            cell_height_pixels = @divFloor(render_height, @as(c_int, @intCast(grid.rows)));
                            applyTerminalLayout(sessions, allocator, &font, render_width, render_height, ui_scale, &anim_state, grid.cols, grid.rows, config.grid.font_scale, &full_cols, &full_rows, session_interaction_component);

                            session_interaction_component.clearSelection(anim_state.focused_session);
                            session_interaction_component.clearSelection(new_idx);

                            anim_state.previous_session = anim_state.focused_session;
                            anim_state.focused_session = new_idx;

                            const buf_size = grid_nav.gridNotificationBufferSize(grid.cols, grid.rows);
                            const notification_buf = try allocator.alloc(u8, buf_size);
                            defer allocator.free(notification_buf);
                            const notification_msg = try grid_nav.formatGridNotification(notification_buf, new_idx, grid.cols, grid.rows);
                            ui.showToast(notification_msg, now);
                            std.debug.print("Grid expanded to {d}x{d}, new terminal at index {d}\n", .{ grid.cols, grid.rows, new_idx });
                        } else {
                            // Grid has space, find next free slot
                            const target_idx: ?usize = if (!focused.spawned)
                                anim_state.focused_session
                            else
                                findNextFreeSlotAfter(sessions, grid.capacity(), anim_state.focused_session);

                            if (target_idx) |next_free_idx| {
                                var working_dir = WorkingDir.init(allocator, focused.cwd_path);
                                defer working_dir.deinit(allocator);

                                try sessions[next_free_idx].ensureSpawnedWithDir(working_dir.cwd_z, &loop);
                                session_interaction_component.setStatus(next_free_idx, .running);
                                session_interaction_component.setAttention(next_free_idx, false, now);

                                session_interaction_component.clearSelection(anim_state.focused_session);
                                session_interaction_component.clearSelection(next_free_idx);

                                anim_state.previous_session = anim_state.focused_session;
                                anim_state.focused_session = next_free_idx;

                                const buf_size = grid_nav.gridNotificationBufferSize(grid.cols, grid.rows);
                                const notification_buf = try allocator.alloc(u8, buf_size);
                                defer allocator.free(notification_buf);
                                const notification_msg = try grid_nav.formatGridNotification(notification_buf, next_free_idx, grid.cols, grid.rows);
                                ui.showToast(notification_msg, now);
                            } else {
                                ui.showToast("All terminals in use", now);
                            }
                        }
                    } else if (terminal_shortcut) |idx| {
                        const hotkey_label = input.terminalHotkeyLabel(idx) orelse "⌘?";
                        if (config.ui.show_hotkey_feedback) ui.showHotkey(hotkey_label, now);

                        if (anim_state.mode == .Grid) {
                            try sessions[idx].ensureSpawnedWithLoop(&loop);
                            session_interaction_component.setStatus(idx, .running);
                            session_interaction_component.setAttention(idx, false, now);

                            const grid_row: c_int = @intCast(idx / grid.cols);
                            const grid_col: c_int = @intCast(idx % grid.cols);
                            const start_rect = Rect{
                                .x = grid_col * cell_width_pixels,
                                .y = grid_row * cell_height_pixels,
                                .w = cell_width_pixels,
                                .h = cell_height_pixels,
                            };
                            const target_rect = Rect{ .x = 0, .y = 0, .w = render_width, .h = render_height };

                            anim_state.focused_session = idx;
                            if (animations_enabled) {
                                anim_state.mode = .Expanding;
                                anim_state.start_time = now;
                                anim_state.start_rect = start_rect;
                                anim_state.target_rect = target_rect;
                            } else {
                                anim_state.mode = .Full;
                                anim_state.start_time = now;
                                anim_state.start_rect = target_rect;
                                anim_state.target_rect = target_rect;
                                anim_state.previous_session = idx;
                            }
                            std.debug.print("Expanding session via hotkey: {d}\n", .{idx});
                        } else if (anim_state.mode == .Full and idx != anim_state.focused_session) {
                            try sessions[idx].ensureSpawnedWithLoop(&loop);
                            session_interaction_component.clearSelection(anim_state.focused_session);
                            session_interaction_component.clearSelection(idx);
                            session_interaction_component.setStatus(idx, .running);
                            session_interaction_component.setAttention(idx, false, now);
                            anim_state.focused_session = idx;

                            const buf_size = grid_nav.gridNotificationBufferSize(grid.cols, grid.rows);
                            const notification_buf = try allocator.alloc(u8, buf_size);
                            defer allocator.free(notification_buf);
                            const notification_msg = try grid_nav.formatGridNotification(notification_buf, idx, grid.cols, grid.rows);
                            ui.showToast(notification_msg, now);
                            std.debug.print("Switched to session via hotkey: {d}\n", .{idx});
                        }
                    } else if (input.gridNavShortcut(key, mod)) |direction| {
                        if (anim_state.mode == .Grid) {
                            if (config.ui.show_hotkey_feedback) {
                                const arrow = switch (direction) {
                                    .up => "⌘↑",
                                    .down => "⌘↓",
                                    .left => "⌘←",
                                    .right => "⌘→",
                                };
                                ui.showHotkey(arrow, now);
                            }
                            try grid_nav.navigateGrid(&anim_state, sessions, session_interaction_component, direction, now, true, false, grid.cols, grid.rows, &loop);
                            const new_session = anim_state.focused_session;
                            session_interaction_component.triggerNavWave(new_session, now);
                            std.debug.print("Grid nav to session {d} (with wrapping)\n", .{new_session});
                        } else if (anim_state.mode == .Full) {
                            if (config.ui.show_hotkey_feedback) {
                                const arrow = switch (direction) {
                                    .up => "⌘↑",
                                    .down => "⌘↓",
                                    .left => "⌘←",
                                    .right => "⌘→",
                                };
                                ui.showHotkey(arrow, now);
                            }
                            try grid_nav.navigateGrid(&anim_state, sessions, session_interaction_component, direction, now, true, animations_enabled, grid.cols, grid.rows, &loop);

                            const buf_size = grid_nav.gridNotificationBufferSize(grid.cols, grid.rows);
                            const notification_buf = try allocator.alloc(u8, buf_size);
                            defer allocator.free(notification_buf);
                            const notification_msg = try grid_nav.formatGridNotification(notification_buf, anim_state.focused_session, grid.cols, grid.rows);
                            ui.showToast(notification_msg, now);

                            std.debug.print("Full mode grid nav to session {d}\n", .{anim_state.focused_session});
                        } else {
                            if (focused.spawned and !focused.dead) {
                                session_interaction_component.resetScrollIfNeeded(anim_state.focused_session);
                                try terminal_key_presses.handlePress(focused, &scaled_event);
                            }
                        }
                    } else if (input.expandTerminalShortcut(key, mod) and anim_state.mode == .Grid) {
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘↵", now);
                        if (countSpawnedSessions(sessions) == 1) {
                            continue;
                        }
                        const clicked_session = anim_state.focused_session;
                        try sessions[clicked_session].ensureSpawnedWithLoop(&loop);

                        session_interaction_component.setStatus(clicked_session, .running);
                        session_interaction_component.setAttention(clicked_session, false, now);

                        const grid_row: c_int = @intCast(clicked_session / grid.cols);
                        const grid_col: c_int = @intCast(clicked_session % grid.cols);
                        const start_rect = Rect{
                            .x = grid_col * cell_width_pixels,
                            .y = grid_row * cell_height_pixels,
                            .w = cell_width_pixels,
                            .h = cell_height_pixels,
                        };
                        const target_rect = Rect{ .x = 0, .y = 0, .w = render_width, .h = render_height };

                        anim_state.focused_session = clicked_session;
                        if (animations_enabled) {
                            anim_state.mode = .Expanding;
                            anim_state.start_time = now;
                            anim_state.start_rect = start_rect;
                            anim_state.target_rect = target_rect;
                        } else {
                            anim_state.mode = .Full;
                            anim_state.start_time = now;
                            anim_state.start_rect = target_rect;
                            anim_state.target_rect = target_rect;
                            anim_state.previous_session = clicked_session;
                        }
                        std.debug.print("Expanding session: {d}\n", .{clicked_session});
                    } else if (focused.spawned and !focused.dead and !input_keys.isModifierKey(key) and
                        (key != c.SDLK_ESCAPE or (mod & (c.SDL_KMOD_SHIFT | c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT | c.SDL_KMOD_GUI)) != 0))
                    {
                        session_interaction_component.resetScrollIfNeeded(anim_state.focused_session);
                        if (anim_state.mode == .Grid) {
                            session_interaction_component.setAttention(anim_state.focused_session, false, now);
                        }
                        try terminal_key_presses.handlePress(focused, &scaled_event);
                    }
                },
                c.SDL_EVENT_KEY_UP => {
                    const key = scaled_event.key.key;
                    if (key == c.SDLK_ESCAPE) {
                        try deferred_escape.release(sessions, anim_state.mode);
                    }
                },
                else => {},
            }
        }

        if (!running) break;

        loop.run(.no_wait) catch |err| {
            log.err("xev loop run failed: {}", .{err});
            return err;
        };
        if (relaunch_trace_frames > 0) {
            log.info("frame trace after xev run", .{});
        }

        pty_wake_pending.store(false, .seq_cst);

        window_focused = (c.SDL_GetWindowFlags(sdl.window) & c.SDL_WINDOW_INPUT_FOCUS) != 0;
        terminal_focus.update(sessions[anim_state.focused_session], window_focused);
        for (sessions) |session| {
            if (relaunch_trace_frames > 0 and session.spawned) {
                log.info("frame trace before process session idx={d} id={d}", .{ session.slot_index, session.id });
            }
            session.checkAlive();
            session.processOutput() catch |err| {
                reportSessionFailure(session, err, "process_output");
                session.failAndTerminate();
                continue;
            };
            terminal_focus.sync(session);
            session.flushPendingWrites() catch |err| {
                reportSessionFailure(session, err, "flush_pending_writes");
                session.failAndTerminate();
                continue;
            };
            const prev_cwd_ptr = if (session.cwd_path) |p| p.ptr else null;
            session.updateCwd(now);
            _ = session.expireSynchronizedOutput(now);
            if (session.cwd_path) |new_cwd| {
                // Compare pointers: if they differ, cwd changed (and old memory was freed by updateCwd)
                const changed = prev_cwd_ptr == null or prev_cwd_ptr != new_cwd.ptr;
                if (changed and session.cwd_settled) {
                    persistence.appendRecentFolder(allocator, new_cwd) catch |err| {
                        log.warn("failed to update recent folders: {}", .{err});
                    };
                    recent_folders_comp_ptr.setFolders(persistence.getRecentFolders());
                    markPersistenceDirty(&persistence_dirty, &persistence_dirty_since_ms, now);
                }
            }
            if (relaunch_trace_frames > 0 and session.spawned) {
                log.info("frame trace after process session idx={d} id={d}", .{ session.slot_index, session.id });
            }
        }

        const terminal_entries_changed = syncPersistenceTerminalEntriesFromSessions(&persistence, sessions, allocator) catch |err| blk: {
            log.warn("failed to sync terminal persistence state: {}", .{err});
            break :blk false;
        };
        if (terminal_entries_changed) {
            markPersistenceDirty(&persistence_dirty, &persistence_dirty_since_ms, now);
        }
        savePersistenceIfDirty(&persistence, allocator, io, &persistence_dirty, &persistence_dirty_since_ms, now);

        if (quit_teardown.isFinished()) {
            running = false;
        }
        var any_session_dirty = render_cache.anyDirty(
            sessions,
            anim_state.mode,
            anim_state.focused_session,
            anim_state.previous_session,
        );

        const spawn_context = SpawnSessionContext{
            .allocator = allocator,
            .io = io,
            .sessions = sessions,
            .grid = &grid,
            .anim_state = &anim_state,
            .session_interaction_component = session_interaction_component,
            .loop = &loop,
            .animations_enabled = animations_enabled,
            .now = now,
            .render_width = render_width,
            .render_height = render_height,
            .ui_scale = ui_scale,
            .font = &font,
            .grid_font_scale = config.grid.font_scale,
            .full_cols = &full_cols,
            .full_rows = &full_rows,
            .cell_width_pixels = &cell_width_pixels,
            .cell_height_pixels = &cell_height_pixels,
            .agent_board = &agent_board,
            .instance_id = control_instance_id.slice(),
        };

        // Track sessions spawned or restored since the last frame before their
        // first hook arrives, so `applyHook` does not drop it.
        agent_control.reconcileBoard(allocator, io, &agent_board, sessions, &agent_board_scratch);

        var notifications = notify_queue.drainAll(io);
        defer notifications.deinit(allocator);
        const had_notifications = notifications.items.len > 0;
        for (notifications.items) |note| {
            switch (note) {
                .status => |s| _ = applyStatusNotification(io, &agent_board, session_interaction_component, sessions, &anim_state, s, now),
                .review => |s| {
                    defer allocator.free(s.path);
                    if (findSessionIndexById(sessions, s.session) == null) continue;
                    diff_overlay_component.showDocument(s.path, s.session, now) catch |err| {
                        log.warn("could not open document review: {}", .{err});
                        ui.showToast(if (err == error.ReviewInProgress) "Finish or close the current review first" else "Could not open document for review", now);
                        continue;
                    };
                    if (story_overlay_component.isShown()) story_overlay_component.hide(now);
                    if (reader_overlay_component.isShown()) reader_overlay_component.hide(now);
                },
                .story => |s| {
                    if (!story_overlay_component.show(s.path, now)) {
                        ui.showToast("Failed to open story file", now);
                    }
                    allocator.free(s.path);
                },
            }
        }

        // Control requests run after this frame's hook notifications, so a
        // `require_idle` check sees every signal that arrived before it.
        var control_requests = control_queue.drainAll(io);
        defer control_requests.deinit(allocator);
        const had_control_requests = control_requests.items.len > 0;
        var control_terminations: std.ArrayList(control.PendingRequest) = .empty;
        defer failControlRequests(allocator, io, &control_terminations);
        var control_quit_requested = false;
        const control_host = ControlHost{
            .picker = &picker,
            .pending_pick = &pending_pick,
            .ui = &ui,
            .diff_overlay = diff_overlay_component,
            .reader_overlay = reader_overlay_component,
            .story_overlay = story_overlay_component,
            .metrics_overlay = metrics_overlay_component,
            .metrics_enabled = config.metrics.enabled,
            .window_focused = window_focused,
            .session_ui_info = session_ui_info,
            .theme = &theme,
            .renderer = renderer,
            .font_cache = &shared_font_cache,
            .metrics = metrics_ptr,
            .font_size = &font_size,
            .persistence = &persistence,
            .persistence_dirty = &persistence_dirty,
            .persistence_dirty_since_ms = &persistence_dirty_since_ms,
            .quit_requested = &control_quit_requested,
        };
        for (control_requests.items) |*request| {
            handleControlRequest(&spawn_context, &control_host, request, &control_terminations);
            terminal_focus.update(sessions[anim_state.focused_session], window_focused);
        }
        if (control_quit_requested and !quit_teardown.active) {
            log.info("control request quits the app", .{});
            if (startQuitFlow(io, &quit_teardown, sessions[0..], quit_blocking_overlay_component)) {
                running = false;
            }
        }

        if (pending_pick) |pending| {
            if (pending.completion.disconnected.load(.acquire)) {
                picker.hide();
                finishPick(allocator, io, control_instance_id.slice(), &pending_pick, null);
            }
        }

        drainPendingSessionSends(allocator, &pending_sends, sessions, now, &ui);

        var focused_has_foreground_process = foreground_cache.get(now, anim_state.focused_session, sessions);
        const ui_update_host = ui_host.makeUiHost(
            now,
            render_width,
            render_height,
            window_focused,
            ui_scale,
            cell_width_pixels,
            cell_height_pixels,
            grid.cols,
            grid.rows,
            full_cols,
            full_rows,
            &anim_state,
            sessions,
            session_ui_info,
            session_interaction_component.viewSlice(),
            focused_has_foreground_process,
            &theme,
        );
        ui.update(&ui_update_host);

        ui_action_loop: while (ui.popAction()) |action| switch (action) {
            .FinishPicker => |selected| {
                picker.hide();
                finishPick(allocator, io, control_instance_id.slice(), &pending_pick, selected);
            },
            .RestartSession => |idx| {
                if (idx < sessions.len) {
                    try sessions[idx].restart();
                    session_interaction_component.resetView(idx);
                    std.debug.print("UI requested restart: {d}\n", .{idx});
                }
            },
            .FocusSession => |idx| {
                if (anim_state.mode != .Grid) continue;
                if (idx >= sessions.len) continue;

                session_interaction_component.clearSelection(anim_state.focused_session);
                try sessions[idx].ensureSpawnedWithLoop(&loop);
                session_interaction_component.setStatus(idx, .running);
                session_interaction_component.setAttention(idx, false, now);

                const grid_row: c_int = @intCast(idx / grid.cols);
                const grid_col: c_int = @intCast(idx % grid.cols);
                const cell_rect = Rect{
                    .x = grid_col * cell_width_pixels,
                    .y = grid_row * cell_height_pixels,
                    .w = cell_width_pixels,
                    .h = cell_height_pixels,
                };
                const target_rect = Rect{ .x = 0, .y = 0, .w = render_width, .h = render_height };

                anim_state.focused_session = idx;
                if (animations_enabled) {
                    anim_state.mode = .Expanding;
                    anim_state.start_time = now;
                    anim_state.start_rect = cell_rect;
                    anim_state.target_rect = target_rect;
                } else {
                    anim_state.mode = .Full;
                    anim_state.start_time = now;
                    anim_state.start_rect = target_rect;
                    anim_state.target_rect = target_rect;
                    anim_state.previous_session = idx;
                }
                std.debug.print("Expanding session: {d}\n", .{idx});
            },
            .DespawnSession => |idx| {
                if (idx < sessions.len) {
                    despawnSessionAt(&spawn_context, sessions, &render_cache, idx);
                }
            },
            .RequestCollapseFocused => {
                if (anim_state.mode == .Full) {
                    const spawned_count = countSpawnedSessions(sessions);
                    if (spawned_count == 1) {
                        std.debug.print("UI requested collapse ignored (single terminal)\n", .{});
                    } else if (animations_enabled) {
                        grid_nav.startCollapseToGrid(&anim_state, now, cell_width_pixels, cell_height_pixels, render_width, render_height, grid.cols);
                    } else {
                        const grid_row: c_int = @intCast(anim_state.focused_session / grid.cols);
                        const grid_col: c_int = @intCast(anim_state.focused_session % grid.cols);
                        anim_state.mode = .Grid;
                        anim_state.start_time = now;
                        anim_state.start_rect = Rect{ .x = 0, .y = 0, .w = render_width, .h = render_height };
                        anim_state.target_rect = Rect{
                            .x = grid_col * cell_width_pixels,
                            .y = grid_row * cell_height_pixels,
                            .w = cell_width_pixels,
                            .h = cell_height_pixels,
                        };
                    }
                    std.debug.print("UI requested collapse of focused session: {d}\n", .{anim_state.focused_session});
                }
            },
            .ConfirmQuit => {
                if (!quit_teardown.active) {
                    if (startQuitFlow(io, &quit_teardown, sessions[0..], quit_blocking_overlay_component)) {
                        running = false;
                    }
                }
            },
            .OpenConfig => {
                if (config_mod.Config.getConfigPath(allocator)) |config_path| {
                    defer allocator.free(config_path);
                    if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘,", now);

                    if (builtin.target.os.tag == .macos) {
                        _ = proc.spawnDetached(io, &.{ "open", "-t", config_path }) catch |err| {
                            std.debug.print("Failed to open config file: {}\n", .{err});
                        };
                    } else {
                        opener.open(config_path) catch |err| {
                            std.debug.print("Failed to open config file: {}\n", .{err});
                        };
                    }
                    ui.showToast("Opening config file", now);
                } else |err| {
                    std.debug.print("Failed to get config path: {}\n", .{err});
                }
            },
            .SwitchWorktree => |switch_action| {
                defer allocator.free(switch_action.path);
                if (switch_action.session >= sessions.len) continue;

                var session = sessions[switch_action.session];
                if (session.hasForegroundProcess()) {
                    ui.showToast("Stop the running process first", now);
                    continue;
                }

                if (!session.spawned or session.dead) {
                    ui.showToast("Start the shell first", now);
                    continue;
                }

                worktree.changeSessionDirectory(session, allocator, switch_action.path) catch |err| {
                    std.debug.print("Failed to change directory for session {d}: {}\n", .{ switch_action.session, err });
                    ui.showToast("Could not switch worktree", now);
                    continue;
                };

                session_interaction_component.setStatus(switch_action.session, .running);
                session_interaction_component.setAttention(switch_action.session, false, now);
                ui.showToast("Switched worktree", now);
            },
            .CreateWorktree => |create_action| {
                defer allocator.free(create_action.base_path);
                defer allocator.free(create_action.name);
                if (create_action.session >= sessions.len) continue;
                var session = sessions[create_action.session];

                if (session.hasForegroundProcess()) {
                    ui.showToast("Stop the running process first", now);
                    continue;
                }
                if (!session.spawned or session.dead) {
                    ui.showToast("Start the shell first", now);
                    continue;
                }

                const target_path = worktree.resolveWorktreeDir(
                    allocator,
                    create_action.base_path,
                    create_action.name,
                    config.worktree.directory,
                ) catch |err| {
                    std.debug.print("Failed to resolve worktree directory: {}\n", .{err});
                    ui.showToast("Could not create worktree", now);
                    continue;
                };
                defer allocator.free(target_path);

                const command = worktree.buildCreateWorktreeCommand(
                    allocator,
                    create_action.base_path,
                    target_path,
                    create_action.name,
                    config.worktree.init_command,
                ) catch |err| {
                    std.debug.print("Failed to build worktree command: {}\n", .{err});
                    ui.showToast("Could not create worktree", now);
                    continue;
                };
                defer allocator.free(command);

                session.sendInput(command) catch |err| {
                    std.debug.print("Failed to send worktree command: {}\n", .{err});
                    ui.showToast("Could not create worktree", now);
                    continue;
                };

                session.recordCwd(target_path) catch |err| {
                    log.warn("session {d}: failed to record cwd: {}", .{ create_action.session, err });
                };

                session_interaction_component.setStatus(create_action.session, .running);
                session_interaction_component.setAttention(create_action.session, false, now);
                ui.showToast("Creating worktree…", now);
            },
            .RemoveWorktree => |remove_action| {
                defer allocator.free(remove_action.path);
                if (remove_action.session >= sessions.len) continue;
                var session = sessions[remove_action.session];

                if (session.hasForegroundProcess()) {
                    ui.showToast("Stop the running process first", now);
                    continue;
                }
                if (!session.spawned or session.dead) {
                    ui.showToast("Start the shell first", now);
                    continue;
                }

                for (sessions, 0..) |other_session, idx| {
                    if (idx == remove_action.session) continue;
                    if (!other_session.spawned or other_session.dead) continue;

                    const other_cwd = other_session.cwd_path orelse continue;
                    if (std.mem.eql(u8, other_cwd, remove_action.path)) {
                        ui.showToast("Worktree in use by another session", now);
                        continue :ui_action_loop;
                    }
                    if (std.mem.startsWith(u8, other_cwd, remove_action.path)) {
                        const suffix = other_cwd[remove_action.path.len..];
                        if (suffix.len > 0 and suffix[0] == '/') {
                            ui.showToast("Worktree in use by another session", now);
                            continue :ui_action_loop;
                        }
                    }
                }

                const command = worktree.buildRemoveWorktreeCommand(allocator, remove_action.path) catch |err| {
                    std.debug.print("Failed to build remove worktree command: {}\n", .{err});
                    ui.showToast("Could not remove worktree", now);
                    continue;
                };
                defer allocator.free(command);

                session.sendInput(command) catch |err| {
                    std.debug.print("Failed to send remove worktree command: {}\n", .{err});
                    ui.showToast("Could not remove worktree", now);
                    continue;
                };

                session_interaction_component.setStatus(remove_action.session, .running);
                session_interaction_component.setAttention(remove_action.session, false, now);
                ui.showToast("Removing worktree…", now);
            },
            .ChangeDirectory => |cd_action| {
                defer allocator.free(cd_action.path);
                if (cd_action.session >= sessions.len) continue;

                var session = sessions[cd_action.session];
                if (session.hasForegroundProcess()) {
                    ui.showToast("Stop the running process first", now);
                    continue;
                }

                if (!session.spawned or session.dead) {
                    ui.showToast("Start the shell first", now);
                    continue;
                }

                worktree.changeSessionDirectory(session, allocator, cd_action.path) catch |err| {
                    std.debug.print("Failed to change directory for session {d}: {}\n", .{ cd_action.session, err });
                    ui.showToast("Could not change directory", now);
                    continue;
                };

                // Note: appendRecentFolder is handled by the per-frame updateCwd loop
                // to avoid double-counting when cwd changes are detected

                session_interaction_component.setStatus(cd_action.session, .running);
                session_interaction_component.setAttention(cd_action.session, false, now);

                const basename = std.fs.path.basename(cd_action.path);
                const toast_msg_buf: ?[]u8 = allocator.print("Changed to {s}", .{basename}) catch |err| blk: {
                    log.warn("failed to allocate cd toast: {}", .{err});
                    break :blk null;
                };
                const toast_msg = toast_msg_buf orelse "Changed directory";
                defer if (toast_msg_buf) |buf| allocator.free(buf);
                ui.showToast(toast_msg, now);
            },
            .ToggleMetrics => {
                if (config.metrics.enabled) {
                    metrics_overlay_component.toggle();
                    if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘⇧M", now);
                } else {
                    ui.showToast("Metrics disabled in config", now);
                }
            },
            .ToggleDiffOverlay => {
                const focused_cwd = if (anim_state.focused_session < sessions.len)
                    sessions[anim_state.focused_session].cwd_path
                else
                    null;
                switch (diff_overlay_component.toggle(focused_cwd, now)) {
                    .not_a_repo => ui.showToast("Not a git repository", now),
                    .clean => ui.showToast("Working tree clean", now),
                    .opened => if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘D", now),
                }
            },
            .ToggleReaderOverlay => {
                const focused_has_foreground = foreground_cache.get(now, anim_state.focused_session, sessions);
                const host_snapshot = ui_host.makeUiHost(
                    now,
                    render_width,
                    render_height,
                    window_focused,
                    ui_scale,
                    cell_width_pixels,
                    cell_height_pixels,
                    grid.cols,
                    grid.rows,
                    full_cols,
                    full_rows,
                    &anim_state,
                    sessions,
                    session_ui_info,
                    session_interaction_component.viewSlice(),
                    focused_has_foreground,
                    &theme,
                );
                switch (reader_overlay_component.toggle(&host_snapshot, now)) {
                    .opened => {
                        ui.showToast("Reader Mode", now);
                        if (config.ui.show_hotkey_feedback) ui.showHotkey("⌘R", now);
                    },
                    .closed => {},
                    .unavailable => ui.showToast("Reader mode requires a selected running terminal", now),
                }
            },
            .OpenSelectionAgent => |selection_action| {
                const session_idx = findSessionIndexById(sessions, selection_action.session_id);
                if (session_idx == null or sessions[session_idx.?].dead) {
                    allocator.free(selection_action.selected_text);
                    continue;
                }
                selection_agent_overlay_component.open(selection_action.selected_text, selection_action.session_id, now);
            },
            .LaunchAgentWithContext => |launch_action| {
                handleLaunchAgentWithContext(&spawn_context, launch_action, diff_overlay_component, &pending_sends, &ui);
            },
            .SendDocumentReview => |source_id| {
                if (!diff_overlay_component.isShown() or diff_overlay_component.document_send_pending or diff_overlay_component.documentSessionId() != source_id) continue;
                const target = findSessionIndexById(sessions, source_id) orelse {
                    ui.showToast("The terminal that opened this review has closed", now);
                    continue;
                };
                if (sessions[target].dead) {
                    ui.showToast("The terminal that opened this review has exited", now);
                    continue;
                }
                const feedback = diff_overlay_component.formatCommentsForAgent() orelse {
                    ui.showToast("Could not prepare document comments", now);
                    continue;
                };
                if (sessions[target].detectForegroundAgent() == null) {
                    // A plain shell (or another foreground program) cannot accept a review prompt.
                    // Give the user the same agent chooser as selection-to-agent.
                    selection_agent_overlay_component.openDocumentReview(feedback, source_id, diff_overlay_component.document_review_id, now);
                    continue;
                }
                defer allocator.free(feedback);
                const payload = terminal_actions.buildSubmittedPaste(allocator, sessions[target], feedback) catch |err| {
                    log.warn("document review paste unavailable: {}", .{err});
                    ui.showToast("The agent is not ready to receive the review", now);
                    continue;
                };
                defer allocator.free(payload);
                sessions[target].sendInput(payload) catch |err| {
                    log.warn("could not send document review: {}", .{err});
                    ui.showToast("Could not send document review", now);
                    continue;
                };
                diff_overlay_component.hide(now);
            },
            .SendDiffComments => |dc_action| {
                if (dc_action.session >= sessions.len) {
                    allocator.free(dc_action.comments_text);
                    if (dc_action.agent_command) |cmd| allocator.free(cmd);
                    continue;
                }
                var dc_session = sessions[dc_action.session];
                if (dc_action.agent_command) |cmd| {
                    const expected_agent = session_state.AgentKind.fromString(cmd) orelse {
                        allocator.free(dc_action.comments_text);
                        allocator.free(cmd);
                        ui.showToast("The selected agent is not supported", now);
                        continue;
                    };
                    const command_input = buildQueuedCommand(allocator, cmd) catch |err| {
                        log.warn("failed to prepare agent command: {}", .{err});
                        allocator.free(dc_action.comments_text);
                        allocator.free(cmd);
                        continue;
                    };
                    allocator.free(cmd);
                    dc_session.sendInput(command_input) catch |err| {
                        log.warn("failed to send agent command: {}", .{err});
                        allocator.free(dc_action.comments_text);
                        allocator.free(command_input);
                        continue;
                    };
                    allocator.free(command_input);
                    pending_sends.append(allocator, .{
                        .session_id = dc_session.id,
                        .text = dc_action.comments_text,
                        .expected_agent = expected_agent,
                        .deadline_ms = now + pending_session_send_timeout_ms,
                        .kind = .diff_comments,
                    }) catch |err| {
                        allocator.free(dc_action.comments_text);
                        log.warn("failed to queue pending diff comments: {}", .{err});
                        ui.showToast("Could not queue the diff comments", now);
                    };
                } else {
                    dc_session.sendInput(dc_action.comments_text) catch |err| {
                        log.warn("failed to send diff comments: {}", .{err});
                    };
                    allocator.free(dc_action.comments_text);
                }
            },
            .OpenStory => |story_action| {
                if (!story_overlay_component.show(story_action.path, now)) {
                    ui.showToast("Failed to open story file", now);
                }
                allocator.free(story_action.path);
            },
            .CheckoutPullRequest => |pr_action| {
                defer allocator.free(pr_action.branch);
                if (pr_action.session >= sessions.len) continue;

                var session = sessions[pr_action.session];
                if (session.hasForegroundProcess()) {
                    ui.showToast("Stop the running process first", now);
                    continue;
                }
                if (!session.spawned or session.dead) {
                    ui.showToast("Start the shell first", now);
                    continue;
                }

                // Send `gh pr checkout <number>` to the focused shell. We rely on
                // gh to do the heavy lifting (fetch, branch creation, switch).
                var command_buf: [64]u8 = undefined;
                const command = std.fmt.bufPrint(&command_buf, "\x15gh pr checkout {d}\n", .{pr_action.pr_number}) catch {
                    ui.showToast("Could not check out PR", now);
                    continue;
                };
                session.sendInput(command) catch |err| {
                    log.warn("failed to send pr checkout command: {}", .{err});
                    ui.showToast("Could not check out PR", now);
                    continue;
                };

                session_interaction_component.setStatus(pr_action.session, .running);
                session_interaction_component.setAttention(pr_action.session, false, now);

                var toast_buf: [64]u8 = undefined;
                const toast_msg = std.fmt.bufPrint(&toast_buf, "Checking out PR #{d}…", .{pr_action.pr_number}) catch |err| blk: {
                    log.warn("failed to format PR checkout toast: {}", .{err});
                    break :blk "Checking out PR…";
                };
                ui.showToast(toast_msg, now);
            },
        };

        handleTerminations(&spawn_context, sessions, &render_cache, &control_terminations);
        terminal_focus.update(sessions[anim_state.focused_session], window_focused);
        agent_control.reconcileBoard(allocator, io, &agent_board, sessions, &agent_board_scratch);

        var animation_settled = false;
        if (anim_state.mode == .Expanding or anim_state.mode == .Collapsing or
            anim_state.mode == .PanningLeft or anim_state.mode == .PanningRight or
            anim_state.mode == .PanningUp or anim_state.mode == .PanningDown)
        {
            if (anim_state.isComplete(now)) {
                animation_settled = true;
                const previous_mode = anim_state.mode;
                const next_mode = switch (anim_state.mode) {
                    .Expanding, .PanningLeft, .PanningRight, .PanningUp, .PanningDown => .Full,
                    .Collapsing => .Grid,
                    else => anim_state.mode,
                };
                anim_state.mode = next_mode;
                if (previous_mode == .Collapsing and next_mode == .Grid and anim_state.focused_session < sessions.len) {
                    sessions[anim_state.focused_session].markDirty();
                }
                std.debug.print("Animation complete, new mode: {s}\n", .{@tagName(anim_state.mode)});
            }
        }

        // Handle grid resize animation completion
        if (anim_state.mode == .GridResizing) {
            if (grid.updateResize(now)) {
                animation_settled = true;
                anim_state.mode = .Grid;
                // Mark all sessions dirty to refresh render cache
                for (sessions) |session| {
                    session.markDirty();
                }
                std.debug.print("Grid resize complete: {d}x{d}\n", .{ grid.cols, grid.rows });
            }
        }

        const terminal_layout_changed = applyTerminalLayoutIfSizeChanged(
            sessions,
            allocator,
            &font,
            render_width,
            render_height,
            ui_scale,
            &anim_state,
            grid.cols,
            grid.rows,
            config.grid.font_scale,
            &full_cols,
            &full_rows,
            session_interaction_component,
        );
        if (terminal_layout_changed) {
            any_session_dirty = true;
            std.debug.print("Terminal layout adjusted for {s}: {d}x{d}\n", .{
                @tagName(anim_state.mode),
                full_cols,
                full_rows,
            });
        }

        if (anim_state.mode != last_logged_mode) {
            emitViewModeTransitionEvents(last_logged_mode, anim_state.mode, anim_state.focused_session, countSpawnedSessions(sessions));
            last_logged_mode = anim_state.mode;
        }

        focused_has_foreground_process = foreground_cache.get(now, anim_state.focused_session, sessions);
        const ui_render_host = ui_host.makeUiHost(
            now,
            render_width,
            render_height,
            window_focused,
            ui_scale,
            cell_width_pixels,
            cell_height_pixels,
            grid.cols,
            grid.rows,
            full_cols,
            full_rows,
            &anim_state,
            sessions,
            session_ui_info,
            session_interaction_component.viewSlice(),
            focused_has_foreground_process,
            &theme,
        );

        const animating = anim_state.mode != .Grid and anim_state.mode != .Full;
        const ui_needs_frame = ui.needsFrame(&ui_render_host);
        const plan = frame_schedule.schedule(.{
            .now_ns = frame_start_ns,
            .demand = .{
                .first_frame = first_frame,
                .animating = animating,
                .animation_settled = animation_settled,
                .ui_wants_frame = ui_needs_frame,
                .processed_event = processed_event,
                .had_notifications = had_notifications,
                .had_control_requests = had_control_requests,
                .session_output_dirty = any_session_dirty,
            },
            .last_present_ns = last_render_ns,
            .last_input_ns = last_input_ns,
            .vsync_enabled = sdl.vsync_enabled,
            .window_occluded = window_occluded,
            .next_timer_deadline_ns = nextTimerDeadlineNs(now, persistence_dirty, persistence_dirty_since_ms, sessions, pending_sends.items),
        });
        if (plan.output_deferred) metrics_mod.increment(.output_render_deferrals);

        if (shouldRenderFrame(window_occluded, plan.render)) {
            if (relaunch_trace_frames > 0) {
                log.info("frame trace before render", .{});
            }
            renderer_mod.render(
                renderer,
                &render_cache,
                sessions,
                session_interaction_component.viewSlice(),
                cell_width_pixels,
                cell_height_pixels,
                grid.cols,
                grid.rows,
                &anim_state,
                now,
                &font,
                full_cols,
                full_rows,
                render_width,
                render_height,
                &theme,
                ui_scale,
                config.grid.font_scale,
                &grid,
                show_onboarding,
                &onboarding_displayed,
            ) catch |err| {
                log.err("render failed: {}", .{err});
                return err;
            };
            if (show_onboarding and onboarding_displayed and !persistence.onboarding_shown) {
                persistence.onboarding_shown = true;
                markPersistenceDirty(&persistence_dirty, &persistence_dirty_since_ms, now);
            }
            ui.render(&ui_render_host, renderer);
            _ = c.SDL_RenderPresent(renderer);
            if (relaunch_trace_frames > 0) {
                log.info("frame trace after render", .{});
            }
            metrics_mod.increment(.frame_count);
            last_render_ns = clock.nowNanos(io);
            first_frame = false;
        }

        if (relaunch_trace_frames > 0) {
            relaunch_trace_frames -= 1;
        }

        if (window_close_suppress_countdown > 0) {
            window_close_suppress_countdown -= 1;
        }

        const frame_end_ns: i128 = clock.nowNanos(io);
        next_wait_timeout_ms = frame_schedule.waitTimeoutMs(plan.wait, frame_end_ns);
    }

    if (builtin.target.os.tag == .macos) {
        const now = clock.nowMillis(io);
        for (sessions) |session| {
            session.updateCwd(now);
        }

        if (quit_teardown.active) {
            quit_blocking_overlay_component.setActive(false);
            quit_teardown.join();
            drainQuitCaptureOutput(io, quit_teardown.tasks[0..quit_teardown.task_count], sessions[0..]);
            for (quit_teardown.tasks[0..quit_teardown.task_count]) |task| {
                const session = sessions[task.session_idx];
                session.stopQuitCapture();
                if (session.agent_session_id) |sid| {
                    allocator.free(sid);
                    session.agent_session_id = null;
                }
                session.agent_kind = null;
                session.agent_metadata_captured = false;
                const text = session.quitCaptureBytes();
                log.debug("quit teardown: session {d} extracted {d} bytes of terminal text", .{ task.session_idx, text.len });
                if (terminal_history.extractLastUuid(text)) |uuid| {
                    log.info("quit teardown: session {d} captured session id: {s}", .{ task.session_idx, uuid });
                    session.agent_kind = task.agent_kind;
                    session.agent_session_id = allocator.dupe(u8, uuid) catch |err| blk: {
                        log.warn("quit teardown: session {d} failed to allocate session id: {}", .{ task.session_idx, err });
                        break :blk null;
                    };
                    if (session.agent_session_id != null) {
                        session.agent_metadata_captured = true;
                    }
                } else {
                    log.warn("quit teardown: session {d} agent {s} exited but no session id found in output", .{ task.session_idx, task.agent_kind.name() });
                }
            }
        }

        _ = syncPersistenceTerminalEntriesFromSessions(&persistence, sessions, allocator) catch |err| {
            std.debug.print("Failed to refresh terminal persistence: {}\n", .{err});
        };
    }

    persistence.save(allocator, io) catch |err| {
        std.debug.print("Failed to save persistence: {}\n", .{err});
    };
    persistence.deinit(allocator);
}

fn allocZ(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, data.len + 1);
    @memcpy(buf[0..data.len], data);
    buf[data.len] = 0;
    return buf;
}

test "planExternalSpawnSlot expands a full current grid" {
    var first: SessionState = undefined;
    first.spawned = true;
    var second: SessionState = undefined;
    second.spawned = false;
    var sessions = [_]*SessionState{ &first, &second };

    const plan = planExternalSpawnSlot(&sessions, 1, 1, 0, true) orelse return error.TestUnexpectedResult;
    try std.testing.expect(plan.expands_grid);
    try std.testing.expectEqual(@as(usize, 2), plan.cols);
    try std.testing.expectEqual(@as(usize, 1), plan.rows);
    try std.testing.expectEqual(@as(usize, 1), plan.slot_index);
}

test "planExternalSpawnSlot reuses free capacity" {
    var first: SessionState = undefined;
    first.spawned = true;
    var second: SessionState = undefined;
    second.spawned = false;
    var sessions = [_]*SessionState{ &first, &second };

    const plan = planExternalSpawnSlot(&sessions, 2, 1, 0, true) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!plan.expands_grid);
    try std.testing.expectEqual(@as(usize, 2), plan.cols);
    try std.testing.expectEqual(@as(usize, 1), plan.rows);
    try std.testing.expectEqual(@as(usize, 1), plan.slot_index);
}

test "background spawns reserve a selected empty tile even when the grid must grow" {
    var running: SessionState = undefined;
    running.spawned = true;
    var selected: SessionState = undefined;
    selected.spawned = false;
    var free: SessionState = undefined;
    free.spawned = false;
    var sessions = [_]*SessionState{ &running, &selected, &free };

    const background = planExternalSpawnSlot(&sessions, 2, 1, 1, false) orelse return error.TestUnexpectedResult;
    try std.testing.expect(background.expands_grid);
    try std.testing.expectEqual(@as(usize, 2), background.slot_index);
    const foreground = planExternalSpawnSlot(&sessions, 2, 1, 1, true) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!foreground.expands_grid);
    try std.testing.expectEqual(@as(usize, 1), foreground.slot_index);
}

test "planExternalSpawnSlot reports full grid" {
    var storage: [grid_layout.max_terminals]SessionState = undefined;
    var sessions: [grid_layout.max_terminals]*SessionState = undefined;
    for (&storage, 0..) |*session, idx| {
        session.* = undefined;
        session.spawned = true;
        sessions[idx] = session;
    }

    try std.testing.expect(planExternalSpawnSlot(&sessions, grid_layout.max_grid_size, grid_layout.max_grid_size, 0, true) == null);
}

test "pending session targets resolve by stable id after slot movement" {
    var first: SessionState = undefined;
    first.spawned = true;
    first.id = 17;
    var second: SessionState = undefined;
    second.spawned = true;
    second.id = 29;
    var sessions = [_]*SessionState{ &first, &second };

    try std.testing.expectEqual(@as(?usize, 0), findSessionIndexById(&sessions, 17));
    std.mem.swap(*SessionState, &sessions[0], &sessions[1]);
    try std.testing.expectEqual(@as(?usize, 1), findSessionIndexById(&sessions, 17));
}

test "drainPendingSessionSends drops a send targeting a missing session" {
    const allocator = std.testing.allocator;
    var session: SessionState = undefined;
    session.id = 1;
    session.spawned = true;
    session.dead = false;
    session.shell = null;
    session.pending_write = .empty;
    session.allocator = allocator;
    var sessions = [_]*SessionState{&session};

    var pending_sends = std.ArrayList(PendingSessionSend).empty;
    defer pending_sends.deinit(allocator);
    try pending_sends.append(allocator, .{
        .session_id = 999,
        .text = try allocator.dupe(u8, "hello"),
        .expected_agent = .claude,
        .deadline_ms = 0,
        .kind = .selection_agent,
    });

    var ui = ui_mod.UiRoot.init(allocator);
    const renderer: *c.SDL_Renderer = undefined;
    defer ui.deinit(renderer);

    drainPendingSessionSends(allocator, &pending_sends, &sessions, 0, &ui);

    try std.testing.expectEqual(@as(usize, 0), pending_sends.items.len);
}

test "drainPendingSessionSends drops a send targeting a dead session" {
    const allocator = std.testing.allocator;
    var session: SessionState = undefined;
    session.id = 1;
    session.spawned = true;
    session.dead = true;
    session.shell = null;
    session.pending_write = .empty;
    session.allocator = allocator;
    var sessions = [_]*SessionState{&session};

    var pending_sends = std.ArrayList(PendingSessionSend).empty;
    defer pending_sends.deinit(allocator);
    try pending_sends.append(allocator, .{
        .session_id = 1,
        .text = try allocator.dupe(u8, "hello"),
        .expected_agent = .claude,
        .deadline_ms = 0,
        .kind = .diff_comments,
    });

    var ui = ui_mod.UiRoot.init(allocator);
    const renderer: *c.SDL_Renderer = undefined;
    defer ui.deinit(renderer);

    drainPendingSessionSends(allocator, &pending_sends, &sessions, 0, &ui);

    try std.testing.expectEqual(@as(usize, 0), pending_sends.items.len);
}

test "drainPendingSessionSends waits for the deadline, then writes the pending text exactly once" {
    const shell_mod = @import("../shell.zig");
    const allocator = std.testing.allocator;

    // A pipe stands in for the PTY: `Shell.write` writes to `pty.master`, so the
    // test can read the other end to observe exactly what was sent, instead of
    // trusting a fabricated session whose `sendInput` would silently no-op.
    var pipe_fds: [2]std.posix.fd_t = undefined;
    try posix_util.pipe(&pipe_fds);
    defer _ = std.c.close(pipe_fds[0]);
    defer _ = std.c.close(pipe_fds[1]);

    var session: SessionState = undefined;
    session.id = 1;
    session.spawned = true;
    session.dead = false;
    session.shell = shell_mod.Shell{
        .io = std.testing.io,
        .pty = .{ .master = pipe_fds[1], .slave = pipe_fds[0] },
        .child_pid = -1,
    };
    session.pending_write = .empty;
    session.allocator = allocator;
    session.io = std.testing.io;
    var sessions = [_]*SessionState{&session};

    var pending_sends = std.ArrayList(PendingSessionSend).empty;
    defer pending_sends.deinit(allocator);
    try pending_sends.append(allocator, .{
        .session_id = 1,
        .text = try allocator.dupe(u8, "hello"),
        .expected_agent = .claude,
        .deadline_ms = 1_000,
        .kind = .selection_agent,
    });

    var ui = ui_mod.UiRoot.init(allocator);
    const renderer: *c.SDL_Renderer = undefined;
    defer ui.deinit(renderer);

    // Before the deadline, the pipe isn't recognized as a foreground `claude`
    // process, so the send stays queued and nothing is written yet.
    drainPendingSessionSends(allocator, &pending_sends, &sessions, 500, &ui);
    try std.testing.expectEqual(@as(usize, 1), pending_sends.items.len);

    // Once the deadline passes, delivery is guaranteed rather than silently dropped.
    drainPendingSessionSends(allocator, &pending_sends, &sessions, 1_000, &ui);
    try std.testing.expectEqual(@as(usize, 0), pending_sends.items.len);

    var buf: [64]u8 = undefined;
    const n = try posix.read(pipe_fds[0], &buf);
    try std.testing.expectEqualStrings("hello", buf[0..n]);
}

test "agentLabel reports the detected agent name or 'none'" {
    var session: SessionState = undefined;
    session.agent_icon = null;
    try std.testing.expectEqualStrings("none", agentLabel(&session));

    session.agent_icon = .codex;
    try std.testing.expectEqualStrings("codex", agentLabel(&session));

    session.agent_icon = .claude;
    try std.testing.expectEqualStrings("claude", agentLabel(&session));
}

test "validateExternalSpawnCwd accepts directories and rejects relative paths" {
    try std.testing.expect(validateExternalSpawnCwd(std.testing.io, "/tmp") == null);

    const failure = validateExternalSpawnCwd(std.testing.io, "relative/path") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(control.ErrorCode.invalid_cwd, failure.code);
}

test "buildQueuedCommand appends a newline only when needed" {
    const allocator = std.testing.allocator;

    const first = try buildQueuedCommand(allocator, "echo ok");
    defer allocator.free(first);
    try std.testing.expectEqualStrings("echo ok\n", first);

    const second = try buildQueuedCommand(allocator, "echo ok\n");
    defer allocator.free(second);
    try std.testing.expectEqualStrings("echo ok\n", second);
}

test "markPersistenceDirty keeps the oldest dirty timestamp" {
    var dirty = false;
    var dirty_since_ms: i64 = 0;

    markPersistenceDirty(&dirty, &dirty_since_ms, 1_000);
    try std.testing.expect(dirty);
    try std.testing.expectEqual(@as(i64, 1_000), dirty_since_ms);

    // A later mark while still dirty must not push the timestamp forward,
    // otherwise continuous events (e.g. a window drag) would starve the save.
    markPersistenceDirty(&dirty, &dirty_since_ms, 1_400);
    try std.testing.expectEqual(@as(i64, 1_000), dirty_since_ms);
}

test "shouldSavePersistenceNow waits for the debounce window then fires" {
    try std.testing.expect(!shouldSavePersistenceNow(false, 0, 10_000));
    try std.testing.expect(!shouldSavePersistenceNow(true, 1_000, 1_000 + persistence_save_debounce_ms - 1));
    try std.testing.expect(shouldSavePersistenceNow(true, 1_000, 1_000 + persistence_save_debounce_ms));
    try std.testing.expect(shouldSavePersistenceNow(true, 1_000, 1_000 + persistence_save_debounce_ms + 500));
}

test "shouldSavePersistenceNow does not stall forever if the clock moves backwards" {
    try std.testing.expect(shouldSavePersistenceNow(true, 5_000, 4_000));
}

test "shouldRenderFrame suppresses rendering while the window is occluded" {
    try std.testing.expect(shouldRenderFrame(false, true));
    try std.testing.expect(!shouldRenderFrame(true, true));
    try std.testing.expect(!shouldRenderFrame(false, false));
    try std.testing.expect(!shouldRenderFrame(true, false));
}

test "fullSetForMode promotes focused (and previous during panning) to full size" {
    try std.testing.expectEqual(@as(?usize, null), fullSetForMode(.Grid, 2, 7).primary);
    try std.testing.expectEqual(@as(?usize, null), fullSetForMode(.GridResizing, 2, 7).primary);

    const full = fullSetForMode(.Full, 2, 7);
    try std.testing.expectEqual(@as(?usize, 2), full.primary);
    try std.testing.expectEqual(@as(?usize, null), full.secondary);

    const expanding = fullSetForMode(.Expanding, 2, 7);
    try std.testing.expectEqual(@as(?usize, 2), expanding.primary);
    try std.testing.expectEqual(@as(?usize, null), expanding.secondary);

    const collapsing = fullSetForMode(.Collapsing, 2, 7);
    try std.testing.expectEqual(@as(?usize, 2), collapsing.primary);
    try std.testing.expectEqual(@as(?usize, null), collapsing.secondary);

    const pan = fullSetForMode(.PanningLeft, 2, 7);
    try std.testing.expectEqual(@as(?usize, 2), pan.primary);
    try std.testing.expectEqual(@as(?usize, 7), pan.secondary);
}

test "markTeardownComplete returns true only once" {
    var done = false;
    try std.testing.expect(markTeardownComplete(&done));
    try std.testing.expect(!markTeardownComplete(&done));
}

test "shouldContinueQuitCaptureDrain stops after quiet window" {
    const start_ns: i128 = 0;
    const last_growth_ns: i128 = 0;
    const at_quiet_boundary = quit_capture_drain_quiet_ns;
    try std.testing.expect(!shouldContinueQuitCaptureDrain(start_ns, last_growth_ns, at_quiet_boundary));

    const just_before_quiet = quit_capture_drain_quiet_ns - 1;
    try std.testing.expect(shouldContinueQuitCaptureDrain(start_ns, last_growth_ns, just_before_quiet));
}

test "shouldContinueQuitCaptureDrain stops after max window" {
    const start_ns: i128 = 0;
    const recent_growth_ns = quit_capture_drain_max_ns - 1;
    const at_max_boundary = quit_capture_drain_max_ns;
    try std.testing.expect(!shouldContinueQuitCaptureDrain(start_ns, recent_growth_ns, at_max_boundary));
}

const TestSwapError = error{InitFailed};

const TestResource = struct {
    id: u8,
    deinit_count: *usize,

    fn deinit(self: *TestResource) void {
        self.deinit_count.* += 1;
    }
};

const TestSwapContext = struct {
    fail_on: enum {
        none,
        first,
        second,
    } = .none,
    next_id: u8 = 10,
    new_deinit_count: usize = 0,
};

fn initTestResourceFirst(ctx: *TestSwapContext) TestSwapError!TestResource {
    if (ctx.fail_on == .first) return error.InitFailed;

    const id = ctx.next_id;
    ctx.next_id += 1;
    return .{
        .id = id,
        .deinit_count = &ctx.new_deinit_count,
    };
}

fn initTestResourceSecond(ctx: *TestSwapContext) TestSwapError!TestResource {
    if (ctx.fail_on == .second) return error.InitFailed;

    const id = ctx.next_id;
    ctx.next_id += 1;
    return .{
        .id = id,
        .deinit_count = &ctx.new_deinit_count,
    };
}

fn deinitTestResource(resource: *TestResource) void {
    resource.deinit();
}

test "swapTwoResources replaces both resources after successful initialization" {
    var first_deinit_count: usize = 0;
    var second_deinit_count: usize = 0;
    var first = TestResource{ .id = 1, .deinit_count = &first_deinit_count };
    var second = TestResource{ .id = 2, .deinit_count = &second_deinit_count };
    var ctx = TestSwapContext{};

    try swapTwoResources(
        TestResource,
        TestSwapContext,
        TestSwapError,
        &first,
        &second,
        &ctx,
        initTestResourceFirst,
        initTestResourceSecond,
        deinitTestResource,
    );

    try std.testing.expectEqual(@as(usize, 1), first_deinit_count);
    try std.testing.expectEqual(@as(usize, 1), second_deinit_count);
    try std.testing.expectEqual(@as(usize, 0), ctx.new_deinit_count);
    try std.testing.expectEqual(@as(u8, 10), first.id);
    try std.testing.expectEqual(@as(u8, 11), second.id);
}

test "swapTwoResources keeps old resources when second initialization fails" {
    var first_deinit_count: usize = 0;
    var second_deinit_count: usize = 0;
    var first = TestResource{ .id = 1, .deinit_count = &first_deinit_count };
    var second = TestResource{ .id = 2, .deinit_count = &second_deinit_count };
    var ctx = TestSwapContext{ .fail_on = .second };

    try std.testing.expectError(
        error.InitFailed,
        swapTwoResources(
            TestResource,
            TestSwapContext,
            TestSwapError,
            &first,
            &second,
            &ctx,
            initTestResourceFirst,
            initTestResourceSecond,
            deinitTestResource,
        ),
    );

    try std.testing.expectEqual(@as(usize, 0), first_deinit_count);
    try std.testing.expectEqual(@as(usize, 0), second_deinit_count);
    try std.testing.expectEqual(@as(usize, 1), ctx.new_deinit_count);
    try std.testing.expectEqual(@as(u8, 1), first.id);
    try std.testing.expectEqual(@as(u8, 2), second.id);
}

const TestScaleChangeError = error{ReloadFailed};

const TestScaleChangeContext = struct {
    reload_calls: usize = 0,
    resize_calls: usize = 0,
    fail_reload: bool = false,
};

fn reloadTestScaleChange(ctx: *TestScaleChangeContext) TestScaleChangeError!void {
    ctx.reload_calls += 1;
    if (ctx.fail_reload) return error.ReloadFailed;
}

fn resizeTestScaleChange(ctx: *TestScaleChangeContext) void {
    ctx.resize_calls += 1;
}

test "adjustedRenderHeightForMode reserves cwd bar only in stable grid mode" {
    const render_height: c_int = 800;
    const grid_height = adjustedRenderHeightForMode(.Grid, render_height, 1.0, 2);

    try std.testing.expect(grid_height < render_height);
    try std.testing.expectEqual(render_height, adjustedRenderHeightForMode(.Collapsing, render_height, 1.0, 2));
    try std.testing.expectEqual(render_height, adjustedRenderHeightForMode(.GridResizing, render_height, 1.0, 2));
    try std.testing.expectEqual(render_height, adjustedRenderHeightForMode(.Full, render_height, 1.0, 2));
}

test "applyScaleChangeAndResize reloads then resizes when scale changes" {
    var ctx = TestScaleChangeContext{};

    try applyScaleChangeAndResize(
        TestScaleChangeContext,
        TestScaleChangeError,
        &ctx,
        1.0,
        2.0,
        reloadTestScaleChange,
        resizeTestScaleChange,
    );

    try std.testing.expectEqual(@as(usize, 1), ctx.reload_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.resize_calls);
}

test "applyScaleChangeAndResize only resizes when scale stays unchanged" {
    var ctx = TestScaleChangeContext{};

    try applyScaleChangeAndResize(
        TestScaleChangeContext,
        TestScaleChangeError,
        &ctx,
        1.0,
        1.0,
        reloadTestScaleChange,
        resizeTestScaleChange,
    );

    try std.testing.expectEqual(@as(usize, 0), ctx.reload_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.resize_calls);
}

test "applyScaleChangeAndResize skips resize when reload fails" {
    var ctx = TestScaleChangeContext{ .fail_reload = true };

    try std.testing.expectError(
        error.ReloadFailed,
        applyScaleChangeAndResize(
            TestScaleChangeContext,
            TestScaleChangeError,
            &ctx,
            1.0,
            2.0,
            reloadTestScaleChange,
            resizeTestScaleChange,
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), ctx.reload_calls);
    try std.testing.expectEqual(@as(usize, 0), ctx.resize_calls);
}

test "seedSessionAgentMetadataFromEntry seeds known restored metadata" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.slot_index = 3;
    session.agent_kind = null;
    session.agent_session_id = null;
    session.agent_metadata_captured = true;

    const entry = config_mod.Persistence.TerminalEntry{
        .path = "/tmp/test",
        .agent_type = "codex",
        .agent_session_id = "abc-123",
    };
    seedSessionAgentMetadataFromEntry(&session, entry, allocator);

    try std.testing.expect(session.agent_kind != null);
    try std.testing.expectEqual(session_state.AgentKind.codex, session.agent_kind.?);
    try std.testing.expect(session.agent_session_id != null);
    try std.testing.expectEqualStrings("abc-123", session.agent_session_id.?);
    try std.testing.expect(session.agent_session_id.?.ptr != entry.agent_session_id.?.ptr);
    try std.testing.expect(!session.agent_metadata_captured);

    if (session.agent_session_id) |sid| allocator.free(sid);
}

test "syncPersistenceTerminalEntriesFromSessions ignores restored agent metadata until quit capture" {
    const allocator = std.testing.allocator;

    var persistence = config_mod.Persistence.init(allocator, std.testing.io);
    defer persistence.deinit(allocator);

    try persistence.appendTerminalEntry(allocator, "/one", "codex", "stale-seed");

    var session: SessionState = undefined;
    session.slot_index = 0;
    session.spawned = true;
    session.dead = false;
    session.cwd_path = "/one";
    session.agent_kind = null;
    session.agent_session_id = null;
    session.agent_metadata_captured = false;

    seedSessionAgentMetadataFromEntry(&session, persistence.terminal_entries.items[0], allocator);
    defer if (session.agent_session_id) |sid| allocator.free(sid);

    var sessions = [_]*SessionState{&session};

    try std.testing.expect(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator));
    try std.testing.expectEqual(@as(usize, 1), persistence.terminal_entries.items.len);
    try std.testing.expect(persistence.terminal_entries.items[0].agent_type == null);
    try std.testing.expect(persistence.terminal_entries.items[0].agent_session_id == null);
}

test "syncPersistenceTerminalEntriesFromSessions reacts to cd, spawn, and despawn" {
    const allocator = std.testing.allocator;

    var persistence = config_mod.Persistence.init(allocator, std.testing.io);
    defer persistence.deinit(allocator);

    var sessions_storage: [2]SessionState = undefined;
    for (&sessions_storage) |*session| {
        session.* = undefined;
        session.spawned = false;
        session.dead = false;
        session.cwd_path = null;
        session.agent_kind = null;
        session.agent_session_id = null;
        session.agent_metadata_captured = false;
    }
    var sessions = [_]*SessionState{ &sessions_storage[0], &sessions_storage[1] };

    sessions_storage[0].spawned = true;
    sessions_storage[0].cwd_path = "/one";

    try std.testing.expect(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator));
    try std.testing.expectEqual(@as(usize, 1), persistence.terminal_entries.items.len);
    try std.testing.expectEqualStrings("/one", persistence.terminal_entries.items[0].path);

    sessions_storage[0].cwd_path = "/two";
    try std.testing.expect(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator));
    try std.testing.expectEqualStrings("/two", persistence.terminal_entries.items[0].path);
    try std.testing.expect(!(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator)));

    sessions_storage[0].spawned = false;
    try std.testing.expect(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator));
    try std.testing.expectEqual(@as(usize, 0), persistence.terminal_entries.items.len);

    sessions_storage[1].spawned = true;
    sessions_storage[1].cwd_path = "/three";
    try std.testing.expect(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator));
    try std.testing.expectEqual(@as(usize, 1), persistence.terminal_entries.items.len);
    try std.testing.expectEqualStrings("/three", persistence.terminal_entries.items[0].path);

    sessions_storage[1].agent_kind = .codex;
    sessions_storage[1].agent_session_id = "sid-42";
    sessions_storage[1].agent_metadata_captured = true;
    try std.testing.expect(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator));
    try std.testing.expectEqualStrings("codex", persistence.terminal_entries.items[0].agent_type.?);
    try std.testing.expectEqualStrings("sid-42", persistence.terminal_entries.items[0].agent_session_id.?);
    try std.testing.expect(!(try syncPersistenceTerminalEntriesFromSessions(&persistence, &sessions, allocator)));
}

test "applyStatusNotification updates the tile only for hooks the agent board accepts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var session: SessionState = undefined;
    session.id = 4;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 0;
    var sessions_storage = [_]*SessionState{&session};
    const sessions: []*SessionState = &sessions_storage;
    var views = [_]SessionViewState{.{}};
    var interaction: ui_mod.SessionInteractionComponent = undefined;
    interaction.sessions = sessions;
    interaction.animations_enabled = true;
    interaction.views = &views;
    var anim_state: AnimationState = undefined;
    anim_state.mode = .Grid;
    anim_state.focused_session = 0;

    var board = agent_state.Board{};
    defer board.deinit(allocator);
    try board.track(allocator, io, 4);

    // ready from a fresh session is accepted: board and tile both go idle.
    try std.testing.expectEqual(
        agent_state.HookOutcome.accepted,
        applyStatusNotification(io, &board, &interaction, sessions, &anim_state, .{ .session = 4, .state = .idle }, 10),
    );
    try std.testing.expectEqual(agent_state.AgentState.idle, (board.get(io, 4) orelse return error.TestUnexpectedResult).state);
    try std.testing.expectEqual(app_state.SessionStatus.idle, views[0].status);

    // ready during a turn (SessionStart after a compaction) changes nothing.
    _ = board.markDelivered(io, 4);
    try std.testing.expectEqual(
        agent_state.HookOutcome.accepted,
        applyStatusNotification(io, &board, &interaction, sessions, &anim_state, .{ .session = 4, .state = .awaiting_approval }, 20),
    );
    try std.testing.expectEqual(app_state.SessionStatus.awaiting_approval, views[0].status);
    try std.testing.expect(views[0].attention);
    try std.testing.expectEqual(
        agent_state.HookOutcome.ignored,
        applyStatusNotification(io, &board, &interaction, sessions, &anim_state, .{ .session = 4, .state = .idle }, 30),
    );
    try std.testing.expectEqual(agent_state.AgentState.awaiting_approval, (board.get(io, 4) orelse return error.TestUnexpectedResult).state);
    try std.testing.expectEqual(app_state.SessionStatus.awaiting_approval, views[0].status);
    try std.testing.expect(views[0].attention);

    // The idle reminder keeps the tile's attention while the board stays idle.
    try std.testing.expectEqual(
        agent_state.HookOutcome.accepted,
        applyStatusNotification(io, &board, &interaction, sessions, &anim_state, .{ .session = 4, .state = .done }, 40),
    );
    views[0].attention = false;
    try std.testing.expectEqual(
        agent_state.HookOutcome.idle_reminder,
        applyStatusNotification(io, &board, &interaction, sessions, &anim_state, .{ .session = 4, .state = .awaiting_approval }, 50),
    );
    try std.testing.expectEqual(agent_state.AgentState.idle, (board.get(io, 4) orelse return error.TestUnexpectedResult).state);
    try std.testing.expectEqual(app_state.SessionStatus.awaiting_approval, views[0].status);
    try std.testing.expect(views[0].attention);

    // An approval for an exited session is ignored by both.
    board.markExited(io, 4);
    views[0].status = .done;
    views[0].attention = false;
    try std.testing.expectEqual(
        agent_state.HookOutcome.ignored,
        applyStatusNotification(io, &board, &interaction, sessions, &anim_state, .{ .session = 4, .state = .awaiting_approval }, 60),
    );
    try std.testing.expectEqual(app_state.SessionStatus.done, views[0].status);
    try std.testing.expect(!views[0].attention);
}

/// A grid of spawned sessions without shells or terminals, enough for the
/// control handlers that only move the focus and switch view modes.
const ControlTestFixture = struct {
    const session_count = 3;

    session_storage: [session_count]SessionState = undefined,
    sessions: [session_count]*SessionState = undefined,
    views: [session_count]SessionViewState = @splat(.{}),
    interaction: ui_mod.SessionInteractionComponent = undefined,
    anim_state: AnimationState = undefined,
    grid: GridLayout = undefined,
    board: agent_state.Board = .{},
    full_cols: u16 = 80,
    full_rows: u16 = 24,
    cell_width: c_int = 400,
    cell_height: c_int = 300,

    fn init(self: *ControlTestFixture) !void {
        const allocator = std.testing.allocator;
        for (&self.session_storage, 0..) |*session, idx| {
            session.id = 10 + idx;
            session.slot_index = idx;
            session.spawned = true;
            session.dead = false;
            session.render_epoch = 0;
            session.terminal = null;
            session.shell = null;
            self.sessions[idx] = session;
            try self.board.track(allocator, std.testing.io, session.id);
        }
        self.interaction.sessions = &self.sessions;
        self.interaction.animations_enabled = true;
        self.interaction.views = &self.views;
        self.anim_state.mode = .Grid;
        self.anim_state.focused_session = 0;
        self.anim_state.previous_session = 0;
        self.grid = try GridLayout.init(allocator);
        self.grid.cols = 2;
        self.grid.rows = 2;
    }

    fn deinit(self: *ControlTestFixture) void {
        self.grid.deinit();
        self.board.deinit(std.testing.allocator);
    }

    fn context(self: *ControlTestFixture, animations_enabled: bool, now: i64) SpawnSessionContext {
        self.interaction.animations_enabled = animations_enabled;
        return .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .sessions = &self.sessions,
            .grid = &self.grid,
            .anim_state = &self.anim_state,
            .session_interaction_component = &self.interaction,
            .loop = undefined,
            .animations_enabled = animations_enabled,
            .now = now,
            .render_width = 800,
            .render_height = 600,
            .ui_scale = 1.0,
            .font = undefined,
            .grid_font_scale = 1.0,
            .full_cols = &self.full_cols,
            .full_rows = &self.full_rows,
            .cell_width_pixels = &self.cell_width,
            .cell_height_pixels = &self.cell_height,
            .agent_board = &self.board,
            .instance_id = "1-ab",
        };
    }
};

fn expectControlSuccess(completion: *control.Completion) !std.json.Parsed(std.json.Value) {
    switch (completion.wait(std.testing.io)) {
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

/// The `result` object of a parsed success reply.
fn controlResult(parsed: std.json.Parsed(std.json.Value)) !std.json.ObjectMap {
    const result = parsed.value.object.get("result") orelse return error.TestUnexpectedResult;
    return result.object;
}

fn controlResultField(parsed: std.json.Parsed(std.json.Value), name: []const u8) !std.json.Value {
    return (try controlResult(parsed)).get(name) orelse error.TestUnexpectedResult;
}

fn expectControlFailure(completion: *control.Completion, code: control.ErrorCode) !void {
    switch (completion.wait(std.testing.io)) {
        .failure => |failure| try std.testing.expectEqual(code, failure.code),
        .success => |payload| {
            std.testing.allocator.free(payload);
            return error.TestUnexpectedResult;
        },
    }
}

const test_control_instance = control.InstanceId.fromSlice("1-ab") catch unreachable;

test "focus_session moves the grid selection and reports the view mode" {
    var fixture = ControlTestFixture{};
    try fixture.init();
    defer fixture.deinit();
    const context = fixture.context(true, 1000);

    var completion = control.Completion{};
    handleFocusRequest(&context, .{ .instance_id = test_control_instance, .session_id = 12 }, &completion);
    var parsed = try expectControlSuccess(&completion);
    defer parsed.deinit();
    const result = try controlResult(parsed);
    try std.testing.expectEqualStrings("focused", result.get("status").?.string);
    try std.testing.expectEqualStrings("grid", result.get("view_mode").?.string);
    try std.testing.expectEqual(@as(i64, 2), result.get("slot_index").?.integer);

    try std.testing.expectEqual(app_state.ViewMode.Grid, fixture.anim_state.mode);
    try std.testing.expectEqual(@as(usize, 2), fixture.anim_state.focused_session);
    try std.testing.expectEqual(@as(usize, 0), fixture.anim_state.previous_session);
    try std.testing.expectEqual(@as(i64, 1000), fixture.views[2].nav_wave_start_time);

    var missing = control.Completion{};
    handleFocusRequest(&context, .{ .instance_id = test_control_instance, .session_id = 99 }, &missing);
    try expectControlFailure(&missing, .session_not_found);
    try std.testing.expectEqual(@as(usize, 2), fixture.anim_state.focused_session);
}

test "focus_session with a view expands from the session's grid cell or switches at once" {
    var fixture = ControlTestFixture{};
    try fixture.init();
    defer fixture.deinit();
    fixture.views[1].status = .done;
    fixture.views[1].attention = true;

    const animated = fixture.context(true, 2000);
    var expand = control.Completion{};
    handleFocusRequest(&animated, .{ .instance_id = test_control_instance, .session_id = 11, .view = .full }, &expand);
    var parsed = try expectControlSuccess(&expand);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("full", (try controlResultField(parsed, "view_mode")).string);

    try std.testing.expectEqual(app_state.ViewMode.Expanding, fixture.anim_state.mode);
    try std.testing.expectEqual(@as(usize, 1), fixture.anim_state.focused_session);
    try std.testing.expectEqual(@as(i64, 2000), fixture.anim_state.start_time);
    // Slot 1 is the second cell of the first row.
    try std.testing.expectEqual(Rect{ .x = 400, .y = 0, .w = 400, .h = 300 }, fixture.anim_state.start_rect);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 800, .h = 600 }, fixture.anim_state.target_rect);
    // Showing the terminal acknowledges its highlight, as when the user opens it.
    try std.testing.expectEqual(app_state.SessionStatus.running, fixture.views[1].status);
    try std.testing.expect(!fixture.views[1].attention);

    // A request during the animation starts from the mode it was heading to:
    // the next session replaces the displayed one without another animation.
    var switch_session = control.Completion{};
    handleFocusRequest(&animated, .{ .instance_id = test_control_instance, .session_id = 12 }, &switch_session);
    var switched = try expectControlSuccess(&switch_session);
    defer switched.deinit();
    try std.testing.expectEqual(app_state.ViewMode.Full, fixture.anim_state.mode);
    try std.testing.expectEqual(@as(usize, 2), fixture.anim_state.focused_session);
    try std.testing.expectEqual(@as(usize, 1), fixture.anim_state.previous_session);

    const instant = fixture.context(false, 3000);
    var collapse = control.Completion{};
    handleFocusRequest(&instant, .{ .instance_id = test_control_instance, .session_id = 10, .view = .grid }, &collapse);
    var collapsed = try expectControlSuccess(&collapse);
    defer collapsed.deinit();
    try std.testing.expectEqual(app_state.ViewMode.Grid, fixture.anim_state.mode);
    try std.testing.expectEqual(@as(usize, 0), fixture.anim_state.focused_session);
}

test "set_view_mode switches between grid and full and settles a running transition" {
    var fixture = ControlTestFixture{};
    try fixture.init();
    defer fixture.deinit();
    fixture.anim_state.focused_session = 2;

    const instant = fixture.context(false, 100);
    var to_full = control.Completion{};
    handleViewModeRequest(&instant, .{ .instance_id = test_control_instance, .mode = .full }, &to_full);
    var full = try expectControlSuccess(&to_full);
    defer full.deinit();
    const full_result = try controlResult(full);
    try std.testing.expectEqualStrings("full", full_result.get("view_mode").?.string);
    try std.testing.expectEqual(@as(i64, 12), full_result.get("focused_session_id").?.integer);
    try std.testing.expectEqual(app_state.ViewMode.Full, fixture.anim_state.mode);

    // Asking for the current mode changes nothing.
    var again = control.Completion{};
    handleViewModeRequest(&instant, .{ .instance_id = test_control_instance, .mode = .full }, &again);
    var unchanged = try expectControlSuccess(&again);
    defer unchanged.deinit();
    try std.testing.expectEqual(app_state.ViewMode.Full, fixture.anim_state.mode);

    const animated = fixture.context(true, 200);
    var to_grid = control.Completion{};
    handleViewModeRequest(&animated, .{ .instance_id = test_control_instance, .mode = .grid }, &to_grid);
    var grid = try expectControlSuccess(&to_grid);
    defer grid.deinit();
    try std.testing.expectEqualStrings("grid", (try controlResultField(grid, "view_mode")).string);
    try std.testing.expectEqual(app_state.ViewMode.Collapsing, fixture.anim_state.mode);
    // Slot 2 is the first cell of the second row.
    try std.testing.expectEqual(Rect{ .x = 0, .y = 300, .w = 400, .h = 300 }, fixture.anim_state.target_rect);

    // Mid-collapse, a request for full view ends the collapse and expands again.
    const epoch_before = fixture.session_storage[2].render_epoch;
    var back_to_full = control.Completion{};
    handleViewModeRequest(&animated, .{ .instance_id = test_control_instance, .mode = .full }, &back_to_full);
    var expanded = try expectControlSuccess(&back_to_full);
    defer expanded.deinit();
    try std.testing.expectEqual(app_state.ViewMode.Expanding, fixture.anim_state.mode);
    try std.testing.expect(fixture.session_storage[2].render_epoch != epoch_before);
}

test "set_view_mode refuses grid view with a single terminal and settles a grid resize" {
    var fixture = ControlTestFixture{};
    try fixture.init();
    defer fixture.deinit();
    const context = fixture.context(true, 500);

    fixture.anim_state.mode = .GridResizing;
    fixture.grid.is_resizing = true;
    var settle = control.Completion{};
    handleViewModeRequest(&context, .{ .instance_id = test_control_instance, .mode = .grid }, &settle);
    var settled = try expectControlSuccess(&settle);
    defer settled.deinit();
    try std.testing.expectEqual(app_state.ViewMode.Grid, fixture.anim_state.mode);
    try std.testing.expect(!fixture.grid.is_resizing);

    fixture.session_storage[1].spawned = false;
    fixture.session_storage[2].spawned = false;
    fixture.anim_state.mode = .Full;
    var single = control.Completion{};
    handleViewModeRequest(&context, .{ .instance_id = test_control_instance, .mode = .grid }, &single);
    try expectControlFailure(&single, .view_unavailable);
    try std.testing.expectEqual(app_state.ViewMode.Full, fixture.anim_state.mode);

    // The refusal also leaves the focus alone.
    var focus = control.Completion{};
    handleFocusRequest(&context, .{ .instance_id = test_control_instance, .session_id = 10, .view = .grid }, &focus);
    try expectControlFailure(&focus, .view_unavailable);

    // An empty focused slot cannot be expanded.
    fixture.anim_state.mode = .Grid;
    fixture.anim_state.focused_session = 1;
    var empty = control.Completion{};
    handleViewModeRequest(&context, .{ .instance_id = test_control_instance, .mode = .full }, &empty);
    try expectControlFailure(&empty, .view_unavailable);
    try std.testing.expectEqual(app_state.ViewMode.Grid, fixture.anim_state.mode);
}

test "notify_session applies agent signals to the board and the tile" {
    var fixture = ControlTestFixture{};
    try fixture.init();
    defer fixture.deinit();
    const context = fixture.context(true, 700);

    var done = control.Completion{};
    handleNotifyRequest(&context, .{ .instance_id = test_control_instance, .session_id = 11, .signal = .done }, &done);
    var parsed = try expectControlSuccess(&done);
    defer parsed.deinit();
    const result = try controlResult(parsed);
    try std.testing.expect(result.get("applied").?.bool);
    try std.testing.expectEqualStrings("idle", result.get("agent_state").?.string);
    try std.testing.expectEqual(app_state.SessionStatus.done, fixture.views[1].status);
    try std.testing.expect(fixture.views[1].attention);

    // `ready` only matters before the first signal.
    var ready = control.Completion{};
    handleNotifyRequest(&context, .{ .instance_id = test_control_instance, .session_id = 11, .signal = .ready }, &ready);
    var ignored = try expectControlSuccess(&ready);
    defer ignored.deinit();
    const ignored_result = try controlResult(ignored);
    try std.testing.expect(!ignored_result.get("applied").?.bool);
    try std.testing.expectEqual(result.get("state_seq").?.integer, ignored_result.get("state_seq").?.integer);
    try std.testing.expectEqual(app_state.SessionStatus.done, fixture.views[1].status);

    fixture.session_storage[1].dead = true;
    var dead = control.Completion{};
    handleNotifyRequest(&context, .{ .instance_id = test_control_instance, .session_id = 11, .signal = .start }, &dead);
    try expectControlFailure(&dead, .session_exited);
}

test "settledViewMode maps every transition to the mode it ends in" {
    try std.testing.expectEqual(control.ViewMode.grid, settledViewMode(.Grid));
    try std.testing.expectEqual(control.ViewMode.grid, settledViewMode(.Collapsing));
    try std.testing.expectEqual(control.ViewMode.grid, settledViewMode(.GridResizing));
    try std.testing.expectEqual(control.ViewMode.full, settledViewMode(.Full));
    try std.testing.expectEqual(control.ViewMode.full, settledViewMode(.Expanding));
    for ([_]app_state.ViewMode{ .PanningLeft, .PanningRight, .PanningUp, .PanningDown }) |mode| {
        try std.testing.expectEqual(control.ViewMode.full, settledViewMode(mode));
        try std.testing.expect(isViewTransition(mode));
    }
    try std.testing.expect(!isViewTransition(.Grid));
    try std.testing.expect(!isViewTransition(.Full));
}

test "reduced motion keeps attention and changes focus without scheduling waves" {
    var fixture = ControlTestFixture{};
    try fixture.init();
    defer fixture.deinit();
    const context = fixture.context(false, 1000);
    fixture.interaction.setAttention(1, true, context.now);
    try std.testing.expect(fixture.views[1].attention);
    try std.testing.expectEqual(@as(i64, 0), fixture.views[1].wave_start_time);
    var completion = control.Completion{};
    handleFocusRequest(&context, .{ .instance_id = test_control_instance, .session_id = 12 }, &completion);
    var parsed = try expectControlSuccess(&completion);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), fixture.anim_state.focused_session);
    try std.testing.expectEqual(@as(i64, 0), fixture.views[2].nav_wave_start_time);
}
