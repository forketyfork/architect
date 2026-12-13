pub const Rect = struct {
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,
};

pub fn containsPoint(r: Rect, x: c_int, y: c_int) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

pub fn intersects(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

test "intersects reports overlapping squares" {
    const std = @import("std");
    const a = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const b = Rect{ .x = 5, .y = 5, .w = 10, .h = 10 };
    try std.testing.expect(intersects(a, b));
}

test "intersects uses height for vertical overlap of non-square rects" {
    const std = @import("std");
    const a = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const wide_above = Rect{ .x = 0, .y = -20, .w = 30, .h = 5 };
    try std.testing.expect(!intersects(a, wide_above));
    try std.testing.expect(!intersects(wide_above, a));
    const wide_overlapping = Rect{ .x = -5, .y = 8, .w = 30, .h = 5 };
    try std.testing.expect(intersects(a, wide_overlapping));
    try std.testing.expect(intersects(wide_overlapping, a));
}

test "intersects treats edge-touching and disjoint rects as non-overlapping" {
    const std = @import("std");
    const a = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    try std.testing.expect(!intersects(a, Rect{ .x = 10, .y = 0, .w = 5, .h = 10 }));
    try std.testing.expect(!intersects(a, Rect{ .x = 0, .y = 10, .w = 10, .h = 5 }));
    try std.testing.expect(!intersects(a, Rect{ .x = 20, .y = 20, .w = 5, .h = 5 }));
}
