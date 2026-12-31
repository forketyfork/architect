const std = @import("std");
const builtin = @import("builtin");
const fs = std.fs;
const Dir = std.Io.Dir;
const File = std.Io.File;
const clock = @import("clock.zig");
const env = @import("env.zig");
const time_c = @import("c_time");

pub const active_log_filename = "architect.log";
pub const default_max_file_size_bytes: u64 = 10 * 1024 * 1024;

pub const InitOptions = struct {
    min_level: std.log.Level = .info,
    max_file_size_bytes: u64 = default_max_file_size_bytes,
    directory_override: ?[]const u8 = null,
};

const LoggerState = struct {
    mutex: std.Io.Mutex = .init,
    initialized: bool = false,
    allocator: ?std.mem.Allocator = null,
    io: ?std.Io = null,
    directory_path: ?[:0]u8 = null,
    file: ?File = null,
    current_size: u64 = 0,
    min_level: std.log.Level = .info,
    max_file_size_bytes: u64 = default_max_file_size_bytes,
};

var state: LoggerState = .{};

fn logLevelLabel(comptime level: std.log.Level) []const u8 {
    return switch (level) {
        .err => "ERROR",
        .warn => "WARN",
        .info => "INFO",
        .debug => "DEBUG",
    };
}

fn normalizeMaxFileSize(bytes: u64) u64 {
    if (bytes == 0) return default_max_file_size_bytes;
    return bytes;
}

fn isEnabled(min_level: std.log.Level, level: std.log.Level) bool {
    return @backingInt(level) <= @backingInt(min_level);
}

fn defaultLogDirectoryPath(allocator: std.mem.Allocator) ![]u8 {
    const home = env.get("HOME") orelse return error.HomeNotFound;
    if (builtin.target.os.tag == .macos) {
        return fs.path.join(allocator, &[_][]const u8{ home, "Library", "Logs", "Architect" });
    }
    return fs.path.join(allocator, &[_][]const u8{ home, ".local", "state", "architect", "logs" });
}

fn buildPath(path_buf: []u8, directory_path: []const u8, basename: []const u8) ![]const u8 {
    return std.fmt.bufPrint(path_buf, "{s}/{s}", .{ directory_path, basename });
}

fn timestampToLocalIso8601(timestamp_secs: i64, output: []u8) ![]const u8 {
    var ts: time_c.time_t = @intCast(timestamp_secs);
    var local_tm: time_c.struct_tm = undefined;
    if (time_c.localtime_r(&ts, &local_tm) == null) return error.TimeConversionFailed;

    var raw_buf: [40]u8 = undefined;
    const written = time_c.strftime(&raw_buf, raw_buf.len, "%Y-%m-%dT%H:%M:%S%z", &local_tm);
    if (written == 0) return error.TimeFormatFailed;

    const raw = raw_buf[0..written];
    if (raw.len < 5) return error.InvalidTimezoneOffset;

    const tz = raw[raw.len - 5 ..];
    const tz_sign = tz[0];
    if (tz_sign != '+' and tz_sign != '-') return error.InvalidTimezoneOffset;
    if (!std.ascii.isDigit(tz[1]) or !std.ascii.isDigit(tz[2]) or
        !std.ascii.isDigit(tz[3]) or !std.ascii.isDigit(tz[4]))
    {
        return error.InvalidTimezoneOffset;
    }

    return std.fmt.bufPrint(output, "{s}{c}{c}{c}:{c}{c}", .{
        raw[0 .. raw.len - 5],
        tz[0],
        tz[1],
        tz[2],
        tz[3],
        tz[4],
    });
}

fn rotationSuffix(timestamp_secs: i64, output: []u8) ![]const u8 {
    const seconds_u64: u64 = if (timestamp_secs < 0) 0 else @intCast(timestamp_secs);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds_u64 };
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const month = month_day.month.numeric();
    const day = month_day.day_index + 1;
    const hour = day_seconds.getHoursIntoDay();
    const minute = day_seconds.getMinutesIntoHour();
    const second = day_seconds.getSecondsIntoMinute();
    return std.fmt.bufPrint(output, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year_day.year,
        month,
        day,
        hour,
        minute,
        second,
    });
}

fn writeEscapedMessage(writer: *std.Io.Writer, message: []const u8) std.Io.Writer.Error!void {
    for (message) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n', '\r', '\t' => try writer.writeByte(' '),
            else => {
                if (ch < 0x20) {
                    try writer.writeByte('?');
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
}

fn openActiveLogFile(io: std.Io, directory_path: []const u8) !struct { file: File, size: u64 } {
    var active_path_buf: [fs.max_path_bytes]u8 = undefined;
    const active_path = try buildPath(&active_path_buf, directory_path, active_log_filename);
    const file = try Dir.createFileAbsolute(io, active_path, .{
        .truncate = false,
        .read = true,
    });
    const size = (try file.stat(io)).size;
    var writer = file.writerStreaming(io, &.{});
    try writer.seekTo(size);
    return .{
        .file = file,
        .size = size,
    };
}

fn rotateLocked(s: *LoggerState) !void {
    const directory_path = s.directory_path orelse return error.LoggerNotInitialized;
    const existing_file = s.file orelse return error.LoggerNotInitialized;
    const io = s.io orelse return error.LoggerNotInitialized;
    existing_file.close(io);
    s.file = null;

    var directory = try Dir.openDirAbsolute(io, directory_path, .{});
    defer directory.close(io);

    const now_secs = clock.nowSeconds(io);
    var suffix_buf: [32]u8 = undefined;
    const suffix = try rotationSuffix(now_secs, &suffix_buf);

    var archive_name_buf: [128]u8 = undefined;
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const archive_name = if (attempt == 0)
            try std.fmt.bufPrint(&archive_name_buf, "architect-{s}.log", .{suffix})
        else
            try std.fmt.bufPrint(&archive_name_buf, "architect-{s}-{d}.log", .{ suffix, attempt });
        directory.renamePreserve(active_log_filename, directory, archive_name, io) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            error.FileNotFound => break,
            else => return err,
        };
        break;
    }

    const active = try openActiveLogFile(io, directory_path);
    s.file = active.file;
    s.current_size = active.size;
}

fn ensureCapacityLocked(s: *LoggerState, incoming_bytes: usize) !void {
    const incoming_u64: u64 = @intCast(incoming_bytes);
    if (s.current_size + incoming_u64 <= s.max_file_size_bytes) return;
    try rotateLocked(s);
}

/// Formats one record as a line. A record that does not fit into `line_buf` keeps its start, so that the
/// next one still begins on a line of its own.
fn formatRecord(
    line_buf: []u8,
    timestamp: []const u8,
    level_label: []const u8,
    scope_name: []const u8,
    message: []const u8,
    extra_data: ?[]const u8,
) []const u8 {
    const truncated_end = " [truncated]\n";
    var writer = std.Io.Writer.fixed(line_buf[0 .. line_buf.len - truncated_end.len]);
    writeFields(&writer, timestamp, level_label, scope_name, message, extra_data) catch |err| switch (err) {
        error.WriteFailed => {
            const kept = writer.buffered().len;
            @memcpy(line_buf[kept..][0..truncated_end.len], truncated_end);
            return line_buf[0 .. kept + truncated_end.len];
        },
    };
    return writer.buffered();
}

fn writeFields(
    writer: *std.Io.Writer,
    timestamp: []const u8,
    level_label: []const u8,
    scope_name: []const u8,
    message: []const u8,
    extra_data: ?[]const u8,
) std.Io.Writer.Error!void {
    try writer.print("{s} level={s} scope={s} msg=\"", .{ timestamp, level_label, scope_name });
    try writeEscapedMessage(writer, message);
    try writer.writeByte('"');
    if (extra_data) |extra| {
        try writer.writeByte(' ');
        try writer.writeAll(extra);
    }
    try writer.writeByte('\n');
}

fn writeRecordLocked(
    s: *LoggerState,
    comptime level: std.log.Level,
    scope_name: []const u8,
    message: []const u8,
    extra_data: ?[]const u8,
    force_write: bool,
) !void {
    if (!s.initialized) return error.LoggerNotInitialized;
    if (!force_write and !isEnabled(s.min_level, level)) return;

    var timestamp_buf: [32]u8 = undefined;
    const timestamp = try timestampToLocalIso8601(clock.nowSeconds(s.io orelse return error.LoggerNotInitialized), &timestamp_buf);

    var line_buf: [8192]u8 = undefined;
    const line = formatRecord(&line_buf, timestamp, logLevelLabel(level), scope_name, message, extra_data);

    try ensureCapacityLocked(s, line.len);
    const log_file = s.file orelse return error.LoggerNotInitialized;
    try log_file.writeStreamingAll(s.io orelse return error.LoggerNotInitialized, line);
    s.current_size += line.len;
}

fn writeEventLocked(
    s: *LoggerState,
    scope_name: []const u8,
    message: []const u8,
    event_name: []const u8,
    extra_data: ?[]const u8,
) !void {
    var event_buf: [512]u8 = undefined;
    const extra_fields = if (extra_data) |extra|
        try std.fmt.bufPrint(&event_buf, "event={s} {s}", .{ event_name, extra })
    else
        try std.fmt.bufPrint(&event_buf, "event={s}", .{event_name});
    try writeRecordLocked(s, .info, scope_name, message, extra_fields, true);
}

fn emitLoggingInternalError(err: anyerror) void {
    var stderr_buf: [128]u8 = undefined;
    const stderr = std.debug.lockStderr(&stderr_buf);
    defer std.debug.unlockStderr();
    nosuspend stderr.file_writer.interface.print("file logging failed: {}\n", .{err}) catch return;
}

pub fn init(allocator: std.mem.Allocator, io: std.Io, options: InitOptions) !void {
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);

    if (state.initialized) return;

    // openActiveLogFile/rotateLocked use the *Absolute fs APIs, so a relative
    // --log-dir override (e.g. ".tmp/logs") must be resolved before storing.
    const directory_path = blk: {
        const raw_directory_path = if (options.directory_override) |override|
            try allocator.dupe(u8, override)
        else
            try defaultLogDirectoryPath(allocator);
        defer allocator.free(raw_directory_path);

        try Dir.cwd().createDirPath(io, raw_directory_path);
        break :blk try Dir.cwd().realPathFileAlloc(io, raw_directory_path, allocator);
    };
    errdefer allocator.free(directory_path);

    const active = try openActiveLogFile(io, directory_path);

    state.allocator = allocator;
    state.io = io;
    state.directory_path = directory_path;
    state.file = active.file;
    state.current_size = active.size;
    state.min_level = options.min_level;
    state.max_file_size_bytes = normalizeMaxFileSize(options.max_file_size_bytes);
    state.initialized = true;
}

pub fn deinit() void {
    const io = state.io orelse return;
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);

    if (!state.initialized) return;

    if (state.file) |file| {
        file.sync(io) catch |err| {
            emitLoggingInternalError(err);
        };
        file.close(io);
    }

    if (state.directory_path) |path| {
        if (state.allocator) |allocator| {
            allocator.free(path);
        }
    }

    state.initialized = false;
    state.allocator = null;
    state.io = null;
    state.directory_path = null;
    state.file = null;
    state.current_size = 0;
    state.min_level = .info;
    state.max_file_size_bytes = default_max_file_size_bytes;
}

pub fn isInitialized() bool {
    const io = state.io orelse return false;
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    return state.initialized;
}

pub fn writeStartupMarker() !void {
    const io = state.io orelse return error.LoggerNotInitialized;
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    try writeEventLocked(&state, "runtime", "architect startup", "startup", null);
}

pub fn writeShutdownMarker() !void {
    const io = state.io orelse return error.LoggerNotInitialized;
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    try writeEventLocked(&state, "runtime", "architect shutdown", "shutdown", null);
}

pub fn writeEvent(
    scope_name: []const u8,
    message: []const u8,
    event_name: []const u8,
    extra_data: ?[]const u8,
) !void {
    const io = state.io orelse return error.LoggerNotInitialized;
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    try writeEventLocked(&state, scope_name, message, event_name, extra_data);
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var should_fallback_to_stderr = false;
    if (state.io) |io| {
        state.mutex.lockUncancelable(io);
        defer state.mutex.unlock(io);

        if (!state.initialized) {
            should_fallback_to_stderr = true;
        } else if (!isEnabled(state.min_level, level)) {
            return;
        } else {
            var message_buf: [4096]u8 = undefined;
            const message = std.fmt.bufPrint(&message_buf, format, args) catch |err| blk: {
                emitLoggingInternalError(err);
                break :blk "message exceeded 4096-byte logging buffer";
            };
            writeRecordLocked(&state, level, @tagName(scope), message, null, false) catch |err| {
                emitLoggingInternalError(err);
                should_fallback_to_stderr = true;
            };
        }
    } else {
        should_fallback_to_stderr = true;
    }

    if (should_fallback_to_stderr) {
        std.log.defaultLog(level, scope, format, args);
    }
}

fn activeLogPathAlloc(allocator: std.mem.Allocator, directory_path: []const u8) ![]u8 {
    return fs.path.join(allocator, &[_][]const u8{ directory_path, active_log_filename });
}

fn readActiveLogAlloc(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8) ![]u8 {
    const active_path = try activeLogPathAlloc(allocator, directory_path);
    defer allocator.free(active_path);
    return try Dir.cwd().readFileAlloc(io, active_path, allocator, .limited(4 * 1024 * 1024));
}

test "timestampToLocalIso8601 includes local timezone offset" {
    var output: [32]u8 = undefined;
    const ts = try timestampToLocalIso8601(0, &output);
    try std.testing.expectEqual(@as(usize, 25), ts.len);
    try std.testing.expectEqual(@as(u8, '-'), ts[4]);
    try std.testing.expectEqual(@as(u8, '-'), ts[7]);
    try std.testing.expectEqual(@as(u8, 'T'), ts[10]);
    try std.testing.expectEqual(@as(u8, ':'), ts[13]);
    try std.testing.expectEqual(@as(u8, ':'), ts[16]);
    try std.testing.expect(ts[19] == '+' or ts[19] == '-');
    try std.testing.expectEqual(@as(u8, ':'), ts[22]);
}

test "logFn respects minimum level filtering" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);

    try init(allocator, std.testing.io, .{
        .directory_override = tmp_path,
        .min_level = .warn,
        .max_file_size_bytes = 1024 * 1024,
    });
    defer deinit();

    logFn(.info, .logging_test, "info message should be filtered", .{});
    logFn(.warn, .logging_test, "warn message should be written", .{});

    const contents = try readActiveLogAlloc(allocator, std.testing.io, tmp_path);
    defer allocator.free(contents);

    try std.testing.expect(!std.mem.containsAtLeast(u8, contents, 1, "info message should be filtered"));
    try std.testing.expect(std.mem.containsAtLeast(u8, contents, 1, "warn message should be written"));
}

test "log line includes timestamp, level, scope, and message fields" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);

    try init(allocator, std.testing.io, .{
        .directory_override = tmp_path,
        .min_level = .debug,
    });
    defer deinit();

    logFn(.info, .runtime, "hello structured log", .{});

    const contents = try readActiveLogAlloc(allocator, std.testing.io, tmp_path);
    defer allocator.free(contents);

    const line = std.mem.trim(u8, contents, "\n");
    try std.testing.expect(line.len > 32);
    try std.testing.expectEqual(@as(u8, '-'), line[4]);
    try std.testing.expectEqual(@as(u8, '-'), line[7]);
    try std.testing.expectEqual(@as(u8, 'T'), line[10]);
    try std.testing.expectEqual(@as(u8, ':'), line[13]);
    try std.testing.expectEqual(@as(u8, ':'), line[16]);
    try std.testing.expect(line[19] == '+' or line[19] == '-');
    try std.testing.expectEqual(@as(u8, ':'), line[22]);
    try std.testing.expect(std.mem.containsAtLeast(u8, line, 1, "level=INFO"));
    try std.testing.expect(std.mem.containsAtLeast(u8, line, 1, "scope=runtime"));
    try std.testing.expect(std.mem.containsAtLeast(u8, line, 1, "msg=\"hello structured log\""));
}

test "rotation archives old file once size limit is exceeded" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);

    try init(allocator, std.testing.io, .{
        .directory_override = tmp_path,
        .min_level = .debug,
        .max_file_size_bytes = 256,
    });
    defer deinit();

    var idx: usize = 0;
    while (idx < 20) : (idx += 1) {
        logFn(.info, .rotation_test, "rotation line {d} abcdefghijklmnopqrstuvwxyz", .{idx});
    }

    var dir = try Dir.openDirAbsolute(std.testing.io, tmp_path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();

    var active_found = false;
    var archive_count: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, active_log_filename)) {
            active_found = true;
            continue;
        }
        if (std.mem.startsWith(u8, entry.name, "architect-")) {
            archive_count += 1;
        }
    }

    try std.testing.expect(active_found);
    try std.testing.expect(archive_count > 0);
}

test "init resolves a relative directory_override to an absolute log directory" {
    const allocator = std.testing.allocator;
    const relative_dir = ".tmp/logging_relative_override_test";
    Dir.cwd().deleteTree(std.testing.io, relative_dir) catch |err| {
        std.debug.print("failed to pre-clean test log directory: {}\n", .{err});
    };
    defer Dir.cwd().deleteTree(std.testing.io, relative_dir) catch |err| {
        std.debug.print("failed to clean up test log directory: {}\n", .{err});
    };

    try init(allocator, std.testing.io, .{
        .directory_override = relative_dir,
        .min_level = .info,
    });
    defer deinit();

    const resolved = state.directory_path orelse return error.TestUnexpectedResult;
    try std.testing.expect(fs.path.isAbsolute(resolved));
    try std.testing.expect(std.mem.endsWith(u8, resolved, "logging_relative_override_test"));

    var dir = try Dir.openDirAbsolute(std.testing.io, resolved, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var found_active = false;
    var iterator = dir.iterate();
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, active_log_filename)) found_active = true;
    }
    try std.testing.expect(found_active);
}

test "startup, shutdown, and explicit events are emitted with info level" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);

    try init(allocator, std.testing.io, .{
        .directory_override = tmp_path,
        .min_level = .err,
    });
    defer deinit();

    try writeStartupMarker();
    try writeEvent("runtime", "entered full view", "view_enter_full", "from=Grid to=Full");
    try writeShutdownMarker();

    const contents = try readActiveLogAlloc(allocator, std.testing.io, tmp_path);
    defer allocator.free(contents);

    var event_lines: usize = 0;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.containsAtLeast(u8, line, 1, "event=")) {
            event_lines += 1;
            try std.testing.expect(std.mem.containsAtLeast(u8, line, 1, "level=INFO"));
        }
    }
    try std.testing.expect(std.mem.containsAtLeast(u8, contents, 1, "event=view_enter_full from=Grid to=Full"));
    try std.testing.expectEqual(@as(usize, 3), event_lines);
}

test "a record that does not fit the line buffer is marked as truncated and ends its line" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);

    try init(allocator, std.testing.io, .{
        .directory_override = tmp_path,
        .min_level = .debug,
    });
    defer deinit();

    const long_message: [9000]u8 = @splat('x');
    try writeEvent("logging_test", &long_message, "long", null);
    try writeEvent("logging_test", "next record", "short", null);

    const contents = try readActiveLogAlloc(allocator, std.testing.io, tmp_path);
    defer allocator.free(contents);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, contents, "\n"), '\n');
    const truncated = lines.next() orelse return error.TestUnexpectedResult;
    const next = lines.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(null, lines.next());
    try std.testing.expect(std.mem.endsWith(u8, truncated, "xxx [truncated]"));
    try std.testing.expect(std.mem.containsAtLeast(u8, next, 1, "msg=\"next record\" event=short"));
}
