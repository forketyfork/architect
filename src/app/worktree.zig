const std = @import("std");
const env = @import("../env.zig");
const session_state = @import("../session/state.zig");
const terminal_actions = @import("terminal_actions.zig");

const SessionState = session_state.SessionState;

fn appendQuotedPath(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, path: []const u8) !void {
    try buf.append(allocator, '\'');
    for (path) |ch| switch (ch) {
        '\'' => try buf.appendSlice(allocator, "'\"'\"'"),
        else => try buf.append(allocator, ch),
    };
    try buf.append(allocator, '\'');
}

pub fn shellQuotePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    try appendQuotedPath(&buf, allocator, path);
    try buf.append(allocator, ' ');

    return buf.toOwnedSlice(allocator);
}

/// Clear current input line before sending command (Ctrl+U)
const clear_line_prefix = "\x15";

pub const ChangeDirectoryError = error{
    /// The path holds a control character, which the line editor would act on
    /// instead of taking it as part of the quoted path.
    InvalidPath,
    /// The quoted command does not fit one canonical-mode line, so the tty
    /// would truncate it into a different command.
    PathTooLong,
} || std.mem.Allocator.Error;

/// The bytes that make the shell `cd` into `path`: clear the input line,
/// type the quoted command, press Enter.
pub fn changeDirectoryCommand(allocator: std.mem.Allocator, path: []const u8) ChangeDirectoryError![]u8 {
    for (path) |byte| {
        if (std.ascii.isControl(byte)) return error.InvalidPath;
    }

    var command: std.ArrayList(u8) = .empty;
    errdefer command.deinit(allocator);

    try command.appendSlice(allocator, clear_line_prefix ++ "cd -- ");
    try appendQuotedPath(&command, allocator, path);
    if (command.items.len - clear_line_prefix.len > terminal_actions.max_unbracketed_input_bytes) return error.PathTooLong;
    try command.append(allocator, '\n');

    return command.toOwnedSlice(allocator);
}

pub fn changeSessionDirectory(session: *SessionState, allocator: std.mem.Allocator, path: []const u8) !void {
    const command = try changeDirectoryCommand(allocator, path);
    defer allocator.free(command);

    try session.sendInput(command);
    try session.recordCwd(path);
}

/// Resolve the absolute worktree target directory for a new worktree.
/// If `config_dir` is set, expands `~` and appends `<repo-subpath>/<worktree-name>`.
/// Otherwise defaults to `~/.architect-worktrees/<repo-subpath>/<worktree-name>`.
/// The repo subpath is relative to $HOME when possible, or the full path minus
/// leading `/` otherwise, to avoid collisions between repos with the same basename.
pub fn resolveWorktreeDir(allocator: std.mem.Allocator, repo_root: []const u8, name: []const u8, config_dir: ?[]const u8) ![]u8 {
    const home = env.get("HOME") orelse return error.HomeNotFound;
    const repo_subpath = repoSubpath(home, repo_root);

    const resolved_dir = try resolveConfigDir(allocator, home, config_dir);
    defer allocator.free(resolved_dir);

    const base = try std.fs.path.join(allocator, &.{ resolved_dir, repo_subpath });
    defer allocator.free(base);

    return std.fs.path.join(allocator, &.{ base, name });
}

/// Resolve the config directory to an absolute path.
/// Expands `~`/`~/...` relative to home, resolves relative paths against home,
/// and returns absolute paths as-is. Returns default when config_dir is null.
fn resolveConfigDir(allocator: std.mem.Allocator, home: []const u8, config_dir: ?[]const u8) ![]u8 {
    const dir = config_dir orelse
        return std.fs.path.join(allocator, &.{ home, ".architect-worktrees" });

    if (dir.len > 0 and dir[0] == '~') {
        if (dir.len == 1) return allocator.dupe(u8, home);
        if (dir[1] == '/') return std.fs.path.join(allocator, &.{ home, dir[2..] });
        return std.fs.path.join(allocator, &.{ home, dir[1..] });
    }

    if (!std.fs.path.isAbsolute(dir)) {
        return std.fs.path.join(allocator, &.{ home, dir });
    }

    return allocator.dupe(u8, dir);
}

/// Derive a collision-safe repo identifier from repo_root.
/// Uses the path relative to $HOME when possible, or the full path minus
/// leading `/` when the repo is outside $HOME.
fn repoSubpath(home: []const u8, repo_root: []const u8) []const u8 {
    if (std.mem.startsWith(u8, repo_root, home)) {
        const after_home = repo_root[home.len..];
        if (after_home.len > 0 and after_home[0] == '/') return after_home[1..];
        if (after_home.len == 0) return std.fs.path.basename(repo_root);
    }
    if (repo_root.len > 0 and repo_root[0] == '/') return repo_root[1..];
    return repo_root;
}

pub fn buildCreateWorktreeCommand(
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    target_path: []const u8,
    name: []const u8,
    init_command: ?[]const u8,
) ![]u8 {
    var cmd: std.ArrayList(u8) = .empty;
    errdefer cmd.deinit(allocator);

    // cd to repo root so git worktree add runs in the right context
    try cmd.appendSlice(allocator, clear_line_prefix ++ "cd -- ");
    try appendQuotedPath(&cmd, allocator, repo_root);

    // create parent directory and add worktree
    const parent = std.fs.path.dirname(target_path) orelse target_path;
    try cmd.appendSlice(allocator, " && mkdir -p ");
    try appendQuotedPath(&cmd, allocator, parent);
    try cmd.appendSlice(allocator, " && git worktree add ");
    try appendQuotedPath(&cmd, allocator, target_path);
    try cmd.appendSlice(allocator, " -b ");
    try appendQuotedPath(&cmd, allocator, name);

    // cd into the new worktree
    try cmd.appendSlice(allocator, " && cd -- ");
    try appendQuotedPath(&cmd, allocator, target_path);

    // run init command (explicit or auto-detected)
    if (init_command) |ic| {
        try cmd.appendSlice(allocator, " && ");
        try cmd.appendSlice(allocator, ic);
    } else {
        try cmd.appendSlice(
            allocator,
            " && if [ -x script/setup ]; then script/setup;" ++
                " elif [ -x .architect-init.sh ]; then ./.architect-init.sh; fi",
        );
    }

    try cmd.append(allocator, '\n');
    return cmd.toOwnedSlice(allocator);
}

pub fn buildRemoveWorktreeCommand(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var cmd: std.ArrayList(u8) = .empty;
    errdefer cmd.deinit(allocator);

    try cmd.appendSlice(allocator, clear_line_prefix ++ "git worktree remove ");
    try appendQuotedPath(&cmd, allocator, path);
    try cmd.appendSlice(allocator, "\n");

    return cmd.toOwnedSlice(allocator);
}

test "changeDirectoryCommand clears the line, quotes the path and presses Enter" {
    const allocator = std.testing.allocator;

    const plain = try changeDirectoryCommand(allocator, "/tmp/a b");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("\x15cd -- '/tmp/a b'\n", plain);

    const quoted = try changeDirectoryCommand(allocator, "/tmp/it's");
    defer allocator.free(quoted);
    try std.testing.expectEqualStrings("\x15cd -- '/tmp/it'\"'\"'s'\n", quoted);
}

test "changeDirectoryCommand rejects control characters the line editor would act on" {
    const allocator = std.testing.allocator;
    const hostile = [_][]const u8{
        "/tmp/a\x15b", // Ctrl+U would erase the typed `cd -- '` and run the rest
        "/tmp/a\nb",
        "/tmp/a\rb",
        "/tmp/a\x03b",
        "/tmp/a\x1b[Ab",
        "/tmp/a\x7fb",
        "/tmp/a\tb",
    };
    for (hostile) |path| {
        try std.testing.expectError(error.InvalidPath, changeDirectoryCommand(allocator, path));
    }

    const unicode = try changeDirectoryCommand(allocator, "/tmp/caf\u{e9} \u{1f600}");
    allocator.free(unicode);
}

test "changeDirectoryCommand keeps the quoted command within one canonical-mode line" {
    const allocator = std.testing.allocator;
    const overhead = "cd -- ''".len;
    const limit = terminal_actions.max_unbracketed_input_bytes;

    var path: [limit]u8 = undefined;
    @memset(&path, 'a');

    const fits = try changeDirectoryCommand(allocator, path[0 .. limit - overhead]);
    defer allocator.free(fits);
    try std.testing.expectEqual(clear_line_prefix.len + limit + 1, fits.len);

    try std.testing.expectError(error.PathTooLong, changeDirectoryCommand(allocator, path[0 .. limit - overhead + 1]));

    // Every quote costs five bytes once escaped, so a short path can still overflow.
    var quotes: [300]u8 = undefined;
    @memset(&quotes, '\'');
    try std.testing.expectError(error.PathTooLong, changeDirectoryCommand(allocator, &quotes));
}
