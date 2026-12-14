const std = @import("std");

pub const Rect = struct {
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,
};

pub fn containsPoint(r: Rect, x: c_int, y: c_int) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

/// Area of the rectangle in pixels.
pub fn area(r: Rect) c_int {
    return r.w * r.h;
}

test "area of a rectangle is width times height" {
    try std.testing.expectEqual(@as(c_int, 12), area(.{ .x = 0, .y = 0, .w = 3, .h = 4 }));
}
