const material = @import("../../gfx/material.zig");
const std = @import("std");
const c = @import("../../c.zig");
const colors = @import("../../colors.zig");
const geom = @import("../../geom.zig");
const types = @import("../types.zig");
const UiComponent = @import("../component.zig").UiComponent;
const dpi = @import("../../dpi.zig");
const FirstFrameGuard = @import("../first_frame_guard.zig").FirstFrameGuard;
const ExpandingOverlay = @import("expanding_overlay.zig").ExpandingOverlay;
const GlyphBadge = @import("glyph_badge.zig").GlyphBadge;

const log = std.log.scoped(.help_overlay);

const Shortcut = struct { key: []const u8, desc: []const u8 };
const shortcuts = [_]Shortcut{
    .{ .key = "Click terminal", .desc = "Expand to full screen" },
    .{ .key = "ESC (hold)", .desc = "Collapse to grid view" },
    .{ .key = "⌘↑/↓/←/→", .desc = "Navigate grid" },
    .{ .key = "⌘1–⌘9/⌘0", .desc = "Jump to a grid slot" },
    .{ .key = "⌘↵", .desc = "Expand focused terminal" },
    .{ .key = "⌘T", .desc = "Open worktree picker" },
    .{ .key = "⌘O", .desc = "Open recent folders" },
    .{ .key = "⌘P", .desc = "Open pull requests" },
    .{ .key = "⌘?", .desc = "Open help" },
    .{ .key = "⌘N", .desc = "Spawn new terminal" },
    .{ .key = "⌘⇧+ / ⌘⇧-", .desc = "Adjust font size" },
    .{ .key = "⌘D", .desc = "Show git diff" },
    .{ .key = "⌘R", .desc = "Open reader mode" },
    .{ .key = "⌘K", .desc = "Clear terminal" },
    .{ .key = "⌘W", .desc = "Delete terminal" },
    .{ .key = "⌘,", .desc = "Open config file" },
    .{ .key = "Drag (full view)", .desc = "Select text" },
    .{ .key = "⌘C", .desc = "Copy selection to clipboard" },
    .{ .key = "⌘V", .desc = "Paste clipboard into terminal" },
    .{ .key = "Mouse wheel", .desc = "Scroll history" },
};

const TextTex = struct {
    tex: *c.SDL_Texture,
    w: c_int,
    h: c_int,
};

const ShortcutTex = struct {
    key: TextTex,
    desc: TextTex,
};

const Cache = struct {
    title_font_size: c_int,
    key_font_size: c_int,
    title: TextTex,
    shortcuts: [shortcuts.len]ShortcutTex,
    theme_fg: c.SDL_Color,
    font_generation: u64,
};

pub const HelpOverlayComponent = struct {
    allocator: std.mem.Allocator,
    overlay: ExpandingOverlay = ExpandingOverlay.init(0, help_button_margin, help_button_size_small, help_button_size_large, help_button_animation_duration_ms),
    cache: ?*Cache = null,
    first_frame: FirstFrameGuard = .{},
    badge: GlyphBadge = .{ .text = "⌘?" },
    const help_button_size_small: c_int = 40;
    const help_button_size_large: c_int = 440;
    const help_button_margin: c_int = 20;
    const help_button_animation_duration_ms = @import("../../anim/easing.zig").popover_ms;
    const line_height: c_int = 28;

    pub fn create(allocator: std.mem.Allocator) !UiComponent {
        const comp = try allocator.create(HelpOverlayComponent);
        comp.* = .{ .allocator = allocator };

        return UiComponent{
            .ptr = comp,
            .vtable = &vtable,
            .z_index = 1000,
        };
    }

    fn deinit(self: *HelpOverlayComponent, _: *c.SDL_Renderer) void {
        self.badge.deinit();
        self.destroyCache();
        self.allocator.destroy(self);
    }

    fn handleEvent(self_ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, _: *types.UiActionQueue) bool {
        const self: *HelpOverlayComponent = @ptrCast(@alignCast(self_ptr));

        switch (event.type) {
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                const mouse_x: c_int = @intFromFloat(event.button.x);
                const mouse_y: c_int = @intFromFloat(event.button.y);
                const rect = self.overlay.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
                const inside = geom.containsPoint(rect, mouse_x, mouse_y);

                if (inside) {
                    switch (self.overlay.state) {
                        .Closed => self.overlay.startExpanding(host.now_ms),
                        .Open => self.overlay.startCollapsing(host.now_ms),
                        else => {},
                    }
                    return true;
                }

                if (self.overlay.state == .Open and !inside) {
                    self.overlay.startCollapsing(host.now_ms);
                    return true;
                }
            },
            c.SDL_EVENT_KEY_DOWN => {
                const key = event.key.key;
                const mod = event.key.mod;
                const has_gui = (mod & c.SDL_KMOD_GUI) != 0;
                const has_blocking_mod = (mod & (c.SDL_KMOD_ALT | c.SDL_KMOD_CTRL)) != 0;
                if (has_gui and !has_blocking_mod and key == c.SDLK_SLASH) {
                    if (self.overlay.state.isOpenOrOpening()) {
                        self.overlay.startCollapsing(host.now_ms);
                    } else {
                        self.overlay.startExpanding(host.now_ms);
                    }
                    return true;
                }
            },
            else => {},
        }

        return false;
    }

    fn hitTest(self_ptr: *anyopaque, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const self: *HelpOverlayComponent = @ptrCast(@alignCast(self_ptr));
        const rect = self.overlay.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
        return geom.containsPoint(rect, x, y);
    }

    fn update(self_ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *HelpOverlayComponent = @ptrCast(@alignCast(self_ptr));
        if (self.overlay.settle(host.now_ms) != null) {
            self.first_frame.markTransition();
        }
    }

    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *HelpOverlayComponent = @ptrCast(@alignCast(self_ptr));
        self.first_frame.markDrawn();
        const cache = if (self.overlay.state == .Closed) null else self.ensureCache(renderer, host.ui_scale, assets, host.theme) catch |err| blk: {
            log.warn("failed to prepare Keyboard Shortcuts: {}", .{err});
            self.overlay.closeImmediately();
            self.first_frame.markTransition();
            assets.pending_toast = "Could not open Keyboard Shortcuts. See the Architect log.";
            break :blk null;
        };
        const rect = self.overlay.rect(host.now_ms, host.window_w, host.window_h, host.ui_scale);
        self.overlay.renderSurface(renderer, rect, host.theme, host.ui_scale);

        if (cache) |ready| {
            const content = self.overlay.contentRect(rect, host.ui_scale);
            const clip = self.overlay.clipContent(renderer, rect, host.ui_scale);
            defer if (clip) |saved| saved.restore();
            renderHelpOverlay(ready, renderer, content, host.ui_scale, host.theme);
        } else {
            self.badge.render(self.allocator, renderer, rect, host.ui_scale, assets, host.theme);
        }
    }

    fn renderHelpOverlay(cache: *const Cache, renderer: *c.SDL_Renderer, rect: geom.Rect, ui_scale: f32, theme: *const colors.Theme) void {
        const scaled_margin: c_int = dpi.scale(help_button_margin, ui_scale);
        const scaled_line_height: c_int = dpi.scale(line_height, ui_scale);
        var y_offset: c_int = rect.y + scaled_margin;

        const title_tex = cache.title;
        const title_x = rect.x + @divFloor(rect.w - title_tex.w, 2);
        _ = c.SDL_RenderTexture(renderer, title_tex.tex, null, &c.SDL_FRect{
            .x = @floatFromInt(title_x),
            .y = @floatFromInt(y_offset),
            .w = @floatFromInt(title_tex.w),
            .h = @floatFromInt(title_tex.h),
        });

        y_offset += title_tex.h + scaled_line_height;

        for (cache.shortcuts) |shortcut_tex| {
            const pad = dpi.scale(4, ui_scale);
            const keycap = geom.Rect{ .x = rect.x + scaled_margin - pad, .y = y_offset - 1, .w = shortcut_tex.key.w + 2 * pad, .h = shortcut_tex.key.h + 2 };
            material.well(renderer, keycap, pad, theme.background, material.alpha(theme.foreground, 52), 0.8);
            _ = c.SDL_RenderTexture(renderer, shortcut_tex.key.tex, null, &c.SDL_FRect{
                .x = @floatFromInt(rect.x + scaled_margin),
                .y = @floatFromInt(y_offset),
                .w = @floatFromInt(shortcut_tex.key.w),
                .h = @floatFromInt(shortcut_tex.key.h),
            });

            _ = c.SDL_RenderTexture(renderer, shortcut_tex.desc.tex, null, &c.SDL_FRect{
                .x = @floatFromInt(rect.x + rect.w - scaled_margin - shortcut_tex.desc.w),
                .y = @floatFromInt(y_offset),
                .w = @floatFromInt(shortcut_tex.desc.w),
                .h = @floatFromInt(shortcut_tex.desc.h),
            });

            y_offset += scaled_line_height;
        }
    }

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

    fn destroyCache(self: *HelpOverlayComponent) void {
        if (self.cache) |cache| {
            c.SDL_DestroyTexture(cache.title.tex);
            for (cache.shortcuts) |shortcut_tex| {
                c.SDL_DestroyTexture(shortcut_tex.key.tex);
                c.SDL_DestroyTexture(shortcut_tex.desc.tex);
            }
            self.allocator.destroy(cache);
            self.cache = null;
        }
    }

    fn ensureCache(self: *HelpOverlayComponent, renderer: *c.SDL_Renderer, ui_scale: f32, assets: *types.UiAssets, theme: *const colors.Theme) !*Cache {
        const cache_store = assets.font_cache orelse return error.FontUnavailable;
        const title_font_size: c_int = dpi.scale(20, ui_scale);
        const key_font_size: c_int = dpi.scale(16, ui_scale);
        const fg = theme.foreground;

        if (self.cache) |cache| {
            if (cache.title_font_size == title_font_size and
                cache.key_font_size == key_font_size and
                cache.theme_fg.r == fg.r and cache.theme_fg.g == fg.g and cache.theme_fg.b == fg.b and
                cache.font_generation == cache_store.generation)
            {
                return cache;
            }
            self.destroyCache();
        }

        const cache = try self.allocator.create(Cache);
        errdefer self.allocator.destroy(cache);

        const title_fonts = try cache_store.get(title_font_size);
        const key_fonts = try cache_store.get(key_font_size);

        const title_text = "Keyboard Shortcuts";
        const title_color = c.SDL_Color{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 255 };
        const title_tex = try makeTextTexture(renderer, title_fonts.regular, title_text, title_color);
        errdefer c.SDL_DestroyTexture(title_tex.tex);

        const key_color = c.SDL_Color{ .r = 97, .g = 175, .b = 239, .a = 255 };
        const desc_color = c.SDL_Color{ .r = 171, .g = 178, .b = 191, .a = 255 };

        var shortcut_tex: [shortcuts.len]ShortcutTex = undefined;
        var initialized: usize = 0;
        errdefer for (shortcut_tex[0..initialized]) |st| {
            c.SDL_DestroyTexture(st.key.tex);
            c.SDL_DestroyTexture(st.desc.tex);
        };
        for (shortcuts, 0..) |shortcut, idx| {
            const key_tex = try makeTextTexture(renderer, key_fonts.regular, shortcut.key, key_color);
            errdefer c.SDL_DestroyTexture(key_tex.tex);
            const desc_tex = try makeTextTexture(renderer, key_fonts.regular, shortcut.desc, desc_color);
            shortcut_tex[idx] = .{ .key = key_tex, .desc = desc_tex };
            initialized += 1;
        }

        cache.* = .{
            .title_font_size = title_font_size,
            .key_font_size = key_font_size,
            .title = title_tex,
            .shortcuts = shortcut_tex,
            .theme_fg = fg,
            .font_generation = cache_store.generation,
        };

        self.cache = cache;

        const scaled_lh: c_int = dpi.scale(line_height, ui_scale);
        const scaled_padding: c_int = dpi.scale(2 * help_button_margin, ui_scale);
        const content_height = scaled_padding + title_tex.h + scaled_lh + @as(c_int, @intCast(shortcuts.len)) * scaled_lh;
        self.overlay.setContentHeight(content_height);

        return cache;
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        const self: *HelpOverlayComponent = @ptrCast(@alignCast(self_ptr));
        self.deinit(renderer);
    }

    fn wantsFrame(self_ptr: *anyopaque, _: *const types.UiHost) bool {
        const self: *HelpOverlayComponent = @ptrCast(@alignCast(self_ptr));
        return self.overlay.isAnimating() or self.first_frame.wantsFrame();
    }

    pub const vtable = UiComponent.VTable{
        .handleEvent = handleEvent,
        .hitTest = hitTest,
        .update = update,
        .render = render,
        .deinit = deinitComp,
        .wantsFrame = wantsFrame,
    };
};

test "finished collapse demands a frame to draw the collapsed badge" {
    var component = HelpOverlayComponent{ .allocator = std.testing.allocator };
    var host: types.UiHost = undefined;
    var actions = types.UiActionQueue.init(std.testing.allocator);
    defer actions.deinit();

    component.overlay.state = .Open;
    component.overlay.startCollapsing(0);
    component.first_frame.markDrawn();

    host.now_ms = component.overlay.duration_ms;
    HelpOverlayComponent.update(&component, &host, &actions);
    try std.testing.expectEqual(ExpandingOverlay.State.Closed, component.overlay.state);
    try std.testing.expect(HelpOverlayComponent.wantsFrame(&component, &host));

    component.first_frame.markDrawn();
    try std.testing.expect(!HelpOverlayComponent.wantsFrame(&component, &host));
}

test "help stays closed when it cannot prepare its content" {
    var component = HelpOverlayComponent{ .allocator = std.testing.allocator };
    const surface = c.SDL_CreateSurface(800, 800, c.SDL_PIXELFORMAT_RGBA8888) orelse return error.SurfaceFailed;
    defer c.SDL_DestroySurface(surface);
    const renderer = c.SDL_CreateSoftwareRenderer(surface) orelse return error.RendererFailed;
    defer c.SDL_DestroyRenderer(renderer);

    const theme = colors.Theme.default();
    var host: types.UiHost = undefined;
    host.now_ms = 0;
    host.window_w = 800;
    host.window_h = 800;
    host.ui_scale = 1;
    host.theme = &theme;
    var assets: types.UiAssets = .{};

    component.overlay.startExpanding(host.now_ms);
    HelpOverlayComponent.render(&component, &host, renderer, &assets);
    try std.testing.expectEqual(ExpandingOverlay.State.Closed, component.overlay.state);
    try std.testing.expect(assets.pending_toast != null);

    assets.pending_toast = null;
    HelpOverlayComponent.render(&component, &host, renderer, &assets);
    try std.testing.expect(assets.pending_toast == null);
}
