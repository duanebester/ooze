//! The Ooze screen: the current request, its commands, the answer and a prompt, with the
//! pinned screen beside them. oozed owns the agent loop and everything that is saved.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const openui = @import("gooey-openui");
const protocol = @import("protocol.zig");
const VisibleCommand = @import("visible_command.zig").VisibleCommand;

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Button = components.Button;
const Frame = protocol.Frame;

const transcript_bytes_max: u32 = 3 * 1024;
const transcript_line_count_max: u32 = 200;
/// oozed starts at the same time as the shell and needs well under a second.
const connect_attempt_count_max: u32 = 50;
const connect_retry_ms: u32 = 100;
/// A longer command scrolls in a box of its own.
const command_bytes_short_max: u32 = 120;
const command_line_count_short_max: u32 = 3;

/// Half each for the pinned screen and the conversation. Unlike `.fill`, this holds when one
/// has a line too long to wrap.
const pane_width: ui.Sizing = .{ .percent = 0.5 };

const Budget = openui.Budget(blk: {
    var value = gooey.ResourceLimits.small;
    // A 1280x800 screen drawn at twice the detail, as run.sh does on a Mac.
    value.window.framebuffer_width_max = 2560;
    value.window.framebuffer_height_max = 1600;
    value.paint.glyph_count_frame_max = 8 * 1024;
    value.text.input.bytes_max = protocol.ask_bytes_max;
    break :blk value;
}, blk: {
    // One answer on one screen.
    var value = openui.Limits.chat;
    value.render.text_bytes_max = 3 * 1024;
    value.render.text_bytes_frame_max = 3 * 1024;
    value.render.element_count_frame_max = 256;
    break :blk value;
});
/// The pinned screen is drawn in the same frame as an answer, so it has its own share.
const PinBudget = openui.Budget(Budget.limits, blk: {
    var value = openui.Limits.chat;
    value.program.source_bytes_max = 32 * 1024;
    value.render.text_bytes_max = 2 * 1024;
    value.render.text_bytes_frame_max = 2 * 1024;
    value.render.element_count_frame_max = 192;
    break :blk value;
});
const limits = PinBudget.limits;
/// Each button takes at least two elements.
const button_count_max: u32 = @divFloor(Budget.openui.render.element_count_frame_max, 2);
const pin_source_bytes_max: u32 =
    protocol.pin_screen_bytes_max + 1 + protocol.pin_data_bytes_max;

comptime {
    assert(protocol.reply_bytes_max <= Budget.openui.program.source_bytes_max);
    // One frame, or a whole request line, always fits an empty transcript.
    assert(Frame.bytes_max <= transcript_bytes_max);
    assert(protocol.request_bytes_max <= transcript_bytes_max);
    assert(pin_source_bytes_max <= PinBudget.openui.program.source_bytes_max);
    assert(PinBudget.openui.render.element_count_frame_max <=
        Budget.openui.render.element_count_frame_max);
    // The agent's request and the pinned screen's watch run side by side.
    assert(limits.events.job_count_max >= 2);
    // The person must be able to see all of a command they approve.
    assert(protocol.command_bytes_max <= Budget.openui.render.text_bytes_max);
    assert(command_bytes_short_max < protocol.command_bytes_max);
    assert(command_line_count_short_max < protocol.command_line_count_max);
}

const Request = SocketJob(protocol.socket_path);
const PinRequest = SocketJob(protocol.pin_socket_path);

/// Sends one request to a socket of oozed's and posts each frame that comes back.
fn SocketJob(comptime socket_path: []const u8) type {
    return struct {
        pub const Input = struct {
            len: u16,
            bytes: [protocol.request_bytes_max]u8,
        };
        pub const Result = Frame;
        pub const posts_max: u32 = limits.events.job_result_count_max;

        pub fn run(request: *const Input, job: *gooey.Job(Result)) !void {
            assert(request.len > 0);
            assert(request.len <= request.bytes.len);
            assert(request.bytes[request.len - 1] == '\n');
            const io = job.io();
            const stream = try connect(io);
            defer stream.close(io);
            var writer = stream.writer(io, &.{});
            try writer.interface.writeAll(request.bytes[0..request.len]);

            var buffer: [2 * Frame.bytes_max]u8 = undefined;
            var reader = stream.reader(io, &buffer);
            var frame: Frame = undefined;
            for (0..Frame.count_turn_max) |_| {
                if (!try frame.read(&reader.interface)) return;
                // The shell cancelled the job. Closing the connection tells oozed.
                if (!job.post(&frame)) return;
            }
            return error.TooManyFrames;
        }

        /// init starts the shell and oozed together, so the socket may not exist yet.
        fn connect(io: std.Io) !std.Io.net.Stream {
            comptime assert(connect_attempt_count_max > 0);
            comptime assert(connect_retry_ms > 0);
            const address = try std.Io.net.UnixAddress.init(socket_path);
            for (0..connect_attempt_count_max) |_| {
                return address.connect(io) catch |err| switch (err) {
                    error.FileNotFound, error.ConnectionRefused => {
                        try io.sleep(.fromMilliseconds(connect_retry_ms), .awake);
                        continue;
                    },
                    else => return err,
                };
            }
            return error.NoService;
        }

        fn input(verb: []const u8, argument: []const u8) Input {
            assert(verb.len > 0);
            assert(argument.len <= protocol.ask_bytes_max);
            assert(std.mem.findScalar(u8, argument, '\n') == null);
            var value: Input = .{ .len = 0, .bytes = @splat(0) };
            // The longest verb, the longest argument and a line break fit exactly.
            const line = std.fmt.bufPrint(&value.bytes, "{s}{s}\n", .{ verb, argument }) catch
                unreachable;
            assert(line.len <= value.bytes.len);
            value.len = @intCast(line.len);
            return value;
        }
    };
}

fn Buffer(comptime bytes_max: u32) type {
    comptime assert(bytes_max > 0);
    return struct {
        bytes: [bytes_max]u8 = undefined,
        bytes_len: u32 = 0,

        fn append(self: *@This(), text: []const u8) void {
            assert(self.bytes_len <= bytes_max);
            assert(text.len <= bytes_max - self.bytes_len);
            @memcpy(self.bytes[self.bytes_len..][0..text.len], text);
            self.bytes_len += @intCast(text.len);
        }

        fn slice(self: *const @This()) []const u8 {
            assert(self.bytes_len <= bytes_max);
            return self.bytes[0..self.bytes_len];
        }
    };
}

const Send = struct {};

const prompt_id = gooey.ElementId.root
    .child(.{ .name = "shell" })
    .child(.{ .name = "composer" })
    .child(.{ .name = "prompt" });

pub const State = struct {
    /// The current request, its commands and their output.
    transcript: [transcript_bytes_max]u8 = undefined,
    transcript_bytes: u32 = 0,
    /// The model's answer to the current request.
    reply: Budget.Reply = undefined,
    /// The command waiting for approval, and the model's reason for it.
    proposal: Buffer(protocol.command_bytes_max) = .{},
    reason: Buffer(protocol.reason_bytes_max) = .{},
    /// Set when approving also pins a screen: the seconds between its updates.
    proposal_seconds: ?u32 = null,
    draft: gooey.TextBuffer(protocol.ask_bytes_max) = .{},
    job: ?gooey.JobId = null,
    status: []const u8 = "Ready",
    pin: PinState = .{},

    fn init(self: *State, _: gooey.Init, effects: *Effects) void {
        assert(self.job == null);
        assert(self.transcript_bytes == 0);
        self.reply.init_in_place();
        self.pin.reply.init_in_place();
        self.request(effects, protocol.history_request, "", "Starting");
        self.pin_request(effects, protocol.watch_request);
    }

    pub fn send(self: *State, effects: *Effects) void {
        effects.focus(prompt_id);
        if (self.ask(effects, self.draft.text())) {
            self.draft.clear();
            assert(self.job != null);
        }
    }

    pub fn approve(self: *State, effects: *Effects) void {
        self.decide(effects, protocol.approve_request, "Running");
    }

    pub fn deny(self: *State, effects: *Effects) void {
        self.decide(effects, protocol.deny_request, "Thinking");
    }

    fn decide(self: *State, effects: *Effects, verb: []const u8, status: []const u8) void {
        effects.focus(prompt_id);
        // A second click can arrive before the panel is gone.
        if (self.job != null) return;
        if (self.proposal.bytes_len == 0) return;
        self.request(effects, verb, "", status);
        // One decision per proposal.
        assert(self.job != null);
        assert(self.proposal.bytes_len == 0);
    }

    pub fn stop(self: *State, effects: *Effects) void {
        effects.focus(prompt_id);
        effects.cancelJob(self.job orelse return);
        self.status = "Stopping";
    }

    /// A button in the model's answer. It can only send a message; there is no browser for
    /// `@OpenUrl`, and commands always go through the approval panel.
    pub fn press(self: *State, ordinal: u32, effects: *Effects) void {
        self.press_in(&self.reply, ordinal, effects);
    }

    /// A button in the pinned screen, which can do no more than one in an answer.
    pub fn press_pinned(self: *State, ordinal: u32, effects: *Effects) void {
        self.press_in(&self.pin.reply, ordinal, effects);
    }

    fn press_in(self: *State, reply: anytype, ordinal: u32, effects: *Effects) void {
        assert(ordinal < button_count_max);
        const outcome = reply.press(ordinal);
        for (outcome.external()) |step| {
            if (!std.mem.eql(u8, step.name, "ToAssistant")) continue;
            if (step.args.len == 0) continue;
            _ = self.ask(effects, reply.arg_text(step.args[0]) orelse continue);
            return;
        }
    }

    pub fn unpin(self: *State, effects: *Effects) void {
        effects.focus(prompt_id);
        self.pin.clear();
        self.pin_change(effects, .unpin);
    }

    /// Ends the current watch before the next request, because oozed serves one at a time.
    fn pin_change(self: *State, effects: *Effects, next: PinState.Next) void {
        assert(next != .none);
        self.pin.next = next;
        if (self.pin.job) |job| effects.cancelJob(job) else self.pin_continue(effects);
    }

    fn pin_continue(self: *State, effects: *Effects) void {
        assert(self.pin.job == null);
        const next = self.pin.next;
        self.pin.next = .none;
        switch (next) {
            .none => {},
            .watch => self.pin_request(effects, protocol.watch_request),
            .unpin => self.pin_request(effects, protocol.unpin_request),
        }
    }

    fn pin_request(self: *State, effects: *Effects, verb: []const u8) void {
        assert(self.pin.job == null);
        self.pin.heard = false;
        self.pin.job = effects.spawn(PinRequest, &PinRequest.input(verb, ""), .{
            .on_result = effects.handler(State.on_pin_frame),
            .on_done = effects.handler(State.on_pin_done),
        }) catch |err| switch (err) {
            // The agent's request takes the only other slot.
            error.JobBusy => unreachable,
        };
    }

    pub fn on_pin_frame(self: *State, effects: *Effects) void {
        assert(self.pin.job != null);
        // Frames that were on their way when this watch was cancelled.
        if (self.pin.next != .none) return;
        const frame = effects.jobResult(PinRequest).?;
        self.pin.heard = true;
        self.pin.on_frame(frame);
    }

    pub fn on_pin_done(self: *State, effects: *Effects) void {
        assert(self.pin.job != null);
        self.pin.job = null;
        if (self.pin.next != .none) return self.pin_continue(effects);
        const failed = switch (effects.jobDone().?.outcome) {
            .finished, .cancelled => false,
            .failed => |err| failed: {
                std.log.err("the pinned screen's request failed: {t}", .{err});
                break :failed true;
            },
        };
        // oozed says nothing when no screen is pinned.
        if (!failed and !self.pin.heard) return self.pin.clear();
        // Otherwise oozed restarted. Connecting waits for it, so this does not spin.
        self.pin.note = "The agent service is not responding";
        self.pin_request(effects, protocol.watch_request);
    }

    fn ask(self: *State, effects: *Effects, message: []const u8) bool {
        const text = std.mem.trim(u8, message, " \t\r\n");
        if (self.job != null) return false;
        if (text.len == 0) return false;
        if (text.len > protocol.ask_bytes_max) {
            self.status = "That message is too long";
            return false;
        }
        // A request is one line.
        var line: [protocol.ask_bytes_max]u8 = undefined;
        for (line[0..text.len], text) |*slot, byte| {
            slot.* = if (std.ascii.isControl(byte)) ' ' else byte;
        }
        self.transcript_bytes = 0;
        self.append("> ");
        self.append(line[0..text.len]);
        self.request(effects, protocol.ask_prefix, line[0..text.len], "Thinking");
        assert(self.job != null);
        return true;
    }

    fn request(
        self: *State,
        effects: *Effects,
        verb: []const u8,
        argument: []const u8,
        status: []const u8,
    ) void {
        assert(self.job == null);
        self.job = effects.spawn(Request, &Request.input(verb, argument), .{
            .on_result = effects.handler(State.on_frame),
            .on_done = effects.handler(State.on_done),
        }) catch |err| switch (err) {
            error.JobBusy => unreachable, // Asserted above: one job runs at a time.
        };
        self.status = status;
        self.reply.reset();
        self.proposal.bytes_len = 0;
        self.reason.bytes_len = 0;
        self.proposal_seconds = null;
        assert(self.reply.text().len == 0);
    }

    pub fn on_frame(self: *State, effects: *Effects) void {
        assert(self.job != null);
        const frame = effects.jobResult(Request).?;
        const text = frame.text();
        switch (frame.kind) {
            .request => {
                self.append("> ");
                self.append(text);
            },
            .command => {
                self.append("\n$ ");
                self.append(text);
                self.append("\n");
            },
            .output => self.append(text),
            // One paragraph, so a reason cannot imitate the rest of the panel.
            .reason => for (text) |byte| {
                self.reason.append(&.{if (std.ascii.isControl(byte)) ' ' else byte});
            },
            .proposal => {
                // Anything the model wrote before the call is not its answer.
                self.reply.reset();
                assert(self.proposal.bytes_len == 0);
                self.proposal.append(text);
            },
            .reply => {
                self.status = "Answering";
                // oozed limits each answer, and starts another only after `.retry`.
                self.reply.feed(text) catch |err| switch (err) {
                    error.TextTooLarge => unreachable,
                };
            },
            .retry => self.reply.reset(),
            .failure => {
                self.append("\n! ");
                self.append(text);
            },
            .interval => self.proposal_seconds = read_seconds(text),
            .pinned => self.pin_change(effects, .watch),
            .screen, .data => unreachable, // Only the pinned screen's socket sends these.
        }
    }

    pub fn on_done(self: *State, effects: *Effects) void {
        assert(self.job != null);
        // A proposal and an answer never come from the same turn.
        if (self.proposal.bytes_len > 0) assert(self.reply.text().len == 0);
        self.job = null;
        self.status = if (self.proposal.bytes_len > 0) "Waiting for you" else "Ready";
        if (self.reply.text().len > 0) self.reply.finish();
        // Gooey ignores a focus request from on_init, so the history request focuses the prompt.
        if (effects.focusedElement() == null) effects.focus(prompt_id);
        switch (effects.jobDone().?.outcome) {
            .finished => {},
            .cancelled => self.append("\n[stopped]"),
            .failed => |err| {
                std.log.err("agent request failed: {t}", .{err});
                self.status = "The agent service is not responding";
            },
        }
    }

    fn append(self: *State, bytes: []const u8) void {
        assert(bytes.len <= self.transcript.len);
        assert(self.transcript_bytes <= self.transcript.len);
        const kept = @min(self.transcript_bytes, self.transcript.len - bytes.len);
        assert(kept <= self.transcript_bytes);
        const dropped = self.transcript_bytes - kept;
        @memmove(self.transcript[0..kept], self.transcript[dropped..][0..kept]);
        for (self.transcript[kept..][0..bytes.len], bytes) |*slot, byte| {
            slot.* = if (std.ascii.isControl(byte) and byte != '\n') ' ' else byte;
        }
        self.transcript_bytes = @intCast(kept + bytes.len);
        assert(self.transcript_bytes <= self.transcript.len);
    }

    fn visible(self: *const State) []const u8 {
        assert(self.transcript_bytes <= self.transcript.len);
        const text = std.mem.trimEnd(u8, self.transcript[0..self.transcript_bytes], "\n");
        var start = text.len;
        for (0..transcript_line_count_max) |_| {
            start = std.mem.findScalarLast(u8, text[0..start], '\n') orelse return text;
        }
        assert(text[start] == '\n');
        return text[start + 1 ..];
    }
};

/// oozed checks the interval before it saves it, so this always reads it back.
fn read_seconds(text: []const u8) u32 {
    const seconds = std.fmt.parseInt(u32, text, 10) catch unreachable;
    assert(seconds >= protocol.pin_seconds_min);
    assert(seconds <= protocol.pin_seconds_max);
    return seconds;
}

/// The pinned screen, as last heard from oozed.
const PinState = struct {
    reply: PinBudget.Reply = undefined,
    /// The model's program, kept to draw again with each refresh's values.
    screen: Buffer(protocol.pin_screen_bytes_max) = .{},
    data: Buffer(protocol.pin_data_bytes_max) = .{},
    seconds: u32 = 0,
    /// Why the values are out of date, or empty.
    note: []const u8 = "",
    note_buffer: [Frame.bytes_max]u8 = undefined,
    job: ?gooey.JobId = null,
    next: Next = .none,
    /// Whether the current request got any answer.
    heard: bool = false,

    /// What to do once the cancelled request has ended.
    const Next = enum { none, watch, unpin };

    fn clear(self: *PinState) void {
        self.reply.reset();
        self.screen.bytes_len = 0;
        self.data.bytes_len = 0;
        self.note = "";
        assert(self.reply.text().len == 0);
    }

    fn on_frame(self: *PinState, frame: *const Frame) void {
        const text = frame.text();
        switch (frame.kind) {
            // Each watch starts with this.
            .interval => {
                self.clear();
                self.seconds = read_seconds(text);
            },
            .screen => self.screen.append(text),
            .data => {
                self.data.append(text);
                if (text[text.len - 1] == '\n') self.update();
            },
            .failure => {
                @memcpy(self.note_buffer[0..text.len], text);
                self.note = self.note_buffer[0..text.len];
            },
            // Only the agent's socket sends the rest.
            else => unreachable,
        }
    }

    /// Draws the program with new values. The later `data` wins if the model wrote its own.
    fn update(self: *PinState) void {
        assert(self.screen.bytes_len > 0);
        assert(self.data.bytes_len > 0);
        self.reply.reset();
        for ([_][]const u8{ self.screen.slice(), "\n", self.data.slice() }) |text| {
            self.reply.feed(text) catch |err| switch (err) {
                error.TextTooLarge => unreachable, // `pin_source_bytes_max` fits.
            };
        }
        self.reply.finish();
        self.data.bytes_len = 0;
        self.note = "";
    }
};

pub const App = gooey.App(State, render, .{
    .title = "Ooze",
    .width = 1280,
    .height = 800,
    .limits = limits,
    .theme = &gooey.Theme.dark,
    .keymap = &.{.{
        .keys = "enter",
        .action = ui.action(Send),
        .key_context = gooey.keymaps.context_input,
    }},
    .jobs = &.{ Request, PinRequest },
    .on_init = State.init,
});

pub const main = App.main;

pub fn render(cx: *Cx) void {
    const state = cx.state(State);
    const send = cx.on(State.send, .{});
    cx.render(ui.box(.{
        .key = .{ .name = "shell" },
        .actions = &.{.{ .action = ui.action(Send), .handler = send }},
        .style = .{
            .width = .fill,
            .height = .fill,
            .padding = .all(16),
            .gap = 12,
            .background = .bg,
        },
    }, .{
        ui.row(.{ .width = .fill, .alignment = .center_cross }, .{
            ui.text("Ooze", .{ .size = 26, .weight = .bold, .color = .text }),
            ui.box(.{ .style = .{ .width = .fill } }, .{}),
            ui.text(state.status, .{ .size = 14, .color = .subtext }),
        }),
        ui.box(.{ .key = .{ .name = "main" }, .style = .{
            .direction = .row,
            .width = .fill,
            .height = .fill,
            .gap = 12,
        } }, .{
            if (state.pin.screen.bytes_len > 0) Pinned{} else null,
            ui.box(.{ .key = .{ .name = "transcript" }, .style = .{
                .width = if (state.pin.screen.bytes_len > 0) pane_width else .fill,
                .height = .fill,
                .padding = .all(20),
                .gap = 4,
                .border = .{ .width = 1 },
                .corner_radius = .all(12),
                .scroll = .{ .anchor = .end },
            } }, .{ Transcript{}, Answer{} }),
        }),
        if (state.proposal.bytes_len > 0 and state.job == null) Approval{} else null,
        ui.box(.{ .key = .{ .name = "composer" }, .style = .{
            .direction = .row,
            .width = .fill,
            .gap = 10,
            .alignment = .center_cross,
        } }, .{
            components.TextInput{
                .key = "prompt",
                .bind = state.draft.binding(cx),
                .placeholder = "Ask the agent",
                .width = null,
            },
            if (state.job == null)
                Button{ .label = "Send", .on_click = send }
            else
                Button{
                    .label = "Stop",
                    .variant = .danger,
                    .on_click = cx.on(State.stop, .{}),
                },
        }),
    }));
}

const Transcript = struct {
    pub fn render(_: Transcript, cx: *Cx) void {
        const text = cx.state(State).visible();
        if (text.len == 0) {
            cx.render(ui.text("What should the agent do?", .{ .size = 16, .color = .muted }));
            return;
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            // Command output is arbitrary bytes; this replaces invalid UTF-8 with U+FFFD.
            const valid = cx.fmt("{f}", .{std.unicode.fmtUtf8(if (line.len == 0) " " else line)});
            cx.render(ui.text(valid, .{
                .size = 16,
                .wrap = .words,
                .color = if (std.mem.startsWith(u8, line, "> "))
                    .text
                else if (std.mem.startsWith(u8, line, "$ "))
                    .primary
                else
                    .subtext,
            }));
        }
    }
};

/// The model's answer, drawn as native UI, or as text when it is not an OpenUI program.
const Answer = struct {
    pub fn render(_: Answer, cx: *Cx) void {
        const state = cx.state(State);
        const reply = &state.reply;
        assert(reply.text().len <= Budget.openui.program.source_bytes_max);
        if (reply.text().len == 0) return;
        reply.update();
        if (reply.result.root.tag == .component) {
            cx.beginBox(&.{
                .key = .{ .name = "answer" },
                .style = .{ .width = .fill, .padding = .symmetric(0, 12) },
            });
            _ = reply.render(cx, .{ .on_button = cx.on(State.press, .{ .arg = @as(u32, 0) }) });
            cx.endBox();
        } else if (reply.status().finished) {
            const text = reply.text();
            const shown = text[0..@min(text.len, Budget.openui.render.text_bytes_max)];
            cx.render(ui.text(cx.fmt("{f}", .{std.unicode.fmtUtf8(shown)}), .{
                .size = 16,
                .wrap = .words,
                .color = .text,
            }));
        }
    }
};

/// The model's live screen. The shell draws the frame, so the person can always see that it
/// is live and unpin it.
const Pinned = struct {
    pub fn render(_: Pinned, cx: *Cx) void {
        const pin = &cx.state(State).pin;
        assert(pin.screen.bytes_len > 0);
        assert(pin.seconds >= protocol.pin_seconds_min);
        cx.beginBox(&.{ .key = .{ .name = "pinned" }, .style = .{
            .width = pane_width,
            .height = .fill,
            .padding = .all(20),
            .gap = 12,
            .border = .{ .width = 1 },
            .corner_radius = .all(12),
        } });
        defer cx.endBox();
        cx.render(ui.row(.{ .width = .fill, .alignment = .center_cross }, .{
            ui.text(cx.fmt("Pinned, updates every {d} s", .{pin.seconds}), .{
                .size = 14,
                .color = .subtext,
            }),
            ui.box(.{ .style = .{ .width = .fill } }, .{}),
            Button{
                .label = "Unpin",
                .variant = .secondary,
                .on_click = cx.on(State.unpin, .{}),
            },
        }));
        if (pin.note.len > 0) {
            const note = std.unicode.fmtUtf8(pin.note);
            cx.render(ui.text(cx.fmt("Out of date: {f}", .{note}), .{
                .size = 14,
                .wrap = .words,
                .color = .danger,
            }));
        }
        if (pin.reply.text().len == 0) return;
        pin.reply.update();
        if (pin.reply.result.root.tag != .component) {
            cx.render(ui.text("This screen cannot be drawn. Ask the agent to fix it.", .{
                .size = 16,
                .wrap = .words,
                .color = .text,
            }));
            return;
        }
        cx.beginBox(&.{ .key = .{ .name = "live" }, .style = .{
            .width = .fill,
            .height = .fill,
            .scroll = .{},
        } });
        const on_button = cx.on(State.press_pinned, .{ .arg = @as(u32, 0) });
        _ = pin.reply.render(cx, .{ .on_button = on_button });
        cx.endBox();
    }
};

/// Drawn by the shell, outside the model's answer, so the model cannot imitate or press it.
const Approval = struct {
    pub fn render(_: Approval, cx: *Cx) void {
        const state = cx.state(State);
        assert(state.job == null);
        assert(state.proposal.bytes_len > 0);
        const command = cx.fmt("{f}", .{VisibleCommand{ .bytes = state.proposal.slice() }});
        const line_count = std.mem.countScalar(u8, command, '\n') + 1;
        const long = command.len > command_bytes_short_max or
            line_count > command_line_count_short_max;
        assert(command.len >= state.proposal.bytes_len);
        cx.render(ui.box(.{ .key = .{ .name = "approval" }, .style = .{
            .width = .fill,
            .padding = .all(16),
            .gap = 12,
            .background = .surface,
            .border = .{ .width = 2, .color = .primary },
            .corner_radius = .all(12),
        } }, .{
            ui.text(
                if (state.proposal_seconds) |seconds|
                    cx.fmt("Pin a screen that runs this command every {d} seconds?", .{seconds})
                else
                    "Run this command?",
                .{ .size = 18, .weight = .bold, .color = .text },
            ),
            if (state.proposal_seconds != null)
                ui.text("It keeps running without asking again, also after a restart, until " ++
                    "you unpin it.", .{ .size = 14, .wrap = .words, .color = .text })
            else
                null,
            if (long)
                ui.text("This command is long. Scroll to read it all.", .{
                    .size = 14,
                    .color = .text,
                })
            else
                null,
            ui.box(.{ .key = .{ .name = "command" }, .style = .{
                .width = .fill,
                .height = if (long) .{ .fixed = 96 } else .fit,
                .scroll = if (long) .{} else null,
            } }, .{ui.text(command, .{ .size = 16, .wrap = .words, .color = .text })}),
            ui.text(cx.fmt("The agent says: {f}", .{std.unicode.fmtUtf8(state.reason.slice())}), .{
                .size = 14,
                .wrap = .words,
                .color = .subtext,
            }),
            ui.row(.{ .gap = 12 }, .{
                Button{ .label = "Approve", .size = .large, .on_click = cx.on(State.approve, .{}) },
                Button{
                    .label = "Deny",
                    .size = .large,
                    .variant = .secondary,
                    .on_click = cx.on(State.deny, .{}),
                },
            }),
        }));
    }
};
