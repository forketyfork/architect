const std = @import("std");
const c = @import("../../c.zig");
const colors = @import("../../colors.zig");
const dpi = @import("../../dpi.zig");
const geom = @import("../../geom.zig");
const text_render = @import("../text_render.zig");
const types = @import("../types.zig");

/// Cached texture for a small static text badge (e.g. the "⌘O" hint shown on
/// collapsed overlays). Rasterizing the text and destroying the texture every
/// frame forces SDL's Metal backend to flush its command queue on each
/// destroy, which can block on drawable acquisition for hundreds of
/// milliseconds while the app is rendering continuously.
pub const GlyphBadge = struct {
    text: [:0]const u8,
    emoji_aware: bool = false,
    fit_width: bool = false,
    texture: ?*c.SDL_Texture = null,
    w: f32 = 0,
    h: f32 = 0,
    font_size: c_int = 0,
    font_generation: u64 = 0,
    fg: c.SDL_Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },

    pub fn deinit(self: *GlyphBadge) void {
        if (self.texture) |tex| {
            c.SDL_DestroyTexture(tex);
            self.texture = null;
        }
    }

    /// Renders the badge centered in `rect`, rebuilding the cached texture
    /// only when the font size, font generation, or theme color changes.
    pub fn render(
        self: *GlyphBadge,
        allocator: std.mem.Allocator,
        renderer: *c.SDL_Renderer,
        rect: geom.Rect,
        ui_scale: f32,
        assets: *types.UiAssets,
        theme: *const colors.Theme,
    ) void {
        const fg = theme.foreground;
        self.renderWithColor(allocator, renderer, rect, ui_scale, assets, .{ .r = fg.r, .g = fg.g, .b = fg.b, .a = 255 });
    }

    pub fn renderWithColor(
        self: *GlyphBadge,
        allocator: std.mem.Allocator,
        renderer: *c.SDL_Renderer,
        rect: geom.Rect,
        ui_scale: f32,
        assets: *types.UiAssets,
        fg_color: c.SDL_Color,
    ) void {
        const cache = assets.font_cache orelse return;
        const font_size = dpi.scale(@max(12, @min(20, @divFloor(rect.h, 2))), ui_scale);

        const stale = self.texture == null or
            self.font_size != font_size or
            self.font_generation != cache.generation or
            !colors.colorsEqual(self.fg, fg_color);
        if (stale) {
            self.deinit();

            const fonts = cache.get(font_size) catch return;
            var texture: *c.SDL_Texture = undefined;
            var width: f32 = 0;
            var height: f32 = 0;
            if (self.emoji_aware) {
                const rendered = text_render.makeTextTexture(
                    allocator,
                    renderer,
                    .{ .text = fonts.regular, .emoji = fonts.emoji },
                    self.text[0..self.text.len],
                    fg_color,
                ) catch return;
                texture = rendered.tex;
                width = @floatFromInt(rendered.w);
                height = @floatFromInt(rendered.h);
            } else {
                const surface = c.TTF_RenderText_Blended(fonts.regular, self.text.ptr, @intCast(self.text.len), fg_color) orelse return;
                defer c.SDL_DestroySurface(surface);

                texture = c.SDL_CreateTextureFromSurface(renderer, surface) orelse return;
                _ = c.SDL_GetTextureSize(texture, &width, &height);
            }
            self.w = width;
            self.h = height;
            self.texture = texture;
            self.font_size = font_size;
            self.font_generation = cache.generation;
            self.fg = fg_color;
        }

        const texture = self.texture orelse return;
        const natural = GlyphSize{ .width = self.w, .height = self.h };
        const size = if (self.fit_width) fitGlyphSize(rect.w, ui_scale, natural) else natural;
        const text_x = rect.x + @divFloor(rect.w - @as(c_int, @intFromFloat(size.width)), 2);
        const text_y = rect.y + @divFloor(rect.h - @as(c_int, @intFromFloat(size.height)), 2);
        _ = c.SDL_RenderTexture(renderer, texture, null, &c.SDL_FRect{
            .x = @floatFromInt(text_x),
            .y = @floatFromInt(text_y),
            .w = size.width,
            .h = size.height,
        });
    }
};

const glyph_horizontal_padding: c_int = 8;
const GlyphSize = struct {
    width: f32,
    height: f32,
};

fn fitGlyphSize(rect_width: c_int, ui_scale: f32, size: GlyphSize) GlyphSize {
    const max_width: c_int = @max(1, rect_width - dpi.scale(glyph_horizontal_padding, ui_scale));
    const max_width_f: f32 = @floatFromInt(max_width);
    if (size.width <= max_width_f) return size;

    const scale = max_width_f / size.width;
    return .{ .width = max_width_f, .height = size.height * scale };
}

test "PR id glyph scales to fit the pill" {
    const fitted = fitGlyphSize(40, 1, .{ .width = 50, .height = 25 });
    try std.testing.expectEqual(@as(f32, 32), fitted.width);
    try std.testing.expectEqual(@as(f32, 16), fitted.height);

    const short = fitGlyphSize(40, 1, .{ .width = 24, .height = 12 });
    try std.testing.expectEqual(@as(f32, 24), short.width);
    try std.testing.expectEqual(@as(f32, 12), short.height);
}
