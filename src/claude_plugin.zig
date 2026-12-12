// Claude Code plugin that gives agents started inside Architect its skill and
// its MCP server. Claude Code loads plugin directories named in
// CLAUDE_CODE_PLUGIN_DIRS for that process only, so sessions outside Architect
// see nothing of it and no user-level configuration is touched.
const std = @import("std");

pub const env_name = "CLAUDE_CODE_PLUGIN_DIRS";
pub const dir_name = "claude-plugin";
const mcp_binary_name = "architect-mcp";

const skill_text = @embedFile("architect_skill.md");

const manifest =
    \\{"name":"architect","description":"Tools and guidance for agents running inside Architect terminals"}
    \\
;

pub const WriteError = std.mem.Allocator.Error || std.Io.Dir.CreateDirPathError || std.Io.Dir.WriteFileError || std.Io.Writer.Error;

/// Writes the plugin into `plugin_dir` (absolute). The MCP entry runs the
/// helper at `mcp_path` (absolute) so the tools always match the running app.
pub fn write(allocator: std.mem.Allocator, io: std.Io, plugin_dir: []const u8, mcp_path: []const u8) WriteError!void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, plugin_dir, .{});
    defer dir.close(io);
    try dir.createDirPath(io, ".claude-plugin");
    try dir.createDirPath(io, "skills/architect");

    try dir.writeFile(io, .{ .sub_path = ".claude-plugin/plugin.json", .data = manifest });
    try dir.writeFile(io, .{ .sub_path = "skills/architect/SKILL.md", .data = skill_text });

    var mcp_json: std.Io.Writer.Allocating = .init(allocator);
    defer mcp_json.deinit();
    try std.json.Stringify.value(.{
        .mcpServers = .{ .architect = .{ .command = mcp_path, .args = [_][]const u8{} } },
    }, .{}, &mcp_json.writer);
    try dir.writeFile(io, .{ .sub_path = ".mcp.json", .data = mcp_json.written() });
}

/// Absolute path of the `architect-mcp` that ships next to the running app
/// executable, or null when there is none (for example in test binaries).
pub fn siblingMcpPath(io: std.Io, buf: []u8) ?[]const u8 {
    const dir_len = std.process.executableDirPath(io, buf) catch return null;
    const path = std.fmt.bufPrint(buf[dir_len..], "/{s}", .{mcp_binary_name}) catch return null;
    const full = buf[0 .. dir_len + path.len];
    std.Io.Dir.cwd().access(io, full, .{}) catch return null;
    return full;
}

/// Value for CLAUDE_CODE_PLUGIN_DIRS: Architect's plugin first, then whatever
/// the user already exported. Fails when it does not fit `buf`.
pub fn joinPluginDirs(buf: []u8, ours: []const u8, existing: ?[]const u8) error{NoSpaceLeft}![:0]const u8 {
    const value = existing orelse "";
    var it = std.mem.splitScalar(u8, value, ':');
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry, ours)) return std.fmt.bufPrintSentinel(buf, "{s}", .{value}, 0);
    }
    const separator: []const u8 = if (value.len > 0) ":" else "";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ ours, separator, value }, 0);
}

test "joinPluginDirs lists the plugin first and keeps the user's directories" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/a", try joinPluginDirs(&buf, "/a", null));
    try std.testing.expectEqualStrings("/a", try joinPluginDirs(&buf, "/a", ""));
    try std.testing.expectEqualStrings("/a:/u1:/u2", try joinPluginDirs(&buf, "/a", "/u1:/u2"));
}

test "joinPluginDirs does not repeat the plugin in a nested Architect" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/a:/u", try joinPluginDirs(&buf, "/a", "/a:/u"));
    try std.testing.expectEqualStrings("/a", try joinPluginDirs(&buf, "/a", "/a"));
    // A longer path that merely starts with ours is a different directory.
    try std.testing.expectEqualStrings("/a:/ab", try joinPluginDirs(&buf, "/a", "/ab"));
}

test "joinPluginDirs reports a value that does not fit" {
    var buf: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, joinPluginDirs(&buf, "/long/path", null));
}

test "write creates a loadable plugin with the skill and an absolute MCP command" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const plugin_dir = try std.fs.path.join(allocator, &.{ root, dir_name });
    defer allocator.free(plugin_dir);

    // Writing twice must be harmless: the app rewrites the plugin on every launch.
    for (0..2) |_| try write(allocator, io, plugin_dir, "/Applications/Odd \"Name\".app/architect-mcp");

    const manifest_text = try tmp.dir.readFileAlloc(io, dir_name ++ "/.claude-plugin/plugin.json", allocator, .limited(4096));
    defer allocator.free(manifest_text);
    var manifest_json = try std.json.parseFromSlice(std.json.Value, allocator, manifest_text, .{});
    defer manifest_json.deinit();
    const name = manifest_json.value.object.get("name") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("architect", name.string);

    const mcp_text = try tmp.dir.readFileAlloc(io, dir_name ++ "/.mcp.json", allocator, .limited(4096));
    defer allocator.free(mcp_text);
    var mcp_json = try std.json.parseFromSlice(std.json.Value, allocator, mcp_text, .{});
    defer mcp_json.deinit();
    const servers = mcp_json.value.object.get("mcpServers") orelse return error.TestUnexpectedResult;
    const entry = servers.object.get("architect") orelse return error.TestUnexpectedResult;
    const command = entry.object.get("command") orelse return error.TestUnexpectedResult;
    const args = entry.object.get("args") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/Applications/Odd \"Name\".app/architect-mcp", command.string);
    try std.testing.expectEqual(@as(usize, 0), args.array.items.len);

    const skill = try tmp.dir.readFileAlloc(io, dir_name ++ "/skills/architect/SKILL.md", allocator, .limited(64 * 1024));
    defer allocator.free(skill);
    try std.testing.expectEqualStrings(skill_text, skill);
    try std.testing.expect(std.mem.startsWith(u8, skill, "---\nname: architect\n"));
}
