const material = @import("../../gfx/material.zig");
const std = @import("std");
const app_state = @import("../../app/app_state.zig");
const c = @import("../../c.zig");
const geom = @import("../../geom.zig");
const types = @import("../types.zig");
const UiComponent = @import("../component.zig").UiComponent;
const text_render = @import("../text_render.zig");
const font_cache = @import("../../font_cache.zig");
const renderer_mod = @import("../../render/renderer.zig");
const session_interaction = @import("session_interaction.zig");
const dpi = @import("../../dpi.zig");
const input = @import("../../input/mapper.zig");
const colors = @import("../../colors.zig");
const metrics = @import("cwd_bar_metrics.zig");

const log = std.log.scoped(.cwd_bar);

const Rect = geom.Rect;

const cwd_bar_height = metrics.height;
const cwd_font_size = metrics.font_size;
const cwd_padding = metrics.padding;
const marquee_speed: f32 = 30.0;
const marquee_idle_ms: f32 = 1000.0;
const fade_fade_width: c_int = 20;

const MarqueePhase = union(enum) {
    idle_start,
    scrolling: c_int,
    idle_end,
};

fn marqueePhase(now_ms: i64, scroll_range: c_int) MarqueePhase {
    const scroll_range_f: f32 = @floatFromInt(scroll_range);
    const scroll_ms: f32 = scroll_range_f / marquee_speed * 1000.0;
    const cycle_ms: f32 = marquee_idle_ms * 2.0 + scroll_ms;
    const cycle_ms_i64: i64 = @max(1, @as(i64, @intFromFloat(std.math.ceil(cycle_ms))));
    const elapsed_ms: f32 = @floatFromInt(@mod(now_ms, cycle_ms_i64));

    if (elapsed_ms < marquee_idle_ms) return .idle_start;
    if (elapsed_ms < marquee_idle_ms + scroll_ms) {
        const progress = (elapsed_ms - marquee_idle_ms) / scroll_ms;
        return .{ .scrolling = @intFromFloat(progress * scroll_range_f) };
    }
    return .idle_end;
}

fn marqueeEnabled(view_mode: app_state.ViewMode, window_focused: bool) bool {
    return view_mode == .Grid and window_focused;
}

fn shouldRenderStaticFocusBorder(is_focused: bool, nav_wave_active: bool) bool {
    return is_focused and !nav_wave_active;
}

pub fn reservedHeight(ui_scale: f32) c_int {
    return metrics.reservedHeight(ui_scale, renderer_mod.grid_border_thickness);
}

pub fn minCellHeight(ui_scale: f32) c_int {
    return metrics.minCellHeight(ui_scale, renderer_mod.grid_border_thickness);
}

pub const CwdBarComponent = struct {
    allocator: std.mem.Allocator,
    animations_enabled: bool = true,
    first_frame: @import("../first_frame_guard.zig").FirstFrameGuard = .{},
    font_generation: u64 = 0,
    session_caches: []SessionCache = &.{},
    max_sessions: usize = 0,

    const SessionCache = struct {
        focus: @import("../../anim/easing.zig").Response = .{},
        basename_tex: ?*c.SDL_Texture = null,
        parent_tex: ?*c.SDL_Texture = null,
        basename_w: c_int = 0,
        basename_h: c_int = 0,
        parent_w: c_int = 0,
        parent_h: c_int = 0,
        cached_key: ?[]const u8 = null,
        named: bool = false,
        font_size: c_int = 0,
        // Hotkey label texture is cached separately: recreating it per frame
        // forces SDL's Metal backend to flush the command queue on every
        // destroy, which can block on drawable acquisition under load.
        hotkey_tex: ?*c.SDL_Texture = null,
        hotkey_w: c_int = 0,
        hotkey_h: c_int = 0,
        hotkey_grid_index: ?usize = null,
        hotkey_font_size: c_int = 0,

        fn deinit(self: *SessionCache, allocator: std.mem.Allocator) void {
            self.invalidate(allocator);
            self.font_size = 0;
        }

        fn invalidate(self: *SessionCache, allocator: std.mem.Allocator) void {
            if (self.basename_tex) |tex| {
                c.SDL_DestroyTexture(tex);
                self.basename_tex = null;
            }
            if (self.parent_tex) |tex| {
                c.SDL_DestroyTexture(tex);
                self.parent_tex = null;
            }
            if (self.cached_key) |path| {
                allocator.free(path);
                self.cached_key = null;
            }
            self.basename_w = 0;
            self.basename_h = 0;
            self.parent_w = 0;
            self.parent_h = 0;
            self.invalidateHotkey();
        }

        fn invalidateHotkey(self: *SessionCache) void {
            if (self.hotkey_tex) |tex| {
                c.SDL_DestroyTexture(tex);
                self.hotkey_tex = null;
            }
            self.hotkey_w = 0;
            self.hotkey_h = 0;
            self.hotkey_grid_index = null;
            self.hotkey_font_size = 0;
        }
    };

    pub fn init(allocator: std.mem.Allocator) !*CwdBarComponent {
        const self = try allocator.create(CwdBarComponent);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn asComponent(self: *CwdBarComponent) UiComponent {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .z_index = 50,
        };
    }

    pub fn destroy(self: *CwdBarComponent, renderer: *c.SDL_Renderer) void {
        _ = renderer;
        for (self.session_caches) |*cache| {
            cache.deinit(self.allocator);
        }
        if (self.session_caches.len > 0) {
            self.allocator.free(self.session_caches);
        }
        self.allocator.destroy(self);
    }

    fn ensureCacheCapacity(self: *CwdBarComponent, count: usize) !void {
        if (count <= self.max_sessions) return;

        const new_caches = try self.allocator.alloc(SessionCache, count);
        @memset(new_caches, SessionCache{});

        if (self.session_caches.len > 0) {
            @memcpy(new_caches[0..self.session_caches.len], self.session_caches);
            self.allocator.free(self.session_caches);
        }

        self.session_caches = new_caches;
        self.max_sessions = count;
    }

    fn handleEvent(_: *anyopaque, _: *const types.UiHost, _: *const c.SDL_Event, _: *types.UiActionQueue) bool {
        return false;
    }

    fn update(ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *CwdBarComponent = @ptrCast(@alignCast(ptr));
        const animate = self.animations_enabled and host.view_mode == .Grid;
        for (self.session_caches, 0..) |*cache, i| {
            cache.focus.retarget(if (i == host.focused_session) 1 else 0, host.now_ms, animate);
            if (cache.focus.update(host.now_ms) and animate) self.first_frame.markTransition();
        }
    }

    fn wantsFrame(self_ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *CwdBarComponent = @ptrCast(@alignCast(self_ptr));
        if (self.first_frame.wantsFrame()) return true;
        if (!self.animations_enabled or !marqueeEnabled(host.view_mode, host.window_focused)) return false;

        const bar_height = dpi.scale(cwd_bar_height, host.ui_scale);
        const border_thickness = dpi.scale(renderer_mod.grid_border_thickness, host.ui_scale);
        const padding = dpi.scale(cwd_padding, host.ui_scale);

        for (host.sessions, 0..) |info, i| {
            if (!info.spawned or i >= self.session_caches.len) continue;

            const grid_row: c_int = @intCast(i / host.grid_cols);
            const grid_col: c_int = @intCast(i % host.grid_cols);
            const cell_rect = Rect{
                .x = grid_col * host.cell_w,
                .y = grid_row * host.cell_h,
                .w = host.cell_w,
                .h = host.cell_h,
            };
            if (cell_rect.w <= border_thickness * 2 or cell_rect.h <= bar_height + border_thickness) continue;

            const bar_rect = Rect{
                .x = cell_rect.x + border_thickness,
                .y = cell_rect.y + cell_rect.h - bar_height - border_thickness,
                .w = cell_rect.w - border_thickness * 2,
                .h = bar_height,
            };
            const cache = &self.session_caches[i];
            if (cache.parent_tex == null or cache.basename_tex == null) continue;

            const hotkey_width = if (cache.hotkey_grid_index != null) cache.hotkey_w else 0;
            const hotkey_extra_padding: c_int = if (hotkey_width > 0) padding else 0;
            const content_right_edge = bar_rect.x + bar_rect.w - hotkey_width - padding - hotkey_extra_padding;
            const available_width = content_right_edge - cache.basename_w - bar_rect.x - padding;
            if (available_width <= 0 or cache.parent_w <= available_width) continue;

            switch (marqueePhase(host.now_ms, cache.parent_w - available_width)) {
                .scrolling => return true,
                .idle_start, .idle_end => {},
            }
        }
        return false;
    }

    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *CwdBarComponent = @ptrCast(@alignCast(self_ptr));

        self.first_frame.markDrawn();
        const cache = assets.font_cache orelse return;
        if (self.font_generation != cache.generation) {
            self.font_generation = cache.generation;
            for (self.session_caches) |*sc| {
                sc.invalidate(self.allocator);
            }
        }

        const previous = self.session_caches.len;
        self.ensureCacheCapacity(host.sessions.len) catch |err| {
            std.log.warn("failed to grow directory bar cache: {}", .{err});
            return;
        };
        if (host.focused_session >= previous and host.focused_session < self.session_caches.len)
            self.session_caches[host.focused_session].focus.retarget(1, host.now_ms, false);

        // CWD bar is only shown in Grid view (not full view or during animations)
        if (host.view_mode != .Grid) return;

        for (host.sessions, 0..) |info, i| {
            if (!info.spawned) continue;
            const grid_row: c_int = @intCast(i / host.grid_cols);
            const grid_col: c_int = @intCast(i % host.grid_cols);
            const cell_rect = Rect{
                .x = grid_col * host.cell_w,
                .y = grid_row * host.cell_h,
                .w = host.cell_w,
                .h = host.cell_h,
            };
            self.renderCwdBar(renderer, i, info, cell_rect, host, cache, i);
            if (shouldRenderStaticFocusBorder(i == host.focused_session, info.nav_wave_active)) {
                renderer_mod.renderFocusBorder(renderer, cell_rect, info.attention, host.theme, host.ui_scale);
            }
        }
    }

    fn renderCwdBar(
        self: *CwdBarComponent,
        renderer: *c.SDL_Renderer,
        session_idx: usize,
        info: types.SessionUiInfo,
        rect: Rect,
        host: *const types.UiHost,
        cache: *font_cache.FontCache,
        grid_index: ?usize,
    ) void {
        const named = info.display_name != null;
        const key = info.display_name orelse info.cwd_path orelse return;
        const basename = info.display_name orelse info.cwd_basename orelse return;

        const bar_height = dpi.scale(cwd_bar_height, host.ui_scale);
        const border_thickness = dpi.scale(renderer_mod.grid_border_thickness, host.ui_scale);
        const padding = dpi.scale(cwd_padding, host.ui_scale);
        const fade_width = dpi.scale(fade_fade_width, host.ui_scale);

        if (rect.w <= border_thickness * 2 or rect.h <= bar_height + border_thickness) return;

        const bar_rect = Rect{
            .x = rect.x + border_thickness,
            .y = rect.y + rect.h - bar_height - border_thickness,
            .w = rect.w - border_thickness * 2,
            .h = bar_height,
        };

        material.bar(renderer, bar_rect, host.theme, self.session_caches[session_idx].focus.value);

        const font_px = dpi.scale(cwd_font_size, host.ui_scale);
        const fonts = cache.get(font_px) catch return;
        const cwd_font = fonts.regular;

        const fg = host.theme.foreground;
        const dimmed_fg = c.SDL_Color{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 180 };

        var sc = &self.session_caches[session_idx];

        var hotkey_width: c_int = 0;
        if (grid_index) |gi| {
            if (input.terminalHotkeyLabel(gi)) |hotkey_str| {
                if (sc.hotkey_tex == null or sc.hotkey_grid_index != gi or sc.hotkey_font_size != font_px) {
                    sc.invalidateHotkey();

                    const hotkey_surface = c.TTF_RenderText_Blended(cwd_font, hotkey_str.ptr, hotkey_str.len, dimmed_fg) orelse return;
                    defer c.SDL_DestroySurface(hotkey_surface);

                    const hotkey_texture = c.SDL_CreateTextureFromSurface(renderer, hotkey_surface) orelse return;

                    var hotkey_w_f: f32 = 0;
                    var hotkey_h_f: f32 = 0;
                    _ = c.SDL_GetTextureSize(hotkey_texture, &hotkey_w_f, &hotkey_h_f);
                    sc.hotkey_tex = hotkey_texture;
                    sc.hotkey_w = @intFromFloat(hotkey_w_f);
                    sc.hotkey_h = @intFromFloat(hotkey_h_f);
                    sc.hotkey_grid_index = gi;
                    sc.hotkey_font_size = font_px;
                }

                if (sc.hotkey_tex) |hotkey_texture| {
                    hotkey_width = sc.hotkey_w;
                    const hotkey_x = bar_rect.x + bar_rect.w - hotkey_width - padding;
                    const hotkey_y = bar_rect.y + @divFloor(bar_rect.h - sc.hotkey_h, 2);

                    const pad = dpi.scale(3, host.ui_scale);
                    material.well(renderer, .{ .x = hotkey_x - pad, .y = hotkey_y - 1, .w = sc.hotkey_w + 2 * pad, .h = sc.hotkey_h + 2 }, pad, host.theme.background, material.alpha(host.theme.foreground, 55), 0.72);
                    _ = c.SDL_RenderTexture(renderer, hotkey_texture, null, &c.SDL_FRect{
                        .x = @floatFromInt(hotkey_x),
                        .y = @floatFromInt(hotkey_y),
                        .w = @floatFromInt(sc.hotkey_w),
                        .h = @floatFromInt(sc.hotkey_h),
                    });
                }
            }
        }

        const text_color = c.SDL_Color{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 255 };
        const hotkey_extra_padding: c_int = if (hotkey_width > 0) padding else 0;
        const content_right_edge = bar_rect.x + bar_rect.w - hotkey_width - padding - hotkey_extra_padding;

        var basename_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const title = if (named or std.mem.eql(u8, basename, "/"))
            basename
        else
            std.fmt.bufPrint(&basename_buf, "{s}/", .{basename}) catch return;

        const key_changed = sc.named != named or sc.cached_key == null or !std.mem.eql(u8, sc.cached_key.?, key);
        const font_changed = sc.font_size != font_px;

        if (key_changed or font_changed or sc.basename_tex == null) {
            sc.invalidate(self.allocator);
            sc.font_size = font_px;
            sc.named = named;
            sc.cached_key = self.allocator.dupe(u8, key) catch |err| blk: {
                log.warn("failed to cache tile label: {}", .{err});
                break :blk null;
            };

            const label = text_render.makeTextTexture(self.allocator, renderer, .{ .text = cwd_font, .emoji = fonts.emoji }, title, text_color) catch |err| {
                log.warn("failed to render tile label: {}", .{err});
                return;
            };
            sc.basename_tex = label.tex;
            sc.basename_w = label.w;
            sc.basename_h = label.h;
        }

        const basename_texture = sc.basename_tex orelse return;
        const basename_width: c_int = sc.basename_w;
        const text_height: c_int = sc.basename_h;
        const text_y = bar_rect.y + @divFloor(bar_rect.h - text_height, 2);
        // Keep a long label inside its tile and clear of the shortcut.
        const left_edge = bar_rect.x + padding;
        const visible_width = @min(basename_width, content_right_edge - left_edge);
        if (visible_width <= 0) return;
        const basename_x = if (named) left_edge else content_right_edge - visible_width;
        const source = c.SDL_FRect{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(visible_width),
            .h = @floatFromInt(text_height),
        };
        _ = c.SDL_RenderTexture(renderer, basename_texture, &source, &c.SDL_FRect{
            .x = @floatFromInt(basename_x),
            .y = @floatFromInt(text_y),
            .w = source.w,
            .h = source.h,
        });
        if (named) return;

        const cwd_path = key;
        const cwd_basename = basename;
        var parent_path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const parent_path = blk: {
            if (cwd_path.len <= cwd_basename.len) return;

            const parent_without_slash = cwd_path[0 .. cwd_path.len - cwd_basename.len];
            if (parent_without_slash.len == 0) return;

            if (parent_without_slash[parent_without_slash.len - 1] == '/') {
                break :blk parent_without_slash;
            } else {
                if (parent_without_slash.len + 1 > parent_path_buf.len) {
                    return;
                }
                @memcpy(parent_path_buf[0..parent_without_slash.len], parent_without_slash);
                parent_path_buf[parent_without_slash.len] = '/';
                break :blk parent_path_buf[0 .. parent_without_slash.len + 1];
            }
        };

        if (key_changed or font_changed or sc.parent_tex == null) {
            if (sc.parent_tex) |tex| {
                c.SDL_DestroyTexture(tex);
                sc.parent_tex = null;
            }
            sc.parent_w = 0;
            sc.parent_h = 0;

            const parent_surface = c.TTF_RenderText_Blended(cwd_font, parent_path.ptr, parent_path.len, text_color) orelse return;
            defer c.SDL_DestroySurface(parent_surface);

            const parent_texture = c.SDL_CreateTextureFromSurface(renderer, parent_surface) orelse return;

            var parent_width_f: f32 = 0;
            var parent_height_f: f32 = 0;
            _ = c.SDL_GetTextureSize(parent_texture, &parent_width_f, &parent_height_f);

            sc.parent_tex = parent_texture;
            sc.parent_w = @intFromFloat(parent_width_f);
            sc.parent_h = @intFromFloat(parent_height_f);
        }

        const parent_texture = sc.parent_tex orelse return;
        const parent_width: c_int = sc.parent_w;
        const parent_height: c_int = sc.parent_h;
        const parent_width_f: f32 = @floatFromInt(parent_width);
        const parent_height_f: f32 = @floatFromInt(parent_height);

        const available_width = basename_x - bar_rect.x - padding;
        if (available_width <= 0) return;

        if (parent_width <= available_width) {
            const parent_x = basename_x - parent_width;
            _ = c.SDL_RenderTexture(renderer, parent_texture, null, &c.SDL_FRect{
                .x = @floatFromInt(parent_x),
                .y = @floatFromInt(text_y),
                .w = parent_width_f,
                .h = parent_height_f,
            });
        } else {
            const clip_rect = c.SDL_Rect{
                .x = bar_rect.x + padding,
                .y = bar_rect.y,
                .w = available_width,
                .h = bar_rect.h,
            };
            _ = c.SDL_SetRenderClipRect(renderer, &clip_rect);

            const scroll_range = parent_width - available_width;
            const scroll_offset: c_int = if (self.animations_enabled and marqueeEnabled(host.view_mode, host.window_focused))
                switch (marqueePhase(host.now_ms, scroll_range)) {
                    .idle_start => 0,
                    .scrolling => |offset| offset,
                    .idle_end => scroll_range,
                }
            else
                0;

            const parent_x = basename_x - parent_width + scroll_offset;
            _ = c.SDL_RenderTexture(renderer, parent_texture, null, &c.SDL_FRect{
                .x = @floatFromInt(parent_x),
                .y = @floatFromInt(text_y),
                .w = parent_width_f,
                .h = parent_height_f,
            });

            _ = c.SDL_SetRenderClipRect(renderer, null);

            const fade_left = scroll_offset < scroll_range;
            const fade_right = scroll_offset > 0;

            if (fade_left) {
                renderFadeGradient(renderer, bar_rect, true, fade_width, padding, host.theme);
            }
            if (fade_right) {
                const visible_end_x = bar_rect.x + padding + available_width;
                const fade_rect = Rect{
                    .x = bar_rect.x,
                    .y = bar_rect.y,
                    .w = visible_end_x - bar_rect.x,
                    .h = bar_rect.h,
                };
                renderFadeGradient(renderer, fade_rect, false, fade_width, padding, host.theme);
            }
        }
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        const self: *CwdBarComponent = @ptrCast(@alignCast(self_ptr));
        self.destroy(renderer);
    }

    const vtable = UiComponent.VTable{
        .handleEvent = handleEvent,
        .update = update,
        .wantsFrame = wantsFrame,
        .render = render,
        .deinit = deinitComp,
    };
};

fn renderFadeGradient(renderer: *c.SDL_Renderer, bar_rect: Rect, is_left: bool, fade_width: c_int, padding: c_int, theme: *const colors.Theme) void {
    const sel = theme.selection;
    const base_color = c.SDL_FColor{
        .r = @as(f32, @floatFromInt(sel.r)) / 255.0,
        .g = @as(f32, @floatFromInt(sel.g)) / 255.0,
        .b = @as(f32, @floatFromInt(sel.b)) / 255.0,
        .a = 230.0 / 255.0,
    };
    const transparent = c.SDL_FColor{ .r = base_color.r, .g = base_color.g, .b = base_color.b, .a = 0.0 };

    const y1: f32 = @floatFromInt(bar_rect.y);
    const y2: f32 = @floatFromInt(bar_rect.y + bar_rect.h);

    if (is_left) {
        const x_start: f32 = @floatFromInt(bar_rect.x + padding);
        const x_end: f32 = @floatFromInt(bar_rect.x + padding + fade_width);

        const verts = [_]c.SDL_Vertex{
            .{ .position = .{ .x = x_start, .y = y1 }, .color = base_color },
            .{ .position = .{ .x = x_end, .y = y1 }, .color = transparent },
            .{ .position = .{ .x = x_start, .y = y2 }, .color = base_color },
            .{ .position = .{ .x = x_end, .y = y2 }, .color = transparent },
        };
        const indices = [_]c_int{ 0, 1, 2, 1, 3, 2 };
        _ = c.SDL_RenderGeometry(renderer, null, &verts, verts.len, &indices, indices.len);
    } else {
        const x_start: f32 = @floatFromInt(bar_rect.x + bar_rect.w - fade_width);
        const x_end: f32 = @floatFromInt(bar_rect.x + bar_rect.w);

        const verts = [_]c.SDL_Vertex{
            .{ .position = .{ .x = x_start, .y = y1 }, .color = transparent },
            .{ .position = .{ .x = x_end, .y = y1 }, .color = base_color },
            .{ .position = .{ .x = x_start, .y = y2 }, .color = transparent },
            .{ .position = .{ .x = x_end, .y = y2 }, .color = base_color },
        };
        const indices = [_]c_int{ 0, 1, 2, 1, 3, 2 };
        _ = c.SDL_RenderGeometry(renderer, null, &verts, verts.len, &indices, indices.len);
    }
}

test "marqueePhase identifies each phase" {
    try std.testing.expectEqual(MarqueePhase.idle_start, marqueePhase(999, 30));

    switch (marqueePhase(1_500, 30)) {
        .scrolling => |offset| try std.testing.expectEqual(@as(c_int, 15), offset),
        .idle_start, .idle_end => try std.testing.expect(false),
    }

    try std.testing.expectEqual(MarqueePhase.idle_end, marqueePhase(2_000, 30));
}

test "marqueePhase wraps at the cycle boundary" {
    // A 30 px scroll at 30 px/s takes 1 s, so the two 1 s idle phases make
    // the cycle exactly 3 s.
    try std.testing.expectEqual(MarqueePhase.idle_start, marqueePhase(3_000, 30));
    switch (marqueePhase(4_000, 30)) {
        .scrolling => |offset| try std.testing.expectEqual(@as(c_int, 0), offset),
        .idle_start, .idle_end => try std.testing.expect(false),
    }
}

test "marqueeEnabled requires focused Grid view" {
    try std.testing.expect(marqueeEnabled(.Grid, true));
    try std.testing.expect(!marqueeEnabled(.Grid, false));
    try std.testing.expect(!marqueeEnabled(.Full, true));
}

test "static focus border yields to nav wave and returns on the settled frame" {
    const start_time_ms: i64 = 1000;
    const mid_wave = session_interaction.navWaveActive(start_time_ms, start_time_ms + 100);
    const settled = session_interaction.navWaveActive(start_time_ms, start_time_ms + session_interaction.nav_wave_total_ms);
    const reduced_motion = session_interaction.navWaveActive(0, start_time_ms + 100);

    try std.testing.expect(mid_wave);
    try std.testing.expect(!shouldRenderStaticFocusBorder(true, mid_wave));
    try std.testing.expect(shouldRenderStaticFocusBorder(true, settled));
    try std.testing.expect(shouldRenderStaticFocusBorder(true, reduced_motion));
    try std.testing.expect(!shouldRenderStaticFocusBorder(false, mid_wave));
}
