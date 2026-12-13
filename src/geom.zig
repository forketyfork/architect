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
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.w and b.y < a.y + a.h;
}

test "intersects reports overlapping squares" {
    const std = @import("std");
    const a = Rect{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const b = Rect{ .x = 5, .y = 5, .w = 10, .h = 10 };
    try std.testing.expect(intersects(a, b));
}
