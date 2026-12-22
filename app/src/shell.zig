//! The Ooze screen: the current request, its commands, the answer and a prompt. oozed
//! owns the agent loop and the saved conversation.
const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const openui = @import("gooey-openui");
const protocol = @import("protocol.zig");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Button = components.Button;
const Frame = protocol.Frame;

const transcript_bytes_max = 3 * 1024;
const transcript_lines_max = 200;

const Budget = openui.Budget(blk: {
    var value = gooey.ResourceLimits.small;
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
const limits = Budget.limits;

const Request = struct {
    pub const Input = struct {
        len: u16,
        bytes: [protocol.request_bytes_max]u8,
    };
    pub const Result = Frame;
    pub const posts_max: u32 = limits.events.job_result_count_max;

    pub fn run(input: *const Input, job: *gooey.Job(Result)) !void {
        const io = job.io();
        const stream = try connect(io);
        defer stream.close(io);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(input.bytes[0..input.len]);

        var buffer: [2 * Frame.bytes_max]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        while (try Frame.read(&reader.interface)) |frame| {
            if (!job.post(&frame)) return;
        }
    }

    /// init starts the shell and oozed together, so the socket may not exist yet.
    fn connect(io: std.Io) !std.Io.net.Stream {
        const address = try std.Io.net.UnixAddress.init(protocol.socket_path);
        var attempts_left: u32 = 50;
        while (true) : (attempts_left -= 1) {
            return address.connect(io) catch |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => {
                    if (attempts_left == 0) return err;
                    try io.sleep(.fromMilliseconds(100), .awake);
                    continue;
                },
                else => return err,
            };
        }
    }
};

fn Buffer(comptime bytes_max: usize) type {
    return struct {
        bytes: [bytes_max]u8 = undefined,
        len: usize = 0,

        fn append(self: *@This(), text: []const u8) void {
            // oozed refuses longer proposals.
            @memcpy(self.bytes[self.len..][0..text.len], text);
            self.len += text.len;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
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
    transcript_len: usize = 0,
    /// The model's answer to the current request.
    reply: Budget.Reply = undefined,
    /// The command waiting for approval, and the model's reason for it.
    proposal: Buffer(protocol.command_bytes_max) = .{},
    reason: Buffer(protocol.reason_bytes_max) = .{},
    draft: gooey.TextBuffer(protocol.ask_bytes_max) = .{},
    job: ?gooey.JobId = null,
    status: []const u8 = "Ready",

    fn init(self: *State, _: gooey.Init, effects: *Effects) void {
        self.reply.init_in_place();
        self.request(effects, protocol.history_request, "", "Starting");
    }

    pub fn send(self: *State, effects: *Effects) void {
        effects.focus(prompt_id);
        if (self.ask(effects, self.draft.text())) self.draft.clear();
    }

    pub fn approve(self: *State, effects: *Effects) void {
        self.decide(effects, protocol.approve_request, "Running");
    }

    pub fn deny(self: *State, effects: *Effects) void {
        self.decide(effects, protocol.deny_request, "Thinking");
    }

    fn decide(self: *State, effects: *Effects, verb: []const u8, status: []const u8) void {
        effects.focus(prompt_id);
        if (self.job != null or self.proposal.len == 0) return;
        self.request(effects, verb, "", status);
    }

    pub fn stop(self: *State, effects: *Effects) void {
        effects.focus(prompt_id);
        effects.cancelJob(self.job orelse return);
        self.status = "Stopping";
    }

    /// A button in the model's answer. It can only send a message; there is no browser for
    /// `@OpenUrl`, and commands always go through the approval panel.
    pub fn press(self: *State, ordinal: u32, effects: *Effects) void {
        const outcome = self.reply.press(ordinal);
        for (outcome.external()) |step| {
            if (!std.mem.eql(u8, step.name, "ToAssistant") or step.args.len == 0) continue;
            _ = self.ask(effects, self.reply.arg_text(step.args[0]) orelse continue);
            return;
        }
    }

    fn ask(self: *State, effects: *Effects, message: []const u8) bool {
        const text = std.mem.trim(u8, message, " \t\r\n");
        if (self.job != null or text.len == 0) return false;
        if (text.len > protocol.ask_bytes_max) {
            self.status = "That message is too long";
            return false;
        }
        // A request is one line.
        var line: [protocol.ask_bytes_max]u8 = undefined;
        for (line[0..text.len], text) |*slot, byte| {
            slot.* = if (std.ascii.isControl(byte)) ' ' else byte;
        }
        self.transcript_len = 0;
        self.append("> ");
        self.append(line[0..text.len]);
        self.request(effects, protocol.ask_prefix, line[0..text.len], "Thinking");
        return true;
    }

    fn request(
        self: *State,
        effects: *Effects,
        verb: []const u8,
        argument: []const u8,
        status: []const u8,
    ) void {
        std.debug.assert(self.job == null);
        var input: Request.Input = .{ .len = 0, .bytes = @splat(0) };
        const line = std.fmt.bufPrint(&input.bytes, "{s}{s}\n", .{ verb, argument }) catch
            unreachable; // `ask` checked the length.
        input.len = @intCast(line.len);
        self.job = effects.spawn(Request, &input, .{
            .on_result = effects.handler(State.onFrame),
            .on_done = effects.handler(State.onDone),
        }) catch |err| switch (err) {
            error.JobBusy => unreachable, // One job runs at a time.
        };
        self.status = status;
        self.reply.reset();
        self.proposal.len = 0;
        self.reason.len = 0;
    }

    pub fn onFrame(self: *State, effects: *Effects) void {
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
            .reason => {
                // One paragraph, so a reason cannot imitate the rest of the panel.
                for (text) |byte| self.reason.append(&.{if (std.ascii.isControl(byte)) ' ' else byte});
            },
            .proposal => {
                // Anything the model wrote before the call is not its answer.
                self.reply.reset();
                self.proposal.append(text);
            },
            .reply => {
                self.status = "Answering";
                self.reply.feed(text) catch unreachable; // oozed sends at most 32 KiB.
            },
            .failure => {
                self.append("\n! ");
                self.append(text);
            },
        }
    }

    pub fn onDone(self: *State, effects: *Effects) void {
        self.job = null;
        self.status = if (self.proposal.len > 0) "Waiting for you" else "Ready";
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
        std.debug.assert(bytes.len <= self.transcript.len);
        const kept = @min(self.transcript_len, self.transcript.len - bytes.len);
        const dropped = self.transcript_len - kept;
        @memmove(self.transcript[0..kept], self.transcript[dropped..][0..kept]);
        for (self.transcript[kept..][0..bytes.len], bytes) |*slot, byte| {
            slot.* = if (std.ascii.isControl(byte) and byte != '\n') ' ' else byte;
        }
        self.transcript_len = kept + bytes.len;
    }

    fn visible(self: *const State) []const u8 {
        const text = std.mem.trimEnd(u8, self.transcript[0..self.transcript_len], "\n");
        var start = text.len;
        for (0..transcript_lines_max) |_| {
            start = std.mem.findScalarLast(u8, text[0..start], '\n') orelse return text;
        }
        return text[start + 1 ..];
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
    .jobs = &.{Request},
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
        ui.box(.{ .key = .{ .name = "transcript" }, .style = .{
            .width = .fill,
            .height = .fill,
            .padding = .all(20),
            .gap = 4,
            .border = .{ .width = 1 },
            .corner_radius = .all(12),
            .scroll = .{ .anchor = .end },
        } }, .{ Transcript{}, Answer{} }),
        if (state.proposal.len > 0 and state.job == null) Approval{} else null,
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

/// Drawn by the shell, outside the model's answer, so the model cannot imitate or press it.
const Approval = struct {
    pub fn render(_: Approval, cx: *Cx) void {
        const state = cx.state(State);
        const command = cx.fmt("{f}", .{Visible{ .bytes = state.proposal.slice() }});
        const long = command.len > 120 or std.mem.countScalar(u8, command, '\n') > 2;
        cx.render(ui.box(.{ .key = .{ .name = "approval" }, .style = .{
            .width = .fill,
            .padding = .all(16),
            .gap = 12,
            .background = .surface,
            .border = .{ .width = 2, .color = .primary },
            .corner_radius = .all(12),
        } }, .{
            ui.text(
                if (long) "Run this long command? Scroll to read it all." else "Run this command?",
                .{ .size = 18, .weight = .bold, .color = .text },
            ),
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

/// Shows exactly what will run. Bytes that could look like something else, such as a tab or
/// a Cyrillic letter, are spelled out. Gooey clips a word wider than its box, so long words
/// are broken with an arrow, which a command cannot contain because it is not ASCII.
const Visible = struct {
    bytes: []const u8,

    /// This many of the widest letter fit on an 800-pixel screen.
    const word_bytes_max = 32;

    pub fn format(self: Visible, writer: *std.Io.Writer) !void {
        var word_len: usize = 0;
        for (self.bytes) |byte| {
            const plain = byte == '\n' or std.ascii.isPrint(byte);
            const len: usize = if (plain) 1 else 4;
            if (byte == ' ' or byte == '\n') {
                word_len = 0;
            } else if (word_len + len > word_bytes_max) {
                try writer.writeAll("\u{21a9}\n");
                word_len = len;
            } else word_len += len;
            if (plain) try writer.writeByte(byte) else try writer.print("\\x{x:0>2}", .{byte});
        }
    }
};
