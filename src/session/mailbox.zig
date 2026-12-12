const std = @import("std");

/// Owned by one terminal session on the UI thread. Sequence numbers start at
/// one and remain monotonic even after the whole queue has been acknowledged.
pub const Mailbox = struct {
    pub const capacity = 16;

    pub const Message = struct {
        seq: u64,
        from_session_id: ?usize,
        body: []const u8,
    };

    messages: std.ArrayList(Message) = .empty,
    last_seq: u64 = 0,

    pub fn send(self: *Mailbox, allocator: std.mem.Allocator, from: ?usize, body: []const u8) !u64 {
        if (self.messages.items.len == capacity) return error.MailboxFull;
        const copy = try allocator.dupe(u8, body);
        errdefer allocator.free(copy);
        const seq = self.last_seq + 1;
        try self.messages.append(allocator, .{ .seq = seq, .from_session_id = from, .body = copy });
        self.last_seq = seq;
        return seq;
    }

    pub fn acknowledge(self: *Mailbox, allocator: std.mem.Allocator, through: u64) error{FutureSequence}!void {
        if (through > self.last_seq) return error.FutureSequence;
        while (self.messages.items.len > 0 and self.messages.items[0].seq <= through) {
            allocator.free(self.messages.orderedRemove(0).body);
        }
    }

    pub fn deinit(self: *Mailbox, allocator: std.mem.Allocator) void {
        for (self.messages.items) |message| allocator.free(message.body);
        self.messages.deinit(allocator);
        self.* = .{};
    }
};

test "mail survives repeated reads and ack retry without consuming concurrent arrivals" {
    const allocator = std.testing.allocator;
    var mailbox = Mailbox{};
    defer mailbox.deinit(allocator);
    const first = try mailbox.send(allocator, 2, "first");
    const second = try mailbox.send(allocator, null, "second");
    try std.testing.expectEqual(@as(?usize, 2), mailbox.messages.items[0].from_session_id);
    try std.testing.expectError(error.FutureSequence, mailbox.acknowledge(allocator, second + 1));
    try mailbox.acknowledge(allocator, first);
    try mailbox.acknowledge(allocator, first);
    try std.testing.expectEqual(@as(usize, 1), mailbox.messages.items.len);
    try std.testing.expectEqualStrings("second", mailbox.messages.items[0].body);
    try mailbox.acknowledge(allocator, second);
    try std.testing.expectEqual(second + 1, try mailbox.send(allocator, null, "third"));
}

test "full mailbox rejects sends without evicting unread messages and cleanup resets identity" {
    const allocator = std.testing.allocator;
    var mailbox = Mailbox{};
    defer mailbox.deinit(allocator);
    for (0..Mailbox.capacity) |_| _ = try mailbox.send(allocator, null, "pending");
    try std.testing.expectError(error.MailboxFull, mailbox.send(allocator, null, "overflow"));
    try std.testing.expectEqual(@as(u64, 1), mailbox.messages.items[0].seq);
    mailbox.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), try mailbox.send(allocator, null, "new session"));
}
