const material = @import("../../gfx/material.zig");
const std = @import("std");
const c = @import("../../c.zig");
const ghostty_vt = @import("ghostty-vt");
const input = @import("../../input/mapper.zig");
const open_url = @import("../../os/open.zig");
const geom = @import("../../geom.zig");
const renderer_mod = @import("../../render/renderer.zig");
const dpi = @import("../../dpi.zig");
const session_state = @import("../../session/state.zig");
const url_matcher = @import("../../url_matcher.zig");
const font_mod = @import("../../font.zig");
const colors = @import("../../colors.zig");
const posix_util = @import("../../posix_util.zig");
const app_state = @import("../../app/app_state.zig");
const types = @import("../types.zig");
const scrollbar = @import("scrollbar.zig");
const view_state = @import("../session_view_state.zig");
const glyph_badge = @import("glyph_badge.zig");
const UiComponent = @import("../component.zig").UiComponent;

const log = std.log.scoped(.session_interaction);

const SessionState = session_state.SessionState;
const SessionViewState = view_state.SessionViewState;

const scroll_lines_per_tick: isize = 1;
const max_scroll_velocity: f32 = 30.0;
pub const wave_total_ms: i64 = 400;
pub const nav_wave_total_ms: i64 = 250;
pub const wave_row_anim_ms: i64 = 150;
pub const wave_amplitude: f32 = 0.08;
pub const nav_wave_amplitude: f32 = 0.02;
pub const wave_strip_height: i64 = 8;

pub fn navWaveActive(start_time_ms: i64, now_ms: i64) bool {
    return start_time_ms > 0 and now_ms >= start_time_ms and now_ms - start_time_ms < nav_wave_total_ms;
}
const selection_pill_width: c_int = 42;
const selection_pill_height: c_int = 30;

const CursorKind = enum { arrow, ibeam, pointer };

pub const SessionInteractionComponent = struct {
    animations_enabled: bool = true,
    allocator: std.mem.Allocator,
    opener: *open_url.Opener,
    sessions: []*SessionState,
    views: []SessionViewState,
    font: *font_mod.Font,
    arrow_cursor: ?*c.SDL_Cursor = null,
    ibeam_cursor: ?*c.SDL_Cursor = null,
    pointer_cursor: ?*c.SDL_Cursor = null,
    current_cursor: CursorKind = .arrow,
    last_update_ms: i64 = 0,
    selection_pill_badge: glyph_badge.GlyphBadge = .{ .text = "🤖", .emoji_aware = true },
    selection_pill_hovered: bool = false,
    link_click: LinkClick = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        opener: *open_url.Opener,
        sessions: []*SessionState,
        font: *font_mod.Font,
    ) !*SessionInteractionComponent {
        const self = try allocator.create(SessionInteractionComponent);
        errdefer allocator.destroy(self);

        const views = try allocator.alloc(SessionViewState, sessions.len);
        for (views) |*view| {
            view.* = .{};
        }
        errdefer allocator.free(views);

        self.* = .{
            .allocator = allocator,
            .opener = opener,
            .sessions = sessions,
            .views = views,
            .font = font,
        };

        self.arrow_cursor = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_DEFAULT);
        self.ibeam_cursor = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_TEXT);
        self.pointer_cursor = c.SDL_CreateSystemCursor(c.SDL_SYSTEM_CURSOR_POINTER);
        if (self.arrow_cursor) |cursor| {
            _ = c.SDL_SetCursor(cursor);
            self.current_cursor = .arrow;
        }

        return self;
    }

    pub fn asComponent(self: *SessionInteractionComponent) UiComponent {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .z_index = -100,
        };
    }

    pub fn destroy(self: *SessionInteractionComponent, renderer: *c.SDL_Renderer) void {
        _ = renderer;
        self.selection_pill_badge.deinit();
        for (self.views) |*view| {
            view.terminal_scrollbar.deinit();
        }
        if (self.arrow_cursor) |cursor| {
            c.SDL_DestroyCursor(cursor);
        }
        if (self.ibeam_cursor) |cursor| {
            c.SDL_DestroyCursor(cursor);
        }
        if (self.pointer_cursor) |cursor| {
            c.SDL_DestroyCursor(cursor);
        }
        self.allocator.free(self.views);
        self.allocator.destroy(self);
    }

    pub fn viewSlice(self: *SessionInteractionComponent) []SessionViewState {
        return self.views;
    }

    pub fn resetView(self: *SessionInteractionComponent, idx: usize) void {
        if (idx >= self.views.len or idx >= self.sessions.len) return;
        self.views[idx].reset();
        self.sessions[idx].markDirty();
    }

    pub fn clearSelection(self: *SessionInteractionComponent, idx: usize) void {
        if (idx >= self.views.len or idx >= self.sessions.len) return;
        const view = &self.views[idx];
        view.clearSelection();
        view.clearHover();
        self.selection_pill_hovered = false;
        if (self.sessions[idx].terminal) |*terminal| {
            terminal.screens.active.clearSelection();
        }
        self.sessions[idx].markDirty();
    }

    pub fn hideSelectionMenus(self: *SessionInteractionComponent) void {
        for (self.views) |*view| view.hideSelectionMenu();
    }

    pub fn setStatus(self: *SessionInteractionComponent, idx: usize, status: app_state.SessionStatus) void {
        if (idx >= self.views.len or idx >= self.sessions.len) return;
        const view = &self.views[idx];
        if (view.status == status) return;
        view.status = status;
        self.sessions[idx].markDirty();
    }

    pub fn setAttention(self: *SessionInteractionComponent, idx: usize, attention: bool, now_ms: i64) void {
        if (idx >= self.views.len or idx >= self.sessions.len) return;
        const view = &self.views[idx];
        if (attention) {
            view.wave_start_time = if (self.animations_enabled) now_ms else 0;
            view.attention = true;
            self.sessions[idx].markDirty();
        } else {
            if (!view.attention) return;
            view.attention = false;
            self.sessions[idx].markDirty();
        }
    }

    pub fn triggerNavWave(self: *SessionInteractionComponent, idx: usize, now_ms: i64) void {
        if (idx >= self.views.len or idx >= self.sessions.len) return;
        if (!self.animations_enabled) return;
        self.views[idx].nav_wave_start_time = now_ms;
        self.sessions[idx].markDirty();
    }

    pub fn resetScrollIfNeeded(self: *SessionInteractionComponent, idx: usize) void {
        if (idx >= self.views.len or idx >= self.sessions.len) return;
        const view = &self.views[idx];
        if (!view.is_viewing_scrollback) return;

        if (self.sessions[idx].terminal) |*terminal| {
            terminal.screens.active.pages.scroll(.{ .active = {} });
            view.clearScroll();
            self.sessions[idx].markDirty();
        }
    }

    fn handleEvent(self_ptr: *anyopaque, host: *const types.UiHost, event: *const c.SDL_Event, actions: *types.UiActionQueue) bool {
        const self: *SessionInteractionComponent = @ptrCast(@alignCast(self_ptr));

        switch (event.type) {
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                const mouse_x: c_int = @intFromFloat(event.button.x);
                const mouse_y: c_int = @intFromFloat(event.button.y);
                const previous_link_click = self.link_click;
                if (event.button.button == c.SDL_BUTTON_LEFT) {
                    self.link_click = .{};
                    if (self.selectionPillRect(host)) |pill_rect| {
                        if (geom.containsPoint(pill_rect, mouse_x, mouse_y)) {
                            self.queueSelectionAgent(host, actions);
                            return true;
                        }
                    }
                }
                if (event.button.button == c.SDL_BUTTON_LEFT and
                    self.handleTerminalScrollbarMouseDown(host, mouse_x, mouse_y))
                {
                    return true;
                }

                if (host.view_mode == .Grid) {
                    const grid_col_idx: usize = @min(@as(usize, @intCast(@divFloor(mouse_x, host.cell_w))), host.grid_cols - 1);
                    const grid_row_idx: usize = @min(@as(usize, @intCast(@divFloor(mouse_y, host.cell_h))), host.grid_rows - 1);
                    const clicked_session: usize = grid_row_idx * host.grid_cols + grid_col_idx;
                    if (clicked_session >= self.sessions.len) return false;

                    actions.append(.{ .FocusSession = clicked_session }) catch |err| {
                        log.warn("failed to queue focus action for session {d}: {}", .{ clicked_session, err });
                    };
                    return true;
                }

                if (host.view_mode == .Full) {
                    const focused_idx = host.focused_session;
                    if (focused_idx >= self.sessions.len) return false;
                    const focused = self.sessions[focused_idx];
                    const view = &self.views[focused_idx];

                    if (focused.spawned and focused.terminal != null) {
                        const terminal = &focused.terminal.?;
                        if (event.button.button == c.SDL_BUTTON_LEFT) {
                            view.selection_menu_visible = false;
                            view.selection_menu_cell = null;
                        }
                        if (terminalHasMouseTracking(terminal) and !view.is_viewing_scrollback) {
                            if (event.button.button == c.SDL_BUTTON_LEFT) {
                                const pin = fullViewPinFromMouse(focused, view, mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale);
                                switch (cmdLinkPress(self.allocator, terminal, pin, view.is_viewing_scrollback, isCmdHeld(), event.button.clicks, previous_link_click.run_owned)) {
                                    .none => {},
                                    .open => |uri| {
                                        defer self.allocator.free(uri);
                                        self.link_click = .{ .held = true, .run_owned = true };
                                        self.opener.open(uri) catch |err| {
                                            log.err("failed to open URL: {}", .{err});
                                        };
                                        return true;
                                    },
                                    .repeat => {
                                        self.link_click = .{ .held = true, .run_owned = true };
                                        return true;
                                    },
                                }
                            }
                            if (sdlToMouseButton(event.button.button)) |btn| {
                                if (fullViewCellFromMouse(mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale)) |cell| {
                                    const sgr = terminal.modes.get(.mouse_format_sgr);
                                    var buf: [32]u8 = undefined;
                                    const n = input.encodeMouseButton(btn, cell.col, cell.row, true, sgr, &buf);
                                    if (n > 0) {
                                        focused.sendInput(buf[0..n]) catch |err| {
                                            log.warn("failed to send mouse button: {}", .{err});
                                        };
                                    }
                                    return true;
                                }
                            }
                        }

                        if (event.button.button == c.SDL_BUTTON_LEFT) {
                            if (fullViewPinFromMouse(focused, view, mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale)) |pin| {
                                const clicks = event.button.clicks;
                                if (clicks >= 3) {
                                    selectLine(focused, view, pin);
                                } else if (clicks == 2) {
                                    selectWord(focused, view, pin);
                                } else {
                                    if (isCmdHeld()) {
                                        if (getLinkAtPin(self.allocator, &focused.terminal.?, pin, view.is_viewing_scrollback)) |uri| {
                                            defer self.allocator.free(uri);
                                            self.opener.open(uri) catch |err| {
                                                log.err("failed to open URL: {}", .{err});
                                            };
                                        } else {
                                            beginSelection(focused, view, pin);
                                        }
                                    } else {
                                        beginSelection(focused, view, pin);
                                    }
                                }
                                return true;
                            }
                        }
                    }
                }
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => {
                if (event.button.button == c.SDL_BUTTON_LEFT and self.link_click.held) {
                    self.link_click.held = false;
                    return true;
                }
                if (event.button.button == c.SDL_BUTTON_LEFT and self.finishTerminalScrollbarDrag(host.now_ms)) {
                    return true;
                }
                if (host.view_mode == .Full) {
                    const focused_idx = host.focused_session;
                    if (focused_idx >= self.sessions.len) return false;
                    const focused = self.sessions[focused_idx];
                    const view = &self.views[focused_idx];

                    if (focused.spawned and focused.terminal != null) {
                        const terminal = &focused.terminal.?;
                        if (terminalHasMouseTracking(terminal) and !view.is_viewing_scrollback) {
                            if (sdlToMouseButton(event.button.button)) |btn| {
                                const mouse_x: c_int = @intFromFloat(event.button.x);
                                const mouse_y: c_int = @intFromFloat(event.button.y);
                                if (fullViewCellFromMouse(mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale)) |cell| {
                                    const sgr = terminal.modes.get(.mouse_format_sgr);
                                    var buf: [32]u8 = undefined;
                                    const n = input.encodeMouseButton(btn, cell.col, cell.row, false, sgr, &buf);
                                    if (n > 0) {
                                        focused.sendInput(buf[0..n]) catch |err| {
                                            log.warn("failed to send mouse release: {}", .{err});
                                        };
                                    }
                                    return true;
                                }
                            }
                        }
                    }

                    if (event.button.button == c.SDL_BUTTON_LEFT) {
                        if (focused_idx >= self.views.len) return false;
                        endSelection(&self.views[focused_idx]);
                        return true;
                    }
                }
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                const mouse_x: c_int = @intFromFloat(event.motion.x);
                const mouse_y: c_int = @intFromFloat(event.motion.y);

                self.selection_pill_hovered = false;
                if (self.selectionPillRect(host)) |pill_rect| {
                    if (geom.containsPoint(pill_rect, mouse_x, mouse_y)) {
                        self.selection_pill_hovered = true;
                        self.updateCursor(.pointer);
                        return true;
                    }
                }

                var desired_cursor: CursorKind = .arrow;
                const dragging_scrollbar = self.handleTerminalScrollbarDrag(host, mouse_x, mouse_y);
                const over_scrollbar = self.updateTerminalScrollbarHover(host, mouse_x, mouse_y) or dragging_scrollbar;

                if (!dragging_scrollbar and host.view_mode == .Full) {
                    const focused_idx = host.focused_session;
                    if (focused_idx < self.sessions.len) {
                        const focused = self.sessions[focused_idx];
                        const view = &self.views[focused_idx];

                        const pin = fullViewPinFromMouse(focused, view, mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale);
                        const over_link = updateLinkHover(self.allocator, focused, view, pin, isCmdHeld() and !host.mouse_over_ui);

                        if (focused.spawned and focused.terminal != null and !view.is_viewing_scrollback) {
                            const terminal = &focused.terminal.?;
                            const any_tracking = terminal.modes.get(.mouse_event_any);
                            const btn_tracking = terminal.modes.get(.mouse_event_button);
                            const btn_held = (event.motion.state & c.SDL_BUTTON_LMASK) != 0 or
                                (event.motion.state & c.SDL_BUTTON_MMASK) != 0 or
                                (event.motion.state & c.SDL_BUTTON_RMASK) != 0;
                            if (any_tracking or (btn_tracking and btn_held)) {
                                if (over_link) desired_cursor = .pointer;
                                if (self.link_click.held and (event.motion.state & c.SDL_BUTTON_LMASK) != 0) {
                                    self.updateCursor(desired_cursor);
                                    return true;
                                }
                                if (fullViewCellFromMouse(mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale)) |cell| {
                                    const held_btn: ?input.MouseButton = if ((event.motion.state & c.SDL_BUTTON_LMASK) != 0)
                                        .left
                                    else if ((event.motion.state & c.SDL_BUTTON_MMASK) != 0)
                                        .middle
                                    else if ((event.motion.state & c.SDL_BUTTON_RMASK) != 0)
                                        .right
                                    else
                                        null;
                                    const sgr = terminal.modes.get(.mouse_format_sgr);
                                    var buf: [32]u8 = undefined;
                                    const n = input.encodeMouseMotion(held_btn, cell.col, cell.row, sgr, &buf);
                                    if (n > 0) {
                                        focused.sendInput(buf[0..n]) catch |err| {
                                            log.warn("failed to send mouse motion: {}", .{err});
                                        };
                                    }
                                    self.updateCursor(desired_cursor);
                                    return true;
                                }
                            }
                        }

                        if (view.selection_dragging) {
                            if (pin) |p| {
                                updateSelectionDrag(focused, view, p);
                            }

                            const edge_threshold: c_int = 50;
                            const scroll_speed: isize = 1;
                            if (mouse_y < edge_threshold) {
                                scrollSession(focused, view, -scroll_speed, host.now_ms);
                            } else if (mouse_y > host.window_h - edge_threshold) {
                                scrollSession(focused, view, scroll_speed, host.now_ms);
                            }
                        } else if (view.selection_pending) {
                            if (view.selection_anchor) |anchor| {
                                if (pin) |p| {
                                    if (!pinsEqual(anchor, p)) {
                                        startSelectionDrag(focused, view, p);
                                    }
                                }
                            } else {
                                view.selection_pending = false;
                            }
                        }

                        if (over_link) {
                            desired_cursor = .pointer;
                        } else if (!host.mouse_over_ui and pin != null) {
                            desired_cursor = .ibeam;
                        }
                    }
                }

                if (over_scrollbar) {
                    desired_cursor = .pointer;
                }
                self.updateCursor(desired_cursor);
                return true;
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                const mouse_x: c_int = @intFromFloat(event.wheel.mouse_x);
                const mouse_y: c_int = @intFromFloat(event.wheel.mouse_y);

                const hovered_session = calculateHoveredSession(
                    mouse_x,
                    mouse_y,
                    host,
                );
                if (hovered_session) |session_idx| {
                    if (session_idx >= self.sessions.len) return false;
                    var session = self.sessions[session_idx];
                    const view = &self.views[session_idx];
                    const ticks_per_notch: isize = scroll_lines_per_tick;
                    const wheel_ticks: isize = if (event.wheel.integer_y != 0)
                        @as(isize, @intCast(event.wheel.integer_y)) * ticks_per_notch
                    else
                        @as(isize, @intFromFloat(event.wheel.y * @as(f32, @floatFromInt(scroll_lines_per_tick))));
                    const scroll_delta = -wheel_ticks;
                    if (scroll_delta != 0) {
                        const terminal_opt = session.terminal;
                        const should_forward = blk: {
                            if (host.view_mode != .Full) break :blk false;
                            if (view.is_viewing_scrollback) break :blk false;
                            const terminal = terminal_opt orelse break :blk false;
                            const mouse_tracking = terminal.modes.get(.mouse_event_normal) or
                                terminal.modes.get(.mouse_event_button) or
                                terminal.modes.get(.mouse_event_any) or
                                terminal.modes.get(.mouse_event_x10);
                            break :blk mouse_tracking;
                        };

                        var forwarded = false;
                        if (should_forward) {
                            if (terminal_opt) |terminal| {
                                if (fullViewCellFromMouse(mouse_x, mouse_y, host.window_w, host.window_h, self.font, host.term_cols, host.term_rows, host.ui_scale)) |cell| {
                                    forwarded = true;
                                    const sgr_format = terminal.modes.get(.mouse_format_sgr);
                                    const direction: input.MouseScrollDirection = if (scroll_delta < 0) .up else .down;
                                    const count = @abs(scroll_delta);
                                    var buf: [32]u8 = undefined;
                                    var i: usize = 0;
                                    while (i < count) : (i += 1) {
                                        const n = input.encodeMouseScroll(direction, cell.col, cell.row, sgr_format, &buf);
                                        if (n > 0) {
                                            session.sendInput(buf[0..n]) catch |err| {
                                                log.warn("session {d}: failed to send mouse scroll: {}", .{ session_idx, err });
                                            };
                                        }
                                    }
                                }
                            }
                        }

                        if (!forwarded) {
                            scrollSession(session, view, scroll_delta, host.now_ms);
                            if (event.wheel.which == c.SDL_TOUCH_MOUSEID) {
                                view.scroll_inertia_allowed = false;
                            }
                        }
                    }
                }
                return true;
            },
            else => {},
        }

        return false;
    }

    fn hitTest(self_ptr: *anyopaque, host: *const types.UiHost, x: c_int, y: c_int) bool {
        const self: *SessionInteractionComponent = @ptrCast(@alignCast(self_ptr));
        const pill_rect = self.selectionPillRect(host) orelse return false;
        return geom.containsPoint(pill_rect, x, y);
    }

    fn render(self_ptr: *anyopaque, host: *const types.UiHost, renderer: *c.SDL_Renderer, assets: *types.UiAssets) void {
        const self: *SessionInteractionComponent = @ptrCast(@alignCast(self_ptr));
        const pill_rect = self.selectionPillRect(host) orelse return;

        material.control(renderer, pill_rect, @divFloor(pill_rect.h, 2), host.theme.accent, if (self.selection_pill_hovered) 1 else 0, 1);
        const fg = host.theme.background;
        self.selection_pill_badge.renderWithColor(self.allocator, renderer, pill_rect, host.ui_scale, assets, .{
            .r = fg.r,
            .g = fg.g,
            .b = fg.b,
            .a = 255,
        });
    }

    fn selectionPillRect(self: *const SessionInteractionComponent, host: *const types.UiHost) ?geom.Rect {
        if (host.view_mode != .Full or host.focused_session >= self.sessions.len) return null;
        const session = self.sessions[host.focused_session];
        const terminal = session.terminal orelse return null;
        const selection = terminal.screens.active.selection orelse return null;
        const view = &self.views[host.focused_session];
        if (!view.selection_menu_visible) return null;
        const cell = selectionMenuCellForSelection(&terminal, view, selection) orelse return null;

        const padding = dpi.scale(renderer_mod.terminal_padding, host.ui_scale);
        const pill_w = dpi.scale(selection_pill_width, host.ui_scale);
        const pill_h = dpi.scale(selection_pill_height, host.ui_scale);
        const cell_right = padding + (@as(c_int, @intCast(cell.col)) + 1) * self.font.cell_width;
        const cell_bottom = padding + (@as(c_int, @intCast(cell.row)) + 1) * self.font.cell_height;
        return selectionPillRectForAnchor(cell_right, cell_bottom, pill_w, pill_h, host.window_w, host.window_h);
    }

    fn selectionPillRectForAnchor(
        cell_right: c_int,
        cell_bottom: c_int,
        pill_w: c_int,
        pill_h: c_int,
        window_w: c_int,
        window_h: c_int,
    ) geom.Rect {
        const max_x = @max(0, window_w - pill_w);
        const max_y = @max(0, window_h - pill_h);
        return .{
            .x = @min(max_x, @max(0, cell_right)),
            .y = @min(max_y, @max(0, cell_bottom)),
            .w = pill_w,
            .h = pill_h,
        };
    }

    fn queueSelectionAgent(self: *SessionInteractionComponent, host: *const types.UiHost, actions: *types.UiActionQueue) void {
        if (host.focused_session >= self.sessions.len) return;
        const terminal = self.sessions[host.focused_session].terminal orelse return;
        const selection = terminal.screens.active.selection orelse return;
        const selected_text = terminal.screens.active.selectionString(self.allocator, .{
            .sel = selection,
            .trim = true,
        }) catch |err| {
            log.warn("failed to read terminal selection: {}", .{err});
            return;
        };
        if (selected_text.len == 0) {
            self.allocator.free(selected_text);
            self.clearSelection(host.focused_session);
            return;
        }

        actions.append(.{ .OpenSelectionAgent = .{
            .session_id = self.sessions[host.focused_session].id,
            .selected_text = selected_text,
        } }) catch |err| {
            log.warn("failed to queue selection agent overlay: {}", .{err});
            self.allocator.free(selected_text);
        };
    }

    fn update(self_ptr: *anyopaque, host: *const types.UiHost, _: *types.UiActionQueue) void {
        const self: *SessionInteractionComponent = @ptrCast(@alignCast(self_ptr));
        if (self.last_update_ms == 0) {
            self.last_update_ms = host.now_ms;
            return;
        }
        const delta_ms = host.now_ms - self.last_update_ms;
        self.last_update_ms = host.now_ms;
        if (delta_ms <= 0) return;

        const delta_time_s: f32 = @as(f32, @floatFromInt(delta_ms)) / 1000.0;
        for (self.sessions, 0..) |session, idx| {
            const view = &self.views[idx];
            const visible = app_state.sessionVisibleInMode(
                host.view_mode,
                idx,
                host.focused_session,
                host.previous_session,
            );
            updateScrollInertia(session, view, delta_time_s, host.now_ms);
            view.terminal_scrollbar.update(host.now_ms);
            if (!visible) {
                // Nothing can draw a hidden tile, so disarm its guard or it
                // would keep the frame loop at vsync rate until it is shown.
                view.terminal_scrollbar.markDrawn();
            }
            if (view.wave_start_time > 0) {
                const wave_elapsed = host.now_ms - view.wave_start_time;
                if (wave_elapsed >= wave_total_ms) {
                    view.wave_start_time = 0;
                    session.markDirty();
                }
            }
            if (view.nav_wave_start_time > 0) {
                const nav_wave_elapsed = host.now_ms - view.nav_wave_start_time;
                if (nav_wave_elapsed >= nav_wave_total_ms) {
                    view.nav_wave_start_time = 0;
                    session.markDirty();
                }
            }
        }
    }

    fn wantsFrame(self_ptr: *anyopaque, host: *const types.UiHost) bool {
        const self: *SessionInteractionComponent = @ptrCast(@alignCast(self_ptr));
        for (self.views, 0..) |view, idx| {
            if (sessionWantsFrame(
                &view,
                host.view_mode,
                idx,
                host.focused_session,
                host.previous_session,
                host.now_ms,
            )) return true;
        }
        return false;
    }

    fn sessionWantsFrame(
        view: *const SessionViewState,
        mode: app_state.ViewMode,
        idx: usize,
        focused: usize,
        previous: usize,
        now_ms: i64,
    ) bool {
        if (!app_state.sessionVisibleInMode(mode, idx, focused, previous)) return false;
        if (view.scroll_velocity != 0.0) return true;
        if (view.wave_start_time > 0 and (now_ms - view.wave_start_time) < wave_total_ms) return true;
        if (view.nav_wave_start_time > 0 and (now_ms - view.nav_wave_start_time) < nav_wave_total_ms) return true;
        return view.terminal_scrollbar.wantsFrame(now_ms);
    }

    const ScrollbarContext = struct {
        session: *SessionState,
        view: *SessionViewState,
        metrics: scrollbar.Metrics,
        layout: scrollbar.Layout,
    };

    fn finishTerminalScrollbarDrag(self: *SessionInteractionComponent, now_ms: i64) bool {
        var handled = false;
        for (self.views) |*view| {
            if (view.terminal_scrollbar.dragging) {
                view.terminal_scrollbar.endDrag(now_ms);
                handled = true;
            }
        }
        return handled;
    }

    fn handleTerminalScrollbarMouseDown(self: *SessionInteractionComponent, host: *const types.UiHost, mouse_x: c_int, mouse_y: c_int) bool {
        const hovered_session = calculateHoveredSession(mouse_x, mouse_y, host) orelse return false;
        const ctx = self.terminalScrollbarContext(host, hovered_session) orelse return false;

        switch (scrollbar.hitTest(ctx.layout, mouse_x, mouse_y)) {
            .thumb => {
                ctx.view.terminal_scrollbar.beginDrag(ctx.layout, mouse_y, host.now_ms);
                ctx.session.markDirty();
                return true;
            },
            .track => {
                const target_offset = scrollbar.offsetForTrackClick(ctx.layout, ctx.metrics, mouse_y);
                self.applyTerminalScrollbarOffset(ctx, target_offset, host.now_ms);
                return true;
            },
            .none => return false,
        }
    }

    fn handleTerminalScrollbarDrag(self: *SessionInteractionComponent, host: *const types.UiHost, _: c_int, mouse_y: c_int) bool {
        for (self.views, 0..) |*view, idx| {
            if (!view.terminal_scrollbar.dragging) continue;
            if (self.terminalScrollbarContext(host, idx)) |ctx| {
                const target_offset = scrollbar.offsetForDrag(&view.terminal_scrollbar, ctx.layout, ctx.metrics, mouse_y);
                self.applyTerminalScrollbarOffset(ctx, target_offset, host.now_ms);
            } else {
                view.terminal_scrollbar.endDrag(host.now_ms);
            }
            return true;
        }
        return false;
    }

    fn updateTerminalScrollbarHover(self: *SessionInteractionComponent, host: *const types.UiHost, mouse_x: c_int, mouse_y: c_int) bool {
        const hovered_session = calculateHoveredSession(mouse_x, mouse_y, host);
        var over_scrollbar = false;

        for (self.views, 0..) |*view, idx| {
            if (view.terminal_scrollbar.dragging) {
                view.terminal_scrollbar.setHovered(true, host.now_ms);
                over_scrollbar = true;
                continue;
            }

            if (hovered_session != null and hovered_session.? == idx) {
                if (self.terminalScrollbarContext(host, idx)) |ctx| {
                    const hovered = scrollbar.hitTest(ctx.layout, mouse_x, mouse_y) != .none;
                    view.terminal_scrollbar.setHovered(hovered, host.now_ms);
                    if (hovered) {
                        over_scrollbar = true;
                    }
                } else {
                    view.terminal_scrollbar.setHovered(false, host.now_ms);
                }
                continue;
            }

            view.terminal_scrollbar.setHovered(false, host.now_ms);
        }

        return over_scrollbar;
    }

    fn terminalScrollbarContext(self: *SessionInteractionComponent, host: *const types.UiHost, session_idx: usize) ?ScrollbarContext {
        if (session_idx >= self.sessions.len or session_idx >= self.views.len) return null;
        const session = self.sessions[session_idx];
        if (!session.spawned) return null;
        const terminal = session.terminal orelse return null;
        const session_rect = sessionRectForIndex(host, session_idx) orelse return null;
        const content_rect = terminalContentRect(session_rect, host.ui_scale) orelse return null;
        const bar = terminal.screens.active.pages.scrollbar();
        const metrics = scrollbar.Metrics.init(
            @as(f32, @floatFromInt(bar.total)),
            @as(f32, @floatFromInt(bar.offset)),
            @as(f32, @floatFromInt(bar.len)),
        );
        const layout = scrollbar.computeLayout(content_rect, host.ui_scale, metrics) orelse return null;
        return .{
            .session = session,
            .view = &self.views[session_idx],
            .metrics = metrics,
            .layout = layout,
        };
    }

    fn applyTerminalScrollbarOffset(_: *SessionInteractionComponent, ctx: ScrollbarContext, raw_offset: f32, now_ms: i64) void {
        const clamped_offset = std.math.clamp(raw_offset, 0.0, ctx.metrics.maxOffset());
        if (ctx.session.terminal) |*terminal| {
            var pages = &terminal.screens.active.pages;
            const target_row: usize = @intFromFloat(std.math.round(clamped_offset));
            pages.scroll(.{ .row = target_row });
            ctx.view.is_viewing_scrollback = (pages.viewport != .active);
            ctx.view.scroll_velocity = 0.0;
            ctx.view.scroll_remainder = 0.0;
            ctx.view.scroll_inertia_allowed = false;
            ctx.view.last_scroll_time = now_ms;
            ctx.view.terminal_scrollbar.noteActivity(now_ms);
            ctx.session.markDirty();
        }
    }

    fn updateCursor(self: *SessionInteractionComponent, desired: CursorKind) void {
        if (desired == self.current_cursor) return;
        const target_cursor = switch (desired) {
            .arrow => self.arrow_cursor,
            .ibeam => self.ibeam_cursor,
            .pointer => self.pointer_cursor,
        };
        if (target_cursor) |cursor| {
            _ = c.SDL_SetCursor(cursor);
            self.current_cursor = desired;
        }
    }

    fn deinitComp(self_ptr: *anyopaque, renderer: *c.SDL_Renderer) void {
        const self: *SessionInteractionComponent = @ptrCast(@alignCast(self_ptr));
        self.destroy(renderer);
    }

    const vtable = UiComponent.VTable{
        .handleEvent = handleEvent,
        .update = update,
        .render = render,
        .hitTest = hitTest,
        .deinit = deinitComp,
        .wantsFrame = wantsFrame,
    };
};

fn terminalHasMouseTracking(terminal: anytype) bool {
    return terminal.modes.get(.mouse_event_normal) or
        terminal.modes.get(.mouse_event_button) or
        terminal.modes.get(.mouse_event_any) or
        terminal.modes.get(.mouse_event_x10);
}

fn sdlToMouseButton(sdl_button: u8) ?input.MouseButton {
    return switch (sdl_button) {
        c.SDL_BUTTON_LEFT => .left,
        c.SDL_BUTTON_MIDDLE => .middle,
        c.SDL_BUTTON_RIGHT => .right,
        else => null,
    };
}

const CellPosition = struct { col: u16, row: u16 };

fn fullViewCellFromMouse(
    mouse_x: c_int,
    mouse_y: c_int,
    render_width: c_int,
    render_height: c_int,
    font: *const font_mod.Font,
    term_cols: u16,
    term_rows: u16,
    ui_scale: f32,
) ?CellPosition {
    const padding = dpi.scale(renderer_mod.terminal_padding, ui_scale);
    const origin_x: c_int = padding;
    const origin_y: c_int = padding;
    const drawable_w: c_int = render_width - padding * 2;
    const drawable_h: c_int = render_height - padding * 2;
    if (drawable_w <= 0 or drawable_h <= 0) return null;

    const cell_w: c_int = font.cell_width;
    const cell_h: c_int = font.cell_height;
    if (cell_w == 0 or cell_h == 0) return null;

    if (mouse_x < origin_x or mouse_y < origin_y) return null;
    if (mouse_x >= origin_x + drawable_w or mouse_y >= origin_y + drawable_h) return null;

    const col = @as(u16, @intCast(@divFloor(mouse_x - origin_x, cell_w)));
    const row = @as(u16, @intCast(@divFloor(mouse_y - origin_y, cell_h)));
    if (col >= term_cols or row >= term_rows) return null;

    return .{ .col = col, .row = row };
}

fn fullViewPinFromMouse(
    session: *SessionState,
    view: *SessionViewState,
    mouse_x: c_int,
    mouse_y: c_int,
    render_width: c_int,
    render_height: c_int,
    font: *const font_mod.Font,
    term_cols: u16,
    term_rows: u16,
    ui_scale: f32,
) ?ghostty_vt.Pin {
    if (!session.spawned or session.terminal == null) return null;

    const padding = dpi.scale(renderer_mod.terminal_padding, ui_scale);
    const origin_x: c_int = padding;
    const origin_y: c_int = padding;
    const drawable_w: c_int = render_width - padding * 2;
    const drawable_h: c_int = render_height - padding * 2;
    if (drawable_w <= 0 or drawable_h <= 0) return null;

    const cell_w: c_int = font.cell_width;
    const cell_h: c_int = font.cell_height;
    if (cell_w == 0 or cell_h == 0) return null;

    if (mouse_x < origin_x or mouse_y < origin_y) return null;
    if (mouse_x >= origin_x + drawable_w or mouse_y >= origin_y + drawable_h) return null;

    const col = @as(u16, @intCast(@divFloor(mouse_x - origin_x, cell_w)));
    const row = @as(u16, @intCast(@divFloor(mouse_y - origin_y, cell_h)));
    if (col >= term_cols or row >= term_rows) return null;

    const point = if (view.is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = col, .y = row } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = col, .y = row } };

    const terminal = session.terminal orelse return null;
    return terminal.screens.active.pages.pin(point);
}

fn beginSelection(session: *SessionState, view: *SessionViewState, pin: ghostty_vt.Pin) void {
    const terminal = session.terminal orelse return;
    terminal.screens.active.clearSelection();
    view.selection_anchor = pin;
    view.selection_menu_cell = null;
    view.selection_menu_visible = false;
    view.selection_pending = true;
    view.selection_dragging = false;
    session.markDirty();
}

fn startSelectionDrag(session: *SessionState, view: *SessionViewState, pin: ghostty_vt.Pin) void {
    const terminal = session.terminal orelse return;
    const anchor = view.selection_anchor orelse return;

    view.selection_dragging = true;
    view.selection_pending = false;

    terminal.screens.active.clearSelection();
    terminal.screens.active.select(ghostty_vt.Selection.init(anchor, pin, false)) catch |err| {
        log.warn("session {d}: failed to start selection: {}", .{ session.id, err });
    };
    setSelectionMenuCell(&terminal, view, anchor, pin);
    session.markDirty();
}

fn updateSelectionDrag(session: *SessionState, view: *SessionViewState, pin: ghostty_vt.Pin) void {
    if (!view.selection_dragging) return;
    const anchor = view.selection_anchor orelse return;
    const terminal = session.terminal orelse return;
    terminal.screens.active.select(ghostty_vt.Selection.init(anchor, pin, false)) catch |err| {
        log.warn("session {d}: failed to update selection: {}", .{ session.id, err });
    };
    setSelectionMenuCell(&terminal, view, anchor, pin);
    session.markDirty();
}

fn endSelection(view: *SessionViewState) void {
    view.selection_dragging = false;
    view.selection_pending = false;
    view.selection_anchor = null;
    view.selection_menu_visible = view.selection_menu_cell != null;
}

fn setSelectionMenuCell(
    terminal: *const ghostty_vt.Terminal,
    view: *SessionViewState,
    anchor: ghostty_vt.Pin,
    current: ghostty_vt.Pin,
) void {
    const anchor_cell = selectionCellForPin(terminal, view, anchor) orelse return;
    const current_cell = selectionCellForPin(terminal, view, current) orelse return;
    view.selection_menu_cell = selectionMenuCellForEndpoints(anchor_cell, current_cell);
}

fn selectionMenuCellForEndpoints(
    anchor: SessionViewState.SelectionCell,
    current: SessionViewState.SelectionCell,
) SessionViewState.SelectionCell {
    const row = @max(anchor.row, current.row);
    const col = if (anchor.row == current.row)
        @max(anchor.col, current.col)
    else if (anchor.row > current.row)
        anchor.col
    else
        current.col;
    return .{ .col = col, .row = row };
}

const PinCoords = struct { x: u16, y: u32 };

/// Resolves a Pin to (x, y) coordinates in whichever page is currently
/// visible: the scrollback viewport while the user is scrolled back, or the
/// live active screen otherwise.
fn pinToCoords(
    terminal: *const ghostty_vt.Terminal,
    pin: ghostty_vt.Pin,
    is_viewing_scrollback: bool,
) ?PinCoords {
    const point = terminal.screens.active.pages.pointFromPin(
        if (is_viewing_scrollback) .viewport else .active,
        pin,
    ) orelse return null;
    return switch (point) {
        .viewport => |p| .{ .x = p.x, .y = p.y },
        .active => |p| .{ .x = p.x, .y = p.y },
        else => null,
    };
}

fn selectionCellForPin(
    terminal: *const ghostty_vt.Terminal,
    view: *const SessionViewState,
    pin: ghostty_vt.Pin,
) ?SessionViewState.SelectionCell {
    const coords = pinToCoords(terminal, pin, view.is_viewing_scrollback) orelse return null;
    return .{ .col = coords.x, .row = @intCast(coords.y) };
}

fn selectionMenuCellForSelection(
    terminal: *const ghostty_vt.Terminal,
    view: *const SessionViewState,
    selection: ghostty_vt.Selection,
) ?SessionViewState.SelectionCell {
    return selectionCellForPin(terminal, view, selection.bottomRight(terminal.screens.active));
}

fn pinsEqual(a: ghostty_vt.Pin, b: ghostty_vt.Pin) bool {
    return a.node == b.node and a.x == b.x and a.y == b.y;
}

fn isWordCharacter(codepoint: u21) bool {
    if (codepoint > 127) return false;
    const ch: u8 = @intCast(codepoint);
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Reads a terminal cell's codepoint while honoring `content_tag`. Only text
/// cells (`.codepoint` / `.codepoint_grapheme`) carry a real codepoint; palette
/// or RGB background cells and wide-char spacers store unrelated bits in the
/// `content` union, so reading `content.codepoint` for them yields garbage.
/// Mirrors the guard in `renderer.zig` so selection and URL detection never act
/// on non-text cells.
fn cellCodepoint(cell: anytype) u21 {
    return if (cell.content_tag == .codepoint or cell.content_tag == .codepoint_grapheme)
        if (comptime @TypeOf(cell.content.codepoint) == u21) cell.content.codepoint else cell.content.codepoint.data
    else
        0;
}

fn selectWord(session: *SessionState, view: *SessionViewState, pin: ghostty_vt.Pin) void {
    const terminal = &(session.terminal orelse return);
    const page = pin.node.page();
    const max_col: u16 = @intCast(page.size.cols - 1);

    const click_coords = pinToCoords(terminal, pin, view.is_viewing_scrollback) orelse return;
    const click_x = click_coords.x;
    const click_y = click_coords.y;

    const clicked_cell = terminal.screens.active.pages.getCell(
        if (view.is_viewing_scrollback)
            ghostty_vt.point.Point{ .viewport = .{ .x = click_x, .y = click_y } }
        else
            ghostty_vt.point.Point{ .active = .{ .x = click_x, .y = click_y } },
    ) orelse return;
    const clicked_cp = cellCodepoint(clicked_cell.cell);
    if (!isWordCharacter(clicked_cp)) return;

    var start_x = click_x;
    while (start_x > 0) {
        const prev_x = start_x - 1;
        const prev_cell = terminal.screens.active.pages.getCell(
            if (view.is_viewing_scrollback)
                ghostty_vt.point.Point{ .viewport = .{ .x = prev_x, .y = click_y } }
            else
                ghostty_vt.point.Point{ .active = .{ .x = prev_x, .y = click_y } },
        ) orelse break;
        if (!isWordCharacter(cellCodepoint(prev_cell.cell))) break;
        start_x = prev_x;
    }

    var end_x = click_x;
    while (end_x < max_col) {
        const next_x = end_x + 1;
        const next_cell = terminal.screens.active.pages.getCell(
            if (view.is_viewing_scrollback)
                ghostty_vt.point.Point{ .viewport = .{ .x = next_x, .y = click_y } }
            else
                ghostty_vt.point.Point{ .active = .{ .x = next_x, .y = click_y } },
        ) orelse break;
        if (!isWordCharacter(cellCodepoint(next_cell.cell))) break;
        end_x = next_x;
    }

    const start_point = if (view.is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = start_x, .y = click_y } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = start_x, .y = click_y } };
    const end_point = if (view.is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = end_x, .y = click_y } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = end_x, .y = click_y } };

    const start_pin = terminal.screens.active.pages.pin(start_point) orelse return;
    const end_pin = terminal.screens.active.pages.pin(end_point) orelse return;

    terminal.screens.active.clearSelection();
    view.selection_menu_cell = null;
    view.selection_menu_visible = false;
    terminal.screens.active.select(ghostty_vt.Selection.init(start_pin, end_pin, false)) catch |err| {
        log.err("failed to select word: {}", .{err});
        return;
    };
    view.selection_menu_cell = .{ .col = end_x, .row = @intCast(click_y) };
    session.markDirty();
}

fn selectLine(session: *SessionState, view: *SessionViewState, pin: ghostty_vt.Pin) void {
    const terminal = &(session.terminal orelse return);
    const page = pin.node.page();
    const max_col: u16 = @intCast(page.size.cols - 1);

    const click_y = (pinToCoords(terminal, pin, view.is_viewing_scrollback) orelse return).y;

    const start_point = if (view.is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = 0, .y = click_y } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = 0, .y = click_y } };
    const end_point = if (view.is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = max_col, .y = click_y } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = max_col, .y = click_y } };

    const start_pin = terminal.screens.active.pages.pin(start_point) orelse return;
    const end_pin = terminal.screens.active.pages.pin(end_point) orelse return;

    terminal.screens.active.clearSelection();
    view.selection_menu_cell = null;
    view.selection_menu_visible = false;
    terminal.screens.active.select(ghostty_vt.Selection.init(start_pin, end_pin, false)) catch |err| {
        log.err("failed to select line: {}", .{err});
        return;
    };
    view.selection_menu_cell = .{ .col = max_col, .row = @intCast(click_y) };
    session.markDirty();
}

const LinkMatch = struct {
    url: []u8,
    start_pin: ghostty_vt.Pin,
    end_pin: ghostty_vt.Pin,
};

fn hyperlinkUri(pin: ghostty_vt.Pin) ?[]const u8 {
    const page = pin.node.page();
    const hyperlink_id = page.lookupHyperlink(pin.rowAndCell().cell) orelse return null;
    return page.hyperlink_set.get(page.memory, hyperlink_id).uri.slice(page.memory);
}

/// The cell before `pin` on the same logical line, following soft wraps.
fn previousCellOnLine(pin: ghostty_vt.Pin) ?ghostty_vt.Pin {
    if (pin.x > 0) return pin.left(1);
    if (!pin.rowAndCell().row.wrap_continuation) return null;
    var prev = pin.up(1) orelse return null;
    prev.x = prev.node.page().size.cols - 1;
    return prev;
}

/// The cell after `pin` on the same logical line, following soft wraps.
fn nextCellOnLine(pin: ghostty_vt.Pin) ?ghostty_vt.Pin {
    if (pin.x + 1 < pin.node.page().size.cols) return pin.right(1);
    if (!pin.rowAndCell().row.wrap) return null;
    var next = pin.down(1) orelse return null;
    next.x = 0;
    return next;
}

fn getLinkMatchAtPin(allocator: std.mem.Allocator, terminal: *ghostty_vt.Terminal, pin: ghostty_vt.Pin, is_viewing_scrollback: bool) ?LinkMatch {
    const page = pin.node.page();
    const row_and_cell = pin.rowAndCell();

    if (hyperlinkUri(pin)) |uri| {
        var start_pin = pin;
        while (previousCellOnLine(start_pin)) |prev| {
            const prev_uri = hyperlinkUri(prev) orelse break;
            if (!std.mem.eql(u8, prev_uri, uri)) break;
            start_pin = prev;
        }
        var end_pin = pin;
        while (nextCellOnLine(end_pin)) |next| {
            const next_uri = hyperlinkUri(next) orelse break;
            if (!std.mem.eql(u8, next_uri, uri)) break;
            end_pin = next;
        }
        const url = allocator.dupe(u8, uri) catch return null;
        return LinkMatch{
            .url = url,
            .start_pin = start_pin,
            .end_pin = end_pin,
        };
    }

    const pin_coords = pinToCoords(terminal, pin, is_viewing_scrollback) orelse return null;
    const start_y_orig = pin_coords.y;

    var start_y = start_y_orig;
    var current_row = row_and_cell.row;

    while (current_row.wrap_continuation and start_y > 0) {
        start_y -= 1;
        const prev_point = if (is_viewing_scrollback)
            ghostty_vt.point.Point{ .viewport = .{ .x = 0, .y = start_y } }
        else
            ghostty_vt.point.Point{ .active = .{ .x = 0, .y = start_y } };
        const prev_pin = terminal.screens.active.pages.pin(prev_point) orelse break;
        current_row = prev_pin.rowAndCell().row;
    }

    var end_y = start_y_orig;
    current_row = row_and_cell.row;
    const max_y: u16 = @intCast(page.size.rows - 1);

    while (current_row.wrap and end_y < max_y) {
        end_y += 1;
        const next_point = if (is_viewing_scrollback)
            ghostty_vt.point.Point{ .viewport = .{ .x = 0, .y = end_y } }
        else
            ghostty_vt.point.Point{ .active = .{ .x = 0, .y = end_y } };
        const next_pin = terminal.screens.active.pages.pin(next_point) orelse break;
        current_row = next_pin.rowAndCell().row;
    }

    const max_x: u16 = @intCast(page.size.cols - 1);
    const row_start_point = if (is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = 0, .y = start_y } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = 0, .y = start_y } };
    const row_end_point = if (is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = max_x, .y = end_y } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = max_x, .y = end_y } };
    const row_start_pin = terminal.screens.active.pages.pin(row_start_point) orelse return null;
    const row_end_pin = terminal.screens.active.pages.pin(row_end_point) orelse return null;

    const selection = ghostty_vt.Selection.init(row_start_pin, row_end_pin, false);
    const row_text = terminal.screens.active.selectionString(allocator, .{
        .sel = selection,
        .trim = false,
    }) catch return null;
    defer allocator.free(row_text);

    var cell_to_byte: std.ArrayList(usize) = .empty;
    defer cell_to_byte.deinit(allocator);

    var byte_pos: usize = 0;
    var cell_idx: usize = 0;
    var y = start_y;
    while (y <= end_y) : (y += 1) {
        var x: u16 = 0;
        while (x < page.size.cols) : (x += 1) {
            const point = if (is_viewing_scrollback)
                ghostty_vt.point.Point{ .viewport = .{ .x = x, .y = y } }
            else
                ghostty_vt.point.Point{ .active = .{ .x = x, .y = y } };
            const list_cell = terminal.screens.active.pages.getCell(point) orelse {
                cell_to_byte.append(allocator, byte_pos) catch return null;
                cell_idx += 1;
                continue;
            };

            cell_to_byte.append(allocator, byte_pos) catch return null;

            const list_cell_cell = list_cell.cell;
            const cp = cellCodepoint(list_cell_cell);
            const encoded_len: usize = blk: {
                if (cp != 0 and cp != ' ') {
                    var utf8_buf: [4]u8 = undefined;
                    break :blk std.unicode.utf8Encode(cp, &utf8_buf) catch 1;
                }
                break :blk 1;
            };

            if (list_cell_cell.wide == .wide) {
                byte_pos += encoded_len;
                if (x + 1 < page.size.cols) {
                    x += 1;
                    const char_start_pos = cell_to_byte.items[cell_to_byte.items.len - 1];
                    cell_to_byte.append(allocator, char_start_pos) catch return null;
                    cell_idx += 1;
                }
            } else {
                byte_pos += encoded_len;
            }
            cell_idx += 1;
        }
        if (y < end_y) {
            byte_pos += 1;
        }
    }

    const pin_x = pin_coords.x;
    const click_cell_idx = (start_y_orig - start_y) * page.size.cols + pin_x;
    if (click_cell_idx >= cell_to_byte.items.len) return null;
    const click_byte_pos = cell_to_byte.items[click_cell_idx];

    const url_match = url_matcher.findUrlMatchAtPosition(row_text, click_byte_pos) orelse return null;

    var start_cell_idx: usize = 0;
    for (cell_to_byte.items, 0..) |byte, idx| {
        if (byte >= url_match.start) {
            start_cell_idx = idx;
            break;
        }
    }

    var end_cell_idx: usize = cell_to_byte.items.len - 1;
    for (cell_to_byte.items, 0..) |byte, idx| {
        if (byte >= url_match.end) {
            end_cell_idx = if (idx > 0) idx - 1 else 0;
            break;
        }
    }

    const start_row = start_y + @as(u16, @intCast(start_cell_idx / page.size.cols));
    const start_col: u16 = @intCast(start_cell_idx % page.size.cols);
    const end_row = start_y + @as(u16, @intCast(end_cell_idx / page.size.cols));
    const end_col: u16 = @intCast(end_cell_idx % page.size.cols);

    const link_start_point = if (is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = start_col, .y = start_row } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = start_col, .y = start_row } };
    const link_end_point = if (is_viewing_scrollback)
        ghostty_vt.point.Point{ .viewport = .{ .x = end_col, .y = end_row } }
    else
        ghostty_vt.point.Point{ .active = .{ .x = end_col, .y = end_row } };
    const link_start_pin = terminal.screens.active.pages.pin(link_start_point) orelse return null;
    const link_end_pin = terminal.screens.active.pages.pin(link_end_point) orelse return null;

    const url = allocator.dupe(u8, url_match.url) catch return null;

    return LinkMatch{
        .url = url,
        .start_pin = link_start_pin,
        .end_pin = link_end_pin,
    };
}

fn getLinkAtPin(allocator: std.mem.Allocator, terminal: *ghostty_vt.Terminal, pin: ghostty_vt.Pin, is_viewing_scrollback: bool) ?[]u8 {
    if (getLinkMatchAtPin(allocator, terminal, pin, is_viewing_scrollback)) |match| {
        return match.url;
    }
    return null;
}

fn isCmdHeld() bool {
    return (c.SDL_GetModState() & c.SDL_KMOD_GUI) != 0;
}

/// Outcome of a left press while the focused app tracks the mouse.
const CmdLinkPress = union(enum) {
    /// Not a Cmd+click on a link: the press is reported to the app.
    none,
    /// Cmd+click on a link that this click run has not opened yet. The caller
    /// opens and frees `url`.
    open: []u8,
    /// Repeat click of a Cmd double or triple click on a link. Swallowed so the
    /// link opens once and the app does not receive a press it never saw start.
    repeat,
};

/// Architect's claim on a Cmd+click on a link in a mouse-tracking app. It
/// lives on the component rather than on a session: focus or the view mode can
/// change while the button is down, and the rest of the click must still not
/// reach any app.
const LinkClick = struct {
    /// The left button is down on a click Architect owns, so its drag and
    /// release are not reported.
    held: bool = false,
    /// The latest press of the current click run was Architect's. SDL counts
    /// repeat clicks by time and distance only, so a click count above one
    /// says nothing about whether the earlier clicks were Cmd+clicks.
    run_owned: bool = false,
};

/// Cmd+click on a link belongs to Architect even while the app tracks the
/// mouse. SGR mouse reports have no bit for Cmd, so forwarding the click would
/// hand the app a plain click, which apps either ignore (Claude Code) or treat
/// as something else.
fn cmdLinkPress(
    allocator: std.mem.Allocator,
    terminal: *ghostty_vt.Terminal,
    pin: ?ghostty_vt.Pin,
    is_viewing_scrollback: bool,
    cmd_held: bool,
    clicks: u8,
    run_owned: bool,
) CmdLinkPress {
    if (!cmd_held) return .none;
    const press_pin = pin orelse return .none;
    const url = getLinkAtPin(allocator, terminal, press_pin, is_viewing_scrollback) orelse return .none;
    if (clicks > 1 and run_owned) {
        allocator.free(url);
        return .repeat;
    }
    return .{ .open = url };
}

/// Underlines the link under `pin` while Cmd is held and clears the underline
/// otherwise. Returns whether the pointer is over a link that Cmd+click opens.
fn updateLinkHover(
    allocator: std.mem.Allocator,
    session: *SessionState,
    view: *SessionViewState,
    pin: ?ghostty_vt.Pin,
    cmd_held: bool,
) bool {
    const link_match: ?LinkMatch = blk: {
        if (!cmd_held) break :blk null;
        const hover_pin = pin orelse break :blk null;
        const terminal = if (session.terminal) |*terminal| terminal else break :blk null;
        break :blk getLinkMatchAtPin(allocator, terminal, hover_pin, view.is_viewing_scrollback);
    };

    if (link_match) |match| {
        allocator.free(match.url);
        const unchanged = if (view.hovered_link_start) |start|
            if (view.hovered_link_end) |end| pinsEqual(start, match.start_pin) and pinsEqual(end, match.end_pin) else false
        else
            false;
        if (!unchanged) {
            view.hovered_link_start = match.start_pin;
            view.hovered_link_end = match.end_pin;
            session.markDirty();
        }
        return true;
    }

    if (view.hovered_link_start != null) {
        view.clearHover();
        session.markDirty();
    }
    return false;
}

test "selection action pill anchors to the lower-right selection endpoint" {
    const forward = selectionMenuCellForEndpoints(.{ .col = 2, .row = 3 }, .{ .col = 7, .row = 5 });
    try std.testing.expectEqual(@as(u16, 7), forward.col);
    try std.testing.expectEqual(@as(u16, 5), forward.row);

    const reverse = selectionMenuCellForEndpoints(.{ .col = 7, .row = 5 }, .{ .col = 2, .row = 3 });
    try std.testing.expectEqual(@as(u16, 7), reverse.col);
    try std.testing.expectEqual(@as(u16, 5), reverse.row);

    const same_line = selectionMenuCellForEndpoints(.{ .col = 9, .row = 4 }, .{ .col = 2, .row = 4 });
    try std.testing.expectEqual(@as(u16, 9), same_line.col);
    try std.testing.expectEqual(@as(u16, 4), same_line.row);
}

test "selection action pill starts at the selection bottom-right corner" {
    const pill = SessionInteractionComponent.selectionPillRectForAnchor(320, 200, 42, 30, 1200, 900);
    try std.testing.expectEqual(@as(c_int, 320), pill.x);
    try std.testing.expectEqual(@as(c_int, 200), pill.y);

    const clamped = SessionInteractionComponent.selectionPillRectForAnchor(1190, 880, 42, 30, 1200, 900);
    try std.testing.expectEqual(@as(c_int, 1158), clamped.x);
    try std.testing.expectEqual(@as(c_int, 870), clamped.y);
}

test "selection action pill becomes visible only after release" {
    var view = SessionViewState{
        .selection_menu_cell = .{ .col = 4, .row = 6 },
    };
    try std.testing.expect(!view.selection_menu_visible);

    endSelection(&view);
    try std.testing.expect(view.selection_menu_visible);

    view.hideSelectionMenu();
    try std.testing.expect(!view.selection_menu_visible);
    try std.testing.expect(view.selection_menu_cell == null);

    view.selection_menu_cell = .{ .col = 4, .row = 6 };
    view.selection_menu_visible = true;
    view.clearSelection();
    try std.testing.expect(!view.selection_menu_visible);
}

test "scrolling preserves the selection action pill" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 10 * 32,
    });
    defer session.terminal.?.deinit(allocator);

    var view = SessionViewState{
        .selection_menu_cell = .{ .col = 4, .row = 1 },
        .selection_menu_visible = true,
    };

    scrollSession(&session, &view, -1, 100);

    try std.testing.expect(view.selection_menu_visible);
}

test "selection action pill follows its selection through scrollback" {
    const allocator = std.testing.allocator;

    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 10,
        .rows = 4,
        .max_scrollback_bytes = 10 * 64,
    });
    defer terminal.deinit(allocator);

    try terminal.screens.active.testWriteString("zero\none\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine");

    var pages = &terminal.screens.active.pages;
    pages.scroll(.{ .top = {} });
    var view = SessionViewState{ .is_viewing_scrollback = true };
    const start = pages.pin(.{ .viewport = .{ .x = 0, .y = 1 } }) orelse return error.TestUnexpectedResult;
    const end = pages.pin(.{ .viewport = .{ .x = 3, .y = 2 } }) orelse return error.TestUnexpectedResult;
    try terminal.screens.active.select(ghostty_vt.Selection.init(start, end, false));
    view.selection_menu_visible = true;

    const selection = terminal.screens.active.selection orelse return error.TestUnexpectedResult;
    const before = selectionMenuCellForSelection(&terminal, &view, selection) orelse return error.TestUnexpectedResult;

    pages.scroll(.{ .delta_row = 1 });
    const after = selectionMenuCellForSelection(&terminal, &view, selection) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(before.col, after.col);
    try std.testing.expectEqual(before.row - 1, after.row);
}

test "frame demand ignores armed scrollbar guards for hidden sessions" {
    var hidden_view: SessionViewState = .{};
    hidden_view.terminal_scrollbar.noteActivity(0);
    var visible_view: SessionViewState = .{};
    visible_view.terminal_scrollbar.noteActivity(0);

    try std.testing.expect(hidden_view.terminal_scrollbar.wantsFrame(0));
    try std.testing.expect(!SessionInteractionComponent.sessionWantsFrame(
        &hidden_view,
        .Full,
        1,
        0,
        0,
        0,
    ));
    try std.testing.expect(SessionInteractionComponent.sessionWantsFrame(
        &visible_view,
        .Full,
        0,
        0,
        1,
        0,
    ));
}

test "disabled scroll inertia clears frame demand after one update" {
    var session: SessionState = undefined;
    session.spawned = true;
    var view = SessionViewState{
        .scroll_velocity = 1.0,
        .scroll_remainder = 0.5,
        .scroll_inertia_allowed = false,
        .last_scroll_time = 100,
    };

    try std.testing.expect(SessionInteractionComponent.sessionWantsFrame(
        &view,
        .Full,
        0,
        0,
        0,
        100,
    ));
    updateScrollInertia(&session, &view, 1.0 / 60.0, 116);
    try std.testing.expectEqual(@as(f32, 0.0), view.scroll_velocity);
    try std.testing.expectEqual(@as(f32, 0.0), view.scroll_remainder);
    try std.testing.expect(!SessionInteractionComponent.sessionWantsFrame(
        &view,
        .Full,
        0,
        0,
        0,
        116,
    ));
}

fn scrollSession(session: *SessionState, view: *SessionViewState, delta: isize, now: i64) void {
    if (!session.spawned) return;

    view.last_scroll_time = now;
    view.scroll_remainder = 0.0;
    view.scroll_inertia_allowed = true;

    if (session.terminal) |*terminal| {
        var pages = &terminal.screens.active.pages;
        pages.scroll(.{ .delta_row = delta });
        view.is_viewing_scrollback = (pages.viewport != .active);
        view.terminal_scrollbar.noteActivity(now);
        session.markDirty();
    }

    const sensitivity: f32 = 0.08;
    view.scroll_velocity += @as(f32, @floatFromInt(delta)) * sensitivity;
    view.scroll_velocity = std.math.clamp(view.scroll_velocity, -max_scroll_velocity, max_scroll_velocity);
}

fn updateScrollInertia(session: *SessionState, view: *SessionViewState, delta_time_s: f32, now_ms: i64) void {
    if (!session.spawned) {
        stopScrollInertia(view);
        return;
    }
    if (!view.scroll_inertia_allowed) {
        stopScrollInertia(view);
        return;
    }
    if (view.scroll_velocity == 0.0) return;
    if (view.last_scroll_time == 0) {
        stopScrollInertia(view);
        return;
    }

    const decay_constant: f32 = 7.5;
    const decay_factor = std.math.exp(-decay_constant * delta_time_s);
    const velocity_threshold: f32 = 0.12;

    if (@abs(view.scroll_velocity) < velocity_threshold) {
        stopScrollInertia(view);
        return;
    }

    const reference_fps: f32 = 60.0;

    if (session.terminal) |*terminal| {
        const scroll_amount = view.scroll_velocity * delta_time_s * reference_fps + view.scroll_remainder;
        const scroll_lines: isize = @intFromFloat(scroll_amount);

        if (scroll_lines != 0) {
            var pages = &terminal.screens.active.pages;
            pages.scroll(.{ .delta_row = scroll_lines });
            view.is_viewing_scrollback = (pages.viewport != .active);
            view.terminal_scrollbar.noteActivity(now_ms);
            session.markDirty();
        }

        view.scroll_remainder = scroll_amount - @as(f32, @floatFromInt(scroll_lines));
    }

    view.scroll_velocity *= decay_factor;
}

fn stopScrollInertia(view: *SessionViewState) void {
    view.scroll_velocity = 0.0;
    view.scroll_remainder = 0.0;
}

fn calculateHoveredSession(
    mouse_x: c_int,
    mouse_y: c_int,
    host: *const types.UiHost,
) ?usize {
    return switch (host.view_mode) {
        .Grid, .GridResizing => {
            if (mouse_x < 0 or mouse_x >= host.window_w or
                mouse_y < 0 or mouse_y >= host.window_h) return null;

            const grid_col_idx: usize = @min(@as(usize, @intCast(@divFloor(mouse_x, host.cell_w))), host.grid_cols - 1);
            const grid_row_idx: usize = @min(@as(usize, @intCast(@divFloor(mouse_y, host.cell_h))), host.grid_rows - 1);
            return grid_row_idx * host.grid_cols + grid_col_idx;
        },
        .Full, .PanningLeft, .PanningRight, .PanningUp, .PanningDown => host.focused_session,
        .Expanding, .Collapsing => {
            const rect = host.animating_rect orelse return host.focused_session;
            if (mouse_x >= rect.x and mouse_x < rect.x + rect.w and
                mouse_y >= rect.y and mouse_y < rect.y + rect.h)
            {
                return host.focused_session;
            }
            return null;
        },
    };
}

fn sessionRectForIndex(host: *const types.UiHost, idx: usize) ?geom.Rect {
    return switch (host.view_mode) {
        .Grid, .GridResizing => {
            const max_slots = host.grid_cols * host.grid_rows;
            if (idx >= max_slots) return null;
            const grid_col: c_int = @intCast(idx % host.grid_cols);
            const grid_row: c_int = @intCast(idx / host.grid_cols);
            return .{
                .x = grid_col * host.cell_w,
                .y = grid_row * host.cell_h,
                .w = host.cell_w,
                .h = host.cell_h,
            };
        },
        .Full, .PanningLeft, .PanningRight, .PanningUp, .PanningDown => {
            if (idx != host.focused_session) return null;
            return .{ .x = 0, .y = 0, .w = host.window_w, .h = host.window_h };
        },
        .Expanding, .Collapsing => {
            if (idx != host.focused_session) return null;
            return host.animating_rect orelse geom.Rect{ .x = 0, .y = 0, .w = host.window_w, .h = host.window_h };
        },
    };
}

fn terminalContentRect(session_rect: geom.Rect, ui_scale: f32) ?geom.Rect {
    const padding = dpi.scale(renderer_mod.terminal_padding, ui_scale);
    const w = session_rect.w - padding * 2;
    const h = session_rect.h - padding * 2;
    if (w <= 0 or h <= 0) return null;
    return .{
        .x = session_rect.x + padding,
        .y = session_rect.y + padding,
        .w = w,
        .h = h,
    };
}

const testing = std.testing;

test "triggerNavWave sets nav_wave_start_time without touching attention or status" {
    var view = view_state.SessionViewState{};
    view.attention = false;
    view.status = .running;
    view.nav_wave_start_time = 0;

    view.nav_wave_start_time = 1000;

    try testing.expectEqual(@as(i64, 1000), view.nav_wave_start_time);
    try testing.expectEqual(false, view.attention);
    try testing.expectEqual(app_state.SessionStatus.running, view.status);
}

test "setAttention does not affect nav_wave_start_time" {
    var view = view_state.SessionViewState{};
    view.nav_wave_start_time = 500;

    view.attention = true;
    view.wave_start_time = 1000;

    try testing.expectEqual(@as(i64, 500), view.nav_wave_start_time);
}

test "nav_wave_amplitude is smaller than wave_amplitude" {
    try testing.expect(nav_wave_amplitude < wave_amplitude);
}

test "nav wave active state covers only its animated frames" {
    const start_time_ms: i64 = 1000;

    try testing.expect(!navWaveActive(0, start_time_ms));
    try testing.expect(!navWaveActive(start_time_ms, start_time_ms - 1));
    try testing.expect(navWaveActive(start_time_ms, start_time_ms));
    try testing.expect(navWaveActive(start_time_ms, start_time_ms + nav_wave_total_ms - 1));
    try testing.expect(!navWaveActive(start_time_ms, start_time_ms + nav_wave_total_ms));
}

test "cellCodepoint honors content_tag for text and non-text cells" {
    const MockTag = enum { codepoint, codepoint_grapheme, bg_color_palette, bg_color_rgb };
    const MockContent = union {
        codepoint: u21,
        color_palette: u8,
    };
    const MockCell = struct {
        content_tag: MockTag,
        content: MockContent,
    };

    // Text cells expose their codepoint, including grapheme bases.
    try testing.expectEqual(@as(u21, 'a'), cellCodepoint(MockCell{
        .content_tag = .codepoint,
        .content = .{ .codepoint = 'a' },
    }));
    try testing.expectEqual(@as(u21, 0x1F600), cellCodepoint(MockCell{
        .content_tag = .codepoint_grapheme,
        .content = .{ .codepoint = 0x1F600 },
    }));

    // Palette/RGB background cells carry unrelated bits in the union; they must
    // read as 0 instead of garbage so selection and URL detection ignore them.
    try testing.expectEqual(@as(u21, 0), cellCodepoint(MockCell{
        .content_tag = .bg_color_palette,
        .content = .{ .color_palette = 7 },
    }));
    try testing.expectEqual(@as(u21, 0), cellCodepoint(MockCell{
        .content_tag = .bg_color_rgb,
        .content = .{ .color_palette = 0xFF },
    }));
}

/// Enters the alternate screen with SGR any-event mouse tracking, as Claude Code's
/// fullscreen TUI and Codex do on startup.
const tracking_tui_prelude = "\x1b[?1049h\x1b[2J\x1b[H\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h";

/// Claude Code writes a reply URL as plain text and skips blank cells with
/// cursor moves instead of writing spaces.
const claude_plain_url_reply = tracking_tui_prelude ++
    "\x1b[10;1H\xe2\x8f\xba\x1b[3GSee\x1b[7Ghttps://github.com/forketyfork/architect/issues\x1b[55Gfor\x1b[59Gdetails";

/// Codex wraps links in OSC 8 hyperlinks and underlines them itself.
const codex_osc8_reply = tracking_tui_prelude ++
    "\x1b[10;3HRead \x1b[4m\x1b]8;;https://example.com/osc8-target\x07the docs\x1b]8;;\x07\x1b[24m now";

fn feedTestTerminal(terminal: *ghostty_vt.Terminal, bytes: []const u8) void {
    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(bytes);
}

fn testActivePin(terminal: *ghostty_vt.Terminal, x: u16, y: u16) !ghostty_vt.Pin {
    return terminal.screens.active.pages.pin(.{ .active = .{ .x = x, .y = y } }) orelse error.TestUnexpectedResult;
}

test "Cmd+click opens a plain-text link while the app tracks the mouse" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);
    feedTestTerminal(&terminal, claude_plain_url_reply);
    try std.testing.expect(terminalHasMouseTracking(&terminal));

    const press = cmdLinkPress(allocator, &terminal, try testActivePin(&terminal, 11, 9), false, true, 1, false);
    switch (press) {
        .open => |url| {
            defer allocator.free(url);
            try std.testing.expectEqualStrings("https://github.com/forketyfork/architect/issues", url);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "Cmd+click opens the OSC 8 target while the app tracks the mouse" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);
    feedTestTerminal(&terminal, codex_osc8_reply);

    const press = cmdLinkPress(allocator, &terminal, try testActivePin(&terminal, 9, 9), false, true, 1, false);
    switch (press) {
        .open => |url| {
            defer allocator.free(url);
            try std.testing.expectEqualStrings("https://example.com/osc8-target", url);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "clicks that are not Cmd+click on a link are reported to the app" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);
    feedTestTerminal(&terminal, claude_plain_url_reply);

    const on_link = try testActivePin(&terminal, 11, 9);
    try std.testing.expectEqual(CmdLinkPress.none, cmdLinkPress(allocator, &terminal, on_link, false, false, 1, false));
    const on_text = try testActivePin(&terminal, 55, 9);
    try std.testing.expectEqual(CmdLinkPress.none, cmdLinkPress(allocator, &terminal, on_text, false, true, 1, false));
    try std.testing.expectEqual(CmdLinkPress.none, cmdLinkPress(allocator, &terminal, null, false, true, 1, false));
}

test "repeat Cmd clicks on a link are swallowed without reopening it" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);
    feedTestTerminal(&terminal, claude_plain_url_reply);

    const on_link = try testActivePin(&terminal, 11, 9);
    try std.testing.expectEqual(CmdLinkPress.repeat, cmdLinkPress(allocator, &terminal, on_link, false, true, 2, true));
    try std.testing.expectEqual(CmdLinkPress.repeat, cmdLinkPress(allocator, &terminal, on_link, false, true, 3, true));
}

test "a Cmd+click that SDL counts as a repeat of a plain click still opens the link" {
    const allocator = std.testing.allocator;
    var terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer terminal.deinit(allocator);
    feedTestTerminal(&terminal, claude_plain_url_reply);

    switch (cmdLinkPress(allocator, &terminal, try testActivePin(&terminal, 11, 9), false, true, 2, false)) {
        .open => |url| {
            defer allocator.free(url);
            try std.testing.expectEqualStrings("https://github.com/forketyfork/architect/issues", url);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "Cmd+hover underlines the whole link and repaints only on change" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer session.terminal.?.deinit(allocator);
    const terminal = &session.terminal.?;
    feedTestTerminal(terminal, claude_plain_url_reply);

    var view = SessionViewState{};
    const on_link = try testActivePin(terminal, 11, 9);

    try std.testing.expect(updateLinkHover(allocator, &session, &view, on_link, true));
    try std.testing.expectEqual(@as(u64, 2), session.render_epoch);
    const start = view.hovered_link_start orelse return error.TestUnexpectedResult;
    const end = view.hovered_link_end orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 6), start.x);
    try std.testing.expectEqual(@as(u16, 52), end.x);

    const elsewhere_on_link = try testActivePin(terminal, 30, 9);
    try std.testing.expect(updateLinkHover(allocator, &session, &view, elsewhere_on_link, true));
    try std.testing.expectEqual(@as(u64, 2), session.render_epoch);

    try std.testing.expect(!updateLinkHover(allocator, &session, &view, on_link, false));
    try std.testing.expect(view.hovered_link_start == null);
    try std.testing.expectEqual(@as(u64, 3), session.render_epoch);

    try std.testing.expect(!updateLinkHover(allocator, &session, &view, on_link, false));
    try std.testing.expectEqual(@as(u64, 3), session.render_epoch);
}

const SessionPipe = struct {
    fds: [2]std.posix.fd_t,

    fn deinit(self: SessionPipe) void {
        _ = std.c.close(self.fds[0]);
        _ = std.c.close(self.fds[1]);
    }

    /// Returns what the session wrote to its app, followed by a sentinel byte
    /// that keeps the blocking read from waiting when the session wrote nothing.
    fn drain(self: SessionPipe, buf: []u8) ![]const u8 {
        _ = try posix_util.write(self.fds[1], "!");
        const len = try std.posix.read(self.fds[0], buf);
        return buf[0..len];
    }
};

/// A spawned session running a mouse-tracking app whose input goes to a pipe.
fn initTrackingTestSession(allocator: std.mem.Allocator, session: *SessionState) !SessionPipe {
    var fds: [2]std.posix.fd_t = undefined;
    try posix_util.pipe(&fds);
    errdefer {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    session.* = undefined;
    session.allocator = allocator;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.pending_write = .empty;
    session.shell = .{
        .io = std.testing.io,
        .pty = .{ .master = fds[1], .slave = fds[0] },
        .child_pid = 0,
    };
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    feedTestTerminal(&session.terminal.?, codex_osc8_reply);
    return .{ .fds = fds };
}

test "a link click stays Architect's after focus moves to another session mid-click" {
    const allocator = std.testing.allocator;

    var session_a: SessionState = undefined;
    const pipe_a = try initTrackingTestSession(allocator, &session_a);
    defer pipe_a.deinit();
    defer if (session_a.terminal) |*terminal| terminal.deinit(allocator);
    var session_b: SessionState = undefined;
    const pipe_b = try initTrackingTestSession(allocator, &session_b);
    defer pipe_b.deinit();
    defer if (session_b.terminal) |*terminal| terminal.deinit(allocator);

    var sessions = [_]*SessionState{ &session_a, &session_b };
    var views = [_]SessionViewState{ .{}, .{} };
    var font: font_mod.Font = undefined;
    font.cell_width = 10;
    font.cell_height = 20;
    var component = SessionInteractionComponent{
        .allocator = allocator,
        .opener = undefined,
        .sessions = &sessions,
        .views = &views,
        .font = &font,
    };
    // State after a Cmd+press on a link in session A.
    component.link_click = .{ .held = true, .run_owned = true };

    const theme: colors.Theme = undefined;
    const host = types.UiHost{
        .now_ms = 0,
        .window_w = 1000,
        .window_h = 800,
        .window_focused = true,
        .ui_scale = 1.0,
        .grid_cols = 2,
        .grid_rows = 1,
        .cell_w = 500,
        .cell_h = 800,
        .term_cols = 80,
        .term_rows = 24,
        .view_mode = .Full,
        .focused_session = 1,
        .focused_cwd = null,
        .focused_has_foreground_process = false,
        .sessions = &.{},
        .theme = &theme,
    };
    var actions = types.UiActionQueue.init(allocator);
    defer actions.deinit();

    var drag: c.SDL_Event = undefined;
    drag.motion = std.mem.zeroes(@TypeOf(drag.motion));
    drag.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    drag.motion.x = 100;
    drag.motion.y = 100;
    drag.motion.state = c.SDL_BUTTON_LMASK;
    _ = SessionInteractionComponent.handleEvent(&component, &host, &drag, &actions);

    var release: c.SDL_Event = undefined;
    release.button = std.mem.zeroes(@TypeOf(release.button));
    release.button.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    release.button.button = c.SDL_BUTTON_LEFT;
    release.button.x = 100;
    release.button.y = 100;
    try std.testing.expect(SessionInteractionComponent.handleEvent(&component, &host, &release, &actions));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("!", try pipe_b.drain(&buf));
    try std.testing.expectEqualStrings("!", try pipe_a.drain(&buf));
}

test "Cmd+hover over an OSC 8 link underlines all of it and repaints only on change" {
    const allocator = std.testing.allocator;

    var session: SessionState = undefined;
    session.spawned = true;
    session.dead = false;
    session.render_epoch = 1;
    session.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{ .cols = 80, .rows = 24 });
    defer session.terminal.?.deinit(allocator);
    const terminal = &session.terminal.?;
    feedTestTerminal(terminal, codex_osc8_reply);

    var view = SessionViewState{};
    // "the docs" occupies columns 7..14 of row 9.
    try std.testing.expect(updateLinkHover(allocator, &session, &view, try testActivePin(terminal, 9, 9), true));
    try std.testing.expectEqual(@as(u64, 2), session.render_epoch);
    const start = view.hovered_link_start orelse return error.TestUnexpectedResult;
    const end = view.hovered_link_end orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 7), start.x);
    try std.testing.expectEqual(@as(u16, 14), end.x);

    try std.testing.expect(updateLinkHover(allocator, &session, &view, try testActivePin(terminal, 13, 9), true));
    try std.testing.expectEqual(@as(u64, 2), session.render_epoch);

    try std.testing.expect(!updateLinkHover(allocator, &session, &view, try testActivePin(terminal, 16, 9), true));
    try std.testing.expect(view.hovered_link_start == null);
    try std.testing.expectEqual(@as(u64, 3), session.render_epoch);
}
