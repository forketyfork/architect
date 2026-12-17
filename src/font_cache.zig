const std = @import("std");
const c = @import("c.zig");
const assets = @import("assets");

const log = std.log.scoped(.font_cache);

pub const FontSet = struct {
    regular: *c.TTF_Font,
    bold: ?*c.TTF_Font,
    italic: ?*c.TTF_Font,
    bold_italic: ?*c.TTF_Font,
    symbol_embedded: ?*c.TTF_Font,
    symbol: ?*c.TTF_Font,
    symbol_secondary: ?*c.TTF_Font,
    emoji: ?*c.TTF_Font,

    pub fn close(self: FontSet) void {
        c.TTF_CloseFont(self.regular);
        if (self.bold) |font| c.TTF_CloseFont(font);
        if (self.italic) |font| c.TTF_CloseFont(font);
        if (self.bold_italic) |font| c.TTF_CloseFont(font);
        if (self.symbol_embedded) |font| c.TTF_CloseFont(font);
        if (self.symbol) |font| c.TTF_CloseFont(font);
        if (self.symbol_secondary) |font| c.TTF_CloseFont(font);
        if (self.emoji) |font| c.TTF_CloseFont(font);
    }
};

pub const FontCache = struct {
    allocator: std.mem.Allocator,
    attach_fallbacks: bool = false,
    regular_path: ?[:0]const u8 = null,
    bold_path: ?[:0]const u8 = null,
    italic_path: ?[:0]const u8 = null,
    bold_italic_path: ?[:0]const u8 = null,
    symbol_path: ?[:0]const u8 = null,
    symbol_secondary_path: ?[:0]const u8 = null,
    emoji_path: ?[:0]const u8 = null,
    generation: u64 = 0,
    source_fonts: ?FontSet = null,
    fonts: std.AutoHashMap(c_int, FontSet),
    pub const Error = error{FontUnavailable} || std.mem.Allocator.Error;

    pub fn init(allocator: std.mem.Allocator) FontCache {
        return .{
            .allocator = allocator,
            .fonts = std.AutoHashMap(c_int, FontSet).init(allocator),
        };
    }

    pub fn initWithFallbacks(allocator: std.mem.Allocator, attach_fallbacks: bool) FontCache {
        var cache = init(allocator);
        cache.attach_fallbacks = attach_fallbacks;
        return cache;
    }

    pub fn deinit(self: *FontCache) void {
        self.releaseFonts();
        self.fonts.deinit();
    }

    pub fn setPaths(
        self: *FontCache,
        regular_path: ?[:0]const u8,
        bold_path: ?[:0]const u8,
        italic_path: ?[:0]const u8,
        bold_italic_path: ?[:0]const u8,
        symbol_path: ?[:0]const u8,
        symbol_secondary_path: ?[:0]const u8,
        emoji_path: ?[:0]const u8,
    ) void {
        if (pathsEqual(self.regular_path, regular_path) and
            pathsEqual(self.bold_path, bold_path) and
            pathsEqual(self.italic_path, italic_path) and
            pathsEqual(self.bold_italic_path, bold_italic_path) and
            pathsEqual(self.symbol_path, symbol_path) and
            pathsEqual(self.symbol_secondary_path, symbol_secondary_path) and
            pathsEqual(self.emoji_path, emoji_path))
        {
            return;
        }

        self.regular_path = regular_path;
        self.bold_path = bold_path;
        self.italic_path = italic_path;
        self.bold_italic_path = bold_italic_path;
        self.symbol_path = symbol_path;
        self.symbol_secondary_path = symbol_secondary_path;
        self.emoji_path = emoji_path;
        self.reset();
    }

    pub fn reset(self: *FontCache) void {
        self.releaseFonts();
        self.fonts.deinit();
        self.fonts = std.AutoHashMap(c_int, FontSet).init(self.allocator);
        self.generation +%= 1;
    }

    /// Returns the set by value: the map relocates its entries when a new size
    /// grows it, so a pointer into it would dangle as soon as the caller fetched
    /// another size. The fonts themselves stay valid until `reset` bumps
    /// `generation`.
    pub fn get(self: *FontCache, size: c_int) Error!FontSet {
        if (self.fonts.get(size)) |existing| return existing;
        try self.fonts.ensureUnusedCapacity(1);

        // SDL_ttf copies share the open file even if an update replaces its path.
        const source = self.source_fonts orelse blk: {
            const opened = try self.openSources(size);
            self.source_fonts = opened;
            break :blk opened;
        };
        var fonts = FontSet{
            .regular = try copyFont(source.regular, size, "regular"),
            .bold = null,
            .italic = null,
            .bold_italic = null,
            .symbol_embedded = null,
            .symbol = null,
            .symbol_secondary = null,
            .emoji = null,
        };
        errdefer fonts.close();
        if (source.bold) |font| fonts.bold = try copyFont(font, size, "bold");
        if (source.italic) |font| fonts.italic = try copyFont(font, size, "italic");
        if (source.bold_italic) |font| fonts.bold_italic = try copyFont(font, size, "bold-italic");
        if (source.symbol_embedded) |font| fonts.symbol_embedded = try copyFont(font, size, "Symbols Nerd Font");
        if (source.symbol) |font| fonts.symbol = try copyFont(font, size, "symbol fallback");
        if (source.symbol_secondary) |font| fonts.symbol_secondary = try copyFont(font, size, "symbol fallback (secondary)");
        if (source.emoji) |font| fonts.emoji = try copyFont(font, size, "emoji fallback");

        if (self.attach_fallbacks) {
            attachFallback(fonts.regular, fonts.symbol_embedded, "Symbols Nerd Font");
            attachFallback(fonts.regular, fonts.symbol, "symbol");
            attachFallback(fonts.regular, fonts.symbol_secondary, "symbol (secondary)");
            attachFallback(fonts.regular, fonts.emoji, "emoji");
        }

        self.fonts.putAssumeCapacity(size, fonts);
        return fonts;
    }

    fn openSources(self: *const FontCache, size: c_int) error{FontUnavailable}!FontSet {
        const regular_path = self.regular_path orelse return error.FontUnavailable;
        return .{
            .regular = try openRequiredFont(regular_path, size, "regular"),
            .bold = openOptionalFont(self.bold_path, size, "bold"),
            .italic = openOptionalFont(self.italic_path, size, "italic"),
            .bold_italic = openOptionalFont(self.bold_italic_path, size, "bold-italic"),
            .symbol_embedded = openEmbeddedFont(assets.symbols_nerd_font, size, "Symbols Nerd Font"),
            .symbol = openOptionalFont(self.symbol_path, size, "symbol fallback"),
            .symbol_secondary = openOptionalFont(self.symbol_secondary_path, size, "symbol fallback (secondary)"),
            .emoji = openOptionalFont(self.emoji_path, size, "emoji fallback"),
        };
    }

    fn releaseFonts(self: *FontCache) void {
        var it = self.fonts.valueIterator();
        while (it.next()) |font| {
            font.*.close();
        }
        if (self.source_fonts) |fonts| fonts.close();
        self.source_fonts = null;
    }

    fn copyFont(source: *c.TTF_Font, size: c_int, label: []const u8) error{FontUnavailable}!*c.TTF_Font {
        const font = c.TTF_CopyFont(source) orelse {
            log.err("Failed to copy {s} font: {s}", .{ label, c.SDL_GetError() });
            return error.FontUnavailable;
        };
        errdefer c.TTF_CloseFont(font);
        const point_size: f32 = @floatFromInt(size);
        if (c.TTF_GetFontSize(font) != point_size and !c.TTF_SetFontSize(font, point_size)) {
            log.err("Failed to set {s} font to {d} points: {s}", .{ label, size, c.SDL_GetError() });
            return error.FontUnavailable;
        }
        _ = c.TTF_SetFontDirection(font, c.TTF_DIRECTION_LTR);
        return font;
    }

    fn openRequiredFont(path: [:0]const u8, size: c_int, label: []const u8) error{FontUnavailable}!*c.TTF_Font {
        const font = c.TTF_OpenFont(path.ptr, @floatFromInt(size)) orelse {
            log.err("Failed to open {s} font: {s}", .{ label, c.SDL_GetError() });
            return error.FontUnavailable;
        };
        _ = c.TTF_SetFontDirection(font, c.TTF_DIRECTION_LTR);
        return font;
    }

    fn openOptionalFont(path_opt: ?[:0]const u8, size: c_int, label: []const u8) ?*c.TTF_Font {
        const path = path_opt orelse return null;
        const font = c.TTF_OpenFont(path.ptr, @floatFromInt(size));
        if (font == null) {
            log.warn("Failed to open {s} font: {s}", .{ label, c.SDL_GetError() });
            return null;
        }
        _ = c.TTF_SetFontDirection(font.?, c.TTF_DIRECTION_LTR);
        return font;
    }

    fn openEmbeddedFont(data: []const u8, size: c_int, label: []const u8) ?*c.TTF_Font {
        const stream = c.SDL_IOFromConstMem(data.ptr, data.len) orelse {
            log.warn("Failed to open {s} font stream: {s}", .{ label, c.SDL_GetError() });
            return null;
        };
        const font = c.TTF_OpenFontIO(stream, true, @floatFromInt(size));
        if (font == null) {
            log.warn("Failed to open {s} font: {s}", .{ label, c.SDL_GetError() });
            return null;
        }
        _ = c.TTF_SetFontDirection(font.?, c.TTF_DIRECTION_LTR);
        return font;
    }

    fn attachFallback(main_font: *c.TTF_Font, fallback: ?*c.TTF_Font, label: []const u8) void {
        const fallback_font = fallback orelse return;
        if (!c.TTF_AddFallbackFont(main_font, fallback_font)) {
            log.warn("Failed to attach {s} fallback: {s}", .{ label, c.SDL_GetError() });
        }
    }

    fn pathsEqual(a: ?[:0]const u8, b: ?[:0]const u8) bool {
        if (a == null) return b == null;
        if (b == null) return false;
        return std.mem.eql(u8, std.mem.sliceTo(a.?, 0), std.mem.sliceTo(b.?, 0));
    }
};

test "font sets returned by get stay valid after later sizes grow the cache" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(c.TTF_Init());
    defer c.TTF_Quit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    const font_path = try std.fs.path.joinZ(allocator, &.{ tmp_path, "regular.ttf" });
    defer allocator.free(font_path);
    {
        const file = try std.Io.Dir.createFileAbsolute(io, font_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, assets.symbols_nerd_font);
    }

    var cache = FontCache.init(allocator);
    defer cache.deinit();
    cache.setPaths(font_path, null, null, null, null, null, null);

    // Callers routinely fetch a second size (e.g. a title font) while still
    // holding the first one; inserting enough sizes forces the map to grow.
    const first = try cache.get(10);
    var size: c_int = 11;
    while (size < 40) : (size += 1) {
        _ = try cache.get(size);
    }

    try std.testing.expectEqual((try cache.get(10)).regular, first.regular);
}

test "uncached sizes can render after the installed font file is removed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(c.TTF_Init());
    defer c.TTF_Quit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    const font_path = try std.fs.path.joinZ(allocator, &.{ tmp_path, "regular.ttf" });
    defer allocator.free(font_path);
    {
        const file = try std.Io.Dir.createFileAbsolute(io, font_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, assets.symbols_nerd_font);
    }

    var cache = FontCache.initWithFallbacks(allocator, true);
    defer cache.deinit();
    cache.setPaths(font_path, font_path, null, null, null, null, null);

    const first = try cache.get(16);
    try tmp.dir.deleteFile(io, "regular.ttf");
    const larger = try cache.get(40);

    try std.testing.expectEqual(@as(f32, 16), c.TTF_GetFontSize(first.regular));
    try std.testing.expectEqual(@as(f32, 40), c.TTF_GetFontSize(larger.regular));
    try std.testing.expectEqual(@as(f32, 40), c.TTF_GetFontSize(larger.bold orelse return error.MissingBoldFont));
    const glyph = "\u{e0b0}";
    const surface: *c.SDL_Surface = c.TTF_RenderText_Blended(larger.regular, glyph, glyph.len, .{ .r = 255, .g = 255, .b = 255, .a = 255 }) orelse return error.SurfaceFailed;
    defer c.SDL_DestroySurface(surface);
    try std.testing.expect(surface.w > 0 and surface.h > 0);
}
