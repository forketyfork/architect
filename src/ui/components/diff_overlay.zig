const std = @import("std");
const c = @import("../../c.zig");
const geom = @import("../../geom.zig");
const proc = @import("../../proc.zig");
const primitives = @import("../../gfx/primitives.zig");
const types = @import("../types.zig");
const UiComponent = @import("../component.zig").UiComponent;
const dpi = @import("../../dpi.zig");
const easing = @import("../../anim/easing.zig");
const FullscreenOverlay = @import("fullscreen_overlay.zig").FullscreenOverlay;
const session_state = @import("../../session/state.zig");
const scrollbar = @import("scrollbar.zig");
const markdown = @import("markdown_parser.zig");
const markdown_renderer = @import("markdown_renderer.zig");
const comment_layout = @import("diff_comment_layout.zig");
const dropdown_menu = @import("dropdown_menu.zig");
const button = @import("button.zig");
const text_render = @import("../text_render.zig");
const text_edit = @import("../text_edit.zig");

const log = std.log.scoped(.diff_overlay);

const HunkLineKind = enum { context, add, remove };

const HunkLine = struct {
    kind: HunkLineKind,
    text: []const u8,
    old_line: ?usize,
    new_line: ?usize,
};

const DiffHunk = struct {
    header_text: []const u8,
    old_start: usize,
    new_start: usize,
    lines: std.ArrayList(HunkLine),
};

const DiffFile = struct {
    path: []const u8,
    collapsed: bool = false,
    hunks: std.ArrayList(DiffHunk),
};

const DisplayRowKind = enum {
    file_header,
    hunk_header,
    diff_line,
    document_line,
    message,
};

const DisplayRow = struct {
    kind: DisplayRowKind,
    file_index: ?usize = null,
    hunk_index: ?usize = null,
    line_index: ?usize = null,
    message: ?[]u8 = null,
    text_byte_offset: usize = 0,
    source: ?markdown.SourceRange = null,
};

const CommentKey = struct {
    file_path: []const u8,
    line_number: usize,
    last_line: ?usize = null,
};

const DiffComment = struct {
    key: CommentKey,
    text: []const u8,
    sent: bool,
    display_row_index: ?usize,
};

/// Comment bodies are prose and may contain newlines (Shift+Enter), so no
/// single-line filter here.
fn newCommentInput() text_edit.TextInput {
    return .{ .separators = text_edit.prose_separators };
}

const EditingComment = struct {
    target_display_row: usize,
    key: CommentKey,
    input: text_edit.TextInput,
    existing_index: ?usize,
};

const ClickTarget = union(enum) {
    diff_row: usize,
    comment_box: usize,
    send_button: void,
    dropdown_item: usize,
    other: void,
};

const SegmentKind = enum {
    file_path,
    hunk_header,
    line_number_old,
    line_number_new,
    marker,
    line_text,
    message,
};

const SegmentTexture = struct {
    tex: *c.SDL_Texture,
    kind: SegmentKind,
    x_offset: c_int,
    w: c_int,
    h: c_int,
};

const LineTexture = struct {
    segments: []SegmentTexture,
};

const TextTex = text_render.TextTex;

const Cache = struct {
    ui_scale: f32,
    font_generation: u64,
    window_width: c_int,
    line_height: c_int,
    title: TextTex,
    /// Valid until `font_generation` changes, which also invalidates this cache.
    mono_font: *c.TTF_Font,
    bold_font: *c.TTF_Font,
    emoji_font: ?*c.TTF_Font,
    /// One slot per display row, built the first time the row is drawn: a large
    /// diff shows a few dozen rows, and rendering every row up front made it
    /// slow to open.
    lines: []?LineTexture,
};

const GitResult = struct {
    stdout: []u8,
    stderr: []u8,
    term: proc.Term,
};

const Document = struct {
    path: []u8,
    source_session_id: usize,
    blocks: std.ArrayList(markdown.DisplayBlock),
    lines: std.ArrayList(markdown_renderer.RenderLine),

    fn deinit(self: *Document, allocator: std.mem.Allocator) void {
        markdown.freeBlocks(allocator, &self.blocks);
        markdown_renderer.freeLines(allocator, &self.lines);
        allocator.free(self.path);
    }
};

pub const DiffOverlayComponent = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    overlay: FullscreenOverlay = .{},
    scrollbar_state: scrollbar.State = .{},

    files: std.ArrayList(DiffFile) = .empty,
    raw_output: ?[]u8 = null,
    display_rows: std.ArrayList(DisplayRow) = .empty,
    cache: ?*Cache = null,
    last_repo_root: ?[]u8 = null,
    document: ?Document = null,
    document_review_id: u64 = 0,
    document_send_pending: bool = false,

    hovered_file: ?usize = null,

    comments: std.ArrayList(DiffComment) = .empty,
    editing: ?EditingComment = null,
    agent_dropdown: dropdown_menu.DropdownMenu,
    send_button_hovered: bool = false,
    delete_hovered_comment: ?usize = null,
    comment_submit_hovered: bool = false,
    comment_cancel_hovered: bool = false,
    comment_submit_button: button.ButtonTexture = .{},
    comment_cancel_button: button.ButtonTexture = .{},
    send_button: button.ButtonTexture = .{},

    wrap_cols: usize = 0,

    arrow_cursor: ?*c.SDL_Cursor = null,
    pointer_cursor: ?*c.SDL_Cursor = null,
    text_cursor: ?*c.SDL_Cursor = null,
    current_cursor: CursorKind = .arrow,

    comment_anim: ?CommentAnimKind = null,
    comment_anim_start_ms: i64 = 0,
    comment_anim_row: usize = 0,
    submit_anim_text: ?[]const u8 = null,

    const CursorKind = enum { arrow, pointer, text };

    const CommentAnimKind = enum {
        editor_opening,
        editor_closing,
        submitting,
        submitted_glow,
    };

    const editor_open_duration_ms: i64 = 200;
    const editor_close_duration_ms: i64 = 150;
    const submit_morph_duration_ms: i64 = 300;
    const submit_glow_duration_ms: i64 = 500;

    const line_height: c_int = 22;
    const font_size: c_int = 13;
    const gutter_width: c_int = 48;
    const marker_width: c_int = 20;
    const chevron_size: c_int = 12;
    const file_header_pad: c_int = 8;
    const max_output_bytes: usize = 4 * 1024 * 1024;
    const tab_display_width: usize = 4;
    const min_printable_char: u8 = 32;

    const saved_comment_min_height: c_int = 32;
    const editing_comment_min_height: c_int = 90;
    const comment_input_min_height: c_int = 44;
    const comment_button_height: c_int = 28;
    const comment_button_width: c_int = 70;
    const comment_delete_btn_size: c_int = 16;
    const agent_dropdown_item_height: c_int = 28;
    const agent_dropdown_width: c_int = 140;
    const send_button_width: c_int = 110;
    const send_button_height: c_int = 26;
    const agent_kind_count: usize = @typeInfo(session_state.AgentKind).@"enum".field_names.len;
    const agent_dropdown_item_count: usize = 1 + agent_kind_count;
    const agent_dropdown_items: [agent_dropdown_item_count][]const u8 = blk: {
        var items: [agent_dropdown_item_count][]const u8 = undefined;
        items[0] = "Paste directly";
        for (0..agent_kind_count) |i| items[i + 1] = @as(session_state.AgentKind, @fromBackingInt(@intCast(i))).name();
        break :blk items;
    };

    // max_chars plus room for tab-to-spaces expansion
    const max_display_buffer: usize = 520;

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*DiffOverlayComponent {
        const comp = try allocator.create(DiffOverlayComponent);
        comp.* = .{ .allocator = allocator, .io = io, .agent_dropdown = dropdown_menu.DropdownMenu.init(allocator) };
        comp.arrow_cursor = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_DEFAULT);
        comp.pointer_cursor = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_POINTER);
        comp.text_cursor = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_TEXT);
        return comp;
    }

    pub fn asComponent(self: *DiffOverlayComponent) UiComponent {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .z_index = 1100,
        };
    }

    pub const ShowResult = enum { opened, not_a_repo, clean };

    /// Opens the overlay on the diff of the repository containing `cwd`. A
    /// diff that is already open is replaced only once the new one is ready:
    /// when there is nothing to show, it stays as it was.
    pub fn show(self: *DiffOverlayComponent, cwd: ?[]const u8, now_ms: i64) ShowResult {
        const result = self.loadDiff(cwd);
        if (result == .opened) self.overlay.show(now_ms);
        return result;
    }

    /// Load and lay out the snapshot before replacing any open review.
    pub fn showDocument(self: *DiffOverlayComponent, path: []const u8, session_id: usize, now_ms: i64) !void {
        if (!std.fs.path.isAbsolute(path)) return error.RelativePath;
        if (self.reviewInProgress())
            return error.ReviewInProgress;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidDocumentPath;
        // A socket client can supply a FIFO directly. Open without waiting for a
        // writer, and check the same descriptor that supplies the snapshot.
        const path_z = try std.posix.toPosixPath(path);
        const fd = std.c.open(&path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.UnreadableDocument;
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.NotRegularFile;
        if (stat.size > max_output_bytes) return error.StreamTooLong;
        var reader = file.reader(self.io, &.{});
        const text = try reader.interface.allocRemaining(self.allocator, .limited(max_output_bytes));
        defer self.allocator.free(text);
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidDocument;
        var blocks = try markdown.parseDocument(self.allocator, text);
        errdefer markdown.freeBlocks(self.allocator, &blocks);
        var lines = try markdown_renderer.buildLines(self.allocator, blocks.items, if (self.wrap_cols == 0) 100 else self.wrap_cols);
        errdefer markdown_renderer.freeLines(self.allocator, &lines);
        if (lines.items.len == 0) return error.EmptyDocument;
        try self.display_rows.ensureTotalCapacity(self.allocator, lines.items.len);
        const owned_path = try self.allocator.dupe(u8, path);
        self.saveCommentsOfShownDiff();
        self.clearContent();
        self.document_review_id += 1;
        self.document = .{ .path = owned_path, .source_session_id = session_id, .blocks = blocks, .lines = lines };
        self.appendDocumentRows(lines.items);
        self.overlay.show(now_ms);
    }

    fn appendDocumentRows(self: *DiffOverlayComponent, lines: []const markdown_renderer.RenderLine) void {
        for (lines, 0..) |line, idx|
            self.display_rows.appendAssumeCapacity(.{ .kind = .document_line, .line_index = idx, .source = line.source });
    }

    pub fn reviewInProgress(self: *const DiffOverlayComponent) bool {
        return self.isShown() and (self.hasUnsentComments() or self.editing != null);
    }

    pub fn canSendReview(self: *const DiffOverlayComponent, review_id: u64) bool {
        return self.isShown() and self.document != null and self.document_review_id == review_id and !self.document_send_pending;
    }

    pub fn finishReviewSend(self: *DiffOverlayComponent, review_id: u64, delivered: bool, now: i64) void {
        if (self.document_review_id != review_id or !self.document_send_pending) return;
        self.document_send_pending = false;
        if (delivered and self.isShown()) self.hide(now);
    }

    pub fn documentSessionId(self: *const DiffOverlayComponent) ?usize {
        return if (self.document) |doc| doc.source_session_id else null;
    }

    pub fn hide(self: *DiffOverlayComponent, now_ms: i64) void {
        self.saveCommentsToFile();
        self.setCursor(.arrow);
        self.scrollbar_state.hideNow();
        self.overlay.hide(now_ms);
    }

    pub fn isShown(self: *const DiffOverlayComponent) bool {
        return self.overlay.isShown();
    }

    pub fn toggle(self: *DiffOverlayComponent, cwd: ?[]const u8, now_ms: i64) ShowResult {
        switch (self.overlay.animation_state) {
            .open, .opening => {
                self.hide(now_ms);
                return .opened;
            },
            .closed => return self.show(cwd, now_ms),
            .closing => return .opened,
        }
    }

    const GatheredDiff = union(enum) {
        not_a_repo,
        clean,
        /// Text to show in place of a diff; owned.
        message: []u8,
        diff: struct { repo_root: []u8, output: []u8 },
    };

    fn loadDiff(self: *DiffOverlayComponent, cwd: ?[]const u8) ShowResult {
        const gathered = self.gatherDiff(cwd) catch |err| {
            log.warn("failed to gather the git diff: {}", .{err});
            self.replaceWithMessage("Failed to build git diff output.");
            return .opened;
        };
        switch (gathered) {
            .not_a_repo => return .not_a_repo,
            .clean => return .clean,
            .message => |text| {
                defer self.allocator.free(text);
                self.replaceWithMessage(text);
            },
            .diff => |diff| {
                self.saveCommentsOfShownDiff();
                self.clearContent();
                self.last_repo_root = diff.repo_root;
                self.raw_output = diff.output;
                self.parseDiffOutput(diff.output);
                self.loadCommentsFromFile();
                self.resolveCommentPositions();
            },
        }
        return .opened;
    }

    fn replaceWithMessage(self: *DiffOverlayComponent, text: []const u8) void {
        self.saveCommentsOfShownDiff();
        self.setSingleLine(text);
    }

    /// Closing a diff saves its review comments; so must replacing it.
    fn saveCommentsOfShownDiff(self: *DiffOverlayComponent) void {
        if (self.overlay.isShown()) self.saveCommentsToFile();
    }

    /// Runs git for the diff of `cwd`'s repository without touching the
    /// displayed content, so the caller decides whether to replace it.
    fn gatherDiff(self: *DiffOverlayComponent, cwd: ?[]const u8) !GatheredDiff {
        const dir = cwd orelse return .not_a_repo;
        const repo_root = self.detectRepoRoot(dir) orelse return .not_a_repo;
        var repo_root_owned = true;
        defer if (repo_root_owned) self.allocator.free(repo_root);

        const argv_unstaged = [_][]const u8{
            "git",
            "--no-pager",
            "diff",
            "--no-ext-diff",
            "--color=never",
            "--unified=3",
        };
        const argv_staged = [_][]const u8{
            "git",
            "--no-pager",
            "diff",
            "--staged",
            "--no-ext-diff",
            "--color=never",
            "--unified=3",
        };

        var combined = try std.ArrayList(u8).initCapacity(self.allocator, 1024);
        defer combined.deinit(self.allocator);

        const unstaged = self.runGitCommand(dir, &argv_unstaged) catch |err| return self.message(gitErrorText(err));
        defer self.freeGitResult(unstaged);
        if (self.gitExitErrorText(unstaged)) |err_text| return self.message(err_text);
        try combined.appendSlice(self.allocator, unstaged.stdout);

        if (self.runGitCommand(dir, &argv_staged)) |staged| {
            defer self.freeGitResult(staged);
            if (self.gitExitErrorText(staged)) |err_text| {
                if (combined.items.len == 0) return self.message(err_text);
                log.warn("staged git diff failed: {s}", .{err_text});
            } else if (staged.stdout.len > 0) {
                if (combined.items.len > 0 and combined.items[combined.items.len - 1] != '\n') {
                    try combined.append(self.allocator, '\n');
                }
                if (combined.items.len > 0) try combined.append(self.allocator, '\n');
                try combined.appendSlice(self.allocator, staged.stdout);
            }
        } else |err| {
            if (combined.items.len == 0) return self.message(gitErrorText(err));
            log.warn("failed to run staged git diff: {}", .{err});
        }

        self.appendUntrackedFiles(repo_root, &combined);

        if (combined.items.len == 0) return .clean;

        const output = try combined.toOwnedSlice(self.allocator);
        repo_root_owned = false;
        return .{ .diff = .{ .repo_root = repo_root, .output = output } };
    }

    fn message(self: *DiffOverlayComponent, text: []const u8) !GatheredDiff {
        return .{ .message = try self.allocator.dupe(u8, text) };
    }

    fn appendUntrackedFiles(self: *DiffOverlayComponent, repo_root: []const u8, combined: *std.ArrayList(u8)) void {
        const argv = [_][]const u8{
            "git",
            "ls-files",
            "--others",
            "--exclude-standard",
        };

        const result = self.runGitCommand(repo_root, &argv) catch |err| {
            log.warn("failed to list untracked files: {}", .{err});
            return;
        };
        defer self.freeGitResult(result);

        if (self.gitExitErrorText(result) != null) return;
        if (result.stdout.len == 0) return;

        var pos: usize = 0;
        while (pos < result.stdout.len) {
            const line_end = std.mem.indexOfScalarPos(u8, result.stdout, pos, '\n') orelse result.stdout.len;
            const rel_path = result.stdout[pos..line_end];
            pos = if (line_end < result.stdout.len) line_end + 1 else result.stdout.len;

            if (rel_path.len == 0) continue;

            self.appendSingleUntrackedFile(repo_root, rel_path, combined);

            if (combined.items.len >= max_output_bytes) break;
        }
    }

    fn appendSingleUntrackedFile(self: *DiffOverlayComponent, repo_root: []const u8, rel_path: []const u8, combined: *std.ArrayList(u8)) void {
        if (rel_path.len > 0 and rel_path[rel_path.len - 1] == '/') return;

        const abs_path = std.fs.path.join(self.allocator, &.{ repo_root, rel_path }) catch |err| {
            log.warn("failed to join path for untracked file: {}", .{err});
            return;
        };
        defer self.allocator.free(abs_path);

        const file = std.Io.Dir.openFileAbsolute(self.io, abs_path, .{}) catch |err| {
            log.warn("failed to open untracked file {s}: {}", .{ rel_path, err });
            return;
        };
        defer file.close(self.io);

        const stat = file.stat(self.io) catch |err| {
            log.warn("failed to stat untracked file {s}: {}", .{ rel_path, err });
            return;
        };

        // Skip files that are too large or likely binary
        const max_file_bytes: usize = 256 * 1024;
        if (stat.size > max_file_bytes) {
            self.appendUntrackedHeader(rel_path, combined);
            combined.appendSlice(self.allocator, "@@ -0,0 +1 @@\n+<file too large to display>\n") catch |err| {
                log.warn("failed to append untracked placeholder: {}", .{err});
            };
            return;
        }

        const content = std.Io.Dir.cwd().readFileAlloc(self.io, abs_path, self.allocator, .limited(max_file_bytes)) catch |err| {
            log.warn("failed to read untracked file {s}: {}", .{ rel_path, err });
            return;
        };
        defer self.allocator.free(content);

        if (content.len == 0) {
            self.appendUntrackedHeader(rel_path, combined);
            combined.appendSlice(self.allocator, "@@ -0,0 +0,0 @@\n") catch |err| {
                log.warn("failed to append empty file hunk: {}", .{err});
            };
            return;
        }

        if (looksLikeBinary(content)) {
            self.appendUntrackedHeader(rel_path, combined);
            combined.appendSlice(self.allocator, "@@ -0,0 +1 @@\n+<binary file>\n") catch |err| {
                log.warn("failed to append binary placeholder: {}", .{err});
            };
            return;
        }

        // Count lines
        var line_count: usize = 0;
        for (content) |ch| {
            if (ch == '\n') line_count += 1;
        }
        if (content.len > 0 and content[content.len - 1] != '\n') line_count += 1;

        self.appendUntrackedHeader(rel_path, combined);

        // Hunk header: @@ -0,0 +1,N @@
        var hunk_buf: [64]u8 = undefined;
        const hunk_header = std.fmt.bufPrint(&hunk_buf, "@@ -0,0 +1,{d} @@\n", .{line_count}) catch return;
        combined.appendSlice(self.allocator, hunk_header) catch |err| {
            log.warn("failed to append hunk header: {}", .{err});
            return;
        };

        // Each line prefixed with '+'
        var line_pos: usize = 0;
        while (line_pos < content.len) {
            if (combined.items.len >= max_output_bytes) break;
            const eol = std.mem.indexOfScalarPos(u8, content, line_pos, '\n') orelse content.len;
            combined.append(self.allocator, '+') catch |err| {
                log.warn("failed to append line marker: {}", .{err});
                return;
            };
            combined.appendSlice(self.allocator, content[line_pos..eol]) catch |err| {
                log.warn("failed to append line content: {}", .{err});
                return;
            };
            combined.append(self.allocator, '\n') catch |err| {
                log.warn("failed to append newline: {}", .{err});
                return;
            };
            line_pos = if (eol < content.len) eol + 1 else content.len;
        }
    }

    fn appendUntrackedHeader(self: *DiffOverlayComponent, rel_path: []const u8, combined: *std.ArrayList(u8)) void {
        if (combined.items.len > 0 and combined.items[combined.items.len - 1] != '\n') {
            combined.append(self.allocator, '\n') catch return;
        }

        // diff --git a/<path> b/<path>
        combined.appendSlice(self.allocator, "diff --git a/") catch return;
        combined.appendSlice(self.allocator, rel_path) catch return;
        combined.appendSlice(self.allocator, " b/") catch return;
        combined.appendSlice(self.allocator, rel_path) catch return;
        combined.appendSlice(self.allocator, "\nnew file\n--- /dev/null\n+++ b/") catch return;
        combined.appendSlice(self.allocator, rel_path) catch return;
        combined.append(self.allocator, '\n') catch return;
    }

    fn looksLikeBinary(content: []const u8) bool {
        const check_len = @min(content.len, 8192);
        for (content[0..check_len]) |ch| {
            if (ch == 0) return true;
        }
        return false;
    }

    /// The top-level directory of the repository containing `cwd`; owned.
    fn detectRepoRoot(self: *DiffOverlayComponent, cwd: []const u8) ?[]u8 {
        const argv = [_][]const u8{
            "git",
            "rev-parse",
            "--show-toplevel",
        };

        const result = self.runGitCommand(cwd, &argv) catch |err| {
            log.warn("failed to run git rev-parse: {}", .{err});
            return null;
        };
        defer self.freeGitResult(result);

        if (self.gitExitErrorText(result) != null) return null;

        const trimmed = std.mem.trim(u8, result.stdout, " \r\n\t");
        if (trimmed.len == 0) return null;

        return self.allocator.dupe(u8, trimmed) catch |err| {
            log.warn("failed to cache repo root: {}", .{err});
            return null;
        };
    }

    fn runGitCommand(self: *DiffOverlayComponent, cwd: []const u8, argv: []const []const u8) !GitResult {
        const result = proc.run(self.allocator, self.io, .{
            .argv = argv,
            .cwd = cwd,
            .max_output_bytes = max_output_bytes,
        }) catch |err| {
            log.warn("failed to run git command: {}", .{err});
            return switch (err) {
                error.StreamTooLong => error.OutputTooLarge,
                error.OutOfMemory => error.OutputAllocFailed,
                else => error.ReadFailed,
            };
        };

        return .{
            .stdout = result.stdout,
            .stderr = result.stderr,
            .term = result.term,
        };
    }

    fn gitErrorText(err: anyerror) []const u8 {
        return switch (err) {
            error.OutputTooLarge => "Git diff output too large to display.",
            error.OutputAllocFailed => "Failed to allocate diff buffer.",
            else => "Failed to run git diff.",
        };
    }

    fn gitExitErrorText(_: *DiffOverlayComponent, result: GitResult) ?[]const u8 {
        return switch (result.term) {
            .exited => |code| if (code == 0)
                null
            else if (result.stderr.len > 0)
                result.stderr
            else
                "Not a git repository.",
            else => if (result.stderr.len > 0) result.stderr else "Not a git repository.",
        };
    }

    fn freeGitResult(self: *DiffOverlayComponent, result: GitResult) void {
        self.allocator.free(result.stdout);
        self.allocator.free(result.stderr);
    }

    // --- Parsing ---

    fn parseDiffOutput(self: *DiffOverlayComponent, output: []const u8) void {
        var current_file_idx: ?usize = null;
        var current_hunk_idx: ?usize = null;
        var old_line: usize = 0;
        var new_line: usize = 0;

        var pos: usize = 0;
        while (pos < output.len) {
            const line_end = std.mem.indexOfScalarPos(u8, output, pos, '\n') orelse output.len;
            const line_text = output[pos..line_end];

            if (std.mem.startsWith(u8, line_text, "diff --git ")) {
                const path = extractFilePath(line_text);
                var hunks: std.ArrayList(DiffHunk) = .empty;
                _ = &hunks;
                self.files.append(self.allocator, .{
                    .path = path,
                    .collapsed = false,
                    .hunks = .empty,
                }) catch |err| {
                    log.warn("failed to append file: {}", .{err});
                    pos = if (line_end < output.len) line_end + 1 else output.len;
                    continue;
                };
                current_file_idx = self.files.items.len - 1;
                current_hunk_idx = null;
            } else if (std.mem.startsWith(u8, line_text, "index ") or
                std.mem.startsWith(u8, line_text, "--- ") or
                std.mem.startsWith(u8, line_text, "+++ ") or
                std.mem.startsWith(u8, line_text, "new file") or
                std.mem.startsWith(u8, line_text, "deleted file") or
                std.mem.startsWith(u8, line_text, "old mode") or
                std.mem.startsWith(u8, line_text, "new mode") or
                std.mem.startsWith(u8, line_text, "similarity") or
                std.mem.startsWith(u8, line_text, "rename") or
                std.mem.startsWith(u8, line_text, "copy"))
            {
                // Skip metadata lines
            } else if (std.mem.startsWith(u8, line_text, "@@")) {
                if (current_file_idx) |fi| {
                    const parsed = parseHunkHeader(line_text);
                    old_line = parsed.old_start;
                    new_line = parsed.new_start;
                    self.files.items[fi].hunks.append(self.allocator, .{
                        .header_text = line_text,
                        .old_start = parsed.old_start,
                        .new_start = parsed.new_start,
                        .lines = .empty,
                    }) catch |err| {
                        log.warn("failed to append hunk: {}", .{err});
                        pos = if (line_end < output.len) line_end + 1 else output.len;
                        continue;
                    };
                    current_hunk_idx = self.files.items[fi].hunks.items.len - 1;
                }
            } else if (current_file_idx != null and current_hunk_idx != null) {
                const fi = current_file_idx.?;
                const hi = current_hunk_idx.?;
                var hunk = &self.files.items[fi].hunks.items[hi];

                if (line_text.len > 0 and line_text[0] == '+') {
                    hunk.lines.append(self.allocator, .{
                        .kind = .add,
                        .text = line_text[1..],
                        .old_line = null,
                        .new_line = new_line,
                    }) catch |err| {
                        log.warn("failed to append hunk line: {}", .{err});
                    };
                    new_line += 1;
                } else if (line_text.len > 0 and line_text[0] == '-') {
                    hunk.lines.append(self.allocator, .{
                        .kind = .remove,
                        .text = line_text[1..],
                        .old_line = old_line,
                        .new_line = null,
                    }) catch |err| {
                        log.warn("failed to append hunk line: {}", .{err});
                    };
                    old_line += 1;
                } else if (line_text.len > 0 and line_text[0] == '\\') {
                    // "\ No newline at end of file" - skip
                } else {
                    const text = if (line_text.len > 0 and line_text[0] == ' ') line_text[1..] else line_text;
                    hunk.lines.append(self.allocator, .{
                        .kind = .context,
                        .text = text,
                        .old_line = old_line,
                        .new_line = new_line,
                    }) catch |err| {
                        log.warn("failed to append hunk line: {}", .{err});
                    };
                    old_line += 1;
                    new_line += 1;
                }
            }

            pos = if (line_end < output.len) line_end + 1 else output.len;
        }

        self.rebuildDisplayRows();
    }

    fn extractFilePath(line: []const u8) []const u8 {
        const prefix = "diff --git ";
        if (line.len <= prefix.len) return line;
        const rest = line[prefix.len..];
        if (std.mem.indexOf(u8, rest, " b/")) |idx| {
            return rest[idx + 3 ..];
        }
        return rest;
    }

    fn parseHunkHeader(line: []const u8) struct { old_start: usize, new_start: usize } {
        var p: usize = 0;
        while (p < line.len and line[p] != '-') : (p += 1) {}
        if (p < line.len) p += 1;
        const old_start = parseNumber(line, &p);
        while (p < line.len and line[p] != '+') : (p += 1) {}
        if (p < line.len) p += 1;
        const new_start = parseNumber(line, &p);
        return .{ .old_start = old_start, .new_start = new_start };
    }

    fn parseNumber(line: []const u8, p: *usize) usize {
        var result: usize = 0;
        while (p.* < line.len and line[p.*] >= '0' and line[p.*] <= '9') {
            result = result * 10 + @as(usize, line[p.*] - '0');
            p.* += 1;
        }
        return result;
    }

    fn clearContent(self: *DiffOverlayComponent) void {
        self.destroyCache();
        self.clearDisplayRows();
        if (self.document) |*doc| doc.deinit(self.allocator);
        self.document = null;
        self.document_send_pending = false;
        for (self.files.items) |*file| {
            for (file.hunks.items) |*hunk| {
                hunk.lines.deinit(self.allocator);
            }
            file.hunks.deinit(self.allocator);
        }
        self.files.deinit(self.allocator);
        self.files = .empty;
        self.hovered_file = null;
        self.freeComments();
        self.cancelEditingImmediate();
        self.agent_dropdown.close();
        self.send_button_hovered = false;
        self.comment_submit_hovered = false;
        self.comment_cancel_hovered = false;
        if (self.last_repo_root) |root| {
            self.allocator.free(root);
            self.last_repo_root = null;
        }
        if (self.raw_output) |output| {
            self.allocator.free(output);
            self.raw_output = null;
        }
        self.overlay.scroll_offset = 0;
        self.scrollbar_state.hideNow();
    }

    fn clearDisplayRows(self: *DiffOverlayComponent) void {
        for (self.display_rows.items) |row| {
            if (row.message) |msg| {
                self.allocator.free(msg);
            }
        }
        self.display_rows.clearRetainingCapacity();
    }

    fn setSingleLine(self: *DiffOverlayComponent, text: []const u8) void {
        self.clearContent();
        const msg = self.allocator.dupe(u8, text) catch |err| {
            log.warn("failed to allocate message: {}", .{err});
            return;
        };
        self.display_rows.append(self.allocator, .{
            .kind = .message,
            .message = msg,
        }) catch |err| {
            log.warn("failed to append message row: {}", .{err});
            self.allocator.free(msg);
        };
    }

    fn rebuildDisplayRows(self: *DiffOverlayComponent) void {
        if (self.document) |*doc| {
            var lines = markdown_renderer.buildLines(self.allocator, doc.blocks.items, self.wrap_cols) catch |err| {
                log.warn("failed to reflow document review: {}", .{err});
                return;
            };
            self.display_rows.ensureTotalCapacity(self.allocator, lines.items.len) catch |err| {
                markdown_renderer.freeLines(self.allocator, &lines);
                log.warn("failed to resize document review: {}", .{err});
                return;
            };
            self.destroyCache();
            self.clearDisplayRows();
            markdown_renderer.freeLines(self.allocator, &doc.lines);
            doc.lines = lines;
            self.appendDocumentRows(doc.lines.items);
            if (self.editing) |*ed| {
                ed.target_display_row = self.documentCommentRow(ed.key.line_number) orelse ed.target_display_row;
                self.comment_anim_row = ed.target_display_row;
            }
            return;
        }
        self.destroyCache();
        self.clearDisplayRows();
        self.hovered_file = null;

        var file_idx: usize = 0;
        while (file_idx < self.files.items.len) : (file_idx += 1) {
            const file = &self.files.items[file_idx];
            self.display_rows.append(self.allocator, .{
                .kind = .file_header,
                .file_index = file_idx,
            }) catch |err| {
                log.warn("failed to append file row: {}", .{err});
                return;
            };
            if (file.collapsed) continue;

            var hunk_idx: usize = 0;
            while (hunk_idx < file.hunks.items.len) : (hunk_idx += 1) {
                self.display_rows.append(self.allocator, .{
                    .kind = .hunk_header,
                    .file_index = file_idx,
                    .hunk_index = hunk_idx,
                }) catch |err| {
                    log.warn("failed to append hunk row: {}", .{err});
                    return;
                };

                var line_idx: usize = 0;
                const hunk = &file.hunks.items[hunk_idx];
                while (line_idx < hunk.lines.items.len) : (line_idx += 1) {
                    const line_text = hunk.lines.items[line_idx].text;
                    self.appendWrappedDiffRows(file_idx, hunk_idx, line_idx, line_text);
                }
            }
        }
    }

    fn appendWrappedDiffRows(self: *DiffOverlayComponent, file_idx: usize, hunk_idx: usize, line_idx: usize, text: []const u8) void {
        if (self.wrap_cols == 0 or textDisplayCols(text) <= self.wrap_cols) {
            self.display_rows.append(self.allocator, .{
                .kind = .diff_line,
                .file_index = file_idx,
                .hunk_index = hunk_idx,
                .line_index = line_idx,
            }) catch |err| {
                log.warn("failed to append diff row: {}", .{err});
            };
            return;
        }

        var byte_off: usize = 0;
        while (byte_off < text.len) {
            self.display_rows.append(self.allocator, .{
                .kind = .diff_line,
                .file_index = file_idx,
                .hunk_index = hunk_idx,
                .line_index = line_idx,
                .text_byte_offset = byte_off,
            }) catch |err| {
                log.warn("failed to append wrapped diff row: {}", .{err});
                return;
            };
            byte_off = byteOffsetAtDisplayCol(text, byte_off, self.wrap_cols);
        }
    }

    fn textDisplayCols(text: []const u8) usize {
        var cols: usize = 0;
        for (text) |ch| {
            if (ch == '\t') cols += tab_display_width else if (ch >= min_printable_char) cols += 1;
        }
        return cols;
    }

    fn byteOffsetAtDisplayCol(text: []const u8, start: usize, max_cols: usize) usize {
        var cols: usize = 0;
        var i: usize = start;
        while (i < text.len) {
            const byte_len = std.unicode.utf8ByteSequenceLength(text[i]) catch |err| blk: {
                log.warn("invalid UTF-8 lead byte at offset {}: {}", .{ i, err });
                break :blk 1;
            };
            const advance: usize = if (text[i] == '\t') tab_display_width else if (text[i] >= min_printable_char) 1 else 0;
            if (cols + advance > max_cols and cols > 0) break;
            cols += advance;
            i += @min(byte_len, text.len - i);
        }
        return i;
    }

    fn wrappedCommentLineCount(text: []const u8, max_cols: usize) usize {
        return comment_layout.wrappedLineCount(text, max_cols, tab_display_width, min_printable_char);
    }

    fn savedCommentHeightForLineCount(ui_scale: f32, line_height_px: c_int, line_count: usize) c_int {
        return comment_layout.savedCommentHeightForLineCount(ui_scale, line_height_px, saved_comment_min_height, line_count);
    }

    const EditingCommentLayout = struct {
        wrap_cols: usize,
        line_count: usize,
        input_h: c_int,
        total_h: c_int,
    };

    fn editingCommentLayoutForLineCount(ui_scale: f32, line_height_px: c_int, line_count: usize) EditingCommentLayout {
        const layout = comment_layout.editingCommentLayoutForLineCount(
            ui_scale,
            line_height_px,
            comment_input_min_height,
            editing_comment_min_height,
            46,
            line_count,
        );
        return .{
            .wrap_cols = 0,
            .line_count = layout.line_count,
            .input_h = layout.input_h,
            .total_h = layout.total_h,
        };
    }

    fn diffTextAreaWidth(host: *const types.UiHost) c_int {
        const rect = FullscreenOverlay.overlayRect(host);
        const scaled_gutter_w = dpi.scale(gutter_width, host.ui_scale);
        const scaled_marker_w = dpi.scale(marker_width, host.ui_scale);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const scrollbar_w = scrollbar.reservedWidth(host.ui_scale);
        return @max(1, rect.w - scaled_gutter_w * 2 - scaled_marker_w - scaled_padding - scrollbar_w);
    }

    fn estimatedCommentCharWidth(self: *const DiffOverlayComponent, host: *const types.UiHost) c_int {
        if (self.wrap_cols > 0) {
            return @max(1, @divFloor(diffTextAreaWidth(host), @as(c_int, @intCast(self.wrap_cols))));
        }
        return @max(1, dpi.scale(8, host.ui_scale));
    }

    fn commentWrapColsForWidth(self: *const DiffOverlayComponent, host: *const types.UiHost, text_width: c_int) usize {
        return @max(
            @as(usize, 1),
            @as(usize, @intCast(@divFloor(@max(text_width, 1), self.estimatedCommentCharWidth(host)))),
        );
    }

    fn savedCommentTextWidth(host: *const types.UiHost, rect: geom.Rect) c_int {
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const accent_w = dpi.scale(4, host.ui_scale);
        const del_space = dpi.scale(comment_delete_btn_size + 16, host.ui_scale);
        return @max(1, rect.w - scaled_padding * 2 - accent_w - dpi.scale(8, host.ui_scale) - del_space);
    }

    fn editingCommentInputWidth(host: *const types.UiHost, rect: geom.Rect) c_int {
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        return @max(1, rect.w - scaled_padding * 2 - dpi.scale(12, host.ui_scale));
    }

    fn editingCommentTextWidth(host: *const types.UiHost, rect: geom.Rect) c_int {
        return @max(1, editingCommentInputWidth(host, rect) - dpi.scale(8, host.ui_scale));
    }

    fn savedCommentHeightForText(self: *const DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, text: []const u8) c_int {
        const wrap_cols = self.commentWrapColsForWidth(host, savedCommentTextWidth(host, rect));
        return savedCommentHeightForLineCount(host.ui_scale, self.lineHeight(host), wrappedCommentLineCount(text, wrap_cols));
    }

    fn editingCommentLayoutForText(self: *const DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, text: []const u8) EditingCommentLayout {
        const wrap_cols = self.commentWrapColsForWidth(host, editingCommentTextWidth(host, rect));
        var layout = editingCommentLayoutForLineCount(host.ui_scale, self.lineHeight(host), wrappedCommentLineCount(text, wrap_cols));
        layout.wrap_cols = wrap_cols;
        return layout;
    }

    fn savedCommentHeightForComment(self: *const DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, comment: DiffComment) c_int {
        return self.savedCommentHeightForText(host, rect, comment.text);
    }

    fn measureTextWidth(font: *c.TTF_Font, text: []const u8) c_int {
        if (text.len == 0) return 0;
        var width: c_int = 0;
        var height: c_int = 0;
        _ = c.TTF_GetStringSize(font, text.ptr, text.len, &width, &height);
        return @max(0, width);
    }

    fn renderTextTextureClipped(renderer: *c.SDL_Renderer, tex: *c.SDL_Texture, x: c_int, y: c_int, width: c_int, height: c_int, max_width: c_int) void {
        var render_width = width;
        var src_rect: c.SDL_FRect = undefined;
        var src_ptr: ?*const c.SDL_FRect = null;

        if (render_width > max_width) {
            render_width = @max(1, max_width);
            src_rect = .{
                .x = 0,
                .y = 0,
                .w = @floatFromInt(render_width),
                .h = @floatFromInt(height),
            };
            src_ptr = &src_rect;
        }

        _ = c.SDL_RenderTexture(renderer, tex, src_ptr, &c.SDL_FRect{
            .x = @floatFromInt(x),
            .y = @floatFromInt(y),
            .w = @floatFromInt(render_width),
            .h = @floatFromInt(height),
        });
    }

    fn renderWrappedCommentText(
        self: *DiffOverlayComponent,
        renderer: *c.SDL_Renderer,
        fonts: text_render.LineFonts,
        text: []const u8,
        color: c.SDL_Color,
        alpha: f32,
        x: c_int,
        y: c_int,
        max_width: c_int,
        line_height_px: c_int,
        wrap_cols: usize,
    ) void {
        const RenderContext = struct {
            self: *DiffOverlayComponent,
            renderer: *c.SDL_Renderer,
            fonts: text_render.LineFonts,
            text: []const u8,
            color: c.SDL_Color,
            alpha: f32,
            x: c_int,
            y: c_int,
            max_width: c_int,
            line_height_px: c_int,
            line_index: usize = 0,

            fn renderLine(ctx: *@This(), line: comment_layout.WrappedLine) void {
                defer ctx.line_index += 1;

                const line_text = ctx.text[line.start..line.end];
                if (line_text.len == 0) return;

                const tex = ctx.self.makeTextTextureEmoji(ctx.renderer, ctx.fonts, line_text, ctx.color) catch return;
                defer c.SDL_DestroyTexture(tex.tex);

                _ = c.SDL_SetTextureAlphaMod(tex.tex, @intFromFloat(255.0 * ctx.alpha));
                const line_y = ctx.y + @as(c_int, @intCast(ctx.line_index)) * ctx.line_height_px;
                const draw_y = line_y + @divFloor(ctx.line_height_px - tex.h, 2);
                renderTextTextureClipped(ctx.renderer, tex.tex, ctx.x, draw_y, tex.w, tex.h, ctx.max_width);
            }
        };

        var context = RenderContext{
            .self = self,
            .renderer = renderer,
            .fonts = fonts,
            .text = text,
            .color = color,
            .alpha = alpha,
            .x = x,
            .y = y,
            .max_width = max_width,
            .line_height_px = line_height_px,
        };
        comment_layout.forEachWrappedLine(text, wrap_cols, tab_display_width, min_printable_char, &context, RenderContext.renderLine);
    }

    /// Paints the ⌘A selection behind the wrapped comment text, one band per
    /// visual line so the highlight follows the wrap.
    fn renderSelectAllHighlight(
        self: *DiffOverlayComponent,
        renderer: *c.SDL_Renderer,
        host: *const types.UiHost,
        ed: *const EditingComment,
        wrap_cols: usize,
        alpha: f32,
        x: c_int,
        y: c_int,
        max_width: c_int,
        line_height_px: c_int,
        font: *c.TTF_Font,
    ) void {
        _ = self;
        const HighlightContext = struct {
            renderer: *c.SDL_Renderer,
            font: *c.TTF_Font,
            text: []const u8,
            x: c_int,
            y: c_int,
            max_width: c_int,
            line_height_px: c_int,
            line_index: usize = 0,

            fn paint(ctx: *@This(), line: comment_layout.WrappedLine) void {
                defer ctx.line_index += 1;
                const line_text = ctx.text[line.start..line.end];
                if (line_text.len == 0) return;
                const w = @min(measureTextWidth(ctx.font, line_text), ctx.max_width);
                const line_y = ctx.y + @as(c_int, @intCast(ctx.line_index)) * ctx.line_height_px;
                _ = c.SDL_RenderFillRect(ctx.renderer, &c.SDL_FRect{
                    .x = @floatFromInt(ctx.x),
                    .y = @floatFromInt(line_y),
                    .w = @floatFromInt(w),
                    .h = @floatFromInt(ctx.line_height_px),
                });
            }
        };

        const sel = host.theme.accent;
        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetRenderDrawColor(renderer, sel.r, sel.g, sel.b, @intFromFloat(110.0 * alpha));
        var context = HighlightContext{
            .renderer = renderer,
            .font = font,
            .text = ed.input.text(),
            .x = x,
            .y = y,
            .max_width = max_width,
            .line_height_px = line_height_px,
        };
        comment_layout.forEachWrappedLine(ed.input.text(), wrap_cols, tab_display_width, min_printable_char, &context, HighlightContext.paint);
    }

    fn wrappedCommentCursorLayout(text: []const u8, wrap_cols: usize) struct { line_index: usize, line_start: usize, line_end: usize } {
        const CursorContext = struct {
            line_index: usize = 0,
            last_line_index: usize = 0,
            last_line_start: usize = 0,
            last_line_end: usize = 0,

            fn visit(ctx: *@This(), line: comment_layout.WrappedLine) void {
                ctx.last_line_index = ctx.line_index;
                ctx.last_line_start = line.start;
                ctx.last_line_end = line.end;
                ctx.line_index += 1;
            }
        };

        var context = CursorContext{};
        comment_layout.forEachWrappedLine(text, wrap_cols, tab_display_width, min_printable_char, &context, CursorContext.visit);
        return .{
            .line_index = context.last_line_index,
            .line_start = context.last_line_start,
            .line_end = context.last_line_end,
        };
    }

    // --- Animation helpers ---

    fn commentAnimProgress(self: *const DiffOverlayComponent, now_ms: i64) f32 {
        const anim = self.comment_anim orelse return 1.0;
        const duration: i64 = switch (anim) {
            .editor_opening => editor_open_duration_ms,
            .editor_closing => editor_close_duration_ms,
            .submitting => submit_morph_duration_ms,
            .submitted_glow => submit_glow_duration_ms,
        };
        const elapsed = now_ms - self.comment_anim_start_ms;
        const clamped = @max(@as(i64, 0), elapsed);
        const t = @min(1.0, @as(f32, @floatFromInt(clamped)) / @as(f32, @floatFromInt(duration)));
        return switch (anim) {
            .editor_opening => easing.easeOutCubic(t),
            .editor_closing => easing.easeInOutCubic(t),
            .submitting => easing.easeInOutCubic(t),
            .submitted_glow => t,
        };
    }

    fn finishCommentAnim(self: *DiffOverlayComponent) void {
        if (self.comment_anim) |anim| {
            if (anim == .editor_closing) {
                self.finishCancelEditing();
            }
        }
        if (self.submit_anim_text) |txt| {
            self.allocator.free(txt);
            self.submit_anim_text = null;
        }
        self.comment_anim = null;
    }

    fn finishCancelEditing(self: *DiffOverlayComponent) void {
        if (self.editing) |*ed| {
            ed.input.deinit(self.allocator);
            self.allocator.free(ed.key.file_path);
            self.editing = null;
        }
    }

    // --- Layout helpers ---

    fn lineHeight(self: *const DiffOverlayComponent, host: *const types.UiHost) c_int {
        if (self.cache) |cache| {
            return cache.line_height;
        }
        return dpi.scale(line_height, host.ui_scale);
    }

    fn scrollContentRect(rect: geom.Rect, title_h: c_int) geom.Rect {
        return .{
            .x = rect.x,
            .y = rect.y + title_h,
            .w = rect.w,
            .h = @max(0, rect.h - title_h),
        };
    }

    fn syncScrollMetrics(self: *DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, title_h: c_int) scrollbar.Metrics {
        const content_rect = scrollContentRect(rect, title_h);
        const row_count_f: f32 = @floatFromInt(self.display_rows.items.len);
        const line_h_f: f32 = @floatFromInt(self.lineHeight(host));
        const total_comment_h: f32 = @floatFromInt(self.totalCommentPixelHeight(host));
        const content_height = row_count_f * line_h_f + total_comment_h;
        const viewport_height: f32 = @floatFromInt(content_rect.h);
        self.overlay.max_scroll = @max(0, content_height - viewport_height);
        self.overlay.scroll_offset = @min(self.overlay.max_scroll, self.overlay.scroll_offset);
        return scrollbar.Metrics.init(content_height, self.overlay.scroll_offset, viewport_height);
    }

    // --- Event handling ---

    fn handleEventFn(self_ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, actions: *types.UiActionQueue) bool {
        const self: *DiffOverlayComponent = @ptrCast(@alignCast(self_ptr));

        if (!self.overlay.visible) {
            if (event.type == c.SDL_EVENT_KEY_DOWN) {
                const key = event.key.key;
                const mod = event.key.mod;
                const has_gui = (mod & c.SDL_KMOD_GUI) != 0;
                const has_blocking = (mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT | c.SDL_KMOD_SHIFT)) != 0;

                if (has_gui and !has_blocking and key == c.SDLK_D) {
                    actions.append(.ToggleDiffOverlay) catch |err| {
                        log.warn("failed to queue ToggleDiffOverlay action: {}", .{err});
                    };
                    return true;
                }
            }
            return false;
        }

        // During close animation, consume all input events to prevent
        // key repeats (e.g. Escape) from leaking to the terminal.
        if (self.overlay.animation_state == .closing or self.document_send_pending) {
            return switch (event.type) {
                c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP, c.SDL_EVENT_TEXT_INPUT, c.SDL_EVENT_TEXT_EDITING, c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP, c.SDL_EVENT_MOUSE_WHEEL, c.SDL_EVENT_MOUSE_MOTION => true,
                else => false,
            };
        }

        switch (event.type) {
            c.SDL_EVENT_KEY_DOWN => {
                const key = event.key.key;
                const mod = event.key.mod;
                const has_gui = (mod & c.SDL_KMOD_GUI) != 0;
                const has_shift = (mod & c.SDL_KMOD_SHIFT) != 0;
                const has_blocking = (mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT | c.SDL_KMOD_SHIFT)) != 0;

                // An open dropdown is keyboard-modal: it must consume Up/Down/Enter/Escape
                // before the comment editor gets a chance to swallow them.
                if (self.agent_dropdown.open) {
                    if (self.agent_dropdown.handleKey(key, &agent_dropdown_items) == .selected) {
                        self.applyAgentDropdownSelection(host, actions);
                    }
                    return true;
                }

                // Editing text input: handle special keys
                const editor_interactive = self.editing != null and
                    (self.comment_anim == null or self.comment_anim.? != .editor_closing);
                if (editor_interactive) {
                    if (key == c.SDLK_ESCAPE) {
                        self.cancelEditing(host.now_ms);
                        return true;
                    }
                    if (key == c.SDLK_RETURN or key == c.SDLK_RETURN2 or key == c.SDLK_KP_ENTER) {
                        if (has_shift) {
                            if (self.editing) |*ed| {
                                _ = ed.input.insert(self.allocator, "\n", host.now_ms);
                            }
                        } else {
                            self.submitComment(host.now_ms);
                        }
                        return true;
                    }
                    if (self.editing) |*ed| {
                        _ = ed.input.handleKey(self.allocator, key, mod, host.now_ms);
                    }
                    return true;
                }

                if (key == c.SDLK_ESCAPE) {
                    actions.append(.ToggleDiffOverlay) catch |err| {
                        log.warn("failed to queue ToggleDiffOverlay action: {}", .{err});
                    };
                    return true;
                }

                if (has_gui and !has_blocking and key == c.SDLK_D) {
                    actions.append(.ToggleDiffOverlay) catch |err| {
                        log.warn("failed to queue ToggleDiffOverlay action: {}", .{err});
                    };
                    return true;
                }

                if (self.overlay.handleScrollKey(key, host)) {
                    self.scrollbar_state.noteActivity(host.now_ms);
                    return true;
                }

                return true;
            },
            c.SDL_EVENT_TEXT_INPUT => {
                if (self.agent_dropdown.open) return true;
                if (self.editing) |*ed| {
                    const is_closing = if (self.comment_anim) |a| a == .editor_closing else false;
                    if (!is_closing) {
                        const text = std.mem.span(event.text.text);
                        _ = ed.input.insert(self.allocator, text, host.now_ms);
                    }
                }
                return true;
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                self.overlay.handleMouseWheel(event.wheel.y);
                self.scrollbar_state.noteActivity(host.now_ms);
                return true;
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                const mouse_x: c_int = @intFromFloat(event.button.x);
                const mouse_y: c_int = @intFromFloat(event.button.y);

                // Agent dropdown click
                if (self.agent_dropdown.open) {
                    const dd = agentDropdownRect(host, FullscreenOverlay.overlayRect(host));
                    const item_h = dpi.scale(agent_dropdown_item_height, host.ui_scale);
                    if (self.agent_dropdown.handleClick(dd, item_h, &agent_dropdown_items, mouse_x, mouse_y) == .selected) {
                        self.applyAgentDropdownSelection(host, actions);
                    }
                    return true;
                }

                const close_rect = FullscreenOverlay.closeButtonRect(host);
                if (geom.containsPoint(close_rect, mouse_x, mouse_y)) {
                    actions.append(.ToggleDiffOverlay) catch |err| {
                        log.warn("failed to queue ToggleDiffOverlay action: {}", .{err});
                    };
                    return true;
                }

                // Send to agent button
                if (self.hasUnsentComments()) {
                    const sb = sendButtonRect(host, FullscreenOverlay.overlayRect(host));
                    if (geom.containsPoint(sb, mouse_x, mouse_y)) {
                        if (self.document) |doc| {
                            actions.append(.{ .SendDocumentReview = doc.source_session_id }) catch |err| log.warn("failed to queue document review: {}", .{err});
                        } else if (host.focused_has_foreground_process) {
                            self.sendCommentsToAgent(host, actions, null);
                        } else {
                            self.agent_dropdown.openMenu();
                        }
                        return true;
                    }
                }

                if (event.button.button == c.SDL_BUTTON_LEFT) {
                    const rect = FullscreenOverlay.overlayRect(host);
                    const title_h = dpi.scale(FullscreenOverlay.title_height, host.ui_scale);
                    const metrics = self.syncScrollMetrics(host, rect, title_h);
                    if (scrollbar.computeLayout(scrollContentRect(rect, title_h), host.ui_scale, metrics)) |layout| {
                        switch (scrollbar.hitTest(layout, mouse_x, mouse_y)) {
                            .thumb => {
                                self.scrollbar_state.beginDrag(layout, mouse_y, host.now_ms);
                                return true;
                            },
                            .track => {
                                self.overlay.scroll_offset = scrollbar.offsetForTrackClick(layout, metrics, mouse_y);
                                self.scrollbar_state.noteActivity(host.now_ms);
                                self.overlay.first_frame.markTransition();
                                return true;
                            },
                            .none => {},
                        }
                    }
                }

                // Comment editing button clicks
                if (self.editing) |ed| {
                    const rect = FullscreenOverlay.overlayRect(host);
                    const scaled_title_h = dpi.scale(FullscreenOverlay.title_height, host.ui_scale);
                    const scaled_line_h = self.lineHeight(host);
                    const scroll_int: c_int = @intFromFloat(self.overlay.scroll_offset);
                    const content_top = rect.y + scaled_title_h;
                    const btn_rects = self.commentButtonRects(host, rect, scaled_line_h, scroll_int, content_top, ed.target_display_row);

                    if (geom.containsPoint(btn_rects.submit, mouse_x, mouse_y)) {
                        self.submitComment(host.now_ms);
                        return true;
                    }
                    if (geom.containsPoint(btn_rects.cancel, mouse_x, mouse_y)) {
                        self.cancelEditing(host.now_ms);
                        return true;
                    }
                }

                const rect = FullscreenOverlay.overlayRect(host);
                const scaled_title_h = dpi.scale(FullscreenOverlay.title_height, host.ui_scale);
                const scaled_line_h = self.lineHeight(host);
                const content_top = rect.y + scaled_title_h;
                const scroll_int: c_int = @intFromFloat(self.overlay.scroll_offset);

                if (mouse_y >= content_top and scaled_line_h > 0) {
                    const relative_y = mouse_y - content_top + scroll_int;
                    if (relative_y >= 0) {
                        const target = self.resolveClickTarget(host, rect, relative_y, scaled_line_h);
                        switch (target) {
                            .diff_row => |row_idx| {
                                const row = self.display_rows.items[row_idx];
                                if (row.kind == .file_header) {
                                    if (row.file_index) |file_idx| {
                                        self.files.items[file_idx].collapsed = !self.files.items[file_idx].collapsed;
                                        self.rebuildDisplayRows();
                                        self.resolveCommentPositions();
                                    }
                                } else if ((row.kind == .diff_line and row.text_byte_offset == 0) or row.kind == .document_line) {
                                    self.openCommentForRow(row_idx, host.now_ms);
                                }
                            },
                            .comment_box => |row_idx| {
                                // Check if clicking the delete button
                                if (self.findCommentDeleteTarget(host, row_idx, mouse_x, mouse_y)) |del_idx| {
                                    if (self.editing) |ed| {
                                        if (ed.existing_index != null and ed.existing_index.? == del_idx) {
                                            self.cancelEditingImmediate();
                                        }
                                    }
                                    self.removeComment(del_idx);
                                    self.destroyCache();
                                    self.saveCommentsToFile();
                                    return true;
                                }
                                // Click on saved comment opens for editing
                                for (self.comments.items, 0..) |comment, ci| {
                                    if (comment.sent) continue;
                                    if (comment.display_row_index) |dri| {
                                        if (dri == row_idx) {
                                            // Open this comment for editing
                                            self.cancelEditingImmediate();
                                            const key_dup = self.allocator.dupe(u8, comment.key.file_path) catch return true;
                                            var input = newCommentInput();
                                            _ = input.insert(self.allocator, comment.text, host.now_ms);
                                            self.editing = EditingComment{
                                                .target_display_row = row_idx,
                                                .key = .{ .file_path = key_dup, .line_number = comment.key.line_number },
                                                .input = input,
                                                .existing_index = ci,
                                            };
                                            self.comment_anim = .editor_opening;
                                            self.comment_anim_start_ms = host.now_ms;
                                            self.comment_anim_row = row_idx;
                                            self.overlay.first_frame.markTransition();
                                            break;
                                        }
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                }

                return true;
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                const mouse_x: c_int = @intFromFloat(event.motion.x);
                const mouse_y: c_int = @intFromFloat(event.motion.y);
                const close_rect = FullscreenOverlay.closeButtonRect(host);
                self.overlay.close_hovered = geom.containsPoint(close_rect, mouse_x, mouse_y);
                self.send_button_hovered = if (self.hasUnsentComments())
                    geom.containsPoint(sendButtonRect(host, FullscreenOverlay.overlayRect(host)), mouse_x, mouse_y)
                else
                    false;

                // Agent dropdown hover
                if (self.agent_dropdown.open) {
                    const dd = agentDropdownRect(host, FullscreenOverlay.overlayRect(host));
                    const item_h = dpi.scale(agent_dropdown_item_height, host.ui_scale);
                    self.agent_dropdown.handleMotion(dd, item_h, &agent_dropdown_items, mouse_x, mouse_y);
                }

                const rect = FullscreenOverlay.overlayRect(host);
                const scaled_title_h = dpi.scale(FullscreenOverlay.title_height, host.ui_scale);
                const metrics = self.syncScrollMetrics(host, rect, scaled_title_h);
                const scroll_layout = scrollbar.computeLayout(scrollContentRect(rect, scaled_title_h), host.ui_scale, metrics);
                const scaled_line_h = self.lineHeight(host);
                const content_top = rect.y + scaled_title_h;
                const scroll_int: c_int = @intFromFloat(self.overlay.scroll_offset);

                if (self.scrollbar_state.dragging) {
                    if (scroll_layout) |layout| {
                        self.overlay.scroll_offset = scrollbar.offsetForDrag(&self.scrollbar_state, layout, metrics, mouse_y);
                        self.scrollbar_state.noteActivity(host.now_ms);
                    } else {
                        self.scrollbar_state.endDrag(host.now_ms);
                    }
                }
                const scroll_hit = if (scroll_layout) |layout| scrollbar.hitTest(layout, mouse_x, mouse_y) else .none;
                self.scrollbar_state.setHovered(self.scrollbar_state.dragging or scroll_hit != .none, host.now_ms);

                self.hovered_file = null;
                self.delete_hovered_comment = null;
                self.comment_submit_hovered = false;
                self.comment_cancel_hovered = false;
                var want_cursor: CursorKind = .arrow;
                if (self.overlay.close_hovered or self.send_button_hovered) {
                    want_cursor = .pointer;
                } else if (self.agent_dropdown.open and dropdown_menu.DropdownMenu.itemAt(
                    agentDropdownRect(host, FullscreenOverlay.overlayRect(host)),
                    dpi.scale(agent_dropdown_item_height, host.ui_scale),
                    &agent_dropdown_items,
                    mouse_x,
                    mouse_y,
                ) != null) {
                    want_cursor = .pointer;
                } else if (mouse_y >= content_top and scaled_line_h > 0) {
                    const relative_y = mouse_y - content_top + scroll_int;
                    if (relative_y >= 0) {
                        const target = self.resolveClickTarget(host, rect, relative_y, scaled_line_h);
                        switch (target) {
                            .diff_row => |row_idx| {
                                if (row_idx < self.display_rows.items.len) {
                                    const row = self.display_rows.items[row_idx];
                                    if (row.kind == .file_header) {
                                        self.hovered_file = row.file_index;
                                        want_cursor = .pointer;
                                    } else if ((row.kind == .diff_line and row.text_byte_offset == 0) or row.kind == .document_line) {
                                        want_cursor = .pointer;
                                    }
                                }
                            },
                            .comment_box => |box_row| {
                                self.delete_hovered_comment = self.findCommentDeleteTarget(host, box_row, mouse_x, mouse_y);
                                if (self.delete_hovered_comment != null) {
                                    want_cursor = .pointer;
                                } else if (self.editing) |ed| {
                                    if (ed.target_display_row == box_row) {
                                        const btn_rects = self.commentButtonRects(host, rect, scaled_line_h, scroll_int, content_top, ed.target_display_row);
                                        if (geom.containsPoint(btn_rects.submit, mouse_x, mouse_y)) {
                                            self.comment_submit_hovered = true;
                                            want_cursor = .pointer;
                                        } else if (geom.containsPoint(btn_rects.cancel, mouse_x, mouse_y)) {
                                            self.comment_cancel_hovered = true;
                                            want_cursor = .pointer;
                                        } else {
                                            want_cursor = .text;
                                        }
                                    } else {
                                        want_cursor = .pointer;
                                    }
                                } else {
                                    want_cursor = .pointer;
                                }
                            },
                            else => {},
                        }
                    }
                }
                if (self.scrollbar_state.dragging or scroll_hit != .none) {
                    want_cursor = .pointer;
                }
                self.setCursor(want_cursor);

                return true;
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => {
                if (event.button.button == c.SDL_BUTTON_LEFT and self.scrollbar_state.dragging) {
                    self.scrollbar_state.endDrag(host.now_ms);
                    return true;
                }
                return true;
            },
            c.SDL_EVENT_KEY_UP, c.SDL_EVENT_TEXT_EDITING => return true,
            else => return false,
        }
    }

    fn updateFn(self_ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *DiffOverlayComponent = @ptrCast(@alignCast(self_ptr));
        if (self.overlay.updateAnimation(host.now_ms)) |event| {
            if (event == .became_closed) {
                self.clearContent();
            }
        }
        self.scrollbar_state.update(host.now_ms);

        if (self.comment_anim) |anim| {
            const comment_elapsed = host.now_ms - self.comment_anim_start_ms;
            const duration: i64 = switch (anim) {
                .editor_opening => editor_open_duration_ms,
                .editor_closing => editor_close_duration_ms,
                .submitting => submit_morph_duration_ms,
                .submitted_glow => submit_glow_duration_ms,
            };
            if (comment_elapsed >= duration) {
                switch (anim) {
                    .editor_opening => {
                        self.comment_anim = null;
                    },
                    .editor_closing => {
                        self.finishCancelEditing();
                        self.comment_anim = null;
                    },
                    .submitting => {
                        self.comment_anim = .submitted_glow;
                        self.comment_anim_start_ms = host.now_ms;
                    },
                    .submitted_glow => {
                        if (self.submit_anim_text) |txt| {
                            self.allocator.free(txt);
                            self.submit_anim_text = null;
                        }
                        self.comment_anim = null;
                    },
                }
            }
        }
    }

    fn hitTestFn(self_ptr: *anyopaque, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const self: *DiffOverlayComponent = @ptrCast(@alignCast(self_ptr));
        return self.overlay.hitTest(host, x, y);
    }

    fn wantsFrameFn(self_ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *DiffOverlayComponent = @ptrCast(@alignCast(self_ptr));
        return self.overlay.wantsFrame() or
            self.overlay.visible or
            self.comment_anim != null or
            self.scrollbar_state.wantsFrame(host.now_ms);
    }

    // --- Rendering ---

    fn renderFn(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *DiffOverlayComponent = @ptrCast(@alignCast(self_ptr));
        self.overlay.first_frame.markDrawn();
        self.scrollbar_state.markDrawn();
        if (!self.overlay.visible) return;

        const progress = self.overlay.renderProgress(host.now_ms);
        self.overlay.render_alpha = progress;

        if (progress <= 0.001) return;

        const cache = self.ensureCache(renderer, host, assets) orelse return;

        const rect = FullscreenOverlay.animatedOverlayRect(host, progress);
        const scaled_title_h = dpi.scale(FullscreenOverlay.title_height, host.ui_scale);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const content_rect = scrollContentRect(rect, scaled_title_h);
        const row_count_f: f32 = @floatFromInt(self.display_rows.items.len);
        const scaled_line_h_f: f32 = @floatFromInt(cache.line_height);
        const total_comment_h: f32 = @floatFromInt(self.totalCommentPixelHeight(host));
        const content_height: f32 = row_count_f * scaled_line_h_f + total_comment_h;
        const viewport_height: f32 = @floatFromInt(content_rect.h);
        self.overlay.max_scroll = @max(0, content_height - viewport_height);
        self.overlay.scroll_offset = @min(self.overlay.max_scroll, self.overlay.scroll_offset);
        const scroll_metrics = scrollbar.Metrics.init(content_height, self.overlay.scroll_offset, viewport_height);

        self.overlay.renderFrame(renderer, host, rect, progress);

        self.renderTitle(renderer, rect, scaled_title_h, scaled_padding, cache);
        FullscreenOverlay.renderTitleSeparator(renderer, host, rect, progress);

        self.renderSendButton(host, renderer, assets, rect);
        self.overlay.renderCloseButton(renderer, host, rect);

        const content_clip = c.SDL_Rect{
            .x = rect.x,
            .y = rect.y + scaled_title_h,
            .w = rect.w,
            .h = rect.h - scaled_title_h,
        };
        _ = c.SDL_SetRenderClipRect(renderer, &content_clip);

        self.renderDiffContent(host, renderer, rect, scaled_title_h, scaled_padding, cache, assets);

        _ = c.SDL_SetRenderClipRect(renderer, null);

        if (scrollbar.computeLayout(content_rect, host.ui_scale, scroll_metrics)) |layout| {
            scrollbar.render(renderer, layout, host.theme.accent, &self.scrollbar_state);
        } else {
            self.scrollbar_state.hideNow();
        }
        self.renderAgentDropdown(host, renderer, assets, rect);
    }

    fn renderTitle(self: *DiffOverlayComponent, renderer: *c.SDL_Renderer, rect: geom.Rect, title_h: c_int, padding: c_int, cache: *Cache) void {
        const tex_alpha: u8 = @intFromFloat(255.0 * self.overlay.render_alpha);
        _ = c.SDL_SetTextureAlphaMod(cache.title.tex, tex_alpha);

        const text_y = rect.y + @divFloor(title_h - cache.title.h, 2);
        _ = c.SDL_RenderTexture(renderer, cache.title.tex, null, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + padding),
            .y = @floatFromInt(text_y),
            .w = @floatFromInt(cache.title.w),
            .h = @floatFromInt(cache.title.h),
        });
    }

    fn updateWrapCols(self: *DiffOverlayComponent, renderer: *c.SDL_Renderer, host: *const types.UiHost, mono_font: *c.TTF_Font) void {
        const char_w = measureCharWidth(renderer, mono_font) orelse return;
        if (char_w <= 0) return;

        const rect = FullscreenOverlay.overlayRect(host);
        const scaled_gutter_w = dpi.scale(gutter_width, host.ui_scale);
        const scaled_marker_w = dpi.scale(marker_width, host.ui_scale);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const scrollbar_w = scrollbar.reservedWidth(host.ui_scale);
        const text_area_w = rect.w - scaled_gutter_w * 2 - scaled_marker_w - scaled_padding - scrollbar_w;
        if (text_area_w <= 0) return;

        const new_wrap: usize = @intCast(@divFloor(text_area_w, char_w));
        if (new_wrap != self.wrap_cols and new_wrap > 0) {
            self.wrap_cols = new_wrap;
            self.rebuildDisplayRows();
            self.resolveCommentPositions();
        }
    }

    fn measureCharWidth(renderer: *c.SDL_Renderer, font: *c.TTF_Font) ?c_int {
        const probe = "0";
        var buf: [2]u8 = .{ probe[0], 0 };
        const surface = c.TTF_RenderText_Blended(font, @ptrCast(&buf), 1, c.SDL_Color{ .r = 255, .g = 255, .b = 255, .a = 255 }) orelse return null;
        defer c.SDL_DestroySurface(surface);
        const tex = c.SDL_CreateTextureFromSurface(renderer, surface) orelse return null;
        defer c.SDL_DestroyTexture(tex);
        var w: f32 = 0;
        var h: f32 = 0;
        _ = c.SDL_GetTextureSize(tex, &w, &h);
        return @intFromFloat(w);
    }

    fn ensureCache(self: *DiffOverlayComponent, renderer: *c.SDL_Renderer, host: *const types.UiHost, assets: *types.UiAssets) ?*Cache {
        const font_cache = assets.font_cache orelse return null;
        const generation = font_cache.generation;

        if (self.cache) |existing| {
            if (existing.ui_scale == host.ui_scale and existing.font_generation == generation and existing.window_width == host.window_w) {
                return existing;
            }
        }

        self.destroyCache();

        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const title_font_size = scaled_font_size + dpi.scale(4, host.ui_scale);
        const line_fonts = font_cache.get(scaled_font_size) catch return null;
        const title_fonts = font_cache.get(title_font_size) catch return null;

        const mono_font = line_fonts.regular;
        const bold_font = line_fonts.bold orelse line_fonts.regular;

        self.updateWrapCols(renderer, host, mono_font);

        const title_text = self.buildTitleText() catch return null;
        defer self.allocator.free(title_text);
        const title_tex = self.makeTextTexture(
            renderer,
            title_fonts.bold orelse title_fonts.regular,
            title_text,
            host.theme.foreground,
        ) catch return null;

        const line_height_scaled = dpi.scale(line_height, host.ui_scale);
        const line_textures = self.allocator.alloc(?LineTexture, self.display_rows.items.len) catch {
            c.SDL_DestroyTexture(title_tex.tex);
            return null;
        };
        @memset(line_textures, null);

        const cache = self.allocator.create(Cache) catch {
            c.SDL_DestroyTexture(title_tex.tex);
            self.allocator.free(line_textures);
            return null;
        };
        cache.* = .{
            .ui_scale = host.ui_scale,
            .font_generation = generation,
            .window_width = host.window_w,
            .line_height = line_height_scaled,
            .title = title_tex,
            .mono_font = mono_font,
            .bold_font = bold_font,
            .emoji_font = line_fonts.emoji,
            .lines = line_textures,
        };
        self.cache = cache;
        return cache;
    }

    fn buildTitleText(self: *DiffOverlayComponent) ![]const u8 {
        if (self.document) |doc| return self.allocator.print("Review - {s}", .{std.fs.path.basename(doc.path)});
        const prefix = "Git Diff";
        const repo_root = self.last_repo_root orelse return self.allocator.dupe(u8, prefix);
        const base = std.fs.path.basename(repo_root);

        const max_len: usize = 120;
        if (prefix.len + 3 + base.len <= max_len) {
            return self.allocator.print("{s} - {s}", .{ prefix, base });
        }

        if (max_len <= prefix.len + 3) {
            return self.allocator.dupe(u8, prefix);
        }

        const tail_len = max_len - prefix.len - 3;
        const tail = base[base.len - tail_len ..];
        return self.allocator.print("{s} - ...{s}", .{ prefix, tail });
    }

    fn makeTextTexture(
        self: *DiffOverlayComponent,
        renderer: *c.SDL_Renderer,
        font: *c.TTF_Font,
        text: []const u8,
        color: c.SDL_Color,
    ) !TextTex {
        return text_render.makeTextTexture(self.allocator, renderer, .{ .text = font }, text, color);
    }

    /// Comment bodies are user text, so emoji must be scaled to the line
    /// height instead of arriving at the bitmap strike's native size.
    fn makeTextTextureEmoji(
        self: *DiffOverlayComponent,
        renderer: *c.SDL_Renderer,
        fonts: text_render.LineFonts,
        text: []const u8,
        color: c.SDL_Color,
    ) !TextTex {
        return text_render.makeTextTexture(self.allocator, renderer, fonts, text, color);
    }

    fn buildLineTexture(
        self: *DiffOverlayComponent,
        renderer: *c.SDL_Renderer,
        host: *const types.UiHost,
        mono_font: *c.TTF_Font,
        bold_font: *c.TTF_Font,
        emoji_font: ?*c.TTF_Font,
        row: DisplayRow,
    ) !LineTexture {
        var segments = try std.ArrayList(SegmentTexture).initCapacity(self.allocator, 4);
        errdefer {
            for (segments.items) |segment| {
                c.SDL_DestroyTexture(segment.tex);
            }
            segments.deinit(self.allocator);
        }

        const scaled_gutter_w = dpi.scale(gutter_width, host.ui_scale);
        const scaled_marker_w = dpi.scale(marker_width, host.ui_scale);
        const scaled_chevron_sz = dpi.scale(chevron_size, host.ui_scale);
        const scaled_fh_pad = dpi.scale(file_header_pad, host.ui_scale);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const gutter_total_w = scaled_gutter_w * 2;
        const text_start_x = gutter_total_w + scaled_marker_w;

        const fg = host.theme.foreground;
        const dim_color = c.SDL_Color{
            .r = @intCast(@as(u16, fg.r) / 2),
            .g = @intCast(@as(u16, fg.g) / 2),
            .b = @intCast(@as(u16, fg.b) / 2),
            .a = 200,
        };

        switch (row.kind) {
            .document_line => {
                const doc = self.document orelse return error.MissingDocument;
                const idx = row.line_index orelse return error.MissingDocumentLine;
                const line = doc.lines.items[idx];
                const source = row.source orelse return error.MissingSourceRange;
                if (idx == 0 or !std.meta.eql(doc.lines.items[idx - 1].source, row.source)) {
                    var number: [32]u8 = undefined;
                    const label = try std.fmt.bufPrint(&number, "{d}", .{source.first});
                    try self.appendSegmentTexture(&segments, renderer, mono_font, label, dim_color, .line_number_new, scaled_padding);
                }
                var x = scaled_gutter_w + scaled_padding;
                for (line.runs) |run| {
                    if (run.text.len == 0) continue;
                    const font = if (line.heading_level > 0 or run.style == .bold) bold_font else mono_font;
                    const color = if (run.style == .link or run.style == .code) host.theme.accent else fg;
                    const tex = try self.makeTextTextureEmoji(renderer, .{ .text = font, .emoji = emoji_font }, run.text, color);
                    errdefer c.SDL_DestroyTexture(tex.tex);
                    try segments.append(self.allocator, .{ .kind = .line_text, .tex = tex.tex, .w = tex.w, .h = tex.h, .x_offset = x });
                    x += tex.w;
                }
            },
            .file_header => {
                const file_idx = row.file_index orelse return LineTexture{ .segments = &.{} };
                const file = &self.files.items[file_idx];
                var buf: [max_display_buffer]u8 = undefined;
                const text = sanitizeText(file.path, &buf);
                if (text.len == 0) return LineTexture{ .segments = &.{} };
                const path_x = scaled_fh_pad + scaled_chevron_sz + dpi.scale(6, host.ui_scale);
                try self.appendSegmentTexture(&segments, renderer, bold_font, text, host.theme.accent, .file_path, path_x);
            },
            .hunk_header => {
                const file_idx = row.file_index orelse return LineTexture{ .segments = &.{} };
                const hunk_idx = row.hunk_index orelse return LineTexture{ .segments = &.{} };
                const hunk = &self.files.items[file_idx].hunks.items[hunk_idx];
                var buf: [max_display_buffer]u8 = undefined;
                const text = sanitizeText(hunk.header_text, &buf);
                if (text.len == 0) return LineTexture{ .segments = &.{} };
                const x_offset = gutter_total_w + scaled_padding;
                try self.appendSegmentTexture(&segments, renderer, mono_font, text, host.theme.palette[5], .hunk_header, x_offset);
            },
            .diff_line => {
                const file_idx = row.file_index orelse return LineTexture{ .segments = &.{} };
                const hunk_idx = row.hunk_index orelse return LineTexture{ .segments = &.{} };
                const line_idx = row.line_index orelse return LineTexture{ .segments = &.{} };
                const line = &self.files.items[file_idx].hunks.items[hunk_idx].lines.items[line_idx];
                const is_continuation = row.text_byte_offset > 0;

                if (!is_continuation) {
                    if (line.old_line) |num| {
                        var num_buf: [12]u8 = undefined;
                        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{num}) catch |err| blk: {
                            log.warn("failed to format old line number: {}", .{err});
                            break :blk "";
                        };
                        if (num_str.len > 0) {
                            const tex = try self.makeTextTexture(renderer, mono_font, num_str, dim_color);
                            errdefer c.SDL_DestroyTexture(tex.tex);
                            const right_pad: f32 = 6.0;
                            const text_x = @as(f32, @floatFromInt(scaled_gutter_w)) - @as(f32, @floatFromInt(tex.w)) - right_pad;
                            try segments.append(self.allocator, .{
                                .tex = tex.tex,
                                .kind = .line_number_old,
                                .x_offset = @intFromFloat(text_x),
                                .w = tex.w,
                                .h = tex.h,
                            });
                        }
                    }

                    if (line.new_line) |num| {
                        var num_buf: [12]u8 = undefined;
                        const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{num}) catch |err| blk: {
                            log.warn("failed to format new line number: {}", .{err});
                            break :blk "";
                        };
                        if (num_str.len > 0) {
                            const tex = try self.makeTextTexture(renderer, mono_font, num_str, dim_color);
                            errdefer c.SDL_DestroyTexture(tex.tex);
                            const right_pad: f32 = 6.0;
                            const gutter_x: c_int = scaled_gutter_w;
                            const text_x = @as(f32, @floatFromInt(gutter_x + scaled_gutter_w)) - @as(f32, @floatFromInt(tex.w)) - right_pad;
                            try segments.append(self.allocator, .{
                                .tex = tex.tex,
                                .kind = .line_number_new,
                                .x_offset = @intFromFloat(text_x),
                                .w = tex.w,
                                .h = tex.h,
                            });
                        }
                    }

                    const marker_str: []const u8 = switch (line.kind) {
                        .add => "+",
                        .remove => "-",
                        .context => "",
                    };
                    if (marker_str.len > 0) {
                        const marker_color: c.SDL_Color = switch (line.kind) {
                            .add => host.theme.palette[2],
                            .remove => host.theme.palette[1],
                            .context => fg,
                        };
                        try self.appendSegmentTexture(&segments, renderer, mono_font, marker_str, marker_color, .marker, gutter_total_w);
                    }
                }

                const slice_start = @min(row.text_byte_offset, line.text.len);
                const slice_end = if (self.wrap_cols > 0)
                    @min(byteOffsetAtDisplayCol(line.text, slice_start, self.wrap_cols), line.text.len)
                else
                    line.text.len;
                const text_slice = line.text[slice_start..slice_end];

                if (text_slice.len > 0) {
                    var text_buf: [max_display_buffer]u8 = undefined;
                    const text = sanitizeText(text_slice, &text_buf);
                    if (text.len > 0) {
                        const text_color: c.SDL_Color = switch (line.kind) {
                            .add => host.theme.palette[2],
                            .remove => host.theme.palette[1],
                            .context => fg,
                        };
                        try self.appendSegmentTexture(&segments, renderer, mono_font, text, text_color, .line_text, text_start_x);
                    }
                }
            },
            .message => {
                const msg = row.message orelse return LineTexture{ .segments = &.{} };
                var buf: [max_display_buffer]u8 = undefined;
                const text = sanitizeText(msg, &buf);
                if (text.len == 0) return LineTexture{ .segments = &.{} };
                try self.appendSegmentTexture(&segments, renderer, bold_font, text, host.theme.foreground, .message, scaled_padding);
            },
        }

        return LineTexture{ .segments = try segments.toOwnedSlice(self.allocator) };
    }

    fn appendSegmentTexture(
        self: *DiffOverlayComponent,
        segments: *std.ArrayList(SegmentTexture),
        renderer: *c.SDL_Renderer,
        font: *c.TTF_Font,
        text: []const u8,
        color: c.SDL_Color,
        kind: SegmentKind,
        x_offset: c_int,
    ) !void {
        if (text.len == 0) return;
        const tex = try self.makeTextTexture(renderer, font, text, color);
        errdefer c.SDL_DestroyTexture(tex.tex);
        try segments.append(self.allocator, .{
            .tex = tex.tex,
            .kind = kind,
            .x_offset = x_offset,
            .w = tex.w,
            .h = tex.h,
        });
    }

    fn sanitizeText(text: []const u8, buf: []u8) []const u8 {
        const max_chars: usize = 512;
        const display_len = @min(text.len, max_chars);
        var buf_pos: usize = 0;

        for (text[0..display_len]) |ch| {
            if (ch == '\t') {
                if (buf_pos + 1 >= buf.len) break;
                const remaining = buf.len - buf_pos - 1;
                const spaces_to_add = @min(4, remaining);
                var idx: usize = 0;
                while (idx < spaces_to_add) : (idx += 1) {
                    buf[buf_pos] = ' ';
                    buf_pos += 1;
                }
            } else if (ch >= 32 or ch == 0) {
                if (buf_pos + 1 >= buf.len) break;
                buf[buf_pos] = ch;
                buf_pos += 1;
            }
        }

        return buf[0..buf_pos];
    }

    fn destroyCache(self: *DiffOverlayComponent) void {
        const cache = self.cache orelse return;
        c.SDL_DestroyTexture(cache.title.tex);
        self.destroyLineTextures(cache.lines);
        self.allocator.free(cache.lines);
        self.allocator.destroy(cache);
        self.cache = null;
    }

    /// A row whose build fails is stored with no segments, so the failure is
    /// logged once rather than on every frame the row stays visible.
    fn lineTexture(self: *DiffOverlayComponent, renderer: *c.SDL_Renderer, host: *const types.UiHost, cache: *Cache, row_index: usize) LineTexture {
        if (cache.lines[row_index]) |built| return built;
        const built = self.buildLineTexture(renderer, host, cache.mono_font, cache.bold_font, cache.emoji_font, self.display_rows.items[row_index]) catch |err| blk: {
            log.warn("failed to build diff line texture: {}", .{err});
            break :blk LineTexture{ .segments = &.{} };
        };
        cache.lines[row_index] = built;
        return built;
    }

    fn builtLineCount(self: *const DiffOverlayComponent) usize {
        const cache = self.cache orelse return 0;
        var count: usize = 0;
        for (cache.lines) |line| {
            if (line != null) count += 1;
        }
        return count;
    }

    fn lineBuilt(self: *const DiffOverlayComponent, row_index: usize) bool {
        const cache = self.cache orelse return false;
        return row_index < cache.lines.len and cache.lines[row_index] != null;
    }

    fn destroyLineTextures(self: *DiffOverlayComponent, lines: []?LineTexture) void {
        for (lines) |maybe_line| {
            const line = maybe_line orelse continue;
            for (line.segments) |segment| {
                c.SDL_DestroyTexture(segment.tex);
            }
            if (line.segments.len > 0) {
                self.allocator.free(line.segments);
            }
        }
    }

    fn renderDiffContent(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, rect: geom.Rect, title_h: c_int, padding: c_int, cache: *Cache, assets: *types.UiAssets) void {
        const alpha = self.overlay.render_alpha;
        const scroll_int: c_int = @intFromFloat(self.overlay.scroll_offset);
        const content_top = rect.y + title_h;
        const content_h = rect.h - title_h;

        const row_height = cache.line_height;
        if (row_height <= 0 or content_h <= 0) return;

        const has_comments = self.comments.items.len > 0 or self.editing != null;
        const first_visible: usize = if (has_comments) 0 else @intCast(@divFloor(scroll_int, row_height));

        const scaled_gutter_w = dpi.scale(gutter_width, host.ui_scale);
        const scaled_chevron_sz = dpi.scale(chevron_size, host.ui_scale);
        const scaled_fh_pad = dpi.scale(file_header_pad, host.ui_scale);
        const gutter_total_w = scaled_gutter_w * 2;

        const fg = host.theme.foreground;
        const accent = host.theme.accent;

        // Compute y_pos incrementally to avoid O(n²) from per-row computeRowY calls
        var cumulative_y: c_int = if (has_comments)
            content_top + self.computeRowY(host, rect, first_visible, row_height) - scroll_int
        else
            content_top + @as(c_int, @intCast(first_visible)) * row_height - scroll_int;

        var row_index: usize = first_visible;
        while (row_index < self.display_rows.items.len) : (row_index += 1) {
            const row = self.display_rows.items[row_index];
            const y_pos = cumulative_y;

            // Advance cumulative_y for the next iteration (row height + any comment height)
            cumulative_y += row_height + self.commentHeightAtRow(host, rect, row_index);

            // Skip rows above the viewport, but render their attached comments
            if (y_pos + row_height < content_top) {
                self.renderRowComments(host, renderer, assets, rect, y_pos + row_height, row_index);
                continue;
            }
            // Stop when below the viewport
            if (y_pos > content_top + content_h) break;

            switch (row.kind) {
                .document_line => {},
                .file_header => {
                    if (row.file_index) |file_idx| {
                        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
                        if (self.hovered_file) |hf| {
                            if (hf == file_idx) {
                                const sel = host.theme.selection;
                                _ = c.SDL_SetRenderDrawColor(renderer, sel.r, sel.g, sel.b, @intFromFloat(40.0 * alpha));
                                _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                                    .x = @floatFromInt(rect.x + 1),
                                    .y = @floatFromInt(y_pos),
                                    .w = @floatFromInt(rect.w - 2),
                                    .h = @floatFromInt(row_height),
                                });
                            }
                        }

                        _ = c.SDL_SetRenderDrawColor(renderer, accent.r, accent.g, accent.b, @intFromFloat(20.0 * alpha));
                        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                            .x = @floatFromInt(rect.x + 1),
                            .y = @floatFromInt(y_pos),
                            .w = @floatFromInt(rect.w - 2),
                            .h = @floatFromInt(row_height),
                        });

                        const file = &self.files.items[file_idx];
                        renderChevron(renderer, host, rect.x + scaled_fh_pad, y_pos, scaled_chevron_sz, row_height, file.collapsed, alpha);
                    }
                },
                .message => {
                    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
                    _ = c.SDL_SetRenderDrawColor(renderer, accent.r, accent.g, accent.b, @intFromFloat(15.0 * alpha));
                    _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                        .x = @floatFromInt(rect.x + 1),
                        .y = @floatFromInt(y_pos),
                        .w = @floatFromInt(rect.w - 2),
                        .h = @floatFromInt(row_height),
                    });
                },
                .hunk_header => {
                    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
                    _ = c.SDL_SetRenderDrawColor(renderer, accent.r, accent.g, accent.b, @intFromFloat(15.0 * alpha));
                    _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                        .x = @floatFromInt(rect.x + 1),
                        .y = @floatFromInt(y_pos),
                        .w = @floatFromInt(rect.w - 2),
                        .h = @floatFromInt(row_height),
                    });

                    _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(10.0 * alpha));
                    _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                        .x = @floatFromInt(rect.x + 1),
                        .y = @floatFromInt(y_pos),
                        .w = @floatFromInt(gutter_total_w),
                        .h = @floatFromInt(line_height),
                    });
                },
                .diff_line => {
                    const file_idx = row.file_index orelse continue;
                    const hunk_idx = row.hunk_index orelse continue;
                    const line_idx = row.line_index orelse continue;
                    const line = &self.files.items[file_idx].hunks.items[hunk_idx].lines.items[line_idx];

                    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
                    switch (line.kind) {
                        .add => {
                            _ = c.SDL_SetRenderDrawColor(renderer, 0, 80, 0, @intFromFloat(60.0 * alpha));
                            _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                                .x = @floatFromInt(rect.x + 1),
                                .y = @floatFromInt(y_pos),
                                .w = @floatFromInt(rect.w - 2),
                                .h = @floatFromInt(row_height),
                            });
                        },
                        .remove => {
                            _ = c.SDL_SetRenderDrawColor(renderer, 80, 0, 0, @intFromFloat(60.0 * alpha));
                            _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                                .x = @floatFromInt(rect.x + 1),
                                .y = @floatFromInt(y_pos),
                                .w = @floatFromInt(rect.w - 2),
                                .h = @floatFromInt(row_height),
                            });
                        },
                        .context => {},
                    }

                    _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(10.0 * alpha));
                    _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                        .x = @floatFromInt(rect.x + 1),
                        .y = @floatFromInt(y_pos),
                        .w = @floatFromInt(gutter_total_w),
                        .h = @floatFromInt(row_height),
                    });
                },
            }

            if (row_index >= cache.lines.len) continue;
            const line_tex = self.lineTexture(renderer, host, cache, row_index);
            for (line_tex.segments) |segment| {
                const tex_alpha: u8 = @intFromFloat(255.0 * alpha);
                _ = c.SDL_SetTextureAlphaMod(segment.tex, tex_alpha);

                const dest_x: c_int = rect.x + segment.x_offset;
                var dest_y: c_int = y_pos;
                if (segment.kind == .line_number_old or segment.kind == .line_number_new) {
                    dest_y = y_pos + @divFloor(row_height - segment.h, 2);
                }

                var render_w: c_int = segment.w;
                var render_h: c_int = segment.h;

                // Scale down oversized glyphs (e.g. emoji from system font) to fit row height
                if (render_h > row_height and row_height > 0) {
                    const scale = @as(f32, @floatFromInt(row_height)) / @as(f32, @floatFromInt(render_h));
                    render_w = @max(1, @as(c_int, @intFromFloat(@as(f32, @floatFromInt(render_w)) * scale)));
                    render_h = row_height;
                }

                var clip_src: c.SDL_FRect = undefined;
                var src_ptr: ?*const c.SDL_FRect = null;

                switch (segment.kind) {
                    .file_path, .hunk_header, .line_text, .message => {
                        const used = dest_x - rect.x;
                        const max_width = rect.w - used - padding;
                        if (max_width <= 0) continue;
                        if (render_w > max_width) {
                            // Convert max_width from destination space back to source texture space.
                            // render_w may be smaller than segment.w when height scaling was applied,
                            // so a plain pixel count would clip a tiny sliver of the original texture.
                            const src_clip_w: c_int = @max(1, @as(c_int, @intFromFloat(
                                @as(f32, @floatFromInt(max_width)) * @as(f32, @floatFromInt(segment.w)) / @as(f32, @floatFromInt(render_w)),
                            )));
                            render_w = max_width;
                            clip_src = c.SDL_FRect{
                                .x = 0,
                                .y = 0,
                                .w = @floatFromInt(src_clip_w),
                                .h = @floatFromInt(segment.h),
                            };
                            src_ptr = &clip_src;
                        }
                    },
                    else => {},
                }

                _ = c.SDL_RenderTexture(renderer, segment.tex, src_ptr, &c.SDL_FRect{
                    .x = @floatFromInt(dest_x),
                    .y = @floatFromInt(dest_y),
                    .w = @floatFromInt(render_w),
                    .h = @floatFromInt(render_h),
                });
            }

            self.renderRowComments(host, renderer, assets, rect, y_pos + row_height, row_index);
        }
    }

    fn renderRowComments(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, rect: geom.Rect, base_y: c_int, row_index: usize) void {
        var comment_y = base_y;
        const is_anim_row = self.comment_anim != null and self.comment_anim_row == row_index;
        const anim_p = if (is_anim_row) self.commentAnimProgress(host.now_ms) else @as(f32, 1.0);

        for (self.comments.items, 0..) |comment, ci| {
            if (comment.sent) continue;
            if (comment.display_row_index) |dri| {
                if (dri == row_index) {
                    if (is_anim_row and self.comment_anim.? == .submitting) {
                        self.renderSubmitMorph(host, renderer, assets, rect, comment_y, comment, anim_p);
                        const full_edit_h: f32 = @floatFromInt(self.editingCommentLayoutForText(host, rect, comment.text).total_h);
                        const full_saved_h: f32 = @floatFromInt(self.savedCommentHeightForComment(host, rect, comment));
                        comment_y += @intFromFloat(full_edit_h + (full_saved_h - full_edit_h) * anim_p);
                    } else if (is_anim_row and self.comment_anim.? == .submitted_glow) {
                        self.renderSavedCommentWithGlow(host, renderer, assets, rect, comment_y, comment, anim_p, ci);
                        comment_y += self.savedCommentHeightForComment(host, rect, comment);
                    } else {
                        self.renderSavedComment(host, renderer, assets, rect, comment_y, comment, ci);
                        comment_y += self.savedCommentHeightForComment(host, rect, comment);
                    }
                }
            }
        }
        if (self.editing) |ed| {
            if (ed.target_display_row == row_index) {
                if (is_anim_row) {
                    if (self.comment_anim) |anim| {
                        if (anim == .editor_opening or anim == .editor_closing) {
                            self.renderEditingCommentAnimated(host, renderer, assets, rect, comment_y, anim_p, anim == .editor_closing);
                        } else {
                            self.renderEditingComment(host, renderer, assets, rect, comment_y);
                        }
                    } else {
                        self.renderEditingComment(host, renderer, assets, rect, comment_y);
                    }
                } else {
                    self.renderEditingComment(host, renderer, assets, rect, comment_y);
                }
            }
        }
    }

    fn renderChevron(renderer: *c.SDL_Renderer, host: *const types.UiHost, x: c_int, y: c_int, size: c_int, row_h: c_int, collapsed: bool, alpha: f32) void {
        const half: f32 = @floatFromInt(@divFloor(size, 2));
        const cx: f32 = @as(f32, @floatFromInt(x)) + half;
        const cy: f32 = @as(f32, @floatFromInt(y)) + @as(f32, @floatFromInt(row_h)) / 2.0;

        const fg = host.theme.foreground;
        const fcolor = c.SDL_FColor{
            .r = @as(f32, @floatFromInt(fg.r)) / 255.0,
            .g = @as(f32, @floatFromInt(fg.g)) / 255.0,
            .b = @as(f32, @floatFromInt(fg.b)) / 255.0,
            .a = 0.7 * alpha,
        };

        const verts: [3]c.SDL_Vertex = if (collapsed) .{
            .{ .position = .{ .x = cx - half * 0.3, .y = cy - half * 0.5 }, .color = fcolor },
            .{ .position = .{ .x = cx - half * 0.3, .y = cy + half * 0.5 }, .color = fcolor },
            .{ .position = .{ .x = cx + half * 0.4, .y = cy }, .color = fcolor },
        } else .{
            .{ .position = .{ .x = cx - half * 0.5, .y = cy - half * 0.3 }, .color = fcolor },
            .{ .position = .{ .x = cx + half * 0.5, .y = cy - half * 0.3 }, .color = fcolor },
            .{ .position = .{ .x = cx, .y = cy + half * 0.4 }, .color = fcolor },
        };

        const indices = [_]c_int{ 0, 1, 2 };
        _ = c.SDL_RenderGeometry(renderer, null, &verts, 3, &indices, 3);
    }

    // --- Comment management ---

    fn freeComments(self: *DiffOverlayComponent) void {
        for (self.comments.items) |comment| {
            self.allocator.free(comment.key.file_path);
            self.allocator.free(comment.text);
        }
        self.comments.deinit(self.allocator);
        self.comments = .empty;
    }

    fn cancelEditing(self: *DiffOverlayComponent, now_ms: i64) void {
        if (self.editing) |ed| {
            if (self.comment_anim) |anim| {
                if (anim == .editor_closing) return;
                if (anim == .editor_opening) {
                    // Interrupt opening with close
                    self.comment_anim = .editor_closing;
                    self.comment_anim_start_ms = now_ms;
                    self.comment_anim_row = ed.target_display_row;
                    return;
                }
            }
            self.comment_anim = .editor_closing;
            self.comment_anim_start_ms = now_ms;
            self.comment_anim_row = ed.target_display_row;
        }
    }

    fn cancelEditingImmediate(self: *DiffOverlayComponent) void {
        self.finishCommentAnim();
        self.finishCancelEditing();
    }

    fn commentKeyForRow(self: *DiffOverlayComponent, row_index: usize) ?CommentKey {
        if (row_index >= self.display_rows.items.len) return null;
        const row = self.display_rows.items[row_index];
        if (row.kind == .document_line) {
            const doc = self.document orelse return null;
            const source = row.source orelse return null;
            return .{ .file_path = self.allocator.dupe(u8, doc.path) catch return null, .line_number = source.first, .last_line = source.last };
        }
        if (row.kind != .diff_line) return null;
        if (row.text_byte_offset != 0) return null;

        const file_idx = row.file_index orelse return null;
        const hunk_idx = row.hunk_index orelse return null;
        const line_idx = row.line_index orelse return null;

        if (file_idx >= self.files.items.len) return null;
        const file = &self.files.items[file_idx];
        if (hunk_idx >= file.hunks.items.len) return null;
        const hunk = &file.hunks.items[hunk_idx];
        if (line_idx >= hunk.lines.items.len) return null;
        const hunk_line = &hunk.lines.items[line_idx];

        const line_num = switch (hunk_line.kind) {
            .add, .context => hunk_line.new_line orelse return null,
            .remove => hunk_line.old_line orelse return null,
        };

        const file_path = self.allocator.dupe(u8, file.path) catch return null;
        return CommentKey{
            .file_path = file_path,
            .line_number = line_num,
        };
    }

    fn findCommentIndex(self: *DiffOverlayComponent, key: CommentKey) ?usize {
        for (self.comments.items, 0..) |comment, i| {
            if (comment.sent) continue;
            if (comment.key.line_number == key.line_number and std.mem.eql(u8, comment.key.file_path, key.file_path)) {
                return i;
            }
        }
        return null;
    }

    fn documentCommentRow(self: *const DiffOverlayComponent, source_line: usize) ?usize {
        var last: ?usize = null;
        for (self.display_rows.items, 0..) |row, i| {
            const source = row.source orelse continue;
            if (source.first > source_line) break;
            if (source.first == source_line) last = i;
        }
        return last;
    }

    fn lastWrappedRowForLine(self: *DiffOverlayComponent, row_index: usize) usize {
        const row = self.display_rows.items[row_index];
        if (row.source) |source| return self.documentCommentRow(source.first) orelse row_index;
        if (row.kind != .diff_line) return row_index;
        const fi = row.file_index orelse return row_index;
        const hi = row.hunk_index orelse return row_index;
        const li = row.line_index orelse return row_index;

        var last = row_index;
        var i = row_index + 1;
        while (i < self.display_rows.items.len) : (i += 1) {
            const r = self.display_rows.items[i];
            if (r.kind != .diff_line) break;
            if (r.file_index != fi or r.hunk_index != hi or r.line_index != li) break;
            last = i;
        }
        return last;
    }

    fn openCommentForRow(self: *DiffOverlayComponent, row_index: usize, now_ms: i64) void {
        const key = self.commentKeyForRow(row_index) orelse return;
        const attach_row = self.lastWrappedRowForLine(row_index);

        if (self.editing) |*existing| {
            if (existing.target_display_row == attach_row) {
                self.allocator.free(key.file_path);
                return;
            }
            self.cancelEditingImmediate();
        }

        const existing_idx = self.findCommentIndex(key);
        var input = newCommentInput();
        input.touch(now_ms);
        if (existing_idx) |idx| {
            _ = input.insert(self.allocator, self.comments.items[idx].text, now_ms);
        }

        self.editing = EditingComment{
            .target_display_row = attach_row,
            .key = key,
            .input = input,
            .existing_index = existing_idx,
        };
        self.comment_anim = .editor_opening;
        self.comment_anim_start_ms = now_ms;
        self.comment_anim_row = attach_row;
        self.overlay.first_frame.markTransition();
    }

    fn submitComment(self: *DiffOverlayComponent, now_ms: i64) void {
        const ed = &(self.editing orelse return);
        if (ed.input.text().len == 0) {
            if (ed.existing_index) |idx| {
                self.removeComment(idx);
            }
            self.cancelEditing(now_ms);
            self.saveCommentsToFile();
            return;
        }

        const anim_row = ed.target_display_row;

        const anim_text = self.allocator.dupe(u8, ed.input.text()) catch |err| {
            log.warn("failed to dupe anim text: {}", .{err});
            return;
        };

        const text = self.allocator.dupe(u8, ed.input.text()) catch |err| {
            log.warn("failed to dupe comment text: {}", .{err});
            self.allocator.free(anim_text);
            return;
        };
        const file_path = self.allocator.dupe(u8, ed.key.file_path) catch |err| {
            log.warn("failed to dupe comment path: {}", .{err});
            self.allocator.free(text);
            self.allocator.free(anim_text);
            return;
        };

        if (ed.existing_index) |idx| {
            self.allocator.free(self.comments.items[idx].text);
            self.comments.items[idx].text = text;
            self.allocator.free(file_path);
        } else {
            self.comments.append(self.allocator, DiffComment{
                .key = .{ .file_path = file_path, .line_number = ed.key.line_number, .last_line = ed.key.last_line },
                .text = text,
                .sent = false,
                .display_row_index = anim_row,
            }) catch |err| {
                log.warn("failed to append comment: {}", .{err});
                self.allocator.free(text);
                self.allocator.free(file_path);
                self.allocator.free(anim_text);
                return;
            };
        }

        self.finishCancelEditing();
        if (self.submit_anim_text) |old| self.allocator.free(old);
        self.submit_anim_text = anim_text;
        self.comment_anim = .submitting;
        self.comment_anim_start_ms = now_ms;
        self.comment_anim_row = anim_row;
        self.destroyCache();
        self.saveCommentsToFile();
    }

    fn removeComment(self: *DiffOverlayComponent, idx: usize) void {
        const comment = self.comments.items[idx];
        self.allocator.free(comment.key.file_path);
        self.allocator.free(comment.text);
        _ = self.comments.orderedRemove(idx);
    }

    fn setCursor(self: *DiffOverlayComponent, kind: CursorKind) void {
        if (self.current_cursor == kind) return;
        self.current_cursor = kind;
        const cursor = switch (kind) {
            .arrow => self.arrow_cursor,
            .pointer => self.pointer_cursor,
            .text => self.text_cursor,
        };
        if (cursor) |cur| _ = c.SDL_SetCursor(cur);
    }

    fn hasUnsentComments(self: *const DiffOverlayComponent) bool {
        for (self.comments.items) |comment| {
            if (!comment.sent) return true;
        }
        return false;
    }

    fn resolveCommentPositions(self: *DiffOverlayComponent) void {
        for (self.comments.items) |*comment| {
            comment.display_row_index = null;
            if (comment.sent) continue;
            if (self.document != null) {
                comment.display_row_index = self.documentCommentRow(comment.key.line_number);
                continue;
            }

            for (self.display_rows.items, 0..) |row, i| {
                if (row.kind != .diff_line) continue;
                if (row.text_byte_offset != 0) continue;
                const fi = row.file_index orelse continue;
                const hi = row.hunk_index orelse continue;
                const li = row.line_index orelse continue;

                if (fi >= self.files.items.len) continue;
                const file = &self.files.items[fi];
                if (hi >= file.hunks.items.len) continue;
                const hunk = &file.hunks.items[hi];
                if (li >= hunk.lines.items.len) continue;
                const hunk_line = &hunk.lines.items[li];

                const line_num = switch (hunk_line.kind) {
                    .add, .context => hunk_line.new_line orelse continue,
                    .remove => hunk_line.old_line orelse continue,
                };

                if (line_num == comment.key.line_number and std.mem.eql(u8, file.path, comment.key.file_path)) {
                    comment.display_row_index = self.lastWrappedRowForLine(i);
                    break;
                }
            }
        }
    }

    fn commentHeightAtRow(self: *DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, row_index: usize) c_int {
        var h: c_int = 0;
        const now_ms = host.now_ms;
        const is_anim_row = self.comment_anim != null and self.comment_anim_row == row_index;

        for (self.comments.items) |comment| {
            if (comment.sent) continue;
            if (comment.display_row_index) |dri| {
                if (dri == row_index) {
                    const full_saved_h = self.savedCommentHeightForComment(host, rect, comment);
                    if (is_anim_row and self.comment_anim.? == .submitting) {
                        const full_edit_h = self.editingCommentLayoutForText(host, rect, comment.text).total_h;
                        const p = self.commentAnimProgress(now_ms);
                        const edit_f: f32 = @floatFromInt(full_edit_h);
                        const saved_f: f32 = @floatFromInt(full_saved_h);
                        h += @intFromFloat(edit_f + (saved_f - edit_f) * p);
                    } else {
                        h += full_saved_h;
                    }
                }
            }
        }
        if (self.editing) |ed| {
            if (ed.target_display_row == row_index) {
                const full_edit_h = self.editingCommentLayoutForText(host, rect, ed.input.text()).total_h;
                if (is_anim_row) {
                    const p = self.commentAnimProgress(now_ms);
                    const edit_f: f32 = @floatFromInt(full_edit_h);
                    if (self.comment_anim.? == .editor_opening) {
                        h += @intFromFloat(edit_f * p);
                    } else if (self.comment_anim.? == .editor_closing) {
                        h += @intFromFloat(edit_f * (1.0 - p));
                    } else {
                        h += full_edit_h;
                    }
                } else {
                    h += full_edit_h;
                }
            }
        }
        return h;
    }

    fn totalCommentPixelHeight(self: *DiffOverlayComponent, host: *const types.UiHost) c_int {
        var total: c_int = 0;
        const rect = FullscreenOverlay.overlayRect(host);
        for (self.display_rows.items, 0..) |_, i| {
            total += self.commentHeightAtRow(host, rect, i);
        }
        return total;
    }

    fn computeRowY(self: *DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, row_index: usize, row_height: c_int) c_int {
        var y: c_int = @as(c_int, @intCast(row_index)) * row_height;
        var i: usize = 0;
        while (i < row_index) : (i += 1) {
            y += self.commentHeightAtRow(host, rect, i);
        }
        return y;
    }

    fn resolveClickTarget(self: *DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, relative_y: c_int, row_height: c_int) ClickTarget {
        if (row_height <= 0) return .{ .other = {} };
        var cumulative_y: c_int = 0;
        for (self.display_rows.items, 0..) |_, i| {
            const row_start = cumulative_y;
            const row_end = cumulative_y + row_height;
            if (relative_y >= row_start and relative_y < row_end) {
                return .{ .diff_row = i };
            }
            cumulative_y = row_end;
            const comment_h = self.commentHeightAtRow(host, rect, i);
            if (comment_h > 0 and relative_y >= cumulative_y and relative_y < cumulative_y + comment_h) {
                return .{ .comment_box = i };
            }
            cumulative_y += comment_h;
        }
        return .{ .other = {} };
    }

    pub fn formatCommentsForAgent(self: *DiffOverlayComponent) ?[]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        var first = true;
        for (self.comments.items) |comment| {
            if (comment.sent) continue;
            if (!first) {
                buf.appendSlice(self.allocator, "\n\n") catch return null;
            }
            buf.appendSlice(self.allocator, comment.key.file_path) catch return null;
            buf.append(self.allocator, ':') catch return null;
            var num_buf: [20]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{comment.key.line_number}) catch return null;
            buf.appendSlice(self.allocator, num_str) catch return null;
            if (comment.key.last_line) |last| {
                if (last != comment.key.line_number) {
                    buf.append(self.allocator, '-') catch return null;
                    const end = std.fmt.bufPrint(&num_buf, "{d}", .{last}) catch return null;
                    buf.appendSlice(self.allocator, end) catch return null;
                }
            }
            buf.appendSlice(self.allocator, ": ") catch return null;
            buf.appendSlice(self.allocator, comment.text) catch return null;
            first = false;
        }
        buf.append(self.allocator, '\n') catch return null;
        return buf.toOwnedSlice(self.allocator) catch |err| {
            log.warn("failed to format comments: {}", .{err});
            return null;
        };
    }

    fn sendCommentsToAgent(self: *DiffOverlayComponent, host: *const types.UiHost, actions: *types.UiActionQueue, agent_name: ?[]const u8) void {
        const comments_text = self.formatCommentsForAgent() orelse return;
        var agent_cmd: ?[]const u8 = null;
        if (agent_name) |name| {
            agent_cmd = self.allocator.dupe(u8, name) catch {
                self.allocator.free(comments_text);
                return;
            };
        }
        actions.append(.{ .SendDiffComments = .{
            .session = host.focused_session,
            .comments_text = comments_text,
            .agent_command = agent_cmd,
        } }) catch |err| {
            log.warn("failed to queue SendDiffComments action: {}", .{err});
            self.allocator.free(comments_text);
            if (agent_cmd) |cmd| self.allocator.free(cmd);
            return;
        };
        self.markCommentsSent();
        // Close the diff overlay after sending
        actions.append(.ToggleDiffOverlay) catch |err| {
            log.warn("failed to queue ToggleDiffOverlay action: {}", .{err});
        };
    }

    fn applyAgentDropdownSelection(self: *DiffOverlayComponent, host: *const types.UiHost, actions: *types.UiActionQueue) void {
        const idx = self.agent_dropdown.selected;
        if (idx == 0) {
            // "Paste directly" — send to terminal without starting an agent
            self.sendCommentsToAgent(host, actions, null);
        } else {
            self.sendCommentsToAgent(host, actions, agent_dropdown_items[idx]);
        }
    }

    fn markCommentsSent(self: *DiffOverlayComponent) void {
        for (self.comments.items) |*comment| {
            comment.sent = true;
            comment.display_row_index = null;
        }
        self.destroyCache();
    }

    fn commentDeleteBtnRect(host: *const types.UiHost, overlay_rect: geom.Rect, comment_y: c_int, comment_h: c_int) geom.Rect {
        const btn_size = dpi.scale(comment_delete_btn_size, host.ui_scale);
        const margin_r = dpi.scale(8, host.ui_scale);
        return .{
            .x = overlay_rect.x + overlay_rect.w - btn_size - margin_r,
            .y = comment_y + @divFloor(comment_h - btn_size, 2),
            .w = btn_size,
            .h = btn_size,
        };
    }

    fn findCommentDeleteTarget(self: *DiffOverlayComponent, host: *const types.UiHost, row_idx: usize, mouse_x: c_int, mouse_y: c_int) ?usize {
        const rect = FullscreenOverlay.overlayRect(host);
        const scaled_title_h = dpi.scale(FullscreenOverlay.title_height, host.ui_scale);
        const scaled_line_h = self.lineHeight(host);
        const content_top = rect.y + scaled_title_h;
        const scroll_int: c_int = @intFromFloat(self.overlay.scroll_offset);
        const row_y = content_top + self.computeRowY(host, rect, row_idx, scaled_line_h) - scroll_int;
        var comment_y = row_y + scaled_line_h;

        for (self.comments.items, 0..) |comment, ci| {
            if (comment.sent) continue;
            if (comment.display_row_index) |dri| {
                if (dri == row_idx) {
                    const saved_h = self.savedCommentHeightForComment(host, rect, comment);
                    const del_btn = commentDeleteBtnRect(host, rect, comment_y, saved_h);
                    if (geom.containsPoint(del_btn, mouse_x, mouse_y)) {
                        return ci;
                    }
                    comment_y += saved_h;
                }
            }
        }
        return null;
    }

    fn sendButtonRect(host: *const types.UiHost, overlay_rect: geom.Rect) geom.Rect {
        const btn_w = dpi.scale(send_button_width, host.ui_scale);
        const btn_h = dpi.scale(send_button_height, host.ui_scale);
        const btn_margin = dpi.scale(FullscreenOverlay.close_btn_margin, host.ui_scale);
        const close_w = dpi.scale(FullscreenOverlay.close_btn_size, host.ui_scale);
        return geom.Rect{
            .x = overlay_rect.x + overlay_rect.w - close_w - btn_margin * 2 - btn_w,
            .y = overlay_rect.y + btn_margin,
            .w = btn_w,
            .h = btn_h,
        };
    }

    fn agentDropdownRect(host: *const types.UiHost, overlay_rect: geom.Rect) geom.Rect {
        const sb = sendButtonRect(host, overlay_rect);
        const item_h = dpi.scale(agent_dropdown_item_height, host.ui_scale);
        const dd_w = dpi.scale(agent_dropdown_width, host.ui_scale);
        return geom.Rect{
            .x = sb.x + sb.w - dd_w,
            .y = sb.y + sb.h + dpi.scale(2, host.ui_scale),
            .w = dd_w,
            .h = item_h * @as(c_int, @intCast(agent_dropdown_item_count)),
        };
    }

    // --- Persistence ---

    fn saveCommentsToFile(self: *DiffOverlayComponent) void {
        const repo_root = self.last_repo_root orelse return;

        const dir_path = std.fs.path.join(self.allocator, &.{ repo_root, ".architect" }) catch return;
        defer self.allocator.free(dir_path);
        std.Io.Dir.createDirAbsolute(self.io, dir_path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                log.warn("failed to create .architect dir: {}", .{err});
                return;
            },
        };

        const file_path = std.fs.path.join(self.allocator, &.{ dir_path, "diff_comments.json" }) catch return;
        defer self.allocator.free(file_path);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        buf.appendSlice(self.allocator, "[\n") catch return;
        var first = true;
        for (self.comments.items) |comment| {
            if (comment.sent) continue;
            if (!first) buf.appendSlice(self.allocator, ",\n") catch return;
            buf.appendSlice(self.allocator, "  {\"file\":\"") catch return;
            self.appendJsonEscaped(&buf, comment.key.file_path);
            buf.appendSlice(self.allocator, "\",\"line\":") catch return;
            var num_buf: [20]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{comment.key.line_number}) catch return;
            buf.appendSlice(self.allocator, num_str) catch return;
            buf.appendSlice(self.allocator, ",\"text\":\"") catch return;
            self.appendJsonEscaped(&buf, comment.text);
            buf.appendSlice(self.allocator, "\"}") catch return;
            first = false;
        }
        buf.appendSlice(self.allocator, "\n]\n") catch return;

        const file = std.Io.Dir.createFileAbsolute(self.io, file_path, .{ .truncate = true }) catch |err| {
            log.warn("failed to create comments file: {}", .{err});
            return;
        };
        defer file.close(self.io);
        file.writeStreamingAll(self.io, buf.items) catch |err| {
            log.warn("failed to write comments file: {}", .{err});
        };
    }

    fn appendJsonEscaped(self: *DiffOverlayComponent, buf: *std.ArrayList(u8), text: []const u8) void {
        for (text) |ch| {
            switch (ch) {
                '"' => buf.appendSlice(self.allocator, "\\\"") catch return,
                '\\' => buf.appendSlice(self.allocator, "\\\\") catch return,
                '\n' => buf.appendSlice(self.allocator, "\\n") catch return,
                '\r' => buf.appendSlice(self.allocator, "\\r") catch return,
                '\t' => buf.appendSlice(self.allocator, "\\t") catch return,
                else => {
                    if (ch < 0x20) {
                        var esc_buf: [6]u8 = undefined;
                        const esc = std.fmt.bufPrint(&esc_buf, "\\u{X:0>4}", .{ch}) catch return;
                        buf.appendSlice(self.allocator, esc) catch return;
                    } else {
                        buf.append(self.allocator, ch) catch return;
                    }
                },
            }
        }
    }

    fn loadCommentsFromFile(self: *DiffOverlayComponent) void {
        const repo_root = self.last_repo_root orelse return;
        const file_path = std.fs.path.join(self.allocator, &.{ repo_root, ".architect", "diff_comments.json" }) catch return;
        defer self.allocator.free(file_path);

        const content = std.Io.Dir.cwd().readFileAlloc(self.io, file_path, self.allocator, .limited(1024 * 1024)) catch return;
        defer self.allocator.free(content);

        self.parseCommentsJson(content);
    }

    fn parseCommentsJson(self: *DiffOverlayComponent, content: []const u8) void {
        var pos: usize = 0;
        // Skip to '['
        while (pos < content.len and content[pos] != '[') pos += 1;
        if (pos >= content.len) return;
        pos += 1;

        while (pos < content.len) {
            // Skip whitespace and commas
            while (pos < content.len and (content[pos] == ' ' or content[pos] == '\n' or content[pos] == '\r' or content[pos] == '\t' or content[pos] == ',')) pos += 1;
            if (pos >= content.len or content[pos] == ']') break;
            if (content[pos] != '{') break;
            pos += 1;

            var file_str: ?[]const u8 = null;
            var line_num: usize = 0;
            var text_str: ?[]const u8 = null;

            // Parse object fields
            while (pos < content.len and content[pos] != '}') {
                while (pos < content.len and content[pos] != '"' and content[pos] != '}') pos += 1;
                if (pos >= content.len or content[pos] == '}') break;
                pos += 1; // skip opening quote
                const key_start = pos;
                while (pos < content.len and content[pos] != '"') pos += 1;
                const key = content[key_start..pos];
                if (pos < content.len) pos += 1; // skip closing quote
                // skip colon
                while (pos < content.len and content[pos] != ':') pos += 1;
                if (pos < content.len) pos += 1;
                // skip whitespace
                while (pos < content.len and (content[pos] == ' ' or content[pos] == '\t')) pos += 1;

                if (std.mem.eql(u8, key, "file") or std.mem.eql(u8, key, "text")) {
                    if (pos < content.len and content[pos] == '"') {
                        pos += 1;
                        const val = self.parseJsonString(content, &pos) orelse continue;
                        if (std.mem.eql(u8, key, "file")) {
                            if (file_str) |old| self.allocator.free(old);
                            file_str = val;
                        } else {
                            if (text_str) |old| self.allocator.free(old);
                            text_str = val;
                        }
                    }
                } else if (std.mem.eql(u8, key, "line")) {
                    var n: usize = 0;
                    while (pos < content.len and content[pos] >= '0' and content[pos] <= '9') {
                        n = n * 10 + @as(usize, content[pos] - '0');
                        pos += 1;
                    }
                    line_num = n;
                }
            }
            if (pos < content.len and content[pos] == '}') pos += 1;

            if (file_str) |fp| {
                if (text_str) |txt| {
                    self.comments.append(self.allocator, DiffComment{
                        .key = .{ .file_path = fp, .line_number = line_num },
                        .text = txt,
                        .sent = false,
                        .display_row_index = null,
                    }) catch |err| {
                        log.warn("failed to load comment: {}", .{err});
                        self.allocator.free(fp);
                        self.allocator.free(txt);
                    };
                    continue;
                }
            }
            if (file_str) |fp| self.allocator.free(fp);
            if (text_str) |txt| self.allocator.free(txt);
        }
    }

    fn parseJsonString(self: *DiffOverlayComponent, content: []const u8, pos: *usize) ?[]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        while (pos.* < content.len and content[pos.*] != '"') {
            if (content[pos.*] == '\\' and pos.* + 1 < content.len) {
                pos.* += 1;
                switch (content[pos.*]) {
                    'n' => buf.append(self.allocator, '\n') catch return null,
                    'r' => buf.append(self.allocator, '\r') catch return null,
                    't' => buf.append(self.allocator, '\t') catch return null,
                    '"' => buf.append(self.allocator, '"') catch return null,
                    '\\' => buf.append(self.allocator, '\\') catch return null,
                    else => buf.append(self.allocator, content[pos.*]) catch return null,
                }
            } else {
                buf.append(self.allocator, content[pos.*]) catch return null;
            }
            pos.* += 1;
        }
        if (pos.* < content.len) pos.* += 1; // skip closing quote
        return buf.toOwnedSlice(self.allocator) catch |err| {
            log.warn("failed to parse JSON string: {}", .{err});
            return null;
        };
    }

    // --- Comment rendering ---

    fn renderSavedComment(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, rect: geom.Rect, y_pos: c_int, comment: DiffComment, comment_idx: usize) void {
        const comment_h = self.savedCommentHeightForComment(host, rect, comment);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const accent_w = dpi.scale(4, host.ui_scale);
        const alpha = self.overlay.render_alpha;
        const text_x = rect.x + scaled_padding + accent_w + dpi.scale(4, host.ui_scale);
        const text_y = y_pos + dpi.scale(4, host.ui_scale);
        const max_w = savedCommentTextWidth(host, rect);
        const wrap_cols = self.commentWrapColsForWidth(host, max_w);
        const del_btn = commentDeleteBtnRect(host, rect, y_pos, comment_h);
        const line_height_px = self.lineHeight(host);

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

        // Background — more visible amber/orange tint
        _ = c.SDL_SetRenderDrawColor(renderer, 180, 140, 40, @intFromFloat(50.0 * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(rect.w - 2),
            .h = @floatFromInt(comment_h),
        });

        // Left accent bar — thick amber
        _ = c.SDL_SetRenderDrawColor(renderer, 220, 170, 50, @intFromFloat(220.0 * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(accent_w),
            .h = @floatFromInt(comment_h),
        });

        const font_cache = assets.font_cache orelse return;
        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const fonts = font_cache.get(scaled_font_size) catch return;

        // Render comment text in warm yellow/amber color
        const comment_color = c.SDL_Color{ .r = 230, .g = 200, .b = 110, .a = 255 };
        self.renderWrappedCommentText(renderer, .{ .text = fonts.regular, .emoji = fonts.emoji }, comment.text, comment_color, alpha, text_x, text_y, max_w, line_height_px, wrap_cols);

        // Delete button "x"
        self.renderCommentDeleteBtn(host, renderer, del_btn, comment_idx);
    }

    fn commentButtonRects(self: *DiffOverlayComponent, host: *const types.UiHost, rect: geom.Rect, scaled_line_h: c_int, scroll_int: c_int, content_top: c_int, target_row: usize) struct { submit: geom.Rect, cancel: geom.Rect } {
        const editing_text = if (self.editing) |ed| ed.input.text() else "";
        const layout = self.editingCommentLayoutForText(host, rect, editing_text);
        const total_h = layout.total_h;
        const btn_h = dpi.scale(comment_button_height, host.ui_scale);
        const btn_w = dpi.scale(comment_button_width, host.ui_scale);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);

        const comment_y_base = self.computeRowY(host, rect, target_row, scaled_line_h) + scaled_line_h;
        var saved_h: c_int = 0;
        for (self.comments.items) |comment| {
            if (comment.sent) continue;
            if (comment.display_row_index) |dri| {
                if (dri == target_row) {
                    saved_h += self.savedCommentHeightForComment(host, rect, comment);
                }
            }
        }
        const edit_y = content_top + comment_y_base + saved_h - scroll_int;
        const btn_y = edit_y + total_h - btn_h - dpi.scale(6, host.ui_scale);
        const submit_x = rect.x + rect.w - scaled_padding - btn_w * 2 - dpi.scale(12, host.ui_scale);
        const cancel_x = submit_x + btn_w + dpi.scale(6, host.ui_scale);
        return .{
            .submit = .{ .x = submit_x, .y = btn_y, .w = btn_w, .h = btn_h },
            .cancel = .{ .x = cancel_x, .y = btn_y, .w = btn_w, .h = btn_h },
        };
    }

    fn renderEditingComment(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, rect: geom.Rect, y_pos: c_int) void {
        const ed = self.editing orelse return;
        const layout = self.editingCommentLayoutForText(host, rect, ed.input.text());
        const total_h = layout.total_h;
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const input_h = layout.input_h;
        const btn_h = dpi.scale(comment_button_height, host.ui_scale);
        const btn_w = dpi.scale(comment_button_width, host.ui_scale);
        const alpha = self.overlay.render_alpha;

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

        // Background
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 44, 52, @intFromFloat(230.0 * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(rect.w - 2),
            .h = @floatFromInt(total_h),
        });

        // Left accent bar
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 167, 69, @intFromFloat(200.0 * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(dpi.scale(3, host.ui_scale)),
            .h = @floatFromInt(total_h),
        });

        // Input area
        const input_x = rect.x + scaled_padding + dpi.scale(6, host.ui_scale);
        const input_y = y_pos + dpi.scale(4, host.ui_scale);
        const input_w = rect.w - scaled_padding * 2 - dpi.scale(12, host.ui_scale);

        const input_rect = geom.Rect{ .x = input_x, .y = input_y, .w = input_w, .h = input_h };
        const input_radius = dpi.scale(4, host.ui_scale);
        _ = c.SDL_SetRenderDrawColor(renderer, 30, 33, 40, @intFromFloat(255.0 * alpha));
        primitives.fillRoundedRect(renderer, input_rect, input_radius);

        // Input border
        const accent = host.theme.accent;
        _ = c.SDL_SetRenderDrawColor(renderer, accent.r, accent.g, accent.b, @intFromFloat(100.0 * alpha));
        primitives.drawRoundedBorder(renderer, input_rect, input_radius);

        // Render input text
        const font_cache = assets.font_cache orelse return;
        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const fonts = font_cache.get(scaled_font_size) catch return;
        const text_x = input_x + dpi.scale(4, host.ui_scale);
        const text_y = input_y + dpi.scale(4, host.ui_scale);
        const max_text_w = editingCommentTextWidth(host, rect);
        const line_height_px = self.lineHeight(host);

        if (ed.input.select_all) {
            self.renderSelectAllHighlight(renderer, host, &ed, layout.wrap_cols, alpha, text_x, text_y, max_text_w, line_height_px, fonts.regular);
        }

        self.renderWrappedCommentText(renderer, .{ .text = fonts.regular, .emoji = fonts.emoji }, ed.input.text(), host.theme.foreground, alpha, text_x, text_y, max_text_w, line_height_px, layout.wrap_cols);

        // Blinking cursor
        if (ed.input.caretVisible(host.now_ms)) {
            const cursor_layout = wrappedCommentCursorLayout(ed.input.text(), layout.wrap_cols);
            const cursor_line = ed.input.text()[cursor_layout.line_start..cursor_layout.line_end];
            const cursor_x = text_x + measureTextWidth(fonts.regular, cursor_line);
            const cursor_h = scaled_font_size + dpi.scale(4, host.ui_scale);
            const cursor_top = text_y + @as(c_int, @intCast(cursor_layout.line_index)) * line_height_px + @divFloor(line_height_px - cursor_h, 2);
            const fg = host.theme.foreground;
            _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(200.0 * alpha));
            _ = c.SDL_RenderLine(
                renderer,
                @floatFromInt(cursor_x),
                @floatFromInt(cursor_top),
                @floatFromInt(cursor_x),
                @floatFromInt(cursor_top + cursor_h),
            );
        }

        // Submit button
        const btn_y = y_pos + total_h - btn_h - dpi.scale(6, host.ui_scale);
        const submit_x = rect.x + rect.w - scaled_padding - btn_w * 2 - dpi.scale(12, host.ui_scale);
        const btn_radius = dpi.scale(4, host.ui_scale);
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 167, 69, @intFromFloat(220.0 * alpha));
        primitives.fillRoundedRect(renderer, .{ .x = submit_x, .y = btn_y, .w = btn_w, .h = btn_h }, btn_radius);
        if (self.comment_submit_hovered) {
            _ = c.SDL_SetRenderDrawColor(renderer, 255, 255, 255, 25);
            primitives.fillRoundedRect(renderer, .{ .x = submit_x, .y = btn_y, .w = btn_w, .h = btn_h }, btn_radius);
        }
        renderCachedButtonLabel(
            &self.comment_submit_button,
            renderer,
            fonts.regular,
            "Submit",
            .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            alpha,
            submit_x,
            btn_y,
            btn_w,
            btn_h,
        );

        // Cancel button
        const cancel_x = submit_x + btn_w + dpi.scale(6, host.ui_scale);
        const fg = host.theme.foreground;
        _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(40.0 * alpha));
        primitives.fillRoundedRect(renderer, .{ .x = cancel_x, .y = btn_y, .w = btn_w, .h = btn_h }, btn_radius);
        _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(80.0 * alpha));
        primitives.drawRoundedBorder(renderer, .{ .x = cancel_x, .y = btn_y, .w = btn_w, .h = btn_h }, btn_radius);
        if (self.comment_cancel_hovered) {
            _ = c.SDL_SetRenderDrawColor(renderer, 255, 255, 255, 25);
            primitives.fillRoundedRect(renderer, .{ .x = cancel_x, .y = btn_y, .w = btn_w, .h = btn_h }, btn_radius);
        }
        renderCachedButtonLabel(
            &self.comment_cancel_button,
            renderer,
            fonts.regular,
            "Cancel",
            host.theme.foreground,
            alpha,
            cancel_x,
            btn_y,
            btn_w,
            btn_h,
        );
    }

    fn renderEditingCommentAnimated(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, rect: geom.Rect, y_pos: c_int, progress: f32, is_closing: bool) void {
        const ed = self.editing orelse return;
        const layout = self.editingCommentLayoutForText(host, rect, ed.input.text());
        const full_h = layout.total_h;
        const anim_alpha = if (is_closing) 1.0 - progress else progress;
        const anim_h_f: f32 = @as(f32, @floatFromInt(full_h)) * anim_alpha;
        const anim_h: c_int = @intFromFloat(anim_h_f);
        if (anim_h <= 0) return;

        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const input_h = layout.input_h;
        const alpha = self.overlay.render_alpha * anim_alpha;

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

        // Background
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 44, 52, @intFromFloat(230.0 * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(rect.w - 2),
            .h = @floatFromInt(anim_h),
        });

        // Accent bar — grows with the height
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 167, 69, @intFromFloat(200.0 * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(dpi.scale(3, host.ui_scale)),
            .h = @floatFromInt(anim_h),
        });

        // Clip interior rendering to the animated height, saving outer clip
        const had_clip = c.SDL_RenderClipEnabled(renderer);
        var prev_clip: c.SDL_Rect = undefined;
        if (had_clip) _ = c.SDL_GetRenderClipRect(renderer, &prev_clip);
        const anim_clip = c.SDL_Rect{
            .x = rect.x,
            .y = y_pos,
            .w = rect.w,
            .h = anim_h,
        };
        _ = c.SDL_SetRenderClipRect(renderer, &anim_clip);

        // Input area
        const input_x = rect.x + scaled_padding + dpi.scale(6, host.ui_scale);
        const input_y = y_pos + dpi.scale(4, host.ui_scale);
        const input_w = rect.w - scaled_padding * 2 - dpi.scale(12, host.ui_scale);

        const input_rect = geom.Rect{ .x = input_x, .y = input_y, .w = input_w, .h = input_h };
        const input_radius = dpi.scale(4, host.ui_scale);
        _ = c.SDL_SetRenderDrawColor(renderer, 30, 33, 40, @intFromFloat(255.0 * alpha));
        primitives.fillRoundedRect(renderer, input_rect, input_radius);

        const accent = host.theme.accent;
        _ = c.SDL_SetRenderDrawColor(renderer, accent.r, accent.g, accent.b, @intFromFloat(100.0 * alpha));
        primitives.drawRoundedBorder(renderer, input_rect, input_radius);

        // Input text
        const font_cache = assets.font_cache orelse {
            _ = c.SDL_SetRenderClipRect(renderer, if (had_clip) &prev_clip else null);
            return;
        };
        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const fonts = font_cache.get(scaled_font_size) catch {
            _ = c.SDL_SetRenderClipRect(renderer, if (had_clip) &prev_clip else null);
            return;
        };
        const text_x = input_x + dpi.scale(4, host.ui_scale);
        const text_y = input_y + dpi.scale(4, host.ui_scale);
        const line_height_px = self.lineHeight(host);

        self.renderWrappedCommentText(renderer, .{ .text = fonts.regular, .emoji = fonts.emoji }, ed.input.text(), host.theme.foreground, alpha, text_x, text_y, editingCommentTextWidth(host, rect), line_height_px, layout.wrap_cols);

        // Buttons
        const btn_h = dpi.scale(comment_button_height, host.ui_scale);
        const btn_w = dpi.scale(comment_button_width, host.ui_scale);
        const btn_y = y_pos + full_h - btn_h - dpi.scale(6, host.ui_scale);
        const submit_x = rect.x + rect.w - scaled_padding - btn_w * 2 - dpi.scale(12, host.ui_scale);
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 167, 69, @intFromFloat(220.0 * alpha));
        primitives.fillRoundedRect(renderer, .{ .x = submit_x, .y = btn_y, .w = btn_w, .h = btn_h }, dpi.scale(4, host.ui_scale));
        renderCachedButtonLabel(
            &self.comment_submit_button,
            renderer,
            fonts.regular,
            "Submit",
            .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            alpha,
            submit_x,
            btn_y,
            btn_w,
            btn_h,
        );

        const cancel_x = submit_x + btn_w + dpi.scale(6, host.ui_scale);
        const fg = host.theme.foreground;
        _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(40.0 * alpha));
        primitives.fillRoundedRect(renderer, .{ .x = cancel_x, .y = btn_y, .w = btn_w, .h = btn_h }, dpi.scale(4, host.ui_scale));
        _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(80.0 * alpha));
        primitives.drawRoundedBorder(renderer, .{ .x = cancel_x, .y = btn_y, .w = btn_w, .h = btn_h }, dpi.scale(4, host.ui_scale));
        renderCachedButtonLabel(
            &self.comment_cancel_button,
            renderer,
            fonts.regular,
            "Cancel",
            host.theme.foreground,
            alpha,
            cancel_x,
            btn_y,
            btn_w,
            btn_h,
        );

        _ = c.SDL_SetRenderClipRect(renderer, if (had_clip) &prev_clip else null);
    }

    fn renderSubmitMorph(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, rect: geom.Rect, y_pos: c_int, comment: DiffComment, progress: f32) void {
        const edit_layout = self.editingCommentLayoutForText(host, rect, comment.text);
        const full_edit_h = edit_layout.total_h;
        const full_saved_h = self.savedCommentHeightForComment(host, rect, comment);
        const edit_h_f: f32 = @floatFromInt(full_edit_h);
        const saved_h_f: f32 = @floatFromInt(full_saved_h);
        const morph_h: c_int = @intFromFloat(edit_h_f + (saved_h_f - edit_h_f) * progress);
        if (morph_h <= 0) return;

        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const accent_w = dpi.scale(4, host.ui_scale);
        const alpha = self.overlay.render_alpha;

        // Interpolate background: editing rgb(40,44,52) → saved rgb(180,140,40)
        const bg_r: u8 = @intFromFloat(40.0 + (180.0 - 40.0) * progress);
        const bg_g: u8 = @intFromFloat(44.0 + (140.0 - 44.0) * progress);
        const bg_b: u8 = @intFromFloat(52.0 + (40.0 - 52.0) * progress);
        // Interpolate background alpha: 230 → 50
        const bg_a: u8 = @intFromFloat((230.0 + (50.0 - 230.0) * progress) * alpha);

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetRenderDrawColor(renderer, bg_r, bg_g, bg_b, bg_a);
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(rect.w - 2),
            .h = @floatFromInt(morph_h),
        });

        // Interpolate accent bar: green (40,167,69) → amber (220,170,50)
        const ac_r: u8 = @intFromFloat(40.0 + (220.0 - 40.0) * progress);
        const ac_g: u8 = @intFromFloat(167.0 + (170.0 - 167.0) * progress);
        const ac_b: u8 = @intFromFloat(69.0 + (50.0 - 69.0) * progress);
        const ac_a: u8 = @intFromFloat((200.0 + (220.0 - 200.0) * progress) * alpha);
        _ = c.SDL_SetRenderDrawColor(renderer, ac_r, ac_g, ac_b, ac_a);
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(accent_w),
            .h = @floatFromInt(morph_h),
        });

        // Clip to morph area, saving outer clip
        const morph_had_clip = c.SDL_RenderClipEnabled(renderer);
        var morph_prev_clip: c.SDL_Rect = undefined;
        if (morph_had_clip) _ = c.SDL_GetRenderClipRect(renderer, &morph_prev_clip);
        const morph_clip = c.SDL_Rect{
            .x = rect.x,
            .y = y_pos,
            .w = rect.w,
            .h = morph_h,
        };
        _ = c.SDL_SetRenderClipRect(renderer, &morph_clip);

        const font_cache = assets.font_cache orelse {
            _ = c.SDL_SetRenderClipRect(renderer, if (morph_had_clip) &morph_prev_clip else null);
            return;
        };
        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const fonts = font_cache.get(scaled_font_size) catch {
            _ = c.SDL_SetRenderClipRect(renderer, if (morph_had_clip) &morph_prev_clip else null);
            return;
        };

        // Crossfade text: fade out editing text (from submit_anim_text), fade in saved comment text
        const text_x = rect.x + scaled_padding + accent_w + dpi.scale(4, host.ui_scale);
        const edit_text_y = y_pos + dpi.scale(8, host.ui_scale);
        const saved_text_y = y_pos + dpi.scale(4, host.ui_scale);

        // Fading out: input text (first half fades faster)
        const fade_out = @max(0.0, 1.0 - progress * 2.0);
        if (fade_out > 0.01) {
            if (self.submit_anim_text) |anim_text| {
                self.renderWrappedCommentText(
                    renderer,
                    .{ .text = fonts.regular, .emoji = fonts.emoji },
                    anim_text,
                    host.theme.foreground,
                    alpha * fade_out,
                    text_x,
                    edit_text_y,
                    editingCommentTextWidth(host, rect),
                    self.lineHeight(host),
                    edit_layout.wrap_cols,
                );
            }
        }

        // Fading in: saved comment text (second half fades in)
        const fade_in = @max(0.0, progress * 2.0 - 1.0);
        if (fade_in > 0.01) {
            const comment_color = c.SDL_Color{ .r = 230, .g = 200, .b = 110, .a = 255 };
            self.renderWrappedCommentText(
                renderer,
                .{ .text = fonts.regular, .emoji = fonts.emoji },
                comment.text,
                comment_color,
                alpha * fade_in,
                text_x,
                saved_text_y,
                savedCommentTextWidth(host, rect),
                self.lineHeight(host),
                self.commentWrapColsForWidth(host, savedCommentTextWidth(host, rect)),
            );
        }

        _ = c.SDL_SetRenderClipRect(renderer, if (morph_had_clip) &morph_prev_clip else null);
    }

    fn renderSavedCommentWithGlow(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, rect: geom.Rect, y_pos: c_int, comment: DiffComment, glow_progress: f32, comment_idx: usize) void {
        const comment_h = self.savedCommentHeightForComment(host, rect, comment);
        const scaled_padding = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale);
        const accent_w = dpi.scale(4, host.ui_scale);
        const alpha = self.overlay.render_alpha;
        const text_x = rect.x + scaled_padding + accent_w + dpi.scale(4, host.ui_scale);
        const text_y = y_pos + dpi.scale(4, host.ui_scale);
        const max_w = savedCommentTextWidth(host, rect);
        const wrap_cols = self.commentWrapColsForWidth(host, max_w);
        const del_btn = commentDeleteBtnRect(host, rect, y_pos, comment_h);

        // Glow effect: pulse peaks at the start and fades out
        const glow = (1.0 - glow_progress) * (1.0 - glow_progress);

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

        // Background with glow: amber tint alpha pulses from ~120 down to 50
        const bg_base_alpha: f32 = 50.0;
        const bg_glow_alpha: f32 = bg_base_alpha + 80.0 * glow;
        _ = c.SDL_SetRenderDrawColor(renderer, 180, 140, 40, @intFromFloat(bg_glow_alpha * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(rect.w - 2),
            .h = @floatFromInt(comment_h),
        });

        // Accent bar with glow: brighter amber
        const accent_base_alpha: f32 = 220.0;
        const accent_glow_alpha: f32 = @min(255.0, accent_base_alpha + 35.0 * glow);
        _ = c.SDL_SetRenderDrawColor(renderer, 220, 170, 50, @intFromFloat(accent_glow_alpha * alpha));
        _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
            .x = @floatFromInt(rect.x + 1),
            .y = @floatFromInt(y_pos),
            .w = @floatFromInt(accent_w),
            .h = @floatFromInt(comment_h),
        });

        // Outer glow: subtle warm highlight that fades
        if (glow > 0.05) {
            const outer_glow_alpha: u8 = @intFromFloat(30.0 * glow * alpha);
            _ = c.SDL_SetRenderDrawColor(renderer, 220, 180, 60, outer_glow_alpha);
            _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                .x = @floatFromInt(rect.x),
                .y = @floatFromInt(y_pos - 1),
                .w = @floatFromInt(rect.w),
                .h = @floatFromInt(comment_h + 2),
            });
        }

        const font_cache = assets.font_cache orelse return;
        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const fonts = font_cache.get(scaled_font_size) catch return;

        const comment_color = c.SDL_Color{ .r = 230, .g = 200, .b = 110, .a = 255 };
        self.renderWrappedCommentText(renderer, .{ .text = fonts.regular, .emoji = fonts.emoji }, comment.text, comment_color, alpha, text_x, text_y, max_w, self.lineHeight(host), wrap_cols);

        // Delete button "x"
        self.renderCommentDeleteBtn(host, renderer, del_btn, comment_idx);
    }

    fn renderCommentDeleteBtn(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, btn: geom.Rect, comment_idx: usize) void {
        const alpha = self.overlay.render_alpha;
        const is_hovered = if (self.delete_hovered_comment) |hc| hc == comment_idx else false;
        const btn_alpha: f32 = if (is_hovered) 220.0 else 100.0;

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

        // Hover background
        if (is_hovered) {
            _ = c.SDL_SetRenderDrawColor(renderer, 180, 140, 40, @intFromFloat(60.0 * alpha));
            _ = c.SDL_RenderFillRect(renderer, &c.SDL_FRect{
                .x = @floatFromInt(btn.x),
                .y = @floatFromInt(btn.y),
                .w = @floatFromInt(btn.w),
                .h = @floatFromInt(btn.h),
            });
        }

        // Draw "x" cross
        const fg = host.theme.foreground;
        _ = c.SDL_SetRenderDrawColor(renderer, fg.r, fg.g, fg.b, @intFromFloat(btn_alpha * alpha));

        const inset = @divFloor(btn.w, 4);
        const x1: f32 = @floatFromInt(btn.x + inset);
        const y1: f32 = @floatFromInt(btn.y + inset);
        const x2: f32 = @floatFromInt(btn.x + btn.w - inset);
        const y2: f32 = @floatFromInt(btn.y + btn.h - inset);

        _ = c.SDL_RenderLine(renderer, x1, y1, x2, y2);
        _ = c.SDL_RenderLine(renderer, x2, y1, x1, y2);

        // Thicker lines on hover
        if (is_hovered) {
            _ = c.SDL_RenderLine(renderer, x1 + 1.0, y1, x2 + 1.0, y2);
            _ = c.SDL_RenderLine(renderer, x2 + 1.0, y1, x1 + 1.0, y2);
        }
    }

    fn renderCachedButtonLabel(
        cache: *button.ButtonTexture,
        renderer: *c.SDL_Renderer,
        font: *c.TTF_Font,
        label: []const u8,
        color: c.SDL_Color,
        alpha: f32,
        x: c_int,
        y: c_int,
        w: c_int,
        h: c_int,
    ) void {
        cache.ensure(renderer, font, label, color) catch |err| {
            log.warn("failed to cache diff button label {s}: {}", .{ label, err });
            return;
        };
        const tex = cache.tex orelse return;
        _ = c.SDL_SetTextureAlphaMod(tex, @intFromFloat(255.0 * alpha));
        _ = c.SDL_RenderTexture(renderer, tex, null, &c.SDL_FRect{
            .x = @floatFromInt(x + @divFloor(w - cache.w, 2)),
            .y = @floatFromInt(y + @divFloor(h - cache.h, 2)),
            .w = @floatFromInt(cache.w),
            .h = @floatFromInt(cache.h),
        });
    }

    fn renderSendButton(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, overlay_rect: geom.Rect) void {
        if (!self.hasUnsentComments()) return;

        const btn = sendButtonRect(host, overlay_rect);
        const alpha = self.overlay.render_alpha;
        const radius = dpi.scale(4, host.ui_scale);

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        const green_alpha: u8 = @intFromFloat(if (self.send_button_hovered) 255.0 * alpha else 200.0 * alpha);
        _ = c.SDL_SetRenderDrawColor(renderer, 40, 167, 69, green_alpha);
        primitives.fillRoundedRect(renderer, btn, radius);

        const font_cache = assets.font_cache orelse return;
        const scaled_font_size = dpi.scale(font_size, host.ui_scale);
        const fonts = font_cache.get(scaled_font_size) catch return;
        renderCachedButtonLabel(
            &self.send_button,
            renderer,
            fonts.regular,
            "Send to agent",
            .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            alpha,
            btn.x,
            btn.y,
            btn.w,
            btn.h,
        );
    }

    fn renderAgentDropdown(self: *DiffOverlayComponent, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets, overlay_rect: geom.Rect) void {
        if (!self.agent_dropdown.open) return;
        const cache = assets.font_cache orelse return;

        const dd = agentDropdownRect(host, overlay_rect);
        const item_h = dpi.scale(agent_dropdown_item_height, host.ui_scale);
        self.agent_dropdown.render(renderer, cache, dd, item_h, &agent_dropdown_items, .{
            .font_size = dpi.scale(font_size, host.ui_scale),
            .radius = dpi.scale(4, host.ui_scale),
            .bg = .{ .r = host.theme.background.r, .g = host.theme.background.g, .b = host.theme.background.b, .a = 250 },
            .border = .{ .r = host.theme.accent.r, .g = host.theme.accent.g, .b = host.theme.accent.b, .a = 150 },
            .highlight = .{ .r = host.theme.selection.r, .g = host.theme.selection.g, .b = host.theme.selection.b, .a = 60 },
            .text = host.theme.foreground,
            .text_inset_x = dpi.scale(FullscreenOverlay.text_padding, host.ui_scale),
            .fade = self.overlay.render_alpha,
        }) catch |err| {
            log.warn("failed to render agent dropdown: {}", .{err});
        };
    }

    fn destroy(self: *DiffOverlayComponent, renderer: *c.SDL_Renderer) void {
        _ = renderer;
        self.comment_submit_button.deinit();
        self.comment_cancel_button.deinit();
        self.send_button.deinit();
        self.scrollbar_state.deinit();
        self.clearContent();
        self.agent_dropdown.deinit();
        self.display_rows.deinit(self.allocator);
        if (self.arrow_cursor) |cur| c.SDL_DestroyCursor(cur);
        if (self.pointer_cursor) |cur| c.SDL_DestroyCursor(cur);
        if (self.text_cursor) |cur| c.SDL_DestroyCursor(cur);
        self.allocator.destroy(self);
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        const self: *DiffOverlayComponent = @ptrCast(@alignCast(self_ptr));
        self.destroy(renderer);
    }

    const vtable = UiComponent.VTable{
        .handleEvent = handleEventFn,
        .hitTest = hitTestFn,
        .update = updateFn,
        .render = renderFn,
        .deinit = deinitComp,
        .wantsFrame = wantsFrameFn,
    };
};

fn testUiHost() types.UiHost {
    return .{
        .now_ms = 0,
        .window_w = 800,
        .window_h = 600,
        .window_focused = true,
        .ui_scale = 1.0,
        .grid_cols = 1,
        .grid_rows = 1,
        .cell_w = 100,
        .cell_h = 100,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Full,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &[_]types.SessionUiInfo{},
        .theme = undefined,
    };
}

test "diff overlay agent dropdown takes keyboard priority over an open comment editor" {
    var component = DiffOverlayComponent{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .overlay = .{ .visible = true },
        .agent_dropdown = dropdown_menu.DropdownMenu.init(std.testing.allocator),
        .editing = .{
            .target_display_row = 0,
            .key = .{ .file_path = "file.zig", .line_number = 1 },
            .input = newCommentInput(),
            .existing_index = null,
        },
    };
    defer component.agent_dropdown.deinit();
    defer component.editing.?.input.deinit(std.testing.allocator);
    component.agent_dropdown.openMenu();

    var host = testUiHost();
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();

    var key_event: c.SDL_Event = undefined;
    @memset(std.mem.asBytes(&key_event), 0);
    key_event.type = c.SDL_EVENT_KEY_DOWN;
    key_event.key.key = c.SDLK_RETURN;

    try std.testing.expect(DiffOverlayComponent.handleEventFn(&component, &host, &key_event, &actions));

    // Confirming the highlighted item ("Paste directly") sends the (empty)
    // comment set; free the queued action's owned payload the same way
    // app/runtime.zig's action loop does.
    while (actions.pop()) |action| {
        switch (action) {
            .SendDiffComments => |dc| {
                std.testing.allocator.free(dc.comments_text);
                if (dc.agent_command) |cmd| std.testing.allocator.free(cmd);
            },
            else => {},
        }
    }

    // The dropdown, not the comment editor, must consume Enter: the editor
    // stays untouched (no submit/cancel animation started) and the dropdown
    // closes having confirmed its highlighted item ("Paste directly", index 0).
    try std.testing.expect(component.editing != null);
    try std.testing.expect(component.comment_anim == null);
    try std.testing.expect(!component.agent_dropdown.open);
    try std.testing.expectEqual(@as(usize, 0), component.agent_dropdown.selected);
}

test "diff overlay text input while the agent dropdown is open does not leak into the comment editor" {
    var component = DiffOverlayComponent{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .overlay = .{ .visible = true },
        .agent_dropdown = dropdown_menu.DropdownMenu.init(std.testing.allocator),
        .editing = .{
            .target_display_row = 0,
            .key = .{ .file_path = "file.zig", .line_number = 1 },
            .input = newCommentInput(),
            .existing_index = null,
        },
    };
    defer component.agent_dropdown.deinit();
    defer component.editing.?.input.deinit(std.testing.allocator);
    component.agent_dropdown.openMenu();

    var host = testUiHost();
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();

    var text_event: c.SDL_Event = undefined;
    @memset(std.mem.asBytes(&text_event), 0);
    text_event.type = c.SDL_EVENT_TEXT_INPUT;
    text_event.text.text = "a";

    try std.testing.expect(DiffOverlayComponent.handleEventFn(&component, &host, &text_event, &actions));
    try std.testing.expectEqual(@as(usize, 0), component.editing.?.input.text().len);
    try std.testing.expect(component.agent_dropdown.open);
}

test "diff overlay builds line textures only for rows it draws" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const colors = @import("../../colors.zig");
    const font_cache = @import("../../font_cache.zig");

    if (!c.TTF_Init()) return error.SkipZigTest;
    defer c.TTF_Quit();

    const surface = c.SDL_CreateSurface(800, 600, c.SDL_PIXELFORMAT_RGBA8888) orelse return error.SkipZigTest;
    defer c.SDL_DestroySurface(surface);
    const renderer = c.SDL_CreateSoftwareRenderer(surface) orelse return error.SkipZigTest;
    defer c.SDL_DestroyRenderer(renderer);

    var fonts = font_cache.FontCache.init(allocator);
    defer fonts.deinit();
    fonts.setPaths("/System/Library/Fonts/SFNSMono.ttf", null, null, null, null, null, null);
    var assets = types.UiAssets{ .font_cache = &fonts };

    const base = c.SDL_Color{ .r = 200, .g = 200, .b = 200, .a = 255 };
    const theme = colors.Theme{
        .background = base,
        .foreground = base,
        .selection = base,
        .accent = base,
        .palette = @splat(base),
    };
    var host = testUiHost();
    host.theme = &theme;

    var diff: std.ArrayList(u8) = .empty;
    defer diff.deinit(allocator);
    try diff.appendSlice(allocator, "diff --git a/big.txt b/big.txt\n--- a/big.txt\n+++ b/big.txt\n@@ -0,0 +1,1000 @@\n");
    for (0..1000) |i| {
        try diff.print(allocator, "+added line {d}\n", .{i});
    }

    const component = try allocator.create(DiffOverlayComponent);
    component.* = .{
        .allocator = allocator,
        .io = std.testing.io,
        .overlay = .{ .visible = true, .animation_state = .open },
        .agent_dropdown = dropdown_menu.DropdownMenu.init(allocator),
    };
    defer component.destroy(renderer);
    component.parseDiffOutput(diff.items);
    const row_count = component.display_rows.items.len;
    try std.testing.expect(row_count > 1000);

    // A 600 px window shows a few dozen rows; building the other ~1000 up
    // front is what made large diffs slow to open.
    DiffOverlayComponent.renderFn(component, &host, renderer, &assets);
    try std.testing.expect(component.lineBuilt(0));
    try std.testing.expect(component.builtLineCount() < 100);

    component.overlay.scroll_offset = component.overlay.max_scroll;
    DiffOverlayComponent.renderFn(component, &host, renderer, &assets);
    try std.testing.expect(component.lineBuilt(row_count - 1));
    try std.testing.expect(component.builtLineCount() < 200);
}

fn initTestRepo(allocator: std.mem.Allocator, dir: []const u8) !void {
    const result = try proc.run(allocator, std.testing.io, .{ .argv = &.{ "git", "init", "--quiet" }, .cwd = dir });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqual(proc.Term{ .exited = 0 }, result.term);
}

fn deinitTestOverlay(component: *DiffOverlayComponent) void {
    component.clearContent();
    component.agent_dropdown.deinit();
    component.display_rows.deinit(component.allocator);
}

test "a diff that cannot be shown leaves the open diff untouched" {
    const allocator = std.testing.allocator;
    var dirty = std.testing.tmpDir(.{});
    defer dirty.cleanup();
    var clean = std.testing.tmpDir(.{});
    defer clean.cleanup();
    const dirty_path = try dirty.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dirty_path);
    const clean_path = try clean.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(clean_path);
    try initTestRepo(allocator, dirty_path);
    try initTestRepo(allocator, clean_path);
    try dirty.dir.writeFile(std.testing.io, .{ .sub_path = "new.txt", .data = "hello\n" });

    var component = DiffOverlayComponent{
        .allocator = allocator,
        .io = std.testing.io,
        .agent_dropdown = dropdown_menu.DropdownMenu.init(allocator),
    };
    defer deinitTestOverlay(&component);

    try std.testing.expectEqual(DiffOverlayComponent.ShowResult.opened, component.show(dirty_path, 0));
    try std.testing.expect(component.isShown());
    const shown_rows = component.display_rows.items.len;
    try std.testing.expect(shown_rows > 0);
    try std.testing.expect(component.files.items.len == 1);

    try std.testing.expectEqual(DiffOverlayComponent.ShowResult.clean, component.show(clean_path, 10));
    try std.testing.expectEqual(DiffOverlayComponent.ShowResult.not_a_repo, component.show(null, 10));

    try std.testing.expect(component.isShown());
    try std.testing.expectEqual(shown_rows, component.display_rows.items.len);
    try std.testing.expect(component.files.items.len == 1);
    try std.testing.expectEqualStrings(dirty_path, component.last_repo_root.?);
}

test "a diff that cannot be shown does not open a closed overlay" {
    const allocator = std.testing.allocator;
    var clean = std.testing.tmpDir(.{});
    defer clean.cleanup();
    const clean_path = try clean.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(clean_path);
    try initTestRepo(allocator, clean_path);

    var component = DiffOverlayComponent{
        .allocator = allocator,
        .io = std.testing.io,
        .agent_dropdown = dropdown_menu.DropdownMenu.init(allocator),
    };
    defer deinitTestOverlay(&component);

    try std.testing.expectEqual(DiffOverlayComponent.ShowResult.clean, component.show(clean_path, 0));
    try std.testing.expect(!component.isShown());
    try std.testing.expectEqual(DiffOverlayComponent.ShowResult.not_a_repo, component.show(null, 0));
    try std.testing.expect(!component.isShown());
}

test "document review edits and batches source ranges in the originating session" {
    const allocator = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "plan.md", .data = "# Plan\n\nFirst long paragraph to wrap\nover more than one line.\n\nLast thought." });
    const path = try dir.dir.realPathFileAlloc(std.testing.io, "plan.md", allocator);
    defer allocator.free(path);
    var component = DiffOverlayComponent{
        .allocator = allocator,
        .io = std.testing.io,
        .agent_dropdown = dropdown_menu.DropdownMenu.init(allocator),
        .wrap_cols = 20,
    };
    defer deinitTestOverlay(&component);
    try std.testing.expectError(error.NotRegularFile, component.showDocument("/dev/null", 42, 0));
    try component.showDocument(path, 42, 0);
    const row = component.documentCommentRow(3) orelse return error.MissingParagraph;
    component.openCommentForRow(row, 1);
    try std.testing.expect(component.editing.?.input.insert(allocator, "First note", 1));
    component.submitComment(2);
    try std.testing.expectError(error.ReviewInProgress, component.showDocument(path, 99, 2));
    component.wrap_cols = 120;
    component.rebuildDisplayRows();
    component.resolveCommentPositions();
    const reflowed = component.documentCommentRow(3) orelse return error.MissingParagraph;
    try std.testing.expect(reflowed < row);
    try std.testing.expectEqual(reflowed, component.comments.items[0].display_row_index.?);
    component.openCommentForRow(reflowed, 3);
    try std.testing.expectEqualStrings("First note", component.editing.?.input.text());
    const editor = if (component.editing) |*ed| ed else return error.MissingEditor;
    editor.input.clear();
    try std.testing.expect(component.editing.?.input.insert(allocator, "Clarify this.\nAdd an example.", 3));
    component.submitComment(4);
    component.openCommentForRow(component.documentCommentRow(6) orelse return error.MissingParagraph, 5);
    try std.testing.expect(component.editing.?.input.insert(allocator, "Good.", 5));
    component.submitComment(6);
    const feedback = component.formatCommentsForAgent() orelse return error.MissingFeedback;
    defer allocator.free(feedback);
    const expected = try allocator.print("{s}:3-4: Clarify this.\nAdd an example.\n\n{s}:6: Good.\n", .{ path, path });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, feedback);

    var host = testUiHost();
    host.focused_session = 1;
    component.overlay.animation_state = .open;
    const send_button = DiffOverlayComponent.sendButtonRect(&host, FullscreenOverlay.overlayRect(&host));
    var click = std.mem.zeroes(c.SDL_Event);
    click.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    click.button.button = c.SDL_BUTTON_LEFT;
    click.button.x = @floatFromInt(send_button.x + 1);
    click.button.y = @floatFromInt(send_button.y + 1);
    var actions = types.UiActionQueue.init(allocator);
    defer actions.deinit();
    try std.testing.expect(DiffOverlayComponent.handleEventFn(&component, &host, &click, &actions));
    try std.testing.expectEqual(@as(usize, 42), actions.pop().?.SendDocumentReview);

    const review_id = component.document_review_id;
    component.document_send_pending = true;
    try std.testing.expect(DiffOverlayComponent.handleEventFn(&component, &host, &click, &actions));
    try std.testing.expect(actions.pop() == null);
    component.finishReviewSend(review_id, false, 6);
    try std.testing.expect(component.canSendReview(review_id));
    try std.testing.expect(component.hasUnsentComments());
    component.document_send_pending = true;
    component.finishReviewSend(review_id + 1, true, 7);
    try std.testing.expect(component.isShown());
    component.finishReviewSend(review_id, true, 8);
    try std.testing.expect(!component.isShown());
}

test "a document notification preserves an unfinished git diff comment" {
    const allocator = std.testing.allocator;
    var component = DiffOverlayComponent{
        .allocator = allocator,
        .io = std.testing.io,
        .overlay = .{ .visible = true, .animation_state = .open },
        .agent_dropdown = dropdown_menu.DropdownMenu.init(allocator),
        .editing = .{
            .target_display_row = 0,
            .key = .{ .file_path = try allocator.dupe(u8, "existing.zig"), .line_number = 9 },
            .input = newCommentInput(),
            .existing_index = null,
        },
    };
    defer deinitTestOverlay(&component);
    try std.testing.expect(component.editing.?.input.insert(allocator, "Unsaved draft", 0));
    try std.testing.expectError(error.ReviewInProgress, component.showDocument("/another.md", 7, 0));
    try std.testing.expectEqualStrings("Unsaved draft", component.editing.?.input.text());
}
