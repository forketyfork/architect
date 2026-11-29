const std = @import("std");
const c = @import("../../c.zig");
const types = @import("../types.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;
const UiComponent = @import("../component.zig").UiComponent;
const font_cache = @import("../../font_cache.zig");
const text_render = @import("../text_render.zig");
const utf8_text = @import("../utf8_text.zig");

const log = std.log.scoped(.toast);

const Segment = struct { start: usize, end: usize };

const FontMeasurer = struct {
    font: *c.TTF_Font,

    /// Bytes of `text` that fit in `max_width` pixels, always ending at a character boundary.
    fn fit(self: FontMeasurer, text: []const u8, max_width: c_int) usize {
        var width: c_int = 0;
        var length: usize = 0;
        if (!c.TTF_MeasureString(self.font, text.ptr, text.len, max_width, &width, &length)) return 0;
        return length;
    }
};

/// Splits one line of text into segments no wider than `max_width`, breaking
/// at spaces where possible. A character wider than the limit still gets a
/// segment of its own. Returns the segment count, at most `out.len`.
fn wrapLine(measurer: anytype, line: []const u8, max_width: c_int, out: []Segment) usize {
    if (out.len == 0) return 0;
    if (line.len == 0) {
        out[0] = .{ .start = 0, .end = 0 };
        return 1;
    }

    var count: usize = 0;
    var start: usize = 0;
    while (start < line.len and count < out.len) {
        const rest = line[start..];
        var fit = measurer.fit(rest, max_width);
        if (fit == 0) fit = utf8_text.decodeAt(rest, 0).len;
        if (fit >= rest.len) {
            out[count] = .{ .start = start, .end = line.len };
            count += 1;
            break;
        }

        var end = start + fit;
        var next = end;
        if (rest[fit] == ' ') {
            next = end + 1;
        } else if (std.mem.lastIndexOfScalar(u8, rest[0..fit], ' ')) |space| {
            if (space > 0) {
                end = start + space;
                next = end + 1;
            }
        }
        out[count] = .{ .start = start, .end = end };
        count += 1;
        start = next;
        while (start < line.len and line[start] == ' ') start += 1;
    }
    return count;
}

pub const ToastComponent = struct {
    allocator: std.mem.Allocator,
    start_time: i64 = 0,
    active: bool = false,
    first_frame: FirstFrameGuard = .{},

    message: [256]u8 = undefined,
    message_len: usize = 0,

    font_generation: u64 = 0,
    lines: [max_toast_lines]?text_render.TextTex = [_]?text_render.TextTex{null} ** max_toast_lines,
    line_count: usize = 0,
    box_w: c_int = 0,
    box_h: c_int = 0,
    /// Window width the lines were wrapped for.
    wrap_window_w: c_int = 0,
    dirty: bool = true,

    const notification_font_size: c_int = 36;
    const notification_duration_ms: i64 = 2500;
    const notification_fade_start_ms: i64 = 1500;
    const notification_bg_max_alpha: u8 = 200;
    const notification_border_max_alpha: u8 = 180;
    const max_toast_lines: usize = 16;
    /// Space kept free on each side of the toast box, beyond its padding.
    const window_margin: c_int = 20;
    const box_padding: c_int = 20;

    pub fn init(allocator: std.mem.Allocator) !*ToastComponent {
        const comp = try allocator.create(ToastComponent);
        comp.* = .{ .allocator = allocator };
        return comp;
    }

    pub fn asComponent(self: *ToastComponent) UiComponent {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .z_index = 900,
        };
    }

    pub fn show(self: *ToastComponent, message: []const u8, now: i64) void {
        const len = utf8_text.truncatedLen(message, self.message.len - 1);
        @memcpy(self.message[0..len], message[0..len]);
        self.message[len] = 0;
        self.message_len = len;
        self.start_time = now;
        self.active = true;
        self.dirty = true;
        self.first_frame.markTransition();
    }

    pub fn destroy(self: *ToastComponent, renderer: *c.SDL_Renderer) void {
        self.destroyLines();
        self.allocator.destroy(self);
        _ = renderer;
    }

    fn handleEvent(_: *anyopaque, _: *const types.UiHost, _: *const c.SDL_Event, _: *types.UiActionQueue) bool {
        return false;
    }

    fn update(self_ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *ToastComponent = @ptrCast(@alignCast(self_ptr));
        if (self.active and !self.isVisible(host.now_ms)) {
            self.active = false;
            // The last presented frame still shows the fading toast.
            self.first_frame.markTransition();
        }
    }

    fn wantsFrame(self_ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *ToastComponent = @ptrCast(@alignCast(self_ptr));
        return self.first_frame.wantsFrame() or self.isVisible(host.now_ms);
    }

    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *ToastComponent = @ptrCast(@alignCast(self_ptr));
        self.first_frame.markDrawn();
        if (!self.isVisible(host.now_ms)) return;

        const alpha = self.getAlpha(host.now_ms);
        if (alpha == 0) return;

        const cache = assets.font_cache orelse return;
        if (self.font_generation != cache.generation) {
            self.font_generation = cache.generation;
            self.dirty = true;
        }
        if (self.wrap_window_w != host.window_w) {
            self.wrap_window_w = host.window_w;
            self.dirty = true;
        }
        self.ensureLines(renderer, cache, host.theme, host.window_w) catch |err| {
            log.warn("failed to render toast: {}", .{err});
            return;
        };

        const padding: c_int = 30;
        const x = @divFloor(host.window_w - self.box_w, 2);
        const y = padding;

        const bg_rect = c.SDL_FRect{
            .x = @as(f32, @floatFromInt(x - box_padding)),
            .y = @as(f32, @floatFromInt(y - box_padding)),
            .w = @as(f32, @floatFromInt(self.box_w + box_padding * 2)),
            .h = @as(f32, @floatFromInt(self.box_h + box_padding * 2)),
        };

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
        const bg_alpha = @min(alpha, notification_bg_max_alpha);
        const sel = host.theme.selection;
        _ = c.SDL_SetRenderDrawColor(renderer, sel.r, sel.g, sel.b, bg_alpha);
        _ = c.SDL_RenderFillRect(renderer, &bg_rect);

        const border_alpha = @min(alpha, notification_border_max_alpha);
        const acc = host.theme.accent;
        _ = c.SDL_SetRenderDrawColor(renderer, acc.r, acc.g, acc.b, border_alpha);
        _ = c.SDL_RenderRect(renderer, &bg_rect);

        var line_y = y;
        for (self.lines[0..self.line_count]) |line_opt| {
            const line = line_opt orelse continue;
            _ = c.SDL_SetTextureAlphaMod(line.tex, alpha);
            _ = c.SDL_RenderTexture(renderer, line.tex, null, &c.SDL_FRect{
                .x = @floatFromInt(x),
                .y = @floatFromInt(line_y),
                .w = @floatFromInt(line.w),
                .h = @floatFromInt(line.h),
            });
            line_y += line.h;
        }
    }

    fn destroyLines(self: *ToastComponent) void {
        for (&self.lines) |*line| {
            if (line.*) |rendered| c.SDL_DestroyTexture(rendered.tex);
            line.* = null;
        }
        self.line_count = 0;
    }

    /// Lays the message out as lines no wider than the window, one texture
    /// per line. The message is external text, so it goes through the
    /// emoji-aware renderer.
    fn ensureLines(
        self: *ToastComponent,
        renderer: *c.SDL_Renderer,
        cache: *font_cache.FontCache,
        theme: *const @import("../../colors.zig").Theme,
        window_w: c_int,
    ) !void {
        if (!self.active) return;
        if (!self.dirty and self.line_count > 0) return;

        const fonts = try cache.get(notification_font_size);
        const line_fonts = text_render.LineFonts{ .text = fonts.regular, .emoji = fonts.emoji };
        const fg = theme.foreground;
        const fg_color = c.SDL_Color{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 255 };
        const max_width = @max(1, window_w - 2 * (window_margin + box_padding));
        const blank_height = c.TTF_GetFontHeight(fonts.regular);

        self.destroyLines();
        self.dirty = false;
        self.box_w = 0;
        self.box_h = 0;

        const message = self.message[0..self.message_len];
        const measurer = FontMeasurer{ .font = fonts.regular };
        var paragraphs = std.mem.splitScalar(u8, message, '\n');
        while (paragraphs.next()) |paragraph| {
            var segments: [max_toast_lines]Segment = undefined;
            const segment_count = wrapLine(measurer, paragraph, max_width, &segments);
            for (segments[0..segment_count]) |segment| {
                if (self.line_count == max_toast_lines) return;
                const text = paragraph[segment.start..segment.end];
                const rendered: ?text_render.TextTex = if (text.len == 0)
                    null
                else
                    text_render.makeTextTexture(self.allocator, renderer, line_fonts, text, fg_color) catch |err| blk: {
                        log.warn("failed to render a toast line: {}", .{err});
                        break :blk null;
                    };
                self.lines[self.line_count] = rendered;
                self.line_count += 1;
                self.box_w = @max(self.box_w, if (rendered) |line| line.w else 0);
                self.box_h += if (rendered) |line| line.h else blank_height;
            }
        }
    }

    fn isVisible(self: *const ToastComponent, now: i64) bool {
        if (!self.active) return false;
        const elapsed = now - self.start_time;
        return elapsed < notification_duration_ms;
    }

    fn getAlpha(self: *const ToastComponent, now: i64) u8 {
        if (!self.isVisible(now)) return 0;
        const elapsed = now - self.start_time;
        if (elapsed < notification_fade_start_ms) {
            return 255;
        }
        const fade_progress = @as(f32, @floatFromInt(elapsed - notification_fade_start_ms)) /
            @as(f32, @floatFromInt(notification_duration_ms - notification_fade_start_ms));
        const eased_progress = fade_progress * fade_progress * (3.0 - 2.0 * fade_progress);
        const alpha = 255.0 * (1.0 - eased_progress);
        return @intFromFloat(@max(0, @min(255, alpha)));
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        const self: *ToastComponent = @ptrCast(@alignCast(self_ptr));
        self.destroy(renderer);
    }

    const vtable = UiComponent.VTable{
        .handleEvent = handleEvent,
        .update = update,
        .render = render,
        .deinit = deinitComp,
        .wantsFrame = wantsFrame,
    };
};

test "expired toast demands one frame to erase its last drawn state" {
    var component = ToastComponent{ .allocator = std.testing.allocator };
    var host: types.UiHost = undefined;
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();

    component.show("done", 0);
    component.first_frame.markDrawn();

    host.now_ms = ToastComponent.notification_duration_ms;
    ToastComponent.update(&component, &host, &actions);
    try std.testing.expect(!component.active);
    try std.testing.expect(ToastComponent.wantsFrame(&component, &host));

    component.first_frame.markDrawn();
    try std.testing.expect(!ToastComponent.wantsFrame(&component, &host));
}

/// Ten pixels per codepoint, so wrapping can be tested without a font.
const FixedWidthMeasurer = struct {
    fn fit(_: FixedWidthMeasurer, text: []const u8, max_width: c_int) usize {
        return utf8_text.prefixLen(text, @intCast(@divFloor(max_width, 10)));
    }
};

fn expectWrapped(line: []const u8, max_width: c_int, expected: []const []const u8) !void {
    var segments: [16]Segment = undefined;
    const count = wrapLine(FixedWidthMeasurer{}, line, max_width, &segments);
    try std.testing.expectEqual(expected.len, count);
    for (expected, segments[0..count]) |want, segment| {
        try std.testing.expectEqualStrings(want, line[segment.start..segment.end]);
    }
}

test "wrapLine breaks at spaces and cuts words that exceed the width" {
    try expectWrapped("short", 100, &.{"short"});
    try expectWrapped("", 100, &.{""});
    try expectWrapped("one two three four", 100, &.{ "one two", "three four" });
    try expectWrapped("abcdefghijklmnopqrstuvwxyz", 100, &.{ "abcdefghij", "klmnopqrst", "uvwxyz" });
    // A space right at the limit is the break; spaces around it are dropped.
    try expectWrapped("abcdefghij   klm", 100, &.{ "abcdefghij", "klm" });
}

test "wrapLine never splits a UTF-8 sequence and bounds the segment count" {
    try expectWrapped("caf\u{e9}s caf\u{e9}s caf\u{e9}s", 60, &.{ "caf\u{e9}s", "caf\u{e9}s", "caf\u{e9}s" });
    try expectWrapped("\u{1f600}\u{1f600}\u{1f600}\u{1f600}", 20, &.{ "\u{1f600}\u{1f600}", "\u{1f600}\u{1f600}" });

    var segments: [2]Segment = undefined;
    try std.testing.expectEqual(@as(usize, 2), wrapLine(FixedWidthMeasurer{}, "a b c d e f g h", 10, &segments));
    // A window narrower than one character still makes progress.
    try expectWrapped("abc", 5, &.{ "a", "b", "c" });
}
