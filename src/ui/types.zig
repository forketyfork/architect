const std = @import("std");
const app_state = @import("../app/app_state.zig");
const font_mod = @import("../font.zig");
const colors = @import("../colors.zig");
const font_cache = @import("../font_cache.zig");
const geom = @import("../geom.zig");

pub const SessionUiInfo = struct {
    dead: bool,
    spawned: bool,
    attention: bool = false,
    nav_wave_active: bool = false,
    display_name: ?[]const u8 = null,
    cwd_path: ?[]const u8 = null,
    cwd_basename: ?[]const u8 = null,
    session_status: app_state.SessionStatus = .idle,
};

pub const UiHost = struct {
    now_ms: i64,

    window_w: c_int,
    window_h: c_int,
    window_focused: bool,
    ui_scale: f32,

    grid_cols: usize,
    grid_rows: usize,
    cell_w: c_int,
    cell_h: c_int,
    term_cols: u16,
    term_rows: u16,

    view_mode: app_state.ViewMode,
    focused_session: usize,
    previous_session: usize = 0,
    focused_cwd: ?[]const u8,
    focused_has_foreground_process: bool,
    animating_rect: ?geom.Rect = null,

    sessions: []const SessionUiInfo,
    theme: *const colors.Theme,

    mouse_x: c_int = 0,
    mouse_y: c_int = 0,
    mouse_has_position: bool = false,
    mouse_over_ui: bool = false,
};

pub const UiAction = union(enum) {
    /// Original choice index, or null when the user dismisses the picker.
    FinishPicker: ?usize,
    RestartSession: usize,
    FocusSession: usize,
    RequestCollapseFocused: void,
    ConfirmQuit: void,
    OpenConfig: void,
    SwitchWorktree: SwitchWorktreeAction,
    CreateWorktree: CreateWorktreeAction,
    RemoveWorktree: RemoveWorktreeAction,
    ChangeDirectory: ChangeDirAction,
    DespawnSession: usize,
    ToggleMetrics: void,
    ToggleDiffOverlay: void,
    ToggleReaderOverlay: void,
    OpenSelectionAgent: OpenSelectionAgentAction,
    LaunchAgentWithContext: LaunchAgentWithContextAction,
    SendDiffComments: SendDiffCommentsAction,
    SendDocumentReview: usize, // Stable ID of the terminal that opened the review.
    OpenStory: OpenStoryAction,
    CheckoutPullRequest: CheckoutPullRequestAction,
};

pub const OpenSelectionAgentAction = struct {
    /// Stable `SessionState.id`, not a slot index — resolved via `findSessionIndexById`
    /// so the target survives grid reindexing between when this is queued and handled.
    session_id: usize,
    /// Heap-allocated; ownership transfers to the selection-agent overlay.
    selected_text: []const u8,
};

pub const LaunchAgentWithContextAction = struct {
    document_review_id: ?u64 = null,
    /// Stable `SessionState.id`, not a slot index — resolved via `findSessionIndexById`
    /// so the target survives grid reindexing between when this is queued and handled.
    session_id: usize,
    /// Heap-allocated; ownership transfers to runtime, which frees after use.
    agent_command: []const u8,
    /// Heap-allocated; ownership transfers to runtime. Includes the selected context.
    prompt: []const u8,
};

pub const SwitchWorktreeAction = struct {
    session: usize,
    path: []const u8,
};

pub const CreateWorktreeAction = struct {
    session: usize,
    base_path: []const u8,
    name: []const u8,
};

pub const RemoveWorktreeAction = struct {
    session: usize,
    path: []const u8,
};

pub const ChangeDirAction = struct {
    session: usize,
    path: []const u8,
};

pub const SendDiffCommentsAction = struct {
    session: usize,
    /// Heap-allocated; ownership transfers to runtime, which frees after send.
    comments_text: []const u8,
    /// Heap-allocated; ownership transfers to runtime, which frees after send.
    agent_command: ?[]const u8,
};

pub const OpenStoryAction = struct {
    /// Heap-allocated path; ownership transfers to runtime, which frees after use.
    path: []const u8,
};

pub const CheckoutPullRequestAction = struct {
    session: usize,
    pr_number: u32,
    /// Heap-allocated branch name; ownership transfers to runtime, which frees after use.
    branch: []const u8,
};

pub const UiAssets = struct {
    ui_font: ?*font_mod.Font = null,
    font_cache: ?*font_cache.FontCache = null,
    /// Static message for UiRoot to show after this render pass.
    pending_toast: ?[]const u8 = null,
};

pub const UiActionQueue = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(UiAction) = .empty,

    pub fn init(allocator: std.mem.Allocator) UiActionQueue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *UiActionQueue) void {
        self.list.deinit(self.allocator);
    }

    pub fn append(self: *UiActionQueue, action: UiAction) std.mem.Allocator.Error!void {
        try self.list.append(self.allocator, action);
    }

    pub fn pop(self: *UiActionQueue) ?UiAction {
        if (self.list.items.len == 0) return null;
        return self.list.orderedRemove(0);
    }
};
