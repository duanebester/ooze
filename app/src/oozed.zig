//! Runs the agent loop: asks the model, waits for the person to approve each command, runs
//! it, and gives the model the output. See protocol.zig for the exchange with the shell.
//!
//! oozed runs as root so that only root can reach its socket and session. Commands run as
//! `agent`, so a command cannot approve another one or rewrite the conversation. pin.zig
//! keeps the pinned screen up to date on a second thread.
//!
//! oozed serves one request at a time from `request_memory`, which is reserved at startup.
//! The exception is std.Io, which briefly allocates two small tasks and one argument list
//! per request from the process allocator and offers no way to reserve them.
const std = @import("std");
const command = @import("command.zig");
const model = @import("model.zig");
const pin = @import("pin.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Frame = protocol.Frame;
const Session = session_mod.Session;
const assert = std.debug.assert;

/// Holds the conversation and the pinned screen. Only root can list or change it.
const state_path = "/var/lib/ooze";
const session_name = "session.jsonl";
/// The person watches the command and can stop it, so it has no time limit.
const command_limits: command.Limits = .{
    .output_bytes_max = protocol.output_bytes_max,
    .time_ms_max = null,
};
/// How often the model may propose something unusable before the turn fails.
const attempt_count_max: u32 = 3;

/// One attempt reads the conversation (96 KiB), encodes it again (112 KiB), streams the answer
/// (about 280 KiB of buffers) and saves up to three lines (96 KiB each): under 1 MiB. The rest is
/// for the command that came before. Untouched pages cost nothing.
const request_memory_bytes_max: u32 = (attempt_count_max + 1) * 1024 * 1024;
var request_memory: [request_memory_bytes_max]u8 = undefined;

comptime {
    assert(attempt_count_max > 0);
    // Linux limits a socket path to 107 bytes and a terminator.
    assert(protocol.socket_path.len <= 107);
    assert(protocol.pin_socket_path.len <= 107);
    assert(command.output_bytes_kept < protocol.output_bytes_max);
    // What one attempt reads, at the very least, fits its share of memory.
    assert(session_mod.window_bytes_max * 4 <= 1024 * 1024);
}

/// Closes a request that never got an answer. prompt.md tells the model what it means.
const no_answer = "[no answer: this request was stopped or failed]";

const Agent = struct {
    io: Io,
    /// `request_memory`, reset after each request.
    arena: Allocator,
    session: *Session,
    state_dir: Io.Dir,
    model_url: ?[]const u8,
    stream: Io.net.Stream,

    fn send(self: *const Agent, kind: Frame.Kind, bytes: []const u8) !void {
        if (kind == .proposal) assert(bytes.len <= protocol.command_bytes_max);
        var buffer: [Frame.bytes_max + Frame.header_bytes]u8 = undefined;
        var writer = self.stream.writer(self.io, &buffer);
        try Frame.write(&writer.interface, kind, bytes);
    }

    fn send_reply(self: *const Agent, bytes: []const u8) anyerror!void {
        assert(bytes.len > 0);
        assert(bytes.len <= protocol.reply_bytes_max);
        try self.send(.reply, bytes);
    }

    fn send_output(self: *const Agent, bytes: []const u8) anyerror!void {
        try self.send(.output, bytes);
    }

    fn append(self: *const Agent, message: *const session_mod.Message) !void {
        try self.session.append(self.io, self.arena, message);
    }

    fn answer_call(self: *const Agent, id: []const u8, content: []const u8) !void {
        assert(id.len > 0);
        assert(content.len > 0);
        try self.append(&.{ .role = .tool, .tool_call_id = id, .content = content });
    }
};

/// What the model fills in to propose a command, or a screen to pin with the last two.
const Proposal = struct {
    reason: []const u8,
    command: []const u8,
    seconds: ?u32 = null,
    screen: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const model_url = try read_model_url(io, init.arena.allocator());
    // Syncing the directory needs a real handle, which iterating also does.
    const state_dir = try Io.Dir.cwd().openDir(io, state_path, .{ .iterate = true });
    defer state_dir.close(io);

    var arena: std.heap.FixedBufferAllocator = .init(&request_memory);
    var session = try Session.open(io, arena.allocator(), state_dir, session_name);
    var server = try listen(io, protocol.socket_path);
    defer server.deinit(io);
    // This thread and the pinned screen's both last until the process ends.
    var pin_server = try listen(io, protocol.pin_socket_path);
    const pin_thread = try std.Thread.spawn(.{}, pin.serve_all, .{ io, &pin_server, state_dir });
    pin_thread.detach();
    // Each pass serves one request, whose memory, output and attempts are bounded.
    while (true) {
        arena.reset();
        assert(arena.end_index == 0);
        const stream = try server.accept(io);
        defer stream.close(io);

        const agent: Agent = .{
            .io = io,
            .arena = arena.allocator(),
            .session = &session,
            .state_dir = state_dir,
            .model_url = model_url,
            .stream = stream,
        };
        serve(&agent) catch |err| {
            std.log.err("request failed: {t}, with {d} of {d} bytes of request memory used", .{
                err, arena.end_index, request_memory_bytes_max,
            });
            agent.send(.failure, explain(err)) catch |send_err| {
                std.log.warn("the shell left before it heard why: {t}", .{send_err});
            };
        };
    }
}

fn listen(io: Io, path: []const u8) !Io.net.Server {
    assert(path.len > 0);
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const address = try Io.net.UnixAddress.init(path);
    return address.listen(io, .{});
}

/// The model server comes from the kernel command line: `ooze.model=http://host/v1`.
fn read_model_url(io: Io, arena: Allocator) !?[]const u8 {
    const line = try Io.Dir.cwd().readFileAlloc(io, "/proc/cmdline", arena, .limited(4096));
    var words = std.mem.tokenizeAny(u8, line, " \n");
    while (words.next()) |word| {
        const url = std.mem.cutPrefix(u8, word, "ooze.model=") orelse continue;
        if (url.len == 0) continue;
        assert(std.mem.findScalar(u8, url, ' ') == null);
        return url;
    }
    return null;
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.NoModel => "No model server is configured.",
        error.ModelRefused => "The model server refused the request.",
        error.AnswerCutOff => "The model server closed the connection before it finished.",
        error.AnswerTooLong, error.MessageTooLong => "The model's answer was too long.",
        error.EmptyAnswer => "The model returned an empty answer.",
        error.BadProposals => "The model kept proposing commands that cannot run.",
        error.TaskTooLong => "This task is too long for the model. Ask for something new.",
        error.NothingPending => "There is no command waiting for approval.",
        error.OutOfMemory => "This request needs more memory than oozed reserves.",
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.UnknownHostName,
        error.NameServerFailure,
        error.Timeout,
        => "Cannot reach the model server.",
        else => @errorName(err),
    };
}

fn serve(agent: *const Agent) !void {
    var buffer: [protocol.request_bytes_max]u8 = undefined;
    var reader = agent.stream.reader(agent.io, &buffer);
    const line = try reader.interface.takeDelimiter('\n') orelse return;
    assert(line.len < protocol.request_bytes_max);
    // `wait_for_hangup` reads into the same buffer.
    const request = try agent.arena.dupe(u8, line);
    assert(std.mem.findScalar(u8, request, '\n') == null);

    if (std.mem.eql(u8, request, protocol.history_request)) return send_history(agent);
    if (try begin_turn(agent, request) == .ended) return;

    const Event = union(enum) { hangup: void, turn: anyerror!void };
    var events: [2]Event = undefined;
    var select: Io.Select(Event) = .init(agent.io, &events);
    defer select.cancelDiscard();

    try select.concurrent(.hangup, wait_for_hangup, .{&reader.interface});
    try select.concurrent(.turn, think, .{agent});
    switch (try select.await()) {
        .hangup => {},
        .turn => |result| try result,
    }
}

/// Whether the model has something to answer.
const Turn = enum { ready, ended };

/// Records what the person said or decided, and runs the command they approved.
fn begin_turn(agent: *const Agent, request: []const u8) !Turn {
    const pending = try agent.session.pending(agent.io, agent.arena);
    if (std.mem.cutPrefix(u8, request, protocol.ask_prefix)) |text| {
        assert(text.len <= protocol.ask_bytes_max);
        if (pending) |*call| {
            try agent.answer_call(call.id, "[not run: the person moved on]");
        } else {
            // Otherwise the model sees an open request and answers it along with this one.
            if (try agent.session.unanswered(agent.io, agent.arena)) {
                try agent.append(&.{ .role = .assistant, .content = no_answer });
            }
        }
        const content = try command.valid_utf8(agent.arena, text);
        try agent.append(&.{ .role = .user, .content = content });
        return .ready;
    }
    if (std.mem.eql(u8, request, protocol.approve_request)) {
        const call = pending orelse return error.NothingPending;
        return run_call(agent, &call);
    }
    if (std.mem.eql(u8, request, protocol.deny_request)) {
        const call = pending orelse return error.NothingPending;
        try agent.answer_call(call.id, "[denied by the person]");
        return .ready;
    }
    return error.UnknownRequest;
}

/// The shell sends nothing after its request, so a byte, the end of the stream and a read
/// error all mean the same: it is gone.
fn wait_for_hangup(reader: *Io.Reader) void {
    if (reader.takeByte()) |_| {
        std.log.warn("the shell sent more than one request", .{});
    } else |err| switch (err) {
        error.EndOfStream, error.ReadFailed => {},
    }
}

/// Replays the last turn, so the shell can redraw it after a restart.
fn send_history(agent: *const Agent) !void {
    const messages = try agent.session.last_turn(agent.io, agent.arena);
    if (messages.len > 0) assert(messages[0].content != null);
    for (messages, 1..) |*message, message_count| {
        const content = message.content orelse "";
        switch (message.role) {
            .user => try agent.send(.request, content),
            .tool => try agent.send(.output, content),
            .assistant => {
                if (message.tool_calls) |calls| {
                    assert(calls.len == 1);
                    const pending = message_count == messages.len;
                    try send_past_call(agent, &calls[0], pending);
                } else {
                    try agent.send(.reply, content);
                }
            },
        }
    }
}

fn send_past_call(agent: *const Agent, call: *const session_mod.ToolCall, pending: bool) !void {
    assert(call.id.len > 0);
    if (pending) return send_proposal(agent, call);
    if (read_proposal(agent.arena, call.function.arguments)) |proposal| {
        try agent.send(.command, proposal.command);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        // `think` saves a call it refused with empty arguments, so there is nothing to show.
        else => assert(std.mem.eql(u8, call.function.arguments, "{}")),
    }
}

fn is_pin(call: *const session_mod.ToolCall) bool {
    assert(call.function.name.len > 0);
    return std.mem.eql(u8, call.function.name, model.pin_tool_name);
}

fn send_proposal(agent: *const Agent, call: *const session_mod.ToolCall) !void {
    const proposal = try read_proposal(agent.arena, call.function.arguments);
    assert(proposal.command.len > 0);
    assert(proposal.command.len <= protocol.command_bytes_max);
    const reason_len = @min(proposal.reason.len, protocol.reason_bytes_max);
    try agent.send(.reason, proposal.reason[0..reason_len]);
    if (is_pin(call)) {
        var buffer: [16]u8 = undefined;
        const seconds = try std.fmt.bufPrint(&buffer, "{d}", .{proposal.seconds.?});
        try agent.send(.interval, seconds);
    }
    try agent.send(.proposal, proposal.command);
}

/// Asks the model until it answers or proposes a command the person can judge.
fn think(agent: *const Agent) anyerror!void {
    const url = agent.model_url orelse return error.NoModel;
    for (0..attempt_count_max) |_| {
        const messages = try agent.session.window(agent.io, agent.arena);
        assert(messages.len > 0);
        const answer = try model.ask(
            agent.io,
            agent.arena,
            url,
            messages,
            agent,
            Agent.send_reply,
        );
        const content = if (answer.content.len > 0) answer.content else null;
        const asked = answer.call orelse {
            if (content == null) return error.EmptyAnswer;
            return agent.append(&.{ .role = .assistant, .content = content });
        };

        assert(asked.id.len > 0);
        const problem = try problem_with(agent.arena, &asked);
        const call: session_mod.ToolCall = .{
            .id = asked.id,
            .function = .{
                .name = if (problem == null) asked.name else model.run_tool_name,
                // Servers parse saved arguments again, so never save broken JSON.
                .arguments = if (problem == null) asked.arguments else "{}",
            },
        };
        try agent.append(&.{ .role = .assistant, .content = content, .tool_calls = &.{call} });
        const refusal = problem orelse return send_proposal(agent, &call);
        try agent.answer_call(call.id, refusal);
        try agent.send(.retry, refusal);
    }
    return error.BadProposals;
}

/// Why the call cannot become a proposal, in words for the model, or null when it can.
fn problem_with(arena: Allocator, call: *const model.Answer.Call) !?[]const u8 {
    assert(call.id.len > 0);
    assert(call.name.len > 0);
    const pins = std.mem.eql(u8, call.name, model.pin_tool_name);
    if (!pins and !std.mem.eql(u8, call.name, model.run_tool_name)) {
        return "[not run: there is no such tool]";
    }
    const proposal = read_proposal(arena, call.arguments) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return "[not run: the arguments must be JSON with reason and command]",
    };
    const script = proposal.command;
    // JSON never spells a string in fewer bytes than it has.
    assert(script.len < call.arguments.len);
    if (std.mem.trim(u8, script, " \t\r\n").len == 0) return "[not run: empty command]";
    const too_long = std.fmt.comptimePrint(
        "[not run: a command may have at most {d} bytes and {d} lines]",
        .{ protocol.command_bytes_max, protocol.command_line_count_max },
    );
    if (script.len > protocol.command_bytes_max) return too_long;
    const line_count = std.mem.countScalar(u8, script, '\n') + 1;
    if (line_count > protocol.command_line_count_max) return too_long;
    if (std.mem.findScalar(u8, script, 0) != null) return "[not run: NUL in command]";
    return if (pins) problem_with_pin(&proposal) else null;
}

fn problem_with_pin(proposal: *const Proposal) ?[]const u8 {
    assert(proposal.command.len > 0);
    const seconds = proposal.seconds orelse return "[not pinned: seconds is missing]";
    if (seconds < protocol.pin_seconds_min or seconds > protocol.pin_seconds_max) {
        return std.fmt.comptimePrint("[not pinned: seconds must be from {d} to {d}]", .{
            protocol.pin_seconds_min, protocol.pin_seconds_max,
        });
    }
    const screen = proposal.screen orelse return "[not pinned: screen is missing]";
    if (screen.len > protocol.pin_screen_bytes_max) {
        return std.fmt.comptimePrint("[not pinned: the screen may have at most {d} bytes]", .{
            protocol.pin_screen_bytes_max,
        });
    }
    if (std.mem.find(u8, screen, "root") == null) return "[not pinned: the screen has no root]";
    // The values go after the program, where a closing fence would hide them.
    if (std.mem.find(u8, screen, "```") != null) return "[not pinned: remove the code fence]";
    // Without a value, or with its name in quotes, the screen would never change.
    if (std.mem.find(u8, screen, "data.") == null) {
        return "[not pinned: the screen shows no value, so use data.name, as in Text(data.name)]";
    }
    if (std.mem.find(u8, screen, "\"data.") != null) {
        return "[not pinned: write data.name without quotes, as in Text(data.name)]";
    }
    return null;
}

fn read_proposal(arena: Allocator, arguments: []const u8) !Proposal {
    return std.json.parseFromSliceLeaky(Proposal, arena, arguments, .{
        .ignore_unknown_fields = true,
    });
}

/// Runs the approved command, and pins its screen if that is what was approved.
fn run_call(agent: *const Agent, call: *const session_mod.ToolCall) !Turn {
    const proposal = try read_proposal(agent.arena, call.function.arguments);
    assert(proposal.command.len > 0);
    assert(proposal.command.len <= protocol.command_bytes_max);
    try agent.send(.command, proposal.command);

    const limits = if (is_pin(call)) &pin.limits else &command_limits;
    var tail: command.Tail = .{};
    const ended = try command.run(
        agent.io,
        agent.arena,
        proposal.command,
        limits,
        agent.stream.socket.handle,
        &tail,
        agent,
        Agent.send_output,
    );
    const status = try ended.describe(agent.arena, limits, tail.text());
    const omitted = if (tail.bytes_total > tail.text().len) "[earlier output omitted]\n" else "";
    const output = try command.valid_utf8(agent.arena, tail.text());
    const content = try std.mem.concat(agent.arena, u8, &.{ omitted, output, status });
    if (ended.how == .stopped) {
        try agent.answer_call(call.id, content);
        return .ended;
    }
    try agent.send(.output, status);
    if (is_pin(call)) {
        try finish_pin(agent, call, &proposal, &ended, output, content);
    } else {
        try agent.answer_call(call.id, content);
    }
    return .ready;
}

/// Pins the screen once its command has worked. Either way the model sees the output, so it
/// can propose a better pin when the values are missing or wrong. That takes a new approval.
fn finish_pin(
    agent: *const Agent,
    call: *const session_mod.ToolCall,
    proposal: *const Proposal,
    ended: *const command.Ended,
    output: []const u8,
    content: []const u8,
) !void {
    assert(is_pin(call));
    assert(ended.how != .stopped);
    const screen = proposal.screen.?; // `problem_with_pin` checked it and the interval.
    const problem = if (ended.succeeded())
        try pin.problem_with(agent.arena, screen, output)
    else
        "[not pinned: the command must succeed]";
    const result = problem orelse "[pinned]";
    if (problem == null) {
        const pinned: pin.Pin = .{
            .command = proposal.command,
            .seconds = proposal.seconds.?,
            .screen = screen,
        };
        try pinned.save(agent.io, agent.arena, agent.state_dir);
    }
    const answer = try std.mem.concat(agent.arena, u8, &.{ content, "\n", result });
    try agent.answer_call(call.id, answer);
    try agent.send(.output, answer[content.len..]);
    if (problem == null) try agent.send(.pinned, result);
}

// Goal: only a command the person can read in full reaches them. Method: try each limit
// exactly and one past it.
test "a call becomes a proposal only within its limits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const byte_count = protocol.command_bytes_max;
    const newline_count = protocol.command_line_count_max - 1;
    const cases = [_]struct { command: []const u8, ok: bool }{
        .{ .command = "ls", .ok = true },
        .{ .command = "", .ok = false },
        .{ .command = " \n\t", .ok = false },
        .{ .command = "a\x00b", .ok = false },
        .{ .command = &@as([byte_count]u8, @splat('a')), .ok = true },
        .{ .command = &@as([byte_count + 1]u8, @splat('a')), .ok = false },
        .{ .command = "a" ++ @as([newline_count]u8, @splat('\n')), .ok = true },
        .{ .command = "a" ++ @as([newline_count + 1]u8, @splat('\n')), .ok = false },
    };
    for (cases) |case| {
        const proposal: Proposal = .{ .reason = "why", .command = case.command };
        const problem = try problem_with(arena.allocator(), &.{
            .id = "a",
            .name = model.run_tool_name,
            .arguments = try std.fmt.allocPrint(arena.allocator(), "{f}", .{
                std.json.fmt(proposal, .{}),
            }),
        });
        try std.testing.expectEqual(case.ok, problem == null);
    }
}

test "a call with a wrong name or broken arguments is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const good = "{\"reason\":\"a\",\"command\":\"b\"}";
    const calls = [_]model.Answer.Call{
        .{ .id = "a", .name = "other", .arguments = good },
        .{ .id = "a", .name = model.run_tool_name, .arguments = good[0 .. good.len - 1] },
        .{ .id = "a", .name = model.run_tool_name, .arguments = "{\"command\":\"b\"}" },
        .{ .id = "a", .name = model.run_tool_name, .arguments = "" },
    };
    for (&calls) |*call| {
        try std.testing.expect(try problem_with(arena.allocator(), call) != null);
    }
}

// Goal: only a pin that can work reaches the person. Method: try each limit of the interval
// and the screen exactly and one past it, and leave each part out.
test "a pin becomes a proposal only within its limits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = "root = Stack([Text(data.a)])";
    const padding: [protocol.pin_screen_bytes_max - root.len]u8 = @splat(' ');
    const cases = [_]struct { seconds: ?u32, screen: ?[]const u8, ok: bool }{
        .{ .seconds = protocol.pin_seconds_min, .screen = root, .ok = true },
        .{ .seconds = protocol.pin_seconds_min - 1, .screen = root, .ok = false },
        .{ .seconds = protocol.pin_seconds_max, .screen = root ++ padding, .ok = true },
        .{ .seconds = protocol.pin_seconds_max + 1, .screen = root, .ok = false },
        .{ .seconds = 5, .screen = root ++ padding ++ " ", .ok = false },
        .{ .seconds = null, .screen = root, .ok = false },
        .{ .seconds = 5, .screen = null, .ok = false },
        .{ .seconds = 5, .screen = "title = 1", .ok = false },
        .{ .seconds = 5, .screen = "root = Stack([Text(\"a\")])", .ok = false },
        .{ .seconds = 5, .screen = root ++ "\na = Text(\"data.a\")", .ok = false },
        .{ .seconds = 5, .screen = "```\n" ++ root ++ "\n```", .ok = false },
    };
    for (cases) |case| {
        const proposal: Proposal = .{
            .reason = "why",
            .command = "echo a=1",
            .seconds = case.seconds,
            .screen = case.screen,
        };
        const problem = try problem_with(arena.allocator(), &.{
            .id = "a",
            .name = model.pin_tool_name,
            .arguments = try std.fmt.allocPrint(arena.allocator(), "{f}", .{
                std.json.fmt(proposal, .{ .emit_null_optional_fields = false }),
            }),
        });
        try std.testing.expectEqual(case.ok, problem == null);
    }
}

// Goal: a new request closes one that was stopped or failed, so the model does not take it up
// again, and leaves an answered one alone. Method: end a turn in each way, then ask again.
test "asking again closes a request that got no answer" {
    const io = std.testing.io;
    const call: session_mod.ToolCall = .{
        .id = "a",
        .function = .{ .name = model.run_tool_name, .arguments = "{}" },
    };
    const output: session_mod.Message = .{ .role = .tool, .tool_call_id = "a", .content = "ok" };
    const cases = [_]struct { rest: []const session_mod.Message, closing: ?[]const u8 }{
        .{ .rest = &.{}, .closing = no_answer },
        .{
            .rest = &.{ .{ .role = .assistant, .tool_calls = &.{call} }, output },
            .closing = no_answer,
        },
        .{ .rest = &.{.{ .role = .assistant, .content = "hi" }}, .closing = null },
        .{
            .rest = &.{.{ .role = .assistant, .tool_calls = &.{call} }},
            .closing = "[not run: the person moved on]",
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var session = try Session.open(io, arena.allocator(), tmp.dir, "log");
        defer session.file.close(io);
        const agent: Agent = .{
            .io = io,
            .arena = arena.allocator(),
            .session = &session,
            .state_dir = tmp.dir,
            .model_url = null,
            .stream = undefined, // Recording a request sends nothing.
        };

        try std.testing.expectEqual(.ready, try begin_turn(&agent, "ask first"));
        for (case.rest) |*message| try agent.append(message);
        try std.testing.expectEqual(.ready, try begin_turn(&agent, "ask second"));

        const window = try session.window(io, arena.allocator());
        var lines = std.mem.tokenizeScalar(u8, window, '\n');
        const kept_count = 1 + case.rest.len;
        for (0..kept_count) |_| _ = lines.next().?;
        if (case.closing) |closing| {
            try std.testing.expect(std.mem.containsAtLeast(u8, lines.next().?, 1, closing));
        }
        const second = "{\"role\":\"user\",\"content\":\"second\"}";
        try std.testing.expectEqualStrings(second, lines.next().?);
        try std.testing.expectEqual(null, lines.next());
    }
}

// Goal: a task too long for the model does not block the next one. Method: outgrow the window
// with one turn, ending it in each way, then ask for something new.
test "asking for something new works after a task that was too long" {
    const io = std.testing.io;
    const half: [session_mod.window_bytes_max / 2]u8 = @splat('a');
    const call: session_mod.ToolCall = .{
        .id = "a",
        .function = .{ .name = model.run_tool_name, .arguments = "{}" },
    };
    const endings = [_]session_mod.Message{
        .{ .role = .assistant, .content = "done" },
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{ .role = .tool, .tool_call_id = "a", .content = "ok" },
    };
    for (&endings) |*ending| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var session = try Session.open(io, arena.allocator(), tmp.dir, "log");
        defer session.file.close(io);
        const agent: Agent = .{
            .io = io,
            .arena = arena.allocator(),
            .session = &session,
            .state_dir = tmp.dir,
            .model_url = null,
            .stream = undefined, // Recording a request sends nothing.
        };

        try std.testing.expectEqual(.ready, try begin_turn(&agent, "ask long"));
        for (0..2) |_| try agent.append(&.{ .role = .assistant, .content = &half });
        try agent.append(ending);
        try std.testing.expectError(error.TaskTooLong, session.window(io, arena.allocator()));

        try std.testing.expectEqual(.ready, try begin_turn(&agent, "ask new"));
        const window = try session.window(io, arena.allocator());
        try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":\"new\"}\n", window);
    }
}

test {
    _ = command;
    _ = pin;
    _ = protocol;
    _ = session_mod;
    _ = model;
}
