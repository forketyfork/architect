const material = @import("../../gfx/material.zig");
const std = @import("std");
const c = @import("../../c.zig");
const geom = @import("../../geom.zig");
const easing = @import("../../anim/easing.zig");
const dpi = @import("../../dpi.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;

pub const idle_hide_delay_ms: i64 = 1500;
pub const fade_in_duration_ms = easing.feedback_ms;
pub const fade_out_duration_ms = easing.overlay_ms;

const track_width: c_int = 12;
const edge_margin: c_int = 4;
const track_margin_y: c_int = 4;
const min_thumb_height: c_int = 22;

pub const Metrics = struct {
    total: f32,
    offset: f32,
    viewport: f32,

    pub fn init(total: f32, offset: f32, viewport: f32) Metrics {
        const safe_total = @max(0.0, total);
        const safe_viewport = @max(0.0, viewport);
        const max_offset = @max(0.0, safe_total - safe_viewport);
        return .{
            .total = safe_total,
            .offset = std.math.clamp(offset, 0.0, max_offset),
            .viewport = safe_viewport,
        };
    }

    pub fn maxOffset(self: Metrics) f32 {
        return @max(0.0, self.total - self.viewport);
    }

    pub fn isScrollable(self: Metrics) bool {
        return self.total > self.viewport and self.viewport > 0.0;
    }

    pub fn normalizedOffset(self: Metrics) f32 {
        const max_offset = self.maxOffset();
        if (max_offset <= 0.0) return 0.0;
        return std.math.clamp(self.offset / max_offset, 0.0, 1.0);
    }

    pub fn offsetForRatio(self: Metrics, ratio: f32) f32 {
        return std.math.clamp(ratio, 0.0, 1.0) * self.maxOffset();
    }
};

pub const Layout = struct {
    track_rect: geom.Rect,
    thumb_rect: geom.Rect,
    thumb_travel: c_int,
};

pub const HitTarget = enum {
    none,
    track,
    thumb,
};

const ThumbStyle = enum(u8) {
    normal,
    hovered,
    dragging,
};

const TextureCache = struct {
    texture: ?*c.SDL_Texture = null,
    width: c_int = 0,
    height: c_int = 0,

    fn clear(self: *TextureCache) void {
        if (self.texture) |tex| {
            c.SDL_DestroyTexture(tex);
        }
        self.* = .{};
    }

    fn isValid(self: *const TextureCache, width: c_int, height: c_int) bool {
        return self.texture != null and self.width == width and self.height == height;
    }
};

pub const State = struct {
    alpha: f32 = 0.0,
    phase: Phase = .hidden,
    phase_start_ms: i64 = 0,
    phase_start_alpha: f32 = 0.0,
    idle_deadline_ms: i64 = 0,
    hovered: bool = false,
    dragging: bool = false,
    drag_grab_offset_px: f32 = 0.0,
    first_frame: FirstFrameGuard = .{},
    track_cache: TextureCache = .{},
    thumb_cache: TextureCache = .{},
    thumb_cache_style: ThumbStyle = .normal,
    thumb_cache_accent: c.SDL_Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },

    const Phase = enum {
        hidden,
        fading_in,
        visible,
        fading_out,
    };

    pub fn hideNow(self: *State) void {
        self.alpha = 0.0;
        self.phase = .hidden;
        self.phase_start_ms = 0;
        self.phase_start_alpha = 0.0;
        self.idle_deadline_ms = 0;
        self.hovered = false;
        self.dragging = false;
        self.drag_grab_offset_px = 0.0;
        self.first_frame.markDrawn();
    }

    pub fn deinit(self: *State) void {
        self.track_cache.clear();
        self.thumb_cache.clear();
        self.hideNow();
    }

    pub fn noteActivity(self: *State, now_ms: i64) void {
        self.idle_deadline_ms = now_ms + idle_hide_delay_ms;
        if (self.phase == .hidden or self.phase == .fading_out) {
            self.startFadeIn(now_ms);
        }
    }

    pub fn setHovered(self: *State, hovered: bool, now_ms: i64) void {
        if (hovered == self.hovered) return;
        self.hovered = hovered;
        if (hovered) {
            self.noteActivity(now_ms);
        }
    }

    pub fn beginDrag(self: *State, layout: Layout, mouse_y: c_int, now_ms: i64) void {
        self.dragging = true;
        self.drag_grab_offset_px = @as(f32, @floatFromInt(mouse_y - layout.thumb_rect.y));
        self.noteActivity(now_ms);
    }

    pub fn endDrag(self: *State, now_ms: i64) void {
        if (!self.dragging) return;
        self.dragging = false;
        self.noteActivity(now_ms);
    }

    pub fn update(self: *State, now_ms: i64) void {
        if (self.dragging or self.hovered) {
            self.idle_deadline_ms = now_ms + idle_hide_delay_ms;
            if (self.phase == .hidden or self.phase == .fading_out) {
                self.startFadeIn(now_ms);
            }
        } else if (self.phase == .visible and now_ms >= self.idle_deadline_ms and self.alpha > 0.0) {
            self.startFadeOut(now_ms);
        }

        switch (self.phase) {
            .hidden => {
                self.alpha = 0.0;
            },
            .visible => {
                self.alpha = 1.0;
            },
            .fading_in => {
                const t = normalizedTime(now_ms - self.phase_start_ms, fade_in_duration_ms);
                const eased = easing.spring(t);
                self.alpha = self.phase_start_alpha + (1.0 - self.phase_start_alpha) * eased;
                if (t >= 1.0) {
                    self.phase = .visible;
                    self.alpha = 1.0;
                }
            },
            .fading_out => {
                const t = normalizedTime(now_ms - self.phase_start_ms, fade_out_duration_ms);
                const eased = easing.spring(t);
                self.alpha = self.phase_start_alpha * (1.0 - eased);
                if (t >= 1.0) {
                    self.phase = .hidden;
                    self.alpha = 0.0;
                }
            },
        }
    }

    pub fn wantsFrame(self: *const State, now_ms: i64) bool {
        if (self.first_frame.wantsFrame()) return true;
        if (self.phase == .fading_in or self.phase == .fading_out) return true;
        return self.phase == .visible and !self.hovered and !self.dragging and now_ms < self.idle_deadline_ms;
    }

    pub fn markDrawn(self: *State) void {
        self.first_frame.markDrawn();
    }

    fn startFadeIn(self: *State, now_ms: i64) void {
        self.phase = .fading_in;
        self.phase_start_ms = now_ms;
        self.phase_start_alpha = self.alpha;
        self.first_frame.markTransition();
    }

    fn startFadeOut(self: *State, now_ms: i64) void {
        self.phase = .fading_out;
        self.phase_start_ms = now_ms;
        self.phase_start_alpha = self.alpha;
        self.first_frame.markTransition();
    }
};

pub fn reservedWidth(ui_scale: f32) c_int {
    return dpi.scale(track_width, ui_scale) + dpi.scale(edge_margin * 2, ui_scale);
}

pub fn computeLayout(bounds: geom.Rect, ui_scale: f32, metrics: Metrics) ?Layout {
    if (!metrics.isScrollable()) return null;
    if (bounds.w <= 0 or bounds.h <= 0) return null;

    const scaled_w = dpi.scale(track_width, ui_scale);
    const scaled_edge_margin = dpi.scale(edge_margin, ui_scale);
    const scaled_y_margin = dpi.scale(track_margin_y, ui_scale);

    const track_h = bounds.h - scaled_y_margin * 2;
    if (track_h <= 0) return null;

    const track_rect = geom.Rect{
        .x = bounds.x + bounds.w - scaled_w - scaled_edge_margin,
        .y = bounds.y + scaled_y_margin,
        .w = scaled_w,
        .h = track_h,
    };

    if (track_rect.w <= 0 or track_rect.h <= 0) return null;

    const thumb_ratio = std.math.clamp(metrics.viewport / metrics.total, 0.0, 1.0);
    const proportional_h = @as(c_int, @intFromFloat(@as(f32, @floatFromInt(track_rect.h)) * thumb_ratio));
    const min_thumb_h = @min(track_rect.h, dpi.scale(min_thumb_height, ui_scale));
    const thumb_h = std.math.clamp(proportional_h, min_thumb_h, track_rect.h);
    const thumb_travel = @max(0, track_rect.h - thumb_h);
    const thumb_y_offset: c_int = if (thumb_travel > 0)
        @intFromFloat(@as(f32, @floatFromInt(thumb_travel)) * metrics.normalizedOffset())
    else
        0;

    const inset = @max(1, dpi.scale(1, ui_scale));
    const thumb_rect = geom.Rect{
        .x = track_rect.x + inset,
        .y = track_rect.y + thumb_y_offset,
        .w = @max(2, track_rect.w - inset * 2),
        .h = thumb_h,
    };

    return .{
        .track_rect = track_rect,
        .thumb_rect = thumb_rect,
        .thumb_travel = thumb_travel,
    };
}

pub fn hitTest(layout: Layout, x: c_int, y: c_int) HitTarget {
    if (geom.containsPoint(layout.thumb_rect, x, y)) return .thumb;
    if (geom.containsPoint(layout.track_rect, x, y)) return .track;
    return .none;
}

pub fn offsetForDrag(state: *const State, layout: Layout, metrics: Metrics, mouse_y: c_int) f32 {
    const thumb_top = @as(f32, @floatFromInt(mouse_y)) - state.drag_grab_offset_px;
    return offsetForThumbTop(layout, metrics, thumb_top);
}

pub fn offsetForTrackClick(layout: Layout, metrics: Metrics, mouse_y: c_int) f32 {
    const thumb_half_h = @as(f32, @floatFromInt(layout.thumb_rect.h)) / 2.0;
    const thumb_top = @as(f32, @floatFromInt(mouse_y)) - thumb_half_h;
    return offsetForThumbTop(layout, metrics, thumb_top);
}

fn offsetForThumbTop(layout: Layout, metrics: Metrics, thumb_top: f32) f32 {
    if (layout.thumb_travel <= 0) return 0.0;
    const top = @as(f32, @floatFromInt(layout.track_rect.y));
    const travel = @as(f32, @floatFromInt(layout.thumb_travel));
    const ratio = std.math.clamp((thumb_top - top) / travel, 0.0, 1.0);
    return metrics.offsetForRatio(ratio);
}

pub fn render(
    renderer: *c.SDL_Renderer,
    layout: Layout,
    accent: c.SDL_Color,
    state: *State,
) void {
    if (state.alpha <= 0.001) return;

    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    const alpha = alphaScaled(255, state.alpha);

    if (ensureTrackTexture(renderer, layout, state)) |track_tex| {
        _ = c.SDL_SetTextureAlphaMod(track_tex, alpha);
        _ = c.SDL_RenderTexture(renderer, track_tex, null, &c.SDL_FRect{
            .x = @floatFromInt(layout.track_rect.x),
            .y = @floatFromInt(layout.track_rect.y),
            .w = @floatFromInt(layout.track_rect.w),
            .h = @floatFromInt(layout.track_rect.h),
        });
    } else {
        drawTrackToCurrentTarget(renderer, layout.track_rect);
    }

    const style: ThumbStyle = if (state.dragging)
        .dragging
    else if (state.hovered)
        .hovered
    else
        .normal;

    if (ensureThumbTexture(renderer, layout, accent, style, state)) |thumb_tex| {
        _ = c.SDL_SetTextureAlphaMod(thumb_tex, alpha);
        _ = c.SDL_RenderTexture(renderer, thumb_tex, null, &c.SDL_FRect{
            .x = @floatFromInt(layout.thumb_rect.x),
            .y = @floatFromInt(layout.thumb_rect.y),
            .w = @floatFromInt(layout.thumb_rect.w),
            .h = @floatFromInt(layout.thumb_rect.h),
        });
    } else {
        drawThumbToCurrentTarget(renderer, layout.thumb_rect, style, accent);
    }
}

fn ensureTrackTexture(
    renderer: *c.SDL_Renderer,
    layout: Layout,
    state: *State,
) ?*c.SDL_Texture {
    const w = layout.track_rect.w;
    const h = layout.track_rect.h;
    if (w <= 0 or h <= 0) return null;

    if (state.track_cache.isValid(w, h)) {
        return state.track_cache.texture;
    }

    state.track_cache.clear();
    const tex = c.SDL_CreateTexture(renderer, c.SDL_PIXELFORMAT_RGBA8888, c.SDL_TEXTUREACCESS_TARGET, w, h) orelse return null;
    _ = c.SDL_SetTextureBlendMode(tex, c.SDL_BLENDMODE_BLEND);

    const previous_target = c.SDL_GetRenderTarget(renderer);
    defer _ = c.SDL_SetRenderTarget(renderer, previous_target);

    _ = c.SDL_SetRenderTarget(renderer, tex);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_NONE);
    _ = c.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 0);
    _ = c.SDL_RenderClear(renderer);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    drawTrackToCurrentTarget(renderer, .{ .x = 0, .y = 0, .w = w, .h = h });

    state.track_cache.texture = tex;
    state.track_cache.width = w;
    state.track_cache.height = h;
    return tex;
}

fn ensureThumbTexture(
    renderer: *c.SDL_Renderer,
    layout: Layout,
    accent: c.SDL_Color,
    style: ThumbStyle,
    state: *State,
) ?*c.SDL_Texture {
    const w = layout.thumb_rect.w;
    const h = layout.thumb_rect.h;
    if (w <= 0 or h <= 0) return null;

    const reusable = state.thumb_cache.isValid(w, h) and
        state.thumb_cache_style == style and
        colorsEqual(state.thumb_cache_accent, accent);
    if (reusable) {
        return state.thumb_cache.texture;
    }

    state.thumb_cache_style = style;
    state.thumb_cache_accent = accent;
    state.thumb_cache.clear();
    const tex = c.SDL_CreateTexture(renderer, c.SDL_PIXELFORMAT_RGBA8888, c.SDL_TEXTUREACCESS_TARGET, w, h) orelse return null;
    _ = c.SDL_SetTextureBlendMode(tex, c.SDL_BLENDMODE_BLEND);

    const previous_target = c.SDL_GetRenderTarget(renderer);
    defer _ = c.SDL_SetRenderTarget(renderer, previous_target);

    _ = c.SDL_SetRenderTarget(renderer, tex);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_NONE);
    _ = c.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 0);
    _ = c.SDL_RenderClear(renderer);
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);
    drawThumbToCurrentTarget(renderer, .{ .x = 0, .y = 0, .w = w, .h = h }, style, accent);

    state.thumb_cache.texture = tex;
    state.thumb_cache.width = w;
    state.thumb_cache.height = h;
    return tex;
}

fn drawTrackToCurrentTarget(renderer: *c.SDL_Renderer, rect: geom.Rect) void {
    const shade = c.SDL_Color{ .r = 0, .g = 0, .b = 0, .a = 95 };
    const edge = c.SDL_Color{ .r = 255, .g = 255, .b = 255, .a = 50 };
    material.well(renderer, rect, @divFloor(rect.w, 2), shade, edge, 1);
}

fn drawThumbToCurrentTarget(renderer: *c.SDL_Renderer, rect: geom.Rect, style: ThumbStyle, accent: c.SDL_Color) void {
    const strength: f32 = switch (style) {
        .normal => 0,
        .hovered => 0.55,
        .dragging => 1,
    };
    material.control(renderer, rect, @divFloor(rect.w, 2), accent, strength, 0.88 + 0.12 * strength);
}

fn normalizedTime(elapsed_ms: i64, duration_ms: i64) f32 {
    if (duration_ms <= 0) return 1.0;
    if (elapsed_ms <= 0) return 0.0;
    return std.math.clamp(
        @as(f32, @floatFromInt(elapsed_ms)) / @as(f32, @floatFromInt(duration_ms)),
        0.0,
        1.0,
    );
}

fn alphaScaled(alpha: u8, scale: f32) u8 {
    return @intFromFloat(@as(f32, @floatFromInt(alpha)) * std.math.clamp(scale, 0.0, 1.0));
}

fn colorsEqual(a: c.SDL_Color, b: c.SDL_Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

test "computeLayout keeps thumb proportional and clamped" {
    const bounds = geom.Rect{ .x = 0, .y = 0, .w = 200, .h = 300 };
    const metrics = Metrics.init(100.0, 40.0, 20.0);
    const layout = computeLayout(bounds, 1.0, metrics) orelse return error.TestExpectedNonNull;

    try std.testing.expect(layout.thumb_rect.h >= min_thumb_height);
    try std.testing.expect(layout.thumb_rect.h < layout.track_rect.h);
    try std.testing.expect(layout.thumb_rect.y > layout.track_rect.y);
    try std.testing.expect(layout.thumb_rect.y < layout.track_rect.y + layout.track_rect.h - layout.thumb_rect.h);
}

test "offset mapping handles track clicks and drag limits" {
    const bounds = geom.Rect{ .x = 0, .y = 0, .w = 240, .h = 420 };
    const metrics = Metrics.init(200.0, 0.0, 40.0);
    const layout = computeLayout(bounds, 1.0, metrics) orelse return error.TestExpectedNonNull;

    const top_offset = offsetForTrackClick(layout, metrics, layout.track_rect.y);
    const bottom_offset = offsetForTrackClick(layout, metrics, layout.track_rect.y + layout.track_rect.h);

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), top_offset, 0.001);
    try std.testing.expectApproxEqAbs(metrics.maxOffset(), bottom_offset, 0.001);
}

test "state fades in, waits, and fades out with auto-hide timing" {
    var state: State = .{};
    const t0: i64 = 100;

    state.noteActivity(t0);
    try std.testing.expect(state.wantsFrame(t0));
    // Each transition arms the FirstFrameGuard; in the app every render calls
    // markDrawn(), so the test does the same after each frame it "draws".
    state.markDrawn();

    state.update(t0 + fade_in_duration_ms);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), state.alpha, 0.001);
    try std.testing.expect(state.wantsFrame(t0 + fade_in_duration_ms));
    state.markDrawn();

    const before_hide = t0 + idle_hide_delay_ms - 1;
    state.update(before_hide);
    try std.testing.expect(state.alpha > 0.9);
    try std.testing.expect(state.wantsFrame(before_hide));
    state.markDrawn();

    const fade_start = t0 + idle_hide_delay_ms + 1;
    state.update(fade_start);
    try std.testing.expect(state.phase == .fading_out);
    state.markDrawn();

    const hidden_at = fade_start + fade_out_duration_ms + 1;
    state.update(hidden_at);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), state.alpha, 0.001);
    try std.testing.expect(!state.wantsFrame(hidden_at));
}

test "fade-out guard demands a frame until the scrollbar is drawn" {
    var state: State = .{};
    const t0: i64 = 100;

    state.noteActivity(t0);
    state.markDrawn();
    state.update(t0 + fade_in_duration_ms);

    const fade_start = t0 + idle_hide_delay_ms + 1;
    state.update(fade_start);
    try std.testing.expect(state.phase == .fading_out);

    const hidden_at = fade_start + fade_out_duration_ms + 1;
    state.update(hidden_at);
    // Once the fade completes, only the guard still demands this frame. The
    // renderer clears it after drawing the scrollbar; hidden tiles have no
    // renderer pass and must be disarmed by their owning component instead.
    try std.testing.expect(state.wantsFrame(hidden_at));
    state.markDrawn();
    try std.testing.expect(!state.wantsFrame(hidden_at));
}
