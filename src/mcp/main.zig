const std = @import("std");
const control = @import("control");
const env = @import("../env.zig");
const tools = @import("tools.zig");

const log = std.log.scoped(.mcp);
/// Protocol revisions this server speaks, newest first. Tool titles,
/// annotations, and structured results are optional additions that older
/// clients ignore, so one implementation serves all of them.
const supported_protocol_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
const server_name = "architect-mcp";
const server_version = "0.2.0";
const base_instructions =
    "Architect is a terminal multiplexer for coding agents. Its terminals (sessions) are tiles in a grid; one " ++
    "session has the keyboard focus and can fill the window (full view). Address a session with the instance_id " ++
    "and session_id returned by spawn_session or list_sessions. Typical flow: spawn_session, send_input to type " ++
    "text or send_keys to press keys, read_session to see the terminal, wait_for_session to block until an " ++
    "agent's turn ends (needs the hooks installed by `architect hook`; without them, poll read_session), and " ++
    "terminate_session to close. get_state, focus_session, set_view_mode, show_overlay, and show_toast control " ++
    "what the user sees. The Architect app must already be running.";

const inside_instructions =
    " You are running inside Architect, in session {s} of instance {s}. To launch another agent in a " ++
    "neighboring terminal, call spawn_session with a command that starts it (prefix `exec` so the session ends " ++
    "with the agent). Act only on sessions you spawned: do not type into, read, clear, restart, or close the " ++
    "user's other sessions unless they name them, and never close your own session or call quit_app unless " ++
    "asked. Start background work with focus=false so the user keeps typing, and close the sessions you spawned " ++
    "when their work is done.";

const outside_instructions =
    " This server's environment names no Architect session: the client may run outside Architect, or may not pass " ++
    "its environment on to MCP servers (Codex does not by default). If `printenv ARCHITECT_SESSION_ID` prints a " ++
    "value in your shell, you are inside Architect; otherwise use these tools only when the user asks you to " ++
    "control Architect.";

/// Guidance that depends on where the client runs. The server inherits the
/// client's environment, which carries the address of the terminal the agent
/// lives in when that terminal is an Architect session.
fn composeInstructions(allocator: std.mem.Allocator, session_id: ?[]const u8, instance_id: ?[]const u8) ![]u8 {
    if (session_id != null and instance_id != null) {
        return allocator.print(base_instructions ++ inside_instructions, .{ session_id.?, instance_id.? });
    }
    return allocator.print(base_instructions ++ outside_instructions, .{});
}

const JsonRpcErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
};

pub fn main(init: std.process.Init) !void {
    env.init(init.minimal.environ);
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |command| {
        if (!std.mem.eql(u8, command, "pick") or args.next() != null) {
            std.debug.print("usage: architect-mcp [pick]\n", .{});
            return std.process.exit(2);
        }
        const code = pickFromStdin(init.gpa, init.io) catch |err| {
            std.debug.print("architect-mcp pick: {}\n", .{err});
            return std.process.exit(2);
        };
        return std.process.exit(code);
    }
    try run(init.gpa, init.io, std.Io.File.stdin(), std.Io.File.stdout());
}

/// Shell front end to the same pick tool. Stdout carries only the chosen id.
fn pickFromStdin(allocator: std.mem.Allocator, io: std.Io) !u8 {
    var buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    const bytes = try stdin.interface.allocRemaining(allocator, .limited(control.max_message_bytes));
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    var request = control.parseArguments(allocator, .pick, parsed.value) catch |err| {
        std.debug.print("architect-mcp pick: {s}\n", .{control.parseErrorMessage(err)});
        return 2;
    };
    const target = request.targetInstance();
    request.deinit(allocator);
    var reply = try control.sendRequest(allocator, io, .pick, parsed.value, if (target) |*id| id.slice() else null);
    defer reply.deinit();
    switch (reply.outcome) {
        .failure => |f| {
            std.debug.print("architect-mcp pick: {s}: {s}\n", .{ f.code.jsonString(), f.message });
            return 2;
        },
        .success => |result| {
            if (result != .object) return error.InvalidPickerReply;
            const id = result.object.get("id") orelse return error.InvalidPickerReply;
            if (id == .null) return 1;
            if (id != .string) return error.InvalidPickerReply;
            try writeJsonLine(io, std.Io.File.stdout(), id.string);
            return 0;
        },
    }
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, stdin_file: std.Io.File, stdout_file: std.Io.File) !void {
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);

    var discarding_oversized_line = false;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = stdin_file.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;

        for (chunk[0..n]) |byte| {
            if (discarding_oversized_line) {
                if (byte == '\n') {
                    discarding_oversized_line = false;
                }
                continue;
            }

            if (byte == '\n') {
                if (buffer.items.len > 0) {
                    try handleMessage(allocator, io, stdout_file, buffer.items);
                    buffer.clearRetainingCapacity();
                }
                continue;
            }
            if (byte == '\r') continue;
            if (buffer.items.len >= control.max_message_bytes) {
                try writeJsonRpcError(allocator, io, stdout_file, null, .invalid_request, "message is too large");
                buffer.clearRetainingCapacity();
                discarding_oversized_line = true;
                continue;
            }
            try buffer.append(allocator, byte);
        }
    }

    if (!discarding_oversized_line and buffer.items.len > 0) {
        try handleMessage(allocator, io, stdout_file, buffer.items);
    }
}

fn handleMessage(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    bytes: []const u8,
) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
        try writeJsonRpcError(allocator, io, stdout_file, null, .parse_error, "parse error");
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try writeJsonRpcError(allocator, io, stdout_file, null, .invalid_request, "request must be an object");
        return;
    }

    const object = parsed.value.object;
    const method_value = object.get("method") orelse {
        try writeJsonRpcError(allocator, io, stdout_file, object.get("id"), .invalid_request, "method is required");
        return;
    };
    if (method_value != .string) {
        try writeJsonRpcError(allocator, io, stdout_file, object.get("id"), .invalid_request, "method must be a string");
        return;
    }

    const id_value = object.get("id");
    if (id_value == null) {
        if (std.mem.eql(u8, method_value.string, "notifications/initialized")) {
            return;
        }
        return;
    }

    if (std.mem.eql(u8, method_value.string, "initialize")) {
        const instructions = try composeInstructions(allocator, env.get("ARCHITECT_SESSION_ID"), env.get("ARCHITECT_INSTANCE_ID"));
        defer allocator.free(instructions);
        try writeInitializeResult(allocator, io, stdout_file, id_value, object.get("params"), instructions);
    } else if (std.mem.eql(u8, method_value.string, "ping")) {
        try writeEmptyResult(allocator, io, stdout_file, id_value);
    } else if (std.mem.eql(u8, method_value.string, "tools/list")) {
        try writeToolsListResult(allocator, io, stdout_file, id_value);
    } else if (std.mem.eql(u8, method_value.string, "tools/call")) {
        try handleToolsCall(allocator, io, stdout_file, id_value, object.get("params"));
    } else {
        try writeJsonRpcError(allocator, io, stdout_file, id_value, .method_not_found, "method not found");
    }
}

fn handleToolsCall(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
    params_value: ?std.json.Value,
) !void {
    const params = params_value orelse {
        try writeJsonRpcError(allocator, io, stdout_file, id_value, .invalid_params, "params are required");
        return;
    };
    if (params != .object) {
        try writeJsonRpcError(allocator, io, stdout_file, id_value, .invalid_params, "params must be an object");
        return;
    }

    const name_value = params.object.get("name") orelse {
        try writeJsonRpcError(allocator, io, stdout_file, id_value, .invalid_params, "tool name is required");
        return;
    };
    const op = if (name_value == .string) control.Op.fromString(name_value.string) else null;
    if (op == null) {
        try writeJsonRpcError(allocator, io, stdout_file, id_value, .invalid_params, "unknown tool");
        return;
    }

    const arguments = params.object.get("arguments");
    var request = control.parseArguments(allocator, op.?, arguments) catch |err| {
        try writeToolFailure(allocator, io, stdout_file, id_value, .invalid_request, control.parseErrorMessage(err));
        return;
    };
    const target = request.targetInstance();
    request.deinit(allocator);

    var reply = control.sendRequest(allocator, io, op.?, arguments, if (target) |*id| id.slice() else null) catch |err| {
        var message_buf: [160]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buf, "failed to contact Architect: {}", .{err}) catch |fmt_err| blk: {
            log.debug("failed to format Architect contact error: {}", .{fmt_err});
            break :blk "failed to contact Architect";
        };
        try writeToolFailure(allocator, io, stdout_file, id_value, .app_not_running, message);
        return;
    };
    defer reply.deinit();

    switch (reply.outcome) {
        .success => |result| try writeToolSuccess(allocator, io, stdout_file, id_value, result),
        .failure => |failure| try writeToolFailure(allocator, io, stdout_file, id_value, failure.code, failure.message),
    }
}

/// The client's requested revision when this server speaks it, otherwise the
/// newest one; the client then decides whether it can continue.
fn negotiateProtocolVersion(params_value: ?std.json.Value) []const u8 {
    const latest = supported_protocol_versions[0];
    const params = params_value orelse return latest;
    if (params != .object) return latest;
    const requested = params.object.get("protocolVersion") orelse return latest;
    if (requested != .string) return latest;
    for (supported_protocol_versions) |version| {
        if (std.mem.eql(u8, version, requested.string)) return version;
    }
    return latest;
}

fn writeInitializeResult(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
    params_value: ?std.json.Value,
    instructions: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRpcResult(&json, id_value);
    try json.objectField("protocolVersion");
    try json.write(negotiateProtocolVersion(params_value));
    try json.objectField("capabilities");
    try json.beginObject();
    try json.objectField("tools");
    try json.beginObject();
    try json.endObject();
    try json.endObject();
    try json.objectField("serverInfo");
    try json.beginObject();
    try json.objectField("name");
    try json.write(server_name);
    try json.objectField("version");
    try json.write(server_version);
    try json.endObject();
    try json.objectField("instructions");
    try json.write(instructions);
    try endRpcResult(&json);

    try writeJsonLine(io, stdout_file, out.written());
}

fn writeEmptyResult(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRpcResult(&json, id_value);
    try endRpcResult(&json);

    try writeJsonLine(io, stdout_file, out.written());
}

fn writeToolsListResult(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRpcResult(&json, id_value);
    try json.objectField("tools");
    try json.beginArray();
    for (tools.all) |tool| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(@tagName(tool.op));
        try json.objectField("title");
        try json.write(tool.title);
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("inputSchema");
        try json.print("{s}", .{tool.input_schema});
        try json.objectField("outputSchema");
        try json.print("{s}", .{tool.output_schema});
        try json.objectField("annotations");
        try json.beginObject();
        try json.objectField("readOnlyHint");
        try json.write(tool.read_only);
        try json.objectField("destructiveHint");
        try json.write(tool.destructive);
        try json.objectField("idempotentHint");
        try json.write(tool.idempotent);
        try json.objectField("openWorldHint");
        try json.write(tool.open_world);
        try json.endObject();
        try json.endObject();
    }
    try json.endArray();
    try endRpcResult(&json);

    try writeJsonLine(io, stdout_file, out.written());
}

fn writeToolSuccess(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
    result: std.json.Value,
) !void {
    const text = try std.json.Stringify.valueAlloc(allocator, result, .{});
    defer allocator.free(text);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRpcResult(&json, id_value);
    try json.objectField("content");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try json.write(text);
    try json.endObject();
    try json.endArray();
    try json.objectField("structuredContent");
    try json.write(result);
    try json.objectField("isError");
    try json.write(false);
    try endRpcResult(&json);

    try writeJsonLine(io, stdout_file, out.written());
}

fn writeToolFailure(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
    code: control.ErrorCode,
    message: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRpcResult(&json, id_value);
    try json.objectField("content");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try json.write(message);
    try json.endObject();
    try json.endArray();
    try json.objectField("structuredContent");
    try json.beginObject();
    try json.objectField("status");
    try json.write("error");
    try json.objectField("code");
    try json.write(code.jsonString());
    try json.objectField("message");
    try json.write(message);
    try json.endObject();
    try json.objectField("isError");
    try json.write(true);
    try endRpcResult(&json);

    try writeJsonLine(io, stdout_file, out.written());
}

fn writeJsonRpcError(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout_file: std.Io.File,
    id_value: ?std.json.Value,
    code: JsonRpcErrorCode,
    message: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    if (id_value) |id| {
        try json.write(id);
    } else {
        try json.write(null);
    }
    try json.objectField("error");
    try json.beginObject();
    try json.objectField("code");
    try json.write(@backingInt(code));
    try json.objectField("message");
    try json.write(message);
    try json.endObject();
    try json.endObject();

    try writeJsonLine(io, stdout_file, out.written());
}

fn beginRpcResult(json: *std.json.Stringify, id_value: ?std.json.Value) !void {
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    if (id_value) |id| {
        try json.write(id);
    } else {
        try json.write(null);
    }
    try json.objectField("result");
    try json.beginObject();
}

fn endRpcResult(json: *std.json.Stringify) !void {
    try json.endObject();
    try json.endObject();
}

fn writeJsonLine(io: std.Io, stdout_file: std.Io.File, bytes: []const u8) !void {
    try stdout_file.writeStreamingAll(io, bytes);
    try stdout_file.writeStreamingAll(io, "\n");
}

fn toolsListLine(allocator: std.mem.Allocator) ![]u8 {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out = try tmp.dir.createFile(io, "tools-list.jsonl", .{ .truncate = true });
    const id = std.json.Value{ .integer = 1 };
    try writeToolsListResult(allocator, io, out, id);
    out.close(io);

    const output = try tmp.dir.readFileAlloc(io, "tools-list.jsonl", allocator, .limited(256 * 1024));
    defer allocator.free(output);
    const line = std.mem.trimEnd(u8, output, "\n");
    try std.testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    return try allocator.dupe(u8, line);
}

fn jsonField(object: std.json.ObjectMap, name: []const u8) !std.json.Value {
    return object.get(name) orelse error.TestUnexpectedResult;
}

/// The `tools` array of a parsed `tools/list` response.
fn listedTools(parsed: std.json.Parsed(std.json.Value)) ![]const std.json.Value {
    const result = try jsonField(parsed.value.object, "result");
    return (try jsonField(result.object, "tools")).array.items;
}

/// Whether the operation acts on something only one Architect app has: a
/// session, or that app's window. Those must name the app.
fn requiresInstance(op: control.Op) bool {
    return switch (op) {
        .spawn_session, .list_sessions, .get_state, .show_toast => false,
        .send_mail,
        .read_mailbox,
        .ack_mail,
        .send_input,
        .wait_for_session,
        .terminate_session,
        .read_session,
        .send_keys,
        .clear_session,
        .restart_session,
        .change_directory,
        .notify_session,
        .focus_session,
        .set_view_mode,
        .set_font_size,
        .show_overlay,
        .hide_overlay,
        .quit_app,
        => true,
        .pick => false,
    };
}

test "tools/list exposes every control operation with valid schemas on one line" {
    const allocator = std.testing.allocator;

    const line = try toolsListLine(allocator);
    defer allocator.free(line);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();

    const listed = try listedTools(parsed);
    const ops = std.enums.values(control.Op);
    try std.testing.expectEqual(ops.len, listed.len);
    for (ops, listed) |op, tool| {
        try std.testing.expectEqualStrings(@tagName(op), tool.object.get("name").?.string);
        try std.testing.expect(tool.object.get("title").?.string.len > 0);
        try std.testing.expect(tool.object.get("description").?.string.len > 0);
        const input_schema = tool.object.get("inputSchema") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("object", input_schema.object.get("type").?.string);
        try std.testing.expect(!input_schema.object.get("additionalProperties").?.bool);
        const output_schema = tool.object.get("outputSchema") orelse return error.TestUnexpectedResult;
        const output_properties = (try jsonField(output_schema.object, "properties")).object;
        try std.testing.expect(output_properties.get("status") != null);
        try std.testing.expect(output_properties.get("code") != null);
        try std.testing.expect(output_properties.get("message") != null);
        // Session ids are only unique per app, so operations on an existing
        // session must name the instance that owns it.
        const required = (input_schema.object.get("required") orelse std.json.Value{ .array = .init(allocator) }).array.items;
        var requires_instance = false;
        for (required) |field| {
            if (std.mem.eql(u8, field.string, "instance_id")) requires_instance = true;
        }
        try std.testing.expectEqual(requiresInstance(op), requires_instance);
        try std.testing.expect(input_schema.object.get("properties").?.object.get("instance_id") != null);

        const annotations = (try jsonField(tool.object, "annotations")).object;
        // What a program started or driven through a terminal does is unbounded.
        const runs_programs = switch (op) {
            .spawn_session, .send_input, .send_keys => true,
            else => false,
        };
        try std.testing.expectEqual(runs_programs, annotations.get("openWorldHint").?.bool);
        if (runs_programs) try std.testing.expect(annotations.get("destructiveHint").?.bool);
        // A read-only tool cannot also be destructive.
        try std.testing.expect(!(annotations.get("readOnlyHint").?.bool and annotations.get("destructiveHint").?.bool));
    }
}

test "every input schema property is accepted by the argument parser and nothing else is" {
    const allocator = std.testing.allocator;

    const line = try toolsListLine(allocator);
    defer allocator.free(line);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const listed = try listedTools(parsed);

    for (std.enums.values(control.Op), listed) |op, tool| {
        const input_schema = try jsonField(tool.object, "inputSchema");
        const properties = (try jsonField(input_schema.object, "properties")).object;

        // A field outside the schema is refused...
        var unknown: std.json.ObjectMap = .empty;
        defer unknown.deinit(allocator);
        try unknown.put(allocator, "not_a_field", .{ .bool = true });
        try std.testing.expectError(error.UnknownField, control.parseArguments(allocator, op, .{ .object = unknown }));

        // ...and each field in it is known: given alone with a value of the
        // wrong type, the parser complains about that value or about another
        // field that is missing, never about an unknown field.
        var iter = properties.iterator();
        while (iter.next()) |entry| {
            var single: std.json.ObjectMap = .empty;
            defer single.deinit(allocator);
            try single.put(allocator, entry.key_ptr.*, .{ .float = 0.5 });
            if (control.parseArguments(allocator, op, .{ .object = single })) |request| {
                var owned = request;
                owned.deinit(allocator);
                std.debug.print("{s}: field {s} accepted a float\n", .{ @tagName(op), entry.key_ptr.* });
                return error.TestUnexpectedResult;
            } else |err| {
                if (err == error.UnknownField) {
                    std.debug.print("{s}: schema lists {s}, which the parser does not know\n", .{ @tagName(op), entry.key_ptr.* });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "initialize negotiates the protocol version and returns instructions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Case = struct { params: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .params = "{\"protocolVersion\":\"2025-06-18\"}", .expected = "2025-06-18" },
        .{ .params = "{\"protocolVersion\":\"2024-11-05\"}", .expected = "2024-11-05" },
        .{ .params = "{\"protocolVersion\":\"1999-01-01\"}", .expected = supported_protocol_versions[0] },
        .{ .params = "{}", .expected = supported_protocol_versions[0] },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var params = try std.json.parseFromSlice(std.json.Value, allocator, case.params, .{});
        defer params.deinit();

        const out = try tmp.dir.createFile(io, "initialize.jsonl", .{ .truncate = true });
        try writeInitializeResult(allocator, io, out, std.json.Value{ .integer = 1 }, params.value, "usage notes");
        out.close(io);

        const output = try tmp.dir.readFileAlloc(io, "initialize.jsonl", allocator, .limited(16 * 1024));
        defer allocator.free(output);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, output, "\n"), .{});
        defer parsed.deinit();
        const result = (try jsonField(parsed.value.object, "result")).object;
        try std.testing.expectEqualStrings(case.expected, result.get("protocolVersion").?.string);
        try std.testing.expectEqualStrings("usage notes", result.get("instructions").?.string);
        try std.testing.expect(result.get("capabilities").?.object.get("tools") != null);
    }
}

test "instructions tell an agent inside Architect its address and the etiquette" {
    const allocator = std.testing.allocator;
    const text = try composeInstructions(allocator, "3", "1-ab");
    defer allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, base_instructions));
    try std.testing.expect(std.mem.indexOf(u8, text, "session 3 of instance 1-ab") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Act only on sessions you spawned") != null);
}

test "instructions report a client outside Architect, whether the address is missing or partial" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { session: ?[]const u8, instance: ?[]const u8 }{
        .{ .session = null, .instance = null },
        .{ .session = "3", .instance = null },
        .{ .session = null, .instance = "1-ab" },
    };
    for (cases) |case| {
        const text = try composeInstructions(allocator, case.session, case.instance);
        defer allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "names no Architect session") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Act only on sessions you spawned") == null);
    }
}

test "tool failure response is an MCP tool error result" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out = try tmp.dir.createFile(io, "failure.jsonl", .{ .truncate = true });

    const id = std.json.Value{ .integer = 9 };
    try writeToolFailure(allocator, io, out, id, .invalid_cwd, "cwd does not exist");
    out.close(io);

    const input = try tmp.dir.readFileAlloc(io, "failure.jsonl", allocator, .limited(16 * 1024));
    defer allocator.free(input);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, input, "\n"), .{});
    defer parsed.deinit();

    const result_value = parsed.value.object.get("result") orelse return error.TestUnexpectedResult;
    const result = result_value.object;
    const is_error = result.get("isError") orelse return error.TestUnexpectedResult;
    try std.testing.expect(is_error.bool);
    const structured_content = result.get("structuredContent") orelse return error.TestUnexpectedResult;
    const status = structured_content.object.get("status") orelse return error.TestUnexpectedResult;
    const code = structured_content.object.get("code") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("error", status.string);
    try std.testing.expectEqualStrings("invalid_cwd", code.string);
}

test "tools/call returns an app-not-running result without aborting" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const runtime_dir_name = try allocator.print(".tmp/mcp_runtime_{d}", .{std.c.getpid()});
    defer allocator.free(runtime_dir_name);
    std.Io.Dir.cwd().createDirPath(io, runtime_dir_name) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    defer std.Io.Dir.cwd().deleteDir(io, runtime_dir_name) catch |err| {
        std.debug.print("cleanup failed: {}\n", .{err});
    };

    const runtime_dir = try std.Io.Dir.cwd().realPathFileAlloc(io, runtime_dir_name, allocator);
    defer allocator.free(runtime_dir);

    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();
    try environ_map.put("XDG_RUNTIME_DIR", runtime_dir);
    const environ_block = try environ_map.createPosixBlock(allocator, .{});
    defer environ_block.deinit(allocator);
    const environ: std.process.Environ = .{ .block = environ_block };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const empty_args: []const [*:0]const u8 = &.{};
    const init: std.process.Init = .{
        .minimal = .{
            .environ = environ,
            .args = .{ .vector = empty_args },
        },
        .arena = &arena,
        .gpa = allocator,
        .io = io,
        .environ_map = &environ_map,
        .preopens = .empty,
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const input = try tmp.dir.createFile(io, "input.jsonl", .{});
        defer input.close(io);
        try input.writeStreamingAll(
            io,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"spawn_session\",\"arguments\":{\"cwd\":\"/tmp\"}}}\n",
        );
    }

    const input = try tmp.dir.openFile(io, "input.jsonl", .{});
    defer input.close(io);
    const output = try tmp.dir.createFile(io, "output.jsonl", .{});
    defer output.close(io);

    const saved_stdin = std.c.dup(0);
    if (saved_stdin < 0) return error.Unexpected;
    const saved_stdout = std.c.dup(1);
    if (saved_stdout < 0) {
        _ = std.c.close(saved_stdin);
        return error.Unexpected;
    }
    defer {
        if (std.c.dup2(saved_stdin, 0) < 0) std.debug.print("failed to restore stdin\n", .{});
        if (std.c.dup2(saved_stdout, 1) < 0) std.debug.print("failed to restore stdout\n", .{});
        _ = std.c.close(saved_stdin);
        _ = std.c.close(saved_stdout);
    }

    if (std.c.dup2(input.handle, 0) < 0) return error.Unexpected;
    if (std.c.dup2(output.handle, 1) < 0) return error.Unexpected;
    try main(init);
    if (std.c.dup2(saved_stdin, 0) < 0) return error.Unexpected;
    if (std.c.dup2(saved_stdout, 1) < 0) return error.Unexpected;

    const response = try tmp.dir.readFileAlloc(io, "output.jsonl", allocator, .limited(16 * 1024));
    defer allocator.free(response);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, response, "\n"), .{});
    defer parsed.deinit();

    const result_value = parsed.value.object.get("result") orelse return error.TestUnexpectedResult;
    const result = result_value.object;
    const is_error = result.get("isError") orelse return error.TestUnexpectedResult;
    try std.testing.expect(is_error.bool);
    const structured_content = result.get("structuredContent") orelse return error.TestUnexpectedResult;
    const code = structured_content.object.get("code") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("app_not_running", code.string);
}

test "run discards the rest of an oversized line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const oversized = try allocator.alloc(u8, control.max_message_bytes + 10);
    defer allocator.free(oversized);
    @memset(oversized, 'x');

    {
        const input_writer = try tmp.dir.createFile(io, "input.jsonl", .{});
        defer input_writer.close(io);
        try input_writer.writeStreamingAll(io, oversized);
        try input_writer.writeStreamingAll(io, "\n");
        try input_writer.writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n");
    }
    const input = try tmp.dir.openFile(io, "input.jsonl", .{});
    defer input.close(io);

    {
        const out = try tmp.dir.createFile(io, "output.jsonl", .{});
        defer out.close(io);
        try run(allocator, io, input, out);
    }

    const output = try tmp.dir.readFileAlloc(io, "output.jsonl", allocator, .limited(64 * 1024));
    defer allocator.free(output);

    var line_count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, output, "\n"), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        line_count += 1;
    }

    try std.testing.expectEqual(@as(usize, 2), line_count);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"message\":\"message is too large\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"tools\"") != null);
}
