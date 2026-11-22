//! Key chords accepted by the `send_keys` control operation, such as
//! `enter`, `ctrl+c`, or `shift+tab`.
//!
//! This file is also compiled into the `architect-mcp` helper through the
//! `control` module, so it must stay free of SDL and terminal imports; the
//! app turns a parsed chord into terminal bytes in `input_keys.zig`.

const std = @import("std");

pub const max_chord_bytes: usize = 32;

pub const Named = enum {
    enter,
    tab,
    escape,
    backspace,
    space,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const Key = union(enum) {
    named: Named,
    /// A printable ASCII character other than space, exactly as written.
    char: u8,
};

pub const Chord = struct {
    key: Key,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,

    pub fn hasModifiers(self: Chord) bool {
        return self.ctrl or self.alt or self.shift or self.super;
    }
};

const Modifier = enum { ctrl, alt, shift, super };

const modifier_names = std.StaticStringMap(Modifier).initComptime(.{
    .{ "ctrl", .ctrl },
    .{ "control", .ctrl },
    .{ "alt", .alt },
    .{ "option", .alt },
    .{ "opt", .alt },
    .{ "meta", .alt },
    .{ "shift", .shift },
    .{ "cmd", .super },
    .{ "command", .super },
    .{ "super", .super },
});

const key_names = std.StaticStringMap(Named).initComptime(.{
    .{ "enter", .enter },
    .{ "return", .enter },
    .{ "tab", .tab },
    .{ "escape", .escape },
    .{ "esc", .escape },
    .{ "backspace", .backspace },
    .{ "space", .space },
    .{ "up", .up },
    .{ "down", .down },
    .{ "left", .left },
    .{ "right", .right },
    .{ "home", .home },
    .{ "end", .end },
    .{ "pageup", .page_up },
    .{ "page_up", .page_up },
    .{ "pagedown", .page_down },
    .{ "page_down", .page_down },
    .{ "insert", .insert },
    .{ "delete", .delete },
    .{ "del", .delete },
    .{ "f1", .f1 },
    .{ "f2", .f2 },
    .{ "f3", .f3 },
    .{ "f4", .f4 },
    .{ "f5", .f5 },
    .{ "f6", .f6 },
    .{ "f7", .f7 },
    .{ "f8", .f8 },
    .{ "f9", .f9 },
    .{ "f10", .f10 },
    .{ "f11", .f11 },
    .{ "f12", .f12 },
});

/// Parses `modifier+modifier+key`. Modifier and key names are
/// case-insensitive; a single character is kept as written, so `A` types a
/// capital A and `ctrl++` is Ctrl with the plus key.
pub fn parse(text: []const u8) error{InvalidKey}!Chord {
    if (text.len == 0 or text.len > max_chord_bytes) return error.InvalidKey;

    // The key is everything after the last separator, except that a chord
    // ending in `+` names the plus key itself.
    const key_start: usize = if (text[text.len - 1] == '+') blk: {
        if (text.len > 1 and text[text.len - 2] != '+') return error.InvalidKey;
        break :blk text.len - 1;
    } else if (std.mem.lastIndexOfScalar(u8, text, '+')) |separator|
        separator + 1
    else
        0;

    var chord = Chord{ .key = try parseKey(text[key_start..]) };
    if (key_start == 0) return chord;

    var modifiers = std.mem.splitScalar(u8, text[0 .. key_start - 1], '+');
    while (modifiers.next()) |name| {
        var lower_buf: [max_chord_bytes]u8 = undefined;
        const lower = std.ascii.lowerString(&lower_buf, name);
        const modifier = modifier_names.get(lower) orelse return error.InvalidKey;
        const flag = switch (modifier) {
            .ctrl => &chord.ctrl,
            .alt => &chord.alt,
            .shift => &chord.shift,
            .super => &chord.super,
        };
        if (flag.*) return error.InvalidKey;
        flag.* = true;
    }
    return chord;
}

fn parseKey(name: []const u8) error{InvalidKey}!Key {
    if (name.len == 1) {
        if (name[0] == ' ') return .{ .named = .space };
        if (name[0] < 0x21 or name[0] > 0x7e) return error.InvalidKey;
        return .{ .char = name[0] };
    }
    var lower_buf: [max_chord_bytes]u8 = undefined;
    const lower = std.ascii.lowerString(&lower_buf, name);
    return .{ .named = key_names.get(lower) orelse return error.InvalidKey };
}

test "parse reads named keys, characters, and modifiers" {
    try std.testing.expectEqual(Chord{ .key = .{ .named = .enter } }, try parse("enter"));
    try std.testing.expectEqual(Chord{ .key = .{ .named = .enter } }, try parse("Return"));
    try std.testing.expectEqual(Chord{ .key = .{ .named = .escape } }, try parse("ESC"));
    try std.testing.expectEqual(Chord{ .key = .{ .named = .page_down } }, try parse("PageDown"));
    try std.testing.expectEqual(Chord{ .key = .{ .named = .f12 } }, try parse("f12"));
    try std.testing.expectEqual(Chord{ .key = .{ .named = .space } }, try parse(" "));
    try std.testing.expectEqual(Chord{ .key = .{ .char = 'c' }, .ctrl = true }, try parse("ctrl+c"));
    try std.testing.expectEqual(Chord{ .key = .{ .char = 'C' }, .ctrl = true }, try parse("Control+C"));
    try std.testing.expectEqual(Chord{ .key = .{ .named = .tab }, .shift = true }, try parse("shift+tab"));
    try std.testing.expectEqual(
        Chord{ .key = .{ .named = .left }, .ctrl = true, .alt = true, .shift = true, .super = true },
        try parse("cmd+option+ctrl+shift+left"),
    );
    try std.testing.expect(!(try parse("y")).hasModifiers());
    try std.testing.expect((try parse("alt+b")).hasModifiers());
}

test "parse treats a trailing plus as the plus key" {
    try std.testing.expectEqual(Chord{ .key = .{ .char = '+' } }, try parse("+"));
    try std.testing.expectEqual(Chord{ .key = .{ .char = '+' }, .ctrl = true }, try parse("ctrl++"));
    try std.testing.expectEqual(Chord{ .key = .{ .char = '-' }, .ctrl = true }, try parse("ctrl+-"));
}

test "parse rejects unknown, repeated, and malformed chords" {
    const invalid = [_][]const u8{
        "",
        "ctrl",
        "ctrl+",
        "hyper+c",
        "ctrl+ctrl+c",
        "ctrl+control+c",
        "+c",
        "ctrl++c",
        "ctrlx+",
        "f13",
        "enter+ctrl",
        "\x01",
        "\x7f",
        "\xc3\xa9",
        "ab",
        "ctrl+shift+alt+cmd+pagedown+too-long-to-be-a-key",
    };
    for (invalid) |text| {
        std.testing.expectError(error.InvalidKey, parse(text)) catch |err| {
            std.debug.print("unexpectedly accepted: {s}\n", .{text});
            return err;
        };
    }
}
