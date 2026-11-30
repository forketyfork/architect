const std = @import("std");
const builtin = @import("builtin");
const env = @import("env.zig");

const log = std.log.scoped(.font_paths);

pub const FontPaths = struct {
    regular: [:0]const u8,
    bold: [:0]const u8,
    italic: [:0]const u8,
    bold_italic: [:0]const u8,
    symbol_fallback: ?[:0]const u8,
    symbol_fallback_secondary: ?[:0]const u8,
    emoji_fallback: ?[:0]const u8,
    allocator: std.mem.Allocator,
    io: std.Io,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, font_family: ?[]const u8) !FontPaths {
        if (builtin.target.os.tag != .macos) {
            log.err("Only macOS is supported", .{});
            return error.UnsupportedPlatform;
        }

        var paths: FontPaths = undefined;
        paths.allocator = allocator;
        paths.io = io;

        const selected_family = if (font_family) |ff| if (ff.len > 0) ff else default_font_family else default_font_family;

        if (findSystemFont(allocator, io, selected_family, "Regular")) |regular_path| {
            paths.regular = regular_path;
        } else |_| {
            if (font_family) |requested| {
                log.warn("Font family '{s}' not found, falling back to {s}", .{ requested, default_font_family });
            }
            paths.regular = try findSystemFont(allocator, io, default_font_family, "Regular");
        }

        const regular_is_ttc = std.mem.endsWith(u8, paths.regular, ".ttc");

        if (findSystemFont(allocator, io, selected_family, "Bold")) |bold_path| {
            paths.bold = bold_path;
        } else |_| {
            if (regular_is_ttc) {
                log.info("Using TTC file for Bold variant: {s}", .{paths.regular});
                paths.bold = try allocator.dupeSentinel(u8, paths.regular, 0);
            } else if (font_family != null and !std.mem.eql(u8, selected_family, default_font_family)) {
                paths.bold = findSystemFont(allocator, io, default_font_family, "Bold") catch try allocator.dupeSentinel(u8, paths.regular, 0);
            } else {
                paths.bold = try allocator.dupeSentinel(u8, paths.regular, 0);
            }
        }

        if (findSystemFont(allocator, io, selected_family, "Italic")) |italic_path| {
            paths.italic = italic_path;
        } else |_| {
            if (regular_is_ttc) {
                log.info("Using TTC file for Italic variant: {s}", .{paths.regular});
                paths.italic = try allocator.dupeSentinel(u8, paths.regular, 0);
            } else if (font_family != null and !std.mem.eql(u8, selected_family, default_font_family)) {
                paths.italic = findSystemFont(allocator, io, default_font_family, "Italic") catch try allocator.dupeSentinel(u8, paths.regular, 0);
            } else {
                paths.italic = try allocator.dupeSentinel(u8, paths.regular, 0);
            }
        }

        if (findSystemFont(allocator, io, selected_family, "BoldItalic")) |bold_italic_path| {
            paths.bold_italic = bold_italic_path;
        } else |_| {
            if (regular_is_ttc) {
                log.info("Using TTC file for BoldItalic variant: {s}", .{paths.regular});
                paths.bold_italic = try allocator.dupeSentinel(u8, paths.regular, 0);
            } else if (font_family != null and !std.mem.eql(u8, selected_family, default_font_family)) {
                paths.bold_italic = findSystemFont(allocator, io, default_font_family, "BoldItalic") catch try allocator.dupeSentinel(u8, paths.regular, 0);
            } else {
                paths.bold_italic = try allocator.dupeSentinel(u8, paths.regular, 0);
            }
        }

        paths.symbol_fallback = try allocator.dupeSentinel(u8, "/System/Library/Fonts/Supplemental/Arial Unicode.ttf", 0);
        const stix_path = "/System/Library/Fonts/Supplemental/STIXTwoMath.otf";
        paths.symbol_fallback_secondary = if (std.Io.Dir.accessAbsolute(io, stix_path, .{})) |_|
            try allocator.dupeSentinel(u8, stix_path, 0)
        else |_|
            null;
        paths.emoji_fallback = try allocator.dupeSentinel(u8, "/System/Library/Fonts/Apple Color Emoji.ttc", 0);

        return paths;
    }

    pub fn deinit(self: *FontPaths) void {
        self.allocator.free(self.regular);
        self.allocator.free(self.bold);
        self.allocator.free(self.italic);
        self.allocator.free(self.bold_italic);
        if (self.symbol_fallback) |fallback| {
            self.allocator.free(fallback);
        }
        if (self.symbol_fallback_secondary) |fallback| {
            self.allocator.free(fallback);
        }
        if (self.emoji_fallback) |fallback| {
            self.allocator.free(fallback);
        }
    }
};

const default_font_family = "SFNSMono";

fn findSystemFont(allocator: std.mem.Allocator, io: std.Io, font_family: []const u8, style: []const u8) ![:0]const u8 {
    const search_dirs = [_][]const u8{
        "/System/Library/Fonts",
        "/Library/Fonts",
    };

    const home = env.get("HOME");
    const style_suffix = style;

    for (search_dirs) |dir| {
        if (searchFontInDirectory(allocator, io, dir, font_family, style_suffix)) |path| {
            return path;
        } else |_| {}
    }

    if (home) |h| {
        const user_fonts_dir = try allocator.print("{s}/Library/Fonts", .{h});
        defer allocator.free(user_fonts_dir);

        if (searchFontInDirectory(allocator, io, user_fonts_dir, font_family, style_suffix)) |path| {
            return path;
        } else |_| {}
    }

    log.err("Font not found: {s} {s}", .{ font_family, style });
    return error.FontNotFound;
}

fn searchFontInDirectory(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, font_family: []const u8, style_suffix: []const u8) ![:0]const u8 {
    const extensions = [_][]const u8{ "otf", "ttf", "ttc" };

    for (extensions) |ext| {
        const font_path = try allocator.print("{s}/{s}-{s}.{s}", .{ dir_path, font_family, style_suffix, ext });
        defer allocator.free(font_path);

        std.Io.Dir.accessAbsolute(io, font_path, .{}) catch |err| {
            log.debug("font not found at {s}: {}", .{ font_path, err });
            continue;
        };
        log.info("Found font: {s}", .{font_path});
        return allocator.dupeSentinel(u8, font_path, 0);
    }

    for (extensions) |ext| {
        const font_path = try allocator.print("{s}/{s}{s}.{s}", .{ dir_path, font_family, style_suffix, ext });
        defer allocator.free(font_path);

        std.Io.Dir.accessAbsolute(io, font_path, .{}) catch |err| {
            log.debug("font not found at {s}: {}", .{ font_path, err });
            continue;
        };
        log.info("Found font: {s}", .{font_path});
        return allocator.dupeSentinel(u8, font_path, 0);
    }

    if (std.mem.eql(u8, style_suffix, "Regular")) {
        for (extensions) |ext| {
            const font_path = try allocator.print("{s}/{s}.{s}", .{ dir_path, font_family, ext });
            defer allocator.free(font_path);

            std.Io.Dir.accessAbsolute(io, font_path, .{}) catch |err| {
                log.debug("font not found at {s}: {}", .{ font_path, err });
                continue;
            };
            log.info("Found font: {s}", .{font_path});
            return allocator.dupeSentinel(u8, font_path, 0);
        }
    }

    const ttc_path = try allocator.print("{s}/{s}.ttc", .{ dir_path, font_family });
    defer allocator.free(ttc_path);
    if (std.Io.Dir.accessAbsolute(io, ttc_path, .{})) {
        log.info("Found TTC file containing {s} variant: {s}", .{ style_suffix, ttc_path });
        return allocator.dupeSentinel(u8, ttc_path, 0);
    } else |_| {}

    log.info("Recursively searching {s} for {s} {s}", .{ dir_path, font_family, style_suffix });

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| {
        log.warn("Could not open directory {s}: {}", .{ dir_path, err });
        return error.FontNotFound;
    };
    defer dir.close(io);

    var walker = dir.walk(allocator) catch |err| {
        log.warn("Could not walk directory {s}: {}", .{ dir_path, err });
        return error.FontNotFound;
    };
    defer walker.deinit();

    while (walker.next(io)) |maybe_entry| {
        const entry = maybe_entry orelse break;
        if (entry.kind != .file) continue;

        const basename = entry.basename;
        const has_valid_ext = blk: {
            for (extensions) |ext| {
                if (std.mem.endsWith(u8, basename, ext)) break :blk true;
            }
            break :blk false;
        };
        if (!has_valid_ext) continue;

        const matches = blk: {
            const pattern1 = try allocator.print("{s}-{s}.", .{ font_family, style_suffix });
            defer allocator.free(pattern1);
            if (std.mem.indexOf(u8, basename, pattern1)) |_| break :blk true;

            const pattern2 = try allocator.print("{s}{s}.", .{ font_family, style_suffix });
            defer allocator.free(pattern2);
            if (std.mem.indexOf(u8, basename, pattern2)) |_| break :blk true;

            if (std.mem.eql(u8, style_suffix, "Regular")) {
                const pattern3 = try allocator.print("{s}.", .{font_family});
                defer allocator.free(pattern3);
                if (std.mem.indexOf(u8, basename, pattern3)) |_| {
                    const has_style_marker = std.mem.indexOf(u8, basename, "-") orelse std.mem.indexOf(u8, basename, "Bold") orelse std.mem.indexOf(u8, basename, "Italic") orelse std.mem.indexOf(u8, basename, "Light") orelse std.mem.indexOf(u8, basename, "Medium");
                    if (has_style_marker == null) break :blk true;
                }
            }

            break :blk false;
        };

        if (matches) {
            const full_path = try allocator.print("{s}/{s}", .{ dir_path, entry.path });
            defer allocator.free(full_path);
            log.info("Found font via recursive search: {s}", .{full_path});
            return allocator.dupeSentinel(u8, full_path, 0);
        }

        if (std.mem.endsWith(u8, basename, ".ttc")) {
            const ttc_name_end = basename.len - 4;
            if (std.mem.eql(u8, basename[0..ttc_name_end], font_family)) {
                const full_path = try allocator.print("{s}/{s}", .{ dir_path, entry.path });
                defer allocator.free(full_path);
                log.info("Found TTC file via recursive search containing {s} variant: {s}", .{ style_suffix, full_path });
                return allocator.dupeSentinel(u8, full_path, 0);
            }
        }
    } else |err| {
        log.warn("Error during directory walk: {}", .{err});
    }

    return error.FontNotFound;
}
