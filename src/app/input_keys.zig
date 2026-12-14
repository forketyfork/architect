const input = @import("../input/mapper.zig");
const session_state = @import("../session/state.zig");
const c = @import("../c.zig");
const std = @import("std");
const builtin = @import("builtin");
const app_state = @import("app_state.zig");
const key_spec = @import("key_spec.zig");
const vt_stream = @import("../vt_stream.zig");
const vt_input = @import("ghostty-vt").input;
const log = std.log.scoped(.input_keys);

const SessionState = session_state.SessionState;

pub const TerminalFocus = struct {
    // Grid compaction reorders pointers. The session storage stays put,
    // and each new shell gets a fresh VT stream.
    target: ?*SessionState = null,

    pub fn update(self: *TerminalFocus, selected: *SessionState, window_focused: bool) void {
        const previous = self.target;
        self.target = if (window_focused) selected else null;
        if (previous == self.target) return;
        if (previous) |session| self.sync(session);
        if (self.target) |session| self.sync(session);
    }

    pub fn sync(self: TerminalFocus, session: *SessionState) void {
        if (!session.spawned or session.dead) return;
        const stream = &(session.stream orelse return);
        const terminal = stream.handler.terminal;
        const focused = self.target == session;
        terminal.flags.focused = focused;
        if (!terminal.modes.get(.focus_event) or stream.handler.reported_focus == focused) return;

        sendFocus(session, focused) catch |err| {
            log.warn("session {d}: failed to report focus: {}", .{ session.id, err });
            return;
        };
        stream.handler.reported_focus = focused;
    }

    fn sendFocus(session: *SessionState, focused: bool) !void {
        var buf: [vt_input.max_focus_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try vt_input.encodeFocus(&writer, if (focused) .gained else .lost);
        try session.sendInput(writer.buffered());
    }
};

pub const KeyTarget = struct {
    session_id: usize,
    process_generation: usize,
    key: c.SDL_Keycode,

    pub fn matches(self: KeyTarget, session: *const SessionState) bool {
        return session.id == self.session_id and session.process_generation == self.process_generation;
    }
};

pub const TerminalKeyPresses = struct {
    pressed: [c.SDL_SCANCODE_COUNT]?KeyTarget = @splat(null),

    pub fn beginPress(self: *TerminalKeyPresses, event: *const c.SDL_Event) void {
        if (!event.key.repeat) _ = self.take(event.key.scancode);
    }

    pub fn get(self: *const TerminalKeyPresses, scancode: c.SDL_Scancode) ?KeyTarget {
        const index = scancodeIndex(scancode) orelse return null;
        return self.pressed[index];
    }

    pub fn take(self: *TerminalKeyPresses, scancode: c.SDL_Scancode) ?KeyTarget {
        const index = scancodeIndex(scancode) orelse return null;
        const target = self.pressed[index];
        self.pressed[index] = null;
        return target;
    }

    pub fn handlePress(self: *TerminalKeyPresses, focused: *SessionState, event: *const c.SDL_Event) !void {
        if (event.key.repeat) return;
        if (isMenuKeyEquivalent(event)) return;
        if (try handleKeyInput(focused, event.key.key, event.key.mod, .press)) {
            if (scancodeIndex(event.key.scancode)) |index| {
                self.pressed[index] = .{ .session_id = focused.id, .process_generation = focused.process_generation, .key = event.key.key };
            }
        }
    }

    /// Returns whether the repeat belongs to a delivered press. Modifiers pressed while
    /// the key is held can turn its repeats into a menu key equivalent; those are not
    /// forwarded, but the press stays owned so its release still reaches the terminal.
    pub fn handleRepeat(self: *const TerminalKeyPresses, sessions: []const *SessionState, event: *const c.SDL_Event) !bool {
        const target = self.get(event.key.scancode) orelse return false;
        if (!isMenuKeyEquivalent(event)) try sendToTarget(sessions, target, event.key.mod, .repeat);
        return true;
    }

    fn isMenuKeyEquivalent(event: *const c.SDL_Event) bool {
        return builtin.target.os.tag == .macos and input.isMacosMenuKeyEquivalent(event.key.key, event.key.mod);
    }

    fn scancodeIndex(scancode: c.SDL_Scancode) ?usize {
        if (scancode <= c.SDL_SCANCODE_UNKNOWN or scancode >= c.SDL_SCANCODE_COUNT) return null;
        return @intCast(scancode);
    }
};

pub const DeferredEscape = struct {
    mod: c.SDL_Keymod = 0,
    target: ?KeyTarget = null,

    pub fn observePress(self: *DeferredEscape, key: c.SDL_Keycode, mod: c.SDL_Keymod, repeat: bool) void {
        if (key == c.SDLK_ESCAPE and !repeat) {
            self.mod = mod;
            self.target = null;
        }
    }

    pub fn arm(self: *DeferredEscape, session: *const SessionState) void {
        self.target = .{ .session_id = session.id, .process_generation = session.process_generation, .key = c.SDLK_ESCAPE };
    }

    pub fn take(self: *DeferredEscape) ?KeyTarget {
        const target = self.target;
        self.target = null;
        return target;
    }

    pub fn release(self: *DeferredEscape, sessions: []const *SessionState, mode: app_state.ViewMode) !void {
        const target = self.take() orelse return;
        if (!self.shouldSend(mode)) return;
        try sendToTarget(sessions, target, self.mod, .press);
        try sendToTarget(sessions, target, self.mod, .release);
    }

    pub fn shouldSend(self: DeferredEscape, mode: app_state.ViewMode) bool {
        return input.canHandleEscapePress(mode) or
            (self.mod & (c.SDL_KMOD_SHIFT | c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT | c.SDL_KMOD_GUI)) != 0;
    }
};

test "deferred escape retains press modifiers until release" {
    var escape: DeferredEscape = .{};
    escape.observePress(c.SDLK_ESCAPE, c.SDL_KMOD_SHIFT, false);
    escape.observePress(c.SDLK_LSHIFT, 0, false);
    escape.observePress(c.SDLK_ESCAPE, 0, true);
    try std.testing.expectEqual(@as(c.SDL_Keymod, c.SDL_KMOD_SHIFT), escape.mod);
    escape.observePress(c.SDLK_ESCAPE, 0, false);
    try std.testing.expectEqual(@as(c.SDL_Keymod, 0), escape.mod);
}

test "modified escape reaches the terminal in grid and transition modes" {
    var escape: DeferredEscape = .{};
    for ([_]app_state.ViewMode{ .Grid, .Collapsing, .GridResizing }) |mode| {
        try std.testing.expect(!escape.shouldSend(mode));
        for ([_]c.SDL_Keymod{ c.SDL_KMOD_SHIFT, c.SDL_KMOD_CTRL, c.SDL_KMOD_ALT, c.SDL_KMOD_GUI }) |mod| {
            escape.observePress(c.SDLK_ESCAPE, mod, false);
            try std.testing.expect(escape.shouldSend(mode));
        }
        escape.observePress(c.SDLK_ESCAPE, 0, false);
    }
}

pub fn isModifierKey(key: c.SDL_Keycode) bool {
    return key == c.SDLK_LSHIFT or key == c.SDLK_RSHIFT or
        key == c.SDLK_LCTRL or key == c.SDLK_RCTRL or
        key == c.SDLK_LALT or key == c.SDLK_RALT or
        key == c.SDLK_LGUI or key == c.SDLK_RGUI;
}

pub fn sendToTarget(sessions: []const *SessionState, target: KeyTarget, mod: c.SDL_Keymod, action: input.KeyAction) !void {
    for (sessions) |session| {
        if (target.matches(session)) {
            _ = try handleKeyInput(session, target.key, mod, action);
            return;
        }
    }
}

pub fn handleKeyInput(focused: *SessionState, key: c.SDL_Keycode, mod: c.SDL_Keymod, action: input.KeyAction) !bool {
    if (!focused.spawned or focused.dead or focused.shell == null) return false;
    var options: input.KeyEncodingOptions = if (focused.terminal) |*terminal|
        .fromTerminal(terminal)
    else
        .default;
    options.macos_option_as_alt = .true;

    var buf: [64]u8 = undefined;
    const n = try input.encodeKeyEvent(key, mod, action, options, &buf);
    if (n > 0) {
        try focused.sendInput(buf[0..n]);
    }
    return n > 0;
}

/// Room for one chord: a press sequence followed by a release sequence.
pub const max_chord_bytes: usize = 128;

pub const EncodeChordError = error{
    /// The session has no live terminal to type into.
    NotReady,
    /// The terminal's current key encoding has no sequence for the chord,
    /// such as a Command chord outside the Kitty keyboard protocol.
    UnsupportedKey,
};

/// Encodes one tap of `chord` for the session's terminal: the press, and the
/// release when the program asked for release events. The bytes are what the
/// same physical keys produce, so they follow the terminal's cursor-key mode
/// and keyboard protocol.
pub fn encodeChord(session: *const SessionState, chord: key_spec.Chord, buf: []u8) EncodeChordError![]const u8 {
    if (!session.spawned or session.dead or session.shell == null) return error.NotReady;
    var options: input.KeyEncodingOptions = if (session.terminal) |*terminal|
        .fromTerminal(terminal)
    else
        .default;
    options.macos_option_as_alt = .true;

    var mod: c.SDL_Keymod = 0;
    if (chord.ctrl) mod |= c.SDL_KMOD_LCTRL;
    if (chord.alt) mod |= c.SDL_KMOD_LALT;
    if (chord.shift) mod |= c.SDL_KMOD_LSHIFT;
    if (chord.super) mod |= c.SDL_KMOD_LGUI;
    const key: c.SDL_Keycode = switch (chord.key) {
        .named => |named| namedKeycode(named),
        // SDL keycodes of printable keys are their unshifted ASCII codes. A
        // capital letter on its own is typed with Shift; next to Ctrl, Alt, or
        // Command the case is only spelling ("ctrl+C" is Ctrl+C).
        .char => |char| blk: {
            if (std.ascii.isUpper(char) and !chord.ctrl and !chord.alt and !chord.super) mod |= c.SDL_KMOD_LSHIFT;
            break :blk std.ascii.toLower(char);
        },
    };

    const press_len = input.encodeTypedKeyEvent(key, mod, .press, options, buf) catch return error.UnsupportedKey;
    if (press_len == 0) return error.UnsupportedKey;
    const release_len = input.encodeTypedKeyEvent(key, mod, .release, options, buf[press_len..]) catch return error.UnsupportedKey;
    return buf[0 .. press_len + release_len];
}

fn namedKeycode(named: key_spec.Named) c.SDL_Keycode {
    return switch (named) {
        .enter => c.SDLK_RETURN,
        .tab => c.SDLK_TAB,
        .escape => c.SDLK_ESCAPE,
        .backspace => c.SDLK_BACKSPACE,
        .space => c.SDLK_SPACE,
        .up => c.SDLK_UP,
        .down => c.SDLK_DOWN,
        .left => c.SDLK_LEFT,
        .right => c.SDLK_RIGHT,
        .home => c.SDLK_HOME,
        .end => c.SDLK_END,
        .page_up => c.SDLK_PAGEUP,
        .page_down => c.SDLK_PAGEDOWN,
        .insert => c.SDLK_INSERT,
        .delete => c.SDLK_DELETE,
        .f1 => c.SDLK_F1,
        .f2 => c.SDLK_F2,
        .f3 => c.SDLK_F3,
        .f4 => c.SDLK_F4,
        .f5 => c.SDLK_F5,
        .f6 => c.SDLK_F6,
        .f7 => c.SDLK_F7,
        .f8 => c.SDLK_F8,
        .f9 => c.SDLK_F9,
        .f10 => c.SDLK_F10,
        .f11 => c.SDLK_F11,
        .f12 => c.SDLK_F12,
    };
}

const KeyInputTestSession = struct {
    session: SessionState,
    pipe_fds: [2]std.posix.fd_t,

    fn init(id: usize, kitty_flags: []const u8) !KeyInputTestSession {
        const posix_util = @import("../posix_util.zig");
        var self: KeyInputTestSession = .{ .session = undefined, .pipe_fds = undefined };
        try posix_util.pipe(&self.pipe_fds);
        errdefer _ = std.c.close(self.pipe_fds[0]);
        errdefer _ = std.c.close(self.pipe_fds[1]);
        _ = try posix_util.fcntl(self.pipe_fds[0], std.posix.F.SETFL, @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
        self.session.id = id;
        self.session.process_generation = 1;
        self.session.spawned = true;
        self.session.dead = false;
        self.session.allocator = std.testing.allocator;
        self.session.io = std.testing.io;
        self.session.pending_write = .empty;
        self.session.shell = .{ .io = std.testing.io, .pty = .{ .master = self.pipe_fds[1], .slave = self.pipe_fds[0] }, .child_pid = -1 };
        var terminal = try @import("ghostty-vt").Terminal.init(std.testing.io, std.testing.allocator, .{ .cols = 10, .rows = 3 });
        {
            var stream = terminal.vtStream();
            defer stream.deinit();
            stream.nextSlice(kitty_flags);
        }
        self.session.terminal = terminal;
        self.session.stream = null;
        return self;
    }

    fn attachStream(self: *KeyInputTestSession) !*vt_stream.StreamType {
        const terminal = &(self.session.terminal orelse return error.MissingTerminal);
        const shell = &(self.session.shell orelse return error.MissingShell);
        self.session.stream = vt_stream.initStream(std.testing.allocator, terminal, shell);
        return &(self.session.stream orelse return error.MissingStream);
    }

    fn deinit(self: *KeyInputTestSession) void {
        if (self.session.stream) |*stream| stream.deinit();
        if (self.session.terminal) |*terminal| terminal.deinit(std.testing.allocator);
        self.session.pending_write.deinit(std.testing.allocator);
        _ = std.c.close(self.pipe_fds[0]);
        _ = std.c.close(self.pipe_fds[1]);
    }

    fn expectOutput(self: *KeyInputTestSession, expected: []const u8) !void {
        var buf: [256]u8 = undefined;
        const n = std.c.read(self.pipe_fds[0], &buf, buf.len);
        if (expected.len == 0) {
            try std.testing.expectEqual(@as(isize, -1), n);
            try std.testing.expectEqual(std.posix.E.AGAIN, std.posix.errno(n));
        } else {
            if (n < 0) return error.PipeReadFailed;
            try std.testing.expectEqualSlices(u8, expected, buf[0..@intCast(n)]);
        }
    }
};

test "focus reports follow the selected session only while its window has focus" {
    var first = try KeyInputTestSession.init(7, "");
    defer first.deinit();
    var second = try KeyInputTestSession.init(8, "");
    defer second.deinit();
    const first_stream = try first.attachStream();
    const second_stream = try second.attachStream();

    var focus: TerminalFocus = .{};
    focus.update(&first.session, true);
    try first.expectOutput("");
    first_stream.nextSlice("\x1b[?10");
    focus.sync(&first.session);
    try first.expectOutput("");
    first_stream.nextSlice("04h");
    second_stream.nextSlice("\x1b[?1004h");
    focus.sync(&first.session);
    focus.sync(&second.session);
    try first.expectOutput("\x1b[I");
    try second.expectOutput("\x1b[O");

    focus.update(&second.session, true);
    focus.update(&second.session, true);
    focus.sync(&second.session);
    try second.session.sendInput("x");
    try first.expectOutput("\x1b[O");
    try second.expectOutput("\x1b[Ix");

    focus.update(&second.session, false);
    focus.update(&first.session, false);
    try second.expectOutput("\x1b[O");
    try first.expectOutput("");
    focus.update(&first.session, true);
    try first.expectOutput("\x1b[I");
    try second.expectOutput("");
}

test "focus reporting follows mode changes within one PTY read and stops on reset or exit" {
    var fixture = try KeyInputTestSession.init(7, "");
    defer fixture.deinit();
    const session = &fixture.session;
    const fixture_stream = try fixture.attachStream();
    var focus: TerminalFocus = .{};
    focus.update(session, true);
    fixture_stream.nextSlice("\x1b[?1004h");
    focus.sync(session);
    try fixture.expectOutput("\x1b[I");
    fixture_stream.nextSlice("\x1b[?1004l\x1b[?1004h");
    focus.sync(session);
    try fixture.expectOutput("\x1b[I");
    fixture_stream.nextSlice("\x1b[?1004s\x1b[?1004l\x1b[?1004r");
    focus.sync(session);
    try fixture.expectOutput("\x1b[I");
    fixture_stream.nextSlice("\x1b[?1004h");
    focus.sync(session);
    try fixture.expectOutput("");
    fixture_stream.nextSlice("\x1b[?1004l");
    focus.update(session, false);
    try fixture.expectOutput("");
    fixture_stream.nextSlice("\x1b[?1004h\x1bc");
    focus.sync(session);
    focus.update(session, true);
    try fixture.expectOutput("");
    fixture_stream.nextSlice("\x1b[?1004h");
    session.dead = true;
    focus.update(session, false);
    try fixture.expectOutput("");
}

test "terminal key ownership preserves repeats and releases across focus changes" {
    var original = try KeyInputTestSession.init(7, "\x1b[>3u");
    defer original.deinit();
    var other = try KeyInputTestSession.init(8, "\x1b[>3u");
    defer other.deinit();
    const sessions = [_]*SessionState{ &other.session, &original.session };
    const cases = [_]struct { key: c.SDL_Keycode, scancode: c.SDL_Scancode, expected: []const u8 }{
        .{ .key = c.SDLK_LEFT, .scancode = c.SDL_SCANCODE_LEFT, .expected = "\x1b[1;2:1D\x1b[1;2:2D\x1b[1;1:3D" },
        .{ .key = c.SDLK_ESCAPE, .scancode = c.SDL_SCANCODE_ESCAPE, .expected = "\x1b[27;2u\x1b[27;2:2u\x1b[27;1:3u" },
    };
    for (cases) |case| {
        var keys: TerminalKeyPresses = .{};
        var event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
        event.type = c.SDL_EVENT_KEY_DOWN;
        event.key.key = case.key;
        event.key.scancode = case.scancode;
        event.key.mod = c.SDL_KMOD_LSHIFT;
        keys.beginPress(&event);
        try keys.handlePress(&original.session, &event);
        event.key.repeat = true;
        keys.beginPress(&event);
        const repeated = keys.get(event.key.scancode) orelse return error.TestUnexpectedResult;
        try sendToTarget(&sessions, repeated, event.key.mod, .repeat);
        const released = keys.take(event.key.scancode) orelse return error.TestUnexpectedResult;
        try sendToTarget(&sessions, released, 0, .release);
        try original.expectOutput(case.expected);
        try other.expectOutput("");
        try std.testing.expect(keys.take(event.key.scancode) == null);
    }
}

test "app-consumed and text presses do not produce terminal releases" {
    var fixture = try KeyInputTestSession.init(7, "\x1b[>3u");
    defer fixture.deinit();
    var keys: TerminalKeyPresses = .{};
    var event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    event.key.key = c.SDLK_LEFT;
    event.key.scancode = c.SDL_SCANCODE_LEFT;
    keys.beginPress(&event);
    try keys.handlePress(&fixture.session, &event);
    try fixture.expectOutput("\x1b[1;1:1D");
    // A new press consumed by the app must invalidate any previous ownership.
    keys.beginPress(&event);
    try std.testing.expect(keys.take(event.key.scancode) == null);
    event.key.repeat = true;
    try keys.handlePress(&fixture.session, &event);
    event.key.repeat = false;
    event.key.key = c.SDLK_A;
    try keys.handlePress(&fixture.session, &event);
    try std.testing.expect(keys.take(event.key.scancode) == null);
    try fixture.expectOutput("");
    try std.testing.expect(keys.take(c.SDL_SCANCODE_UNKNOWN) == null);
    try std.testing.expect(keys.take(c.SDL_SCANCODE_COUNT) == null);
}

test "macOS menu key equivalents never reach the terminal, including their releases" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var fixture = try KeyInputTestSession.init(7, "\x1b[>11u");
    defer fixture.deinit();
    const sessions = [_]*SessionState{&fixture.session};
    var keys: TerminalKeyPresses = .{};
    var event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    event.type = c.SDL_EVENT_KEY_DOWN;
    event.key.key = c.SDLK_F;
    event.key.scancode = c.SDL_SCANCODE_F;
    event.key.mod = c.SDL_KMOD_LCTRL | c.SDL_KMOD_LGUI;
    keys.beginPress(&event);
    try keys.handlePress(&fixture.session, &event);
    try std.testing.expect(keys.take(event.key.scancode) == null);
    try fixture.expectOutput("");

    // An unreserved Ctrl+Cmd chord still reaches a Kitty-aware application, with its release.
    event.key.key = c.SDLK_D;
    event.key.scancode = c.SDL_SCANCODE_D;
    keys.beginPress(&event);
    try keys.handlePress(&fixture.session, &event);
    const target = keys.take(event.key.scancode) orelse return error.TestUnexpectedResult;
    try sendToTarget(&sessions, target, event.key.mod, .release);
    try fixture.expectOutput("\x1b[100;13u\x1b[100;13:3u");
}

test "repeats that become a menu key equivalent are withheld but the release is kept" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var fixture = try KeyInputTestSession.init(7, "\x1b[>3u");
    defer fixture.deinit();
    const sessions = [_]*SessionState{&fixture.session};
    var keys: TerminalKeyPresses = .{};
    var event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    event.type = c.SDL_EVENT_KEY_DOWN;
    event.key.key = c.SDLK_F;
    event.key.scancode = c.SDL_SCANCODE_F;
    event.key.mod = c.SDL_KMOD_LCTRL;
    keys.beginPress(&event);
    try keys.handlePress(&fixture.session, &event);

    // Command goes down while Ctrl+F is held: its repeats are now Ctrl+Cmd+F.
    event.key.repeat = true;
    event.key.mod = c.SDL_KMOD_LCTRL | c.SDL_KMOD_LGUI;
    keys.beginPress(&event);
    try std.testing.expect(try keys.handleRepeat(&sessions, &event));
    event.key.mod = c.SDL_KMOD_LCTRL;
    try std.testing.expect(try keys.handleRepeat(&sessions, &event));

    const released = keys.take(event.key.scancode) orelse return error.TestUnexpectedResult;
    try sendToTarget(&sessions, released, 0, .release);
    try fixture.expectOutput("\x1b[102;5u\x1b[102;5:2u\x1b[102;1:3u");
    try std.testing.expect(!try keys.handleRepeat(&sessions, &event));
}

test "key events cannot reach a restarted or removed session" {
    var fixture = try KeyInputTestSession.init(7, "\x1b[>3u");
    defer fixture.deinit();
    const sessions = [_]*SessionState{&fixture.session};
    const target: KeyTarget = .{ .session_id = fixture.session.id, .process_generation = fixture.session.process_generation, .key = c.SDLK_LEFT };
    fixture.session.process_generation += 1;
    try sendToTarget(&sessions, target, 0, .release);
    try sendToTarget(&.{}, target, 0, .repeat);
    try fixture.expectOutput("");
}

test "plain escape sends a deferred press release pair only for a short tap" {
    for ([_][]const u8{ "", "\x1b[>3u" }) |flags| {
        var fixture = try KeyInputTestSession.init(7, flags);
        defer fixture.deinit();
        const sessions = [_]*SessionState{&fixture.session};
        var escape: DeferredEscape = .{};
        escape.observePress(c.SDLK_ESCAPE, 0, false);
        escape.arm(&fixture.session);
        try escape.release(&sessions, .Full);
        const expected = if (flags.len == 0) "\x1b" else "\x1b[27u\x1b[27;1:3u";
        try fixture.expectOutput(expected);
        try escape.release(&sessions, .Full);
        escape.arm(&fixture.session);
        _ = escape.take();
        try escape.release(&sessions, .Full);
        escape.arm(&fixture.session);
        try escape.release(&sessions, .Grid);
        try fixture.expectOutput("");
    }
}

fn expectChord(session: *const SessionState, text: []const u8, expected: []const u8) !void {
    var buf: [max_chord_bytes]u8 = undefined;
    const bytes = encodeChord(session, try key_spec.parse(text), &buf) catch |err| {
        std.debug.print("chord {s} failed: {}\n", .{ text, err });
        return err;
    };
    std.testing.expectEqualSlices(u8, expected, bytes) catch |err| {
        std.debug.print("wrong bytes for chord {s}\n", .{text});
        return err;
    };
}

test "encodeChord types named keys, control characters, and text in the legacy encoding" {
    var fixture = try KeyInputTestSession.init(7, "");
    defer fixture.deinit();
    const session = &fixture.session;

    try expectChord(session, "enter", "\r");
    try expectChord(session, "tab", "\t");
    try expectChord(session, "shift+tab", "\x1b[Z");
    try expectChord(session, "escape", "\x1b");
    try expectChord(session, "backspace", "\x7f");
    try expectChord(session, "space", " ");
    try expectChord(session, "up", "\x1b[A");
    try expectChord(session, "down", "\x1b[B");
    try expectChord(session, "pagedown", "\x1b[6~");
    try expectChord(session, "delete", "\x1b[3~");
    try expectChord(session, "f5", "\x1b[15~");
    try expectChord(session, "ctrl+c", "\x03");
    try expectChord(session, "ctrl+C", "\x03");
    try expectChord(session, "ctrl+d", "\x04");
    try expectChord(session, "ctrl+l", "\x0c");
    try expectChord(session, "y", "y");
    try expectChord(session, "Y", "Y");
    try expectChord(session, "shift+y", "Y");
    try expectChord(session, "1", "1");
    try expectChord(session, "/", "/");
    try expectChord(session, "shift+1", "!");
    try expectChord(session, "shift+/", "?");
    try expectChord(session, "shift+;", ":");
    try expectChord(session, "shift+-", "_");
    try expectChord(session, "shift+\\", "|");
    try expectChord(session, "shift+'", "\"");
    try expectChord(session, "!", "!");
    try expectChord(session, "alt+b", "\x1bb");
    try expectChord(session, "ctrl+left", "\x1b[1;5D");
}

test "encodeChord follows the terminal's cursor-key mode and keyboard protocol" {
    var application = try KeyInputTestSession.init(7, "\x1b[?1h");
    defer application.deinit();
    try expectChord(&application.session, "up", "\x1bOA");

    // With release events requested, a tap is a press followed by a release.
    var kitty = try KeyInputTestSession.init(8, "\x1b[>3u");
    defer kitty.deinit();
    try expectChord(&kitty.session, "escape", "\x1b[27u\x1b[27;1:3u");
    try expectChord(&kitty.session, "left", "\x1b[1;1:1D\x1b[1;1:3D");
    try expectChord(&kitty.session, "ctrl+c", "\x1b[99;5u\x1b[99;5:3u");
    try expectChord(&kitty.session, "cmd+left", "\x1b[1;9:1D\x1b[1;9:3D");
}

test "encodeChord refuses chords the encoding cannot represent and sessions that cannot take input" {
    var fixture = try KeyInputTestSession.init(7, "");
    defer fixture.deinit();
    var buf: [max_chord_bytes]u8 = undefined;

    // Outside the Kitty protocol a text key has no Command encoding.
    try std.testing.expectError(error.UnsupportedKey, encodeChord(&fixture.session, try key_spec.parse("cmd+c"), &buf));

    fixture.session.dead = true;
    try std.testing.expectError(error.NotReady, encodeChord(&fixture.session, try key_spec.parse("enter"), &buf));
    try fixture.expectOutput("");
}
