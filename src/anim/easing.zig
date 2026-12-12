const std = @import("std");

pub const layout_ms: i64 = 260;
pub const overlay_ms: i64 = 210;
pub const popover_ms: i64 = 180;
pub const feedback_ms: i64 = 130;
pub const fade_ms: i64 = 160;

/// Finite, critically damped unit step. Normalizing at the deadline keeps
/// texture sizes and opacity in range, including after a missed frame.
pub fn spring(t: f32) f32 {
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    const rate = 7.0;
    const x = rate * t;
    return (1 - (1 + x) * @exp(-x)) / (1 - (1 + rate) * @exp(-rate));
}

pub fn progress(elapsed: i64, duration: i64) f32 {
    if (elapsed >= duration) return 1;
    return spring(@as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(duration)));
}

/// Retarget a visual value without a jump. A settled transition stops
/// requesting frames in update(), even if the control is no longer drawn.
pub const Response = struct {
    start: f32 = 0,
    value: f32 = 0,
    target: f32 = 0,
    since: i64 = 0,

    pub fn retarget(self: *Response, target: f32, now: i64, enabled: bool) void {
        if (target == self.target and enabled) return;
        self.start = self.value;
        self.target = target;
        self.since = now;
        if (!enabled) self.value = target;
    }

    pub fn update(self: *Response, now: i64) bool {
        if (!self.active()) return false;
        const t = progress(now - self.since, feedback_ms);
        self.value = if (t == 1) self.target else self.start + (self.target - self.start) * t;
        return true;
    }

    pub fn active(self: Response) bool {
        return self.value != self.target;
    }
};

test "spring is finite, monotonic and bounded across frame skips" {
    try std.testing.expectEqual(@as(f32, 0), progress(-1, layout_ms));
    try std.testing.expectEqual(@as(f32, 1), progress(0, 0));
    var last: f32 = 0;
    for (0..layout_ms + 1) |i| {
        const value = progress(@intCast(i), layout_ms);
        try std.testing.expect(value >= last and value <= 1);
        last = value;
    }
    try std.testing.expectEqual(@as(f32, 1), last);
    try std.testing.expect(progress(80, layout_ms) > 0.6);
}

test "feedback reverses continuously, settles once and respects reduced motion" {
    var response: Response = .{};
    response.retarget(1, 10, true);
    try std.testing.expect(response.update(40));
    const mid = response.value;
    try std.testing.expect(mid > 0 and mid < 1);
    response.retarget(0, 40, true);
    try std.testing.expect(response.update(40));
    try std.testing.expectEqual(mid, response.value);
    try std.testing.expect(response.update(40 + feedback_ms));
    try std.testing.expect(!response.active());
    try std.testing.expect(!response.update(1000));
    response.retarget(1, 1000, true);
    response.retarget(1, 1001, false);
    try std.testing.expectEqual(@as(f32, 1), response.value);
    try std.testing.expect(!response.active());
}
