const material = @import("../../gfx/material.zig");
const std = @import("std");
const c = @import("../../c.zig");
const font_mod = @import("../../font.zig");
const types = @import("../types.zig");
const UiComponent = @import("../component.zig").UiComponent;
const dpi = @import("../../dpi.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;

const log = std.log.scoped(.hotkey_indicator);

pub const HotkeyIndicatorComponent = struct {
    allocator: std.mem.Allocator,
    font: *font_mod.Font,
    first_frame: FirstFrameGuard = .{},

    active: bool = false,
    start_ms: i64 = 0,

    label: [32]u8 = undefined,
    label_len: usize = 0,

    const indicator_margin: c_int = 40;
    const indicator_radius: c_int = 30;
    const display_duration_ms: i64 = 400;
    const fade_start_ms: i64 = 200;

    pub fn init(allocator: std.mem.Allocator, font: *font_mod.Font) !*HotkeyIndicatorComponent {
        const comp = try allocator.create(HotkeyIndicatorComponent);
        comp.* = .{ .allocator = allocator, .font = font };
        return comp;
    }

    pub fn asComponent(self: *HotkeyIndicatorComponent) UiComponent {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .z_index = 800,
        };
    }

    pub fn destroy(self: *HotkeyIndicatorComponent, renderer: *c.SDL_Renderer) void {
        _ = renderer;
        self.allocator.destroy(self);
    }

    pub fn show(self: *HotkeyIndicatorComponent, label: []const u8, now_ms: i64) void {
        const len = @min(label.len, self.label.len);
        @memcpy(self.label[0..len], label[0..len]);
        self.label_len = len;
        self.start_ms = now_ms;
        self.active = true;
        self.first_frame.markTransition();
    }

    fn handleEvent(_: *anyopaque, _: *const types.UiHost, _: *const c.SDL_Event, _: *types.UiActionQueue) bool {
        return false;
    }

    fn update(self_ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *HotkeyIndicatorComponent = @ptrCast(@alignCast(self_ptr));
        if (!self.active) return;

        const elapsed = host.now_ms - self.start_ms;
        if (elapsed >= display_duration_ms) {
            self.active = false;
            // The last presented frame still shows the indicator; without one
            // more frame it stays on screen until something else repaints.
            self.first_frame.markTransition();
        }
    }

    fn wantsFrame(self_ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *HotkeyIndicatorComponent = @ptrCast(@alignCast(self_ptr));
        if (self.first_frame.wantsFrame()) return true;
        if (!self.active) return false;
        const elapsed = host.now_ms - self.start_ms;
        return elapsed < display_duration_ms;
    }

    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, _: *types.UiAssets) void {
        const self: *HotkeyIndicatorComponent = @ptrCast(@alignCast(self_ptr));
        self.first_frame.markDrawn();
        if (!self.active) return;

        const elapsed = host.now_ms - self.start_ms;
        if (elapsed >= display_duration_ms) return;

        const alpha = self.getAlpha(host.now_ms);
        if (alpha == 0) return;

        const margin = dpi.scale(indicator_margin, host.ui_scale);
        const radius = dpi.scale(indicator_radius, host.ui_scale);
        const center_offset = dpi.scale(10, host.ui_scale);
        const center_x = margin + radius + center_offset;
        const center_y = margin + radius + center_offset;

        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

        const bounds = @import("../../geom.zig").Rect{ .x = center_x - radius, .y = center_y - radius, .w = radius * 2, .h = radius * 2 };
        const opacity = @as(f32, @floatFromInt(alpha)) / 255;
        material.panel(renderer, bounds, radius, host.theme.selection, host.ui_scale, opacity);
        material.rim(renderer, bounds, radius, dpi.scale(2, host.ui_scale), host.theme.accent, material.mix(host.theme.accent, host.theme.selection, 0.5), opacity);
        const text_color = material.alpha(host.theme.foreground, alpha);
        const label_slice = self.label[0..self.label_len];

        // Count display width (codepoints, handles multi-byte UTF-8)
        const display_width = countCodepoints(label_slice);

        const text_width = self.font.cell_width * @as(c_int, @intCast(display_width));
        const text_height = self.font.cell_height;

        var x = center_x - @divFloor(text_width, 2);
        const y = center_y - @divFloor(text_height, 2);

        var idx: usize = 0;
        while (idx < label_slice.len) {
            const first_byte = label_slice[idx];
            const seq_len = std.unicode.utf8ByteSequenceLength(first_byte) catch |err| blk: {
                log.warn("invalid UTF-8 sequence length: {}", .{err});
                break :blk 1;
            };
            const end = @min(idx + seq_len, label_slice.len);
            const cp_slice = label_slice[idx..end];
            const codepoint = std.unicode.utf8Decode(cp_slice) catch |err| blk: {
                log.warn("failed to decode UTF-8: {}", .{err});
                break :blk 0xFFFD;
            };
            self.font.renderGlyph(codepoint, x, y, self.font.cell_width, self.font.cell_height, text_color) catch |err| {
                log.debug("failed to render glyph U+{X:0>4}: {}", .{ codepoint, err });
            };
            x += self.font.cell_width;
            idx = end;
        }
    }

    fn getAlpha(self: *const HotkeyIndicatorComponent, now_ms: i64) u8 {
        const elapsed = now_ms - self.start_ms;
        if (elapsed < 0) return 0;
        if (elapsed >= display_duration_ms) return 0;
        if (elapsed < fade_start_ms) return 255;

        const fade_elapsed = elapsed - fade_start_ms;
        const fade_duration = display_duration_ms - fade_start_ms;
        const progress = @as(f32, @floatFromInt(fade_elapsed)) / @as(f32, @floatFromInt(fade_duration));
        const eased = progress * progress * (3.0 - 2.0 * progress);
        return @intFromFloat(255.0 * (1.0 - eased));
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        const self: *HotkeyIndicatorComponent = @ptrCast(@alignCast(self_ptr));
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

const log_global = std.log.scoped(.hotkey_indicator);

fn countCodepoints(bytes: []const u8) usize {
    var idx: usize = 0;
    var total: usize = 0;
    while (idx < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[idx]) catch |err| blk: {
            log_global.warn("invalid UTF-8 sequence length: {}", .{err});
            break :blk 1;
        };
        const end = @min(idx + seq_len, bytes.len);
        _ = std.unicode.utf8Decode(bytes[idx..end]) catch |err| blk: {
            log_global.warn("failed to decode UTF-8: {}", .{err});
            break :blk 0xFFFD;
        };
        total += 1;
        idx = end;
    }
    return total;
}

test "expired indicator demands one frame to erase its last drawn state" {
    var component = HotkeyIndicatorComponent{ .allocator = std.testing.allocator, .font = undefined };
    var host: types.UiHost = undefined;
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();

    component.show("⌘↵", 0);
    component.first_frame.markDrawn();

    host.now_ms = HotkeyIndicatorComponent.display_duration_ms - 10;
    HotkeyIndicatorComponent.update(&component, &host, &actions);
    try std.testing.expect(HotkeyIndicatorComponent.wantsFrame(&component, &host));
    component.first_frame.markDrawn();

    host.now_ms = HotkeyIndicatorComponent.display_duration_ms;
    HotkeyIndicatorComponent.update(&component, &host, &actions);
    try std.testing.expect(!component.active);
    try std.testing.expect(HotkeyIndicatorComponent.wantsFrame(&component, &host));

    component.first_frame.markDrawn();
    try std.testing.expect(!HotkeyIndicatorComponent.wantsFrame(&component, &host));
}
