const material = @import("../../gfx/material.zig");
const std = @import("std");
const c = @import("../../c.zig");
const dpi = @import("../../dpi.zig");
const geom = @import("../../geom.zig");
const types = @import("../types.zig");
const UiComponent = @import("../component.zig").UiComponent;
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;
const TextInput = @import("../text_edit.zig").TextInput;
const singleLine = @import("../text_edit.zig").isSingleLineChar;
const DropdownMenu = @import("dropdown_menu.zig").DropdownMenu;
const GlyphBadge = @import("glyph_badge.zig").GlyphBadge;
const search_utils = @import("search_utils.zig");
const modal_frame = @import("modal_frame.zig");
const log = std.log.scoped(.picker);

pub const Picker = struct {
    allocator: std.mem.Allocator,
    // These labels are borrowed from the pending request until hide().
    labels: []const []const u8 = &.{},
    matches: std.ArrayList(usize) = .empty,
    cursor: usize = 0,
    hovered: ?usize = null,
    animations_enabled: bool = true,
    opened_at: i64 = 0,
    search_textures: search_utils.SearchTextures = .{},
    search: TextInput = .{ .accepts = singleLine, .max_len = 512 },
    title: GlyphBadge = .{ .text = "", .emoji_aware = true },
    menu: DropdownMenu,
    frame: FirstFrameGuard = .{},
    submitted: bool = false,
    escape_pressed: bool = false,
    const max_rows = 8;

    pub fn init(allocator: std.mem.Allocator) Picker {
        return .{ .allocator = allocator, .menu = DropdownMenu.init(allocator) };
    }

    pub fn component(self: *Picker) UiComponent {
        return .{ .ptr = self, .vtable = &.{ .handleEvent = handle, .render = render, .hitTest = hit, .wantsFrame = wantsFrame }, .z_index = 1900 };
    }

    pub fn deinit(self: *Picker) void {
        self.hide();
        self.menu.deinit();
        self.search_textures.deinit(self.allocator);
        self.search.deinit(self.allocator);
        self.matches.deinit(self.allocator);
    }

    pub fn show(self: *Picker, prompt: [:0]const u8, labels: []const []const u8, now: i64) !void {
        try self.matches.ensureTotalCapacity(self.allocator, labels.len);
        self.labels = labels;
        self.title.text = prompt;
        self.opened_at = now;
        self.search.touch(now);
        self.filter();
        self.frame.markTransition();
    }

    pub fn hide(self: *Picker) void {
        self.labels = &.{};
        self.title.deinit();
        self.title.text = "";
        self.menu.close();
        self.search.clear();
        self.matches.clearRetainingCapacity();
        self.submitted = false;
        self.frame.markTransition();
    }

    fn filter(self: *Picker) void {
        self.cursor = 0;
        self.hovered = null;
        self.matches.clearRetainingCapacity();
        const q = std.mem.trim(u8, self.search.text(), " \t");
        for (self.labels, 0..) |label, i| {
            if (q.len == 0 or search_utils.findCaseInsensitive(label, q, 0) != null)
                self.matches.appendAssumeCapacity(i);
        }
    }

    fn move(self: *Picker, delta: isize) void {
        self.hovered = null;
        if (self.matches.items.len == 0) return;
        self.cursor = @intCast(@mod(@as(isize, @intCast(self.cursor)) + delta, @as(isize, @intCast(self.matches.items.len))));
    }

    const Layout = struct {
        panel: geom.Rect,
        title: geom.Rect,
        search: geom.Rect,
        list: geom.Rect,
        row_h: c_int,
        count: usize,
        start: usize,
    };

    fn layout(self: *const Picker, host: *const types.UiHost) Layout {
        const pad = dpi.scale(16, host.ui_scale);
        const gap = dpi.scale(8, host.ui_scale);
        const row = @max(1, dpi.scale(32, host.ui_scale));
        const count = @min(self.matches.items.len, max_rows, @as(usize, @intCast(@max(1, @divFloor(host.window_h - 4 * pad, row) - 2))));
        const w = @max(1, @min(host.window_w, dpi.scale(520, host.ui_scale)));
        const h = 2 * (pad + gap) + (2 + @as(c_int, @intCast(count))) * row;
        const easing = @import("../../anim/easing.zig");
        const entrance = if (self.animations_enabled) easing.progress(host.now_ms - self.opened_at, easing.popover_ms) else 1;
        const offset = dpi.scale(10, host.ui_scale) - dpi.scale(10, host.ui_scale * entrance);
        const panel = geom.Rect{ .x = @divFloor(host.window_w - w, 2), .y = @max(0, @divFloor(host.window_h - h, 2)) + offset, .w = w, .h = h };
        const title = geom.Rect{ .x = panel.x + pad, .y = panel.y + pad, .w = @max(1, w - 2 * pad), .h = row };
        const search = geom.Rect{ .x = title.x, .y = title.y + row + gap, .w = title.w, .h = row };
        return .{ .panel = panel, .title = title, .search = search, .list = .{ .x = title.x, .y = search.y + row + gap, .w = title.w, .h = @as(c_int, @intCast(count)) * row }, .count = count, .row_h = row, .start = (self.cursor + 1) -| count };
    }

    fn submit(self: *Picker, actions: *types.UiActionQueue, index: ?usize) void {
        actions.append(.{ .FinishPicker = index }) catch |err| {
            log.warn("failed to queue picker answer: {}", .{err});
            return;
        };
        self.submitted = true;
    }

    fn handle(ptr: *anyopaque, host: *const types.UiHost, e: *const c.SDL_Event, actions: *types.UiActionQueue) bool {
        const self: *Picker = @ptrCast(@alignCast(ptr));
        if (e.type == c.SDL_EVENT_KEY_UP and e.key.key == c.SDLK_ESCAPE and self.escape_pressed) {
            self.escape_pressed = false;
            return true;
        }
        if (self.labels.len == 0) return false;
        switch (e.type) {
            c.SDL_EVENT_KEY_DOWN => {
                if (self.submitted) return true;
                const key = e.key.key;
                if (key == c.SDLK_Q and e.key.mod & c.SDL_KMOD_GUI != 0) return false;
                if (modal_frame.isDismissKey(key, e.key.mod)) {
                    self.escape_pressed = key == c.SDLK_ESCAPE;
                    self.submit(actions, null);
                } else if (key == c.SDLK_RETURN or key == c.SDLK_KP_ENTER) {
                    if (self.matches.items.len > 0) self.submit(actions, self.matches.items[self.cursor]);
                } else if (key == c.SDLK_DOWN or key == c.SDLK_UP) {
                    self.move(if (key == c.SDLK_DOWN) 1 else -1);
                } else {
                    const edit = self.search.handleKey(self.allocator, key, e.key.mod, host.now_ms);
                    if (edit.text_changed) self.filter();
                }
            },
            c.SDL_EVENT_TEXT_INPUT => {
                if (!self.submitted and self.search.insert(self.allocator, std.mem.span(e.text.text), host.now_ms)) self.filter();
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (self.submitted) return true;
                const l = self.layout(host);
                const x: c_int = @intFromFloat(e.button.x);
                const y: c_int = @intFromFloat(e.button.y);
                if (geom.containsPoint(l.list, x, y)) {
                    const i: usize = @intCast(@divFloor(y - l.list.y, l.row_h));
                    self.submit(actions, self.matches.items[l.start + i]);
                } else if (!geom.containsPoint(l.panel, x, y)) self.submit(actions, null);
            },
            c.SDL_EVENT_MOUSE_WHEEL => if (e.wheel.y != 0 and !self.submitted) self.move(if (e.wheel.y < 0) 1 else -1),
            c.SDL_EVENT_MOUSE_MOTION => {
                const l = self.layout(host);
                const x: c_int = @intFromFloat(e.motion.x);
                const y: c_int = @intFromFloat(e.motion.y);
                self.hovered = if (geom.containsPoint(l.list, x, y)) @intCast(@divFloor(y - l.list.y, l.row_h)) else null;
            },
            c.SDL_EVENT_KEY_UP, c.SDL_EVENT_MOUSE_BUTTON_UP => {},
            else => return false,
        }
        self.frame.markTransition();
        return true;
    }

    fn hit(ptr: *anyopaque, _: *const types.UiHost, _: c_int, _: c_int) bool {
        const self: *Picker = @ptrCast(@alignCast(ptr));
        return self.labels.len != 0;
    }

    fn wantsFrame(ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *Picker = @ptrCast(@alignCast(ptr));
        return self.frame.wantsFrame() or (self.labels.len != 0 and host.window_focused);
    }

    fn render(ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *Picker = @ptrCast(@alignCast(ptr));
        self.frame.markDrawn();
        if (self.labels.len == 0) return;
        const cache = assets.font_cache orelse return;
        const l = self.layout(host);
        modal_frame.renderScrimAndPanel(renderer, host, l.panel, dpi.scale(material.Radius.panel, host.ui_scale));
        const had_clip = c.SDL_RenderClipEnabled(renderer);
        var previous: c.SDL_Rect = undefined;
        _ = c.SDL_GetRenderClipRect(renderer, &previous);
        _ = c.SDL_SetRenderClipRect(renderer, &.{ .x = l.title.x, .y = l.panel.y, .w = l.title.w, .h = l.panel.h });
        defer _ = c.SDL_SetRenderClipRect(renderer, if (had_clip) &previous else null);
        self.title.render(self.allocator, renderer, l.title, host.ui_scale, assets, host.theme);
        search_utils.renderSearchBar(&self.search_textures, self.allocator, renderer, host, l.search, cache, &self.search, self.matches.items.len, self.cursor) catch |err| {
            log.warn("failed to render picker search: {}", .{err});
        };
        if (l.count == 0) return;
        var rows: [max_rows][]const u8 = undefined;
        for (self.matches.items[l.start..][0..l.count], 0..) |i, j| rows[j] = self.labels[i];
        self.menu.open = true;
        self.menu.active = self.cursor - l.start;
        self.menu.render(renderer, cache, l.list, l.row_h, rows[0..l.count], .{
            .font_size = dpi.scale(15, host.ui_scale),
            .radius = dpi.scale(material.Radius.field, host.ui_scale),
            .bg = material.mix(host.theme.selection, host.theme.background, 0.3),
            .border = host.theme.selection,
            .highlight = host.theme.accent,
            .hovered = self.hovered,
            .text = host.theme.foreground,
            .text_inset_x = dpi.scale(8, host.ui_scale),
            .fade = 1,
        }) catch |err| log.warn("failed to render picker choices: {}", .{err});
    }
};

test "filter and navigation return source indices independent of labels" {
    var p = Picker.init(std.testing.allocator);
    defer p.deinit();
    try p.show("Pick", &.{ "one", "Same Label", "Same Label" }, 0);
    try std.testing.expect(p.search.insert(p.allocator, "same", 1));
    p.filter();
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, p.matches.items);
    p.move(-1);
    try std.testing.expectEqual(@as(usize, 2), p.matches.items[p.cursor]);
}

test "Return selects the original row and Escape cancels an empty search" {
    const allocator = std.testing.allocator;
    var picker = Picker.init(allocator);
    defer picker.deinit();
    var actions = types.UiActionQueue.init(allocator);
    defer actions.deinit();
    const host: types.UiHost = .{
        .now_ms = 1,
        .window_w = 800,
        .window_h = 600,
        .window_focused = true,
        .ui_scale = 1,
        .grid_cols = 1,
        .grid_rows = 1,
        .cell_w = 8,
        .cell_h = 16,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Full,
        .focused_session = 0,
        .focused_cwd = null,
        .focused_has_foreground_process = true,
        .sessions = &.{},
        .theme = undefined,
    };
    var key = std.mem.zeroes(c.SDL_Event);
    key.type = c.SDL_EVENT_KEY_DOWN;
    key.key.key = c.SDLK_RETURN;
    try picker.show("Pick", &.{ "First", "Second" }, host.now_ms);
    picker.frame.markDrawn();
    try std.testing.expect(Picker.wantsFrame(&picker, &host));
    var unfocused = host;
    unfocused.window_focused = false;
    try std.testing.expect(!Picker.wantsFrame(&picker, &unfocused));
    const input_text: [:0]const u8 = "Second";
    var input = std.mem.zeroes(c.SDL_Event);
    input.type = c.SDL_EVENT_TEXT_INPUT;
    input.text.text = input_text.ptr;
    try std.testing.expect(Picker.handle(&picker, &host, &input, &actions));
    try std.testing.expect(Picker.handle(&picker, &host, &key, &actions));
    try std.testing.expectEqual(@as(?usize, 1), actions.pop().?.FinishPicker);
    picker.hide();
    try picker.show("Pick again", &.{"First"}, host.now_ms);
    try std.testing.expect(Picker.handle(&picker, &host, &input, &actions));
    try std.testing.expect(Picker.handle(&picker, &host, &key, &actions));
    try std.testing.expect(actions.pop() == null);
    key.key.key = c.SDLK_ESCAPE;
    try std.testing.expect(Picker.handle(&picker, &host, &key, &actions));
    try std.testing.expectEqual(@as(?usize, null), actions.pop().?.FinishPicker);
}

test "hover keeps a scrolled picker stable and clicks follow the moving panel" {
    var picker = Picker.init(std.testing.allocator);
    defer picker.deinit();
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();
    var host: types.UiHost = undefined;
    host.now_ms = 20;
    host.window_w = 800;
    host.window_h = 600;
    host.ui_scale = 2;
    try picker.show("Select", &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9" }, 20);
    picker.move(-1);
    const initial = picker.layout(&host);
    try std.testing.expect(initial.start > 0);
    picker.animations_enabled = false;
    const settled = picker.layout(&host);
    try std.testing.expect(settled.list.y < initial.list.y);
    picker.animations_enabled = true;
    var event = std.mem.zeroes(c.SDL_Event);
    event.type = c.SDL_EVENT_MOUSE_MOTION;
    event.motion.x = @floatFromInt(initial.list.x + 2);
    event.motion.y = @floatFromInt(initial.list.y + initial.row_h - 1);
    try std.testing.expect(Picker.handle(&picker, &host, &event, &actions));
    try std.testing.expectEqual(@as(?usize, 0), picker.hovered);
    try std.testing.expectEqual(initial.start, picker.layout(&host).start);
    try std.testing.expectEqual(@as(usize, 8), picker.cursor);
    event.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    event.button.x = @floatFromInt(initial.list.x + 2);
    event.button.y = @floatFromInt(initial.list.y + initial.row_h - 1);
    try std.testing.expect(Picker.handle(&picker, &host, &event, &actions));
    try std.testing.expectEqual(@as(?usize, initial.start), actions.pop().?.FinishPicker);
}
