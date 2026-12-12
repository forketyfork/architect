//! Theme-relative finishes shared by terminal chrome and UI overlays.
//! The renderer interpolates vertex colors across each face and ring.
//! Work per surface is independent of its pixel dimensions.
const std = @import("std");
const c = @import("../c.zig");
const Rect = @import("../geom.zig").Rect;
const Theme = @import("../colors.zig").Theme;
const dpi = @import("../dpi.zig");
const Color = c.SDL_Color;

pub const Radius = struct {
    pub const field = 7;
    pub const control = 9;
    pub const tile = 11;
    pub const badge = 12;
    pub const panel = 16;
};

const ink = Color{ .r = 0, .g = 0, .b = 0, .a = 255 };
const light = Color{ .r = 255, .g = 255, .b = 255, .a = 255 };

pub fn alpha(color: Color, opacity: u8) Color {
    var result = color;
    result.a = opacity;
    return result;
}

fn channel(a: u8, b: u8, t: f32) u8 {
    const start: f32 = @floatFromInt(a);
    return @intFromFloat(@round(start + (@as(f32, @floatFromInt(b)) - start) * t));
}

pub fn mix(a: Color, b: Color, t: f32) Color {
    return .{ .r = channel(a.r, b.r, t), .g = channel(a.g, b.g, t), .b = channel(a.b, b.b, t), .a = a.a };
}

fn vertexColor(color: Color, opacity: f32) c.SDL_FColor {
    return .{
        .r = @as(f32, @floatFromInt(color.r)) / 255,
        .g = @as(f32, @floatFromInt(color.g)) / 255,
        .b = @as(f32, @floatFromInt(color.b)) / 255,
        .a = @as(f32, @floatFromInt(color.a)) / 255 * opacity,
    };
}

const Gradient = struct {
    top: Color,
    bottom: Color,

    fn sample(self: Gradient, t: f32, opacity: f32) c.SDL_FColor {
        const a = vertexColor(self.top, opacity);
        const b = vertexColor(self.bottom, opacity);
        return .{
            .r = a.r + (b.r - a.r) * t,
            .g = a.g + (b.g - a.g) * t,
            .b = a.b + (b.b - a.b) * t,
            .a = a.a + (b.a - a.a) * t,
        };
    }
};

const steps = 8;
const points = (steps + 1) * 4;
const Point = struct { x: f32, y: f32 };
const arc = blk: {
    var result: [points]Point = undefined;
    for (0..points) |i| {
        const quadrant = i / (steps + 1);
        const step = i % (steps + 1);
        const angle = @as(f32, @floatFromInt(quadrant * steps + step)) * (std.math.pi / (2.0 * steps));
        result[i] = .{ .x = @cos(angle), .y = @sin(angle) };
    }
    break :blk result;
};

const face_indices = blk: {
    var result: [(points - 2) * 3]c_int = undefined;
    // Join corresponding points on the left and right arcs. A fan from
    // one corner makes every opposite arc triangle span the whole panel.
    const top_right = 3 * (steps + 1);
    for (0..points / 2 - 1) |i| {
        const left = top_right - i - 1;
        const right = (top_right + i) % points;
        const next = (right + 1) % points;
        result[6 * i ..][0..6].* = .{ left, right, next, left, next, left - 1 };
    }
    break :blk result;
};
const ring_indices = blk: {
    var result: [points * 6]c_int = undefined;
    for (0..points) |i| {
        const next = (i + 1) % points;
        result[6 * i ..][0..6].* = .{ i, next, i + points, next, next + points, i + points };
    }
    break :blk result;
};

fn contour(out: *[points]c.SDL_Vertex, rect: Rect, radius: c_int, gradient: Gradient, opacity: f32) void {
    const r: f32 = @floatFromInt(std.math.clamp(radius, 0, @divFloor(@min(rect.w, rect.h), 2)));
    const x: f32 = @floatFromInt(rect.x);
    const y: f32 = @floatFromInt(rect.y);
    const w: f32 = @floatFromInt(rect.w);
    const h: f32 = @floatFromInt(rect.h);
    for (arc, 0..) |p, i| {
        const quadrant = i / (steps + 1);
        const cx = if (quadrant == 1 or quadrant == 2) r else w - r;
        const cy = if (quadrant < 2) h - r else r;
        const py = cy + p.y * r;
        out[i] = .{ .position = .{ .x = x + cx + p.x * r, .y = y + py }, .color = gradient.sample(py / h, opacity) };
    }
}

fn submit(renderer: *c.SDL_Renderer, vertices: []const c.SDL_Vertex, indices: []const c_int) void {
    if (!c.SDL_RenderGeometry(renderer, null, vertices.ptr, @intCast(vertices.len), indices.ptr, @intCast(indices.len))) {
        std.log.scoped(.material).err("failed to render surface: {s}", .{c.SDL_GetError()});
    }
}

pub fn inset(r: Rect, d: c_int) Rect {
    return .{ .x = r.x + d, .y = r.y + d, .w = r.w - 2 * d, .h = r.h - 2 * d };
}

pub fn face(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, top: Color, bottom: Color, opacity: f32) void {
    if (rect.w <= 0 or rect.h <= 0 or opacity <= 0) return;
    // Opaque faces can overwrite the destination without reading it.
    const is_opaque = top.a == 255 and bottom.a == 255 and opacity == 1;
    if (is_opaque) _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_NONE);
    defer if (is_opaque) {
        _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    };
    if (radius <= 0) {
        const x: f32 = @floatFromInt(rect.x);
        const y: f32 = @floatFromInt(rect.y);
        const right = x + @as(f32, @floatFromInt(rect.w));
        const bottom_y = y + @as(f32, @floatFromInt(rect.h));
        const first = vertexColor(top, opacity);
        const last = vertexColor(bottom, opacity);
        submit(renderer, &.{
            .{ .position = .{ .x = x, .y = y }, .color = first },
            .{ .position = .{ .x = right, .y = y }, .color = first },
            .{ .position = .{ .x = right, .y = bottom_y }, .color = last },
            .{ .position = .{ .x = x, .y = bottom_y }, .color = last },
        }, &.{ 0, 1, 2, 0, 2, 3 });
        return;
    }
    var vertices: [points]c.SDL_Vertex = undefined;
    contour(&vertices, rect, radius, .{ .top = top, .bottom = bottom }, opacity);
    submit(renderer, &vertices, &face_indices);
}

pub fn rim(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, width: c_int, top: Color, bottom: Color, opacity: f32) void {
    if (width <= 0 or rect.w <= 0 or rect.h <= 0 or opacity <= 0) return;
    const inner = inset(rect, width);
    if (inner.w <= 0 or inner.h <= 0) return face(renderer, rect, radius, top, bottom, opacity);
    var vertices: [2 * points]c.SDL_Vertex = undefined;
    const gradient = Gradient{ .top = top, .bottom = bottom };
    contour(vertices[0..points], rect, radius, gradient, opacity);
    contour(vertices[points..], inner, radius - width, gradient, opacity);
    submit(renderer, &vertices, &ring_indices);
}

fn shadow(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, spread: c_int, opacity: f32) void {
    var outer = inset(rect, -spread);
    outer.y += @divFloor(spread, 3);
    var vertices: [2 * points]c.SDL_Vertex = undefined;
    contour(vertices[0..points], outer, radius + spread, .{ .top = ink, .bottom = ink }, 0);
    contour(vertices[points..], rect, radius, .{ .top = alpha(ink, 56), .bottom = alpha(ink, 150) }, opacity);
    submit(renderer, &vertices, &ring_indices);
}

pub fn panel(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, base: Color, scale: f32, opacity: f32) void {
    if (rect.w <= 0 or rect.h <= 0 or opacity <= 0) return;
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    shadow(renderer, rect, radius, dpi.scale(18, scale), opacity * 0.65);
    shadow(renderer, rect, radius, dpi.scale(4, scale), opacity);
    face(renderer, rect, radius, mix(base, light, 0.062), mix(base, ink, 0.1), opacity);
    rim(renderer, rect, radius, 1, alpha(light, 96), alpha(light, 32), opacity);
}

pub fn well(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, base: Color, border: Color, opacity: f32) void {
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    face(renderer, rect, radius, mix(base, ink, 0.16), base, opacity);
    rim(renderer, rect, radius, 1, border, mix(border, light, 0.15), opacity);
}

pub fn control(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, base: Color, hover: f32, opacity: f32) void {
    if (rect.w <= 0 or rect.h <= 0 or opacity <= 0) return;
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    const fill = mix(base, light, hover * 0.10);
    shadow(renderer, rect, radius, @max(2, @divFloor(radius, 2)), opacity);
    face(renderer, rect, radius, mix(fill, light, 0.16), mix(fill, ink, 0.14), opacity);
    var lens = inset(rect, 1);
    lens.h = @divFloor(lens.h, 2);
    face(renderer, lens, radius - 1, alpha(light, 30), alpha(light, 6), opacity);
    rim(renderer, rect, radius, 1, alpha(light, 155), alpha(light, 38), opacity);
}

pub fn tile(renderer: *c.SDL_Renderer, rect: Rect, width: c_int, scale: f32, color: Color, focused: bool) void {
    const radius = dpi.scale(Radius.tile, scale);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    const base = if (focused) mix(color, ink, 0.6) else color;
    rim(renderer, rect, radius, width, mix(base, light, 0.06), mix(base, ink, 0.30), 1);
    if (focused) {
        const band = @max(1, @divFloor(width, 2));
        rim(renderer, inset(rect, 1), radius - 1, band, mix(color, light, 0.32), mix(color, ink, 0.1), 1);
        rim(renderer, inset(rect, width), radius - width, 1, alpha(color, 92), alpha(color, 30), 1);
    }
    rim(renderer, rect, radius, 1, alpha(ink, 190), alpha(ink, 220), 1);
    rim(renderer, inset(rect, 1), radius - 1, 1, alpha(light, if (focused) 145 else 34), alpha(light, 8), 1);
}

pub fn badge(renderer: *c.SDL_Renderer, rect: Rect, theme: *const Theme, scale: f32, hover: f32) void {
    control(renderer, rect, dpi.scale(Radius.badge, scale), mix(theme.selection, theme.accent, 0.10 + hover * 0.18), hover, 1);
}

pub fn row(renderer: *c.SDL_Renderer, rect: Rect, radius: c_int, accent: Color, selected: bool, opacity: f32) void {
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    const strength: f32 = if (selected) 1 else 0.52;
    face(renderer, rect, radius, alpha(accent, 86), alpha(accent, 44), opacity * strength);
    rim(renderer, rect, radius, 1, alpha(accent, 130), alpha(accent, 44), opacity * strength);
}

pub fn listRow(renderer: *c.SDL_Renderer, bounds: Rect, y: c_int, height: c_int, scale: f32, accent: Color, selected: bool) void {
    const pad = dpi.scale(10, scale);
    const rect = Rect{ .x = bounds.x + pad, .y = y - dpi.scale(4, scale), .w = bounds.w - 2 * pad, .h = height };
    row(renderer, rect, dpi.scale(Radius.field, scale), accent, selected, 1);
}

pub fn bar(renderer: *c.SDL_Renderer, rect: Rect, theme: *const Theme, focus: f32) void {
    const base = mix(theme.selection, theme.accent, 0.16 * focus);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    face(renderer, rect, 0, mix(base, light, 0.055), mix(base, ink, 0.16), 1);
    var rule = rect;
    rule.h = 1;
    face(renderer, rule, 0, alpha(light, 35), alpha(light, 35), 1);
}

test "rounded contour stays inside narrow and non-square bounds at any scale" {
    const gradient = Gradient{ .top = alpha(light, 200), .bottom = alpha(ink, 100) };
    for ([_]Rect{
        .{ .x = -50, .y = 19, .w = 1, .h = 1 },
        .{ .x = 100, .y = -20, .w = 15, .h = 6 },
        .{ .x = 1, .y = 2, .w = 580, .h = 338 },
    }) |rect| {
        var vertices: [points]c.SDL_Vertex = undefined;
        contour(&vertices, rect, 37, gradient, 0.5);
        const x: f32 = @floatFromInt(rect.x);
        const y: f32 = @floatFromInt(rect.y);
        const w: f32 = @floatFromInt(rect.w);
        const h: f32 = @floatFromInt(rect.h);
        var area: f32 = 0;
        for (vertices, 0..) |v, i| {
            const p = v.position;
            const q = vertices[(i + 1) % points].position;
            try std.testing.expect(p.x >= x and p.x <= x + w);
            try std.testing.expect(p.y >= y and p.y <= y + h);
            const t = (p.y - y) / h;
            try std.testing.expectApproxEqAbs((100 - 50 * t) / 255, v.color.a, 0.0001);
            area += p.x * q.y - p.y * q.x;
        }
        try std.testing.expect(area > 0 and area <= 2 * w * h);
        var covered: f32 = 0;
        for (0..face_indices.len / 3) |i| {
            const a = vertices[@intCast(face_indices[i * 3])].position;
            const b = vertices[@intCast(face_indices[i * 3 + 1])].position;
            const d = vertices[@intCast(face_indices[i * 3 + 2])].position;
            covered += @abs((b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x));
        }
        try std.testing.expectApproxEqAbs(area, covered, @max(0.001, 0.00001 * area));
    }
}

test "accents derived from a custom theme preserve the surface opacity" {
    const base = Color{ .r = 22, .g = 36, .b = 48, .a = 104 };
    const tint = mix(base, .{ .r = 210, .g = 4, .b = 16, .a = 255 }, 0.25);
    try std.testing.expectEqual(Color{ .r = 69, .g = 28, .b = 40, .a = 104 }, tint);
}
