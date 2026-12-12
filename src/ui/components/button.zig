const material = @import("../../gfx/material.zig");
const std = @import("std");
const c = @import("../../c.zig");
const geom = @import("../../geom.zig");
const dpi = @import("../../dpi.zig");
const colors = @import("../../colors.zig");

const log = std.log.scoped(.ui_button);

pub const State = enum { normal, hovered, pressed };

pub const DialogPointer = struct {
    const Target = enum { cancel, confirm };
    hovered: ?Target = null,
    pressed: ?Target = null,

    pub fn state(self: DialogPointer, target: Target) State {
        if (self.hovered != target) return .normal;
        return if (self.pressed == target) .pressed else .hovered;
    }

    /// A press can be cancelled by dragging off the button before release.
    pub fn handle(self: *DialogPointer, event: *const c.SDL_Event, cancel: geom.Rect, confirm: geom.Rect) ?Target {
        if (event.type == c.SDL_EVENT_WINDOW_FOCUS_LOST or event.type == c.SDL_EVENT_WINDOW_MOUSE_LEAVE) {
            self.* = .{};
            return null;
        }
        const motion = event.type == c.SDL_EVENT_MOUSE_MOTION;
        if (!motion and event.button.button != c.SDL_BUTTON_LEFT) return null;
        const x: c_int = @intFromFloat(if (motion) event.motion.x else event.button.x);
        const y: c_int = @intFromFloat(if (motion) event.motion.y else event.button.y);
        self.hovered = if (geom.containsPoint(cancel, x, y)) .cancel else if (geom.containsPoint(confirm, x, y)) .confirm else null;
        if (event.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN) self.pressed = self.hovered;
        if (event.type != c.SDL_EVENT_MOUSE_BUTTON_UP) return null;
        defer self.pressed = null;
        return if (self.pressed == self.hovered) self.pressed else null;
    }
};

pub const ButtonVariant = enum {
    default,
    primary,
    danger,
};

/// A button label texture that survives until the next frame.
///
/// SDL's Metal renderer may queue texture draws, so destroying a label after
/// rendering it in the same frame can make the label disappear or force a
/// synchronous command-buffer flush. The cache is invalidated by the font,
/// label, or color changing.
pub const ButtonTexture = struct {
    tex: ?*c.SDL_Texture = null,
    w: c_int = 0,
    h: c_int = 0,
    font: ?*c.TTF_Font = null,
    label: []const u8 = &.{},
    color: c.SDL_Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },

    pub fn deinit(self: *ButtonTexture) void {
        if (self.tex) |tex| c.SDL_DestroyTexture(tex);
        self.* = .{};
    }

    pub fn ensure(
        self: *ButtonTexture,
        renderer: *c.SDL_Renderer,
        font: *c.TTF_Font,
        label: []const u8,
        color: c.SDL_Color,
    ) !void {
        if (self.tex != null and self.font == font and std.mem.eql(u8, self.label, label) and colorsEqual(self.color, color)) {
            return;
        }

        const next = try makeTextTexture(renderer, font, label, color);
        if (self.tex) |old| c.SDL_DestroyTexture(old);
        self.* = .{
            .tex = next.tex,
            .w = next.w,
            .h = next.h,
            .font = font,
            .label = label,
            .color = color,
        };
    }
};

pub fn renderButton(
    renderer: *c.SDL_Renderer,
    font: *c.TTF_Font,
    rect: c.SDL_FRect,
    label: []const u8,
    variant: ButtonVariant,
    theme: *const @import("../../colors.zig").Theme,
    ui_scale: f32,
    texture: *ButtonTexture,
    state: State,
) void {
    const rect_int = geom.Rect{
        .x = @intFromFloat(rect.x),
        .y = @intFromFloat(rect.y),
        .w = @intFromFloat(rect.w),
        .h = @intFromFloat(rect.h),
    };

    const base = switch (variant) {
        .default => material.mix(theme.selection, theme.foreground, 0.08),
        .primary => theme.accent,
        .danger => theme.palette[1],
    };
    drawSurface(renderer, rect_int, ui_scale, base, state);

    const text_color = labelColor(variant, theme);
    texture.ensure(renderer, font, label, text_color) catch |err| {
        log.warn("failed to cache {s} button label: {}", .{ label, err });
        return;
    };
    const tex = texture.tex orelse return;

    const text_x = rect.x + (rect.w - @as(f32, @floatFromInt(texture.w))) / 2.0;
    const text_y = rect.y + (rect.h - @as(f32, @floatFromInt(texture.h))) / 2.0;
    _ = c.SDL_RenderTexture(renderer, tex, null, &c.SDL_FRect{
        .x = text_x,
        .y = text_y,
        .w = @floatFromInt(texture.w),
        .h = @floatFromInt(texture.h),
    });
}

pub fn drawSurface(renderer: *c.SDL_Renderer, rect: geom.Rect, scale: f32, base: c.SDL_Color, state: State) void {
    const radius = dpi.scale(material.Radius.control, scale);
    if (state == .pressed) {
        material.well(renderer, material.inset(rect, 1), radius, base, material.mix(base, .{ .r = 0, .g = 0, .b = 0, .a = 255 }, 0.5), 1);
    } else {
        material.control(renderer, rect, radius, base, if (state == .hovered) 1 else 0, 1);
    }
}

pub fn labelColor(variant: ButtonVariant, theme: *const colors.Theme) c.SDL_Color {
    return switch (variant) {
        .default => theme.foreground,
        .primary => contrastLabel(theme.accent, theme),
        .danger => contrastLabel(theme.palette[1], theme),
    };
}

pub fn contrastLabel(fill: c.SDL_Color, theme: *const colors.Theme) c.SDL_Color {
    const level = luminance(fill);
    const fg = luminance(theme.foreground);
    const bg = luminance(theme.background);
    const fg_ratio = (@max(level, fg) + 0.05) / (@min(level, fg) + 0.05);
    const bg_ratio = (@max(level, bg) + 0.05) / (@min(level, bg) + 0.05);
    return if (fg_ratio > bg_ratio) theme.foreground else theme.background;
}

fn luminance(color: c.SDL_Color) f32 {
    return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b);
}

fn linear(channel: u8) f32 {
    const value = @as(f32, @floatFromInt(channel)) / 255;
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
}

const TextTex = struct {
    tex: *c.SDL_Texture,
    w: c_int,
    h: c_int,
};

fn makeTextTexture(
    renderer: *c.SDL_Renderer,
    font: *c.TTF_Font,
    text: []const u8,
    color: c.SDL_Color,
) !TextTex {
    var buf: [256]u8 = undefined;
    if (text.len >= buf.len) return error.TextTooLong;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    const surface = c.TTF_RenderText_Blended(font, @ptrCast(&buf), text.len, color) orelse return error.SurfaceFailed;
    defer c.SDL_DestroySurface(surface);
    const tex = c.SDL_CreateTextureFromSurface(renderer, surface) orelse return error.TextureFailed;
    var w: f32 = 0;
    var h: f32 = 0;
    _ = c.SDL_GetTextureSize(tex, &w, &h);
    _ = c.SDL_SetTextureBlendMode(tex, c.SDL_BLENDMODE_BLEND);
    return TextTex{
        .tex = tex,
        .w = @intFromFloat(w),
        .h = @intFromFloat(h),
    };
}

fn colorsEqual(a: c.SDL_Color, b: c.SDL_Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

test "button label colors contrast with their fills" {
    const palette_color = c.SDL_Color{ .r = 30, .g = 40, .b = 50, .a = 255 };
    var theme = colors.Theme{
        .background = .{ .r = 1, .g = 2, .b = 3, .a = 255 },
        .foreground = .{ .r = 220, .g = 221, .b = 222, .a = 255 },
        .selection = .{ .r = 10, .g = 11, .b = 12, .a = 255 },
        .accent = .{ .r = 90, .g = 160, .b = 230, .a = 255 },
        .palette = @splat(palette_color),
    };

    try std.testing.expectEqual(theme.foreground, labelColor(.default, &theme));
    try std.testing.expectEqual(theme.background, labelColor(.primary, &theme));
    try std.testing.expectEqual(theme.foreground, labelColor(.danger, &theme));
    theme.palette[1] = .{ .r = 255, .g = 108, .b = 118, .a = 255 };
    try std.testing.expectEqual(theme.background, labelColor(.danger, &theme));
    std.mem.swap(c.SDL_Color, &theme.foreground, &theme.background);
    try std.testing.expectEqual(theme.foreground, labelColor(.danger, &theme));
}

test "dialog presses require a matching left release and reset on focus loss" {
    var pointer = DialogPointer{};
    const cancel = geom.Rect{ .x = 10, .y = 5, .w = 40, .h = 30 };
    const confirm = geom.Rect{ .x = 60, .y = 5, .w = 40, .h = 30 };
    var event = std.mem.zeroes(c.SDL_Event);
    event.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    event.button.button = c.SDL_BUTTON_LEFT;
    event.button.x = 65;
    event.button.y = 15;
    try std.testing.expect(pointer.handle(&event, cancel, confirm) == null);
    try std.testing.expectEqual(State.pressed, pointer.state(.confirm));
    event.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    event.button.x = 20;
    try std.testing.expect(pointer.handle(&event, cancel, confirm) == null);
    try std.testing.expectEqual(State.hovered, pointer.state(.cancel));
    event.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    _ = pointer.handle(&event, cancel, confirm);
    event.type = c.SDL_EVENT_WINDOW_FOCUS_LOST;
    _ = pointer.handle(&event, cancel, confirm);
    event.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    try std.testing.expect(pointer.handle(&event, cancel, confirm) == null);
    event.button.x = 65;
    event.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    _ = pointer.handle(&event, cancel, confirm);
    event.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    try std.testing.expect(pointer.handle(&event, cancel, confirm) == .confirm);
    try std.testing.expect(pointer.handle(&event, cancel, confirm) == null);
}
