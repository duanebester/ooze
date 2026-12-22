//! Runs the agent loop: asks the model, waits for the person to approve each command, runs
//! it, and gives the model the output. See protocol.zig for the exchange with the shell.
//!
//! oozed runs as root so that only root can reach its socket and session. Commands run as
//! `agent`, so a command cannot approve another one or rewrite the conversation.
//!
//! oozed serves one request at a time from `request_memory`, which is reserved at startup.
//! The exception is std.Io, which briefly allocates two small tasks and one argument list
//! per request from the process allocator and offers no way to reserve them.
const std = @import("std");
const model = @import("model.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Frame = protocol.Frame;
const Session = session_mod.Session;
const assert = std.debug.assert;
const linux = std.os.linux;
const posix = std.posix;

const session_path = "/var/lib/ooze/session.jsonl";
const workspace_path = "/var/lib/ooze/workspace";
/// The `agent` user and group. Keep in step with OOZE_USERS in ooze.mk.
const agent_id: u32 = 1000;
/// The end of a command's output, which is what the model gets.
const output_bytes_kept: u32 = 8 * 1024;
const output_read_bytes_max: u32 = 4096;
/// How often the model may propose something unusable before the turn fails.
const attempt_count_max: u32 = 3;

/// One attempt reads the conversation (96 KiB), encodes it again (112 KiB), streams the answer
/// (about 250 KiB of buffers) and saves up to three lines (96 KiB each): under 1 MiB. The rest is
/// for the command that came before. Untouched pages cost nothing.
const request_memory_bytes_max: u32 = (attempt_count_max + 1) * 1024 * 1024;
var request_memory: [request_memory_bytes_max]u8 = undefined;

comptime {
    // Root must not run the commands.
    assert(agent_id != 0);
    assert(attempt_count_max > 0);
    // Linux limits a socket path to 107 bytes and a terminator.
    assert(protocol.socket_path.len <= 107);
    assert(output_bytes_kept < protocol.output_bytes_max);
    assert(output_read_bytes_max <= output_bytes_kept);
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

    fn append(self: *const Agent, message: *const session_mod.Message) !void {
        try self.session.append(self.io, self.arena, message);
    }

    fn answer_call(self: *const Agent, id: []const u8, content: []const u8) !void {
        assert(id.len > 0);
        assert(content.len > 0);
        try self.append(&.{ .role = .tool, .tool_call_id = id, .content = content });
    }
};

/// What the model fills in to propose a command.
const Proposal = struct { reason: []const u8, command: []const u8 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const model_url = try read_model_url(io, init.arena.allocator());
    Io.Dir.cwd().deleteFile(io, protocol.socket_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const address = try Io.net.UnixAddress.init(protocol.socket_path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    var arena: std.heap.FixedBufferAllocator = .init(&request_memory);
    var session = try Session.open(io, arena.allocator(), Io.Dir.cwd(), session_path);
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
    if (try begin_turn(agent, request) == .stopped) return;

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

/// Records what the person said or decided, and runs the command they approved.
fn begin_turn(agent: *const Agent, request: []const u8) !enum { ready, stopped } {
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
        const content = try valid_utf8(agent.arena, text);
        try agent.append(&.{ .role = .user, .content = content });
        return .ready;
    }
    if (std.mem.eql(u8, request, protocol.approve_request)) {
        const call = pending orelse return error.NothingPending;
        return switch (try run_command(agent, &call)) {
            .stopped => .stopped,
            .exited, .flooded => .ready,
        };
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
    assert(std.mem.eql(u8, call.function.name, model.tool_name));
    if (pending) return send_proposal(agent, call);
    if (read_proposal(agent.arena, call.function.arguments)) |proposal| {
        try agent.send(.command, proposal.command);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        // `think` saves a call it refused with empty arguments, so there is nothing to show.
        else => assert(std.mem.eql(u8, call.function.arguments, "{}")),
    }
}

fn send_proposal(agent: *const Agent, call: *const session_mod.ToolCall) !void {
    const proposal = try read_proposal(agent.arena, call.function.arguments);
    assert(proposal.command.len > 0);
    assert(proposal.command.len <= protocol.command_bytes_max);
    const reason_len = @min(proposal.reason.len, protocol.reason_bytes_max);
    try agent.send(.reason, proposal.reason[0..reason_len]);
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
                .name = model.tool_name,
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
    if (!std.mem.eql(u8, call.name, model.tool_name)) return "[not run: there is no such tool]";
    const proposal = read_proposal(arena, call.arguments) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return "[not run: the arguments must be JSON with reason and command]",
    };
    const command = proposal.command;
    // JSON never spells a string in fewer bytes than it has.
    assert(command.len < call.arguments.len);
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return "[not run: empty command]";
    const too_long = std.fmt.comptimePrint(
        "[not run: a command may have at most {d} bytes and {d} lines]",
        .{ protocol.command_bytes_max, protocol.command_line_count_max },
    );
    if (command.len > protocol.command_bytes_max) return too_long;
    const line_count = std.mem.countScalar(u8, command, '\n') + 1;
    if (line_count > protocol.command_line_count_max) return too_long;
    if (std.mem.findScalar(u8, command, 0) != null) return "[not run: NUL in command]";
    return null;
}

fn read_proposal(arena: Allocator, arguments: []const u8) !Proposal {
    return std.json.parseFromSliceLeaky(Proposal, arena, arguments, .{
        .ignore_unknown_fields = true,
    });
}

const Outcome = enum { exited, stopped, flooded };

fn run_command(agent: *const Agent, call: *const session_mod.ToolCall) !Outcome {
    const command = (try read_proposal(agent.arena, call.function.arguments)).command;
    assert(command.len > 0);
    assert(command.len <= protocol.command_bytes_max);
    try agent.send(.command, command);
    const script = try std.fmt.allocPrint(agent.arena, "exec 2>&1\n{s}", .{command});

    var child = try std.process.spawn(agent.io, .{
        // BusyBox is setuid root; no-new-privileges keeps a command from using that.
        .argv = &.{ "/usr/bin/setpriv", "--nnp", "/bin/sh", "-c", script },
        .cwd = .{ .path = workspace_path },
        .stdin = .ignore,
        .stdout = .pipe,
        .uid = agent_id,
        .gid = agent_id,
        .pgid = 0,
    });
    const pid = child.id.?;
    assert(pid > 1);
    var tail: Tail = .{};
    const outcome = pump(agent, &tail, child.stdout.?.handle, pid) catch |err| {
        kill_group(pid);
        _ = child.wait(agent.io) catch |wait_err| {
            std.log.err("cannot reap a command: {t}", .{wait_err});
        };
        return err;
    };
    // The unreaped child still holds the group id, so this cannot hit an unrelated group.
    kill_group(pid);
    const term = try child.wait(agent.io);

    const status = try describe(agent.arena, outcome, term, tail.text());
    const omitted = if (tail.bytes_total > tail.text().len) "[earlier output omitted]\n" else "";
    const output = try valid_utf8(agent.arena, tail.text());
    const content = try std.mem.concat(agent.arena, u8, &.{ omitted, output, status });
    try agent.answer_call(call.id, content);
    if (outcome != .stopped) try agent.send(.output, status);
    return outcome;
}

/// How the command ended, on a line of its own after `output`.
fn describe(
    arena: Allocator,
    outcome: Outcome,
    term: std.process.Child.Term,
    output: []const u8,
) ![]const u8 {
    assert(output.len <= output_bytes_kept);
    if (outcome == .flooded) assert(output.len > 0);
    const at_line_start = output.len == 0 or output[output.len - 1] == '\n';
    const line_break = if (at_line_start) "" else "\n";
    return switch (outcome) {
        .stopped => std.fmt.allocPrint(arena, "{s}[stopped by the person]", .{line_break}),
        .flooded => std.fmt.allocPrint(
            arena,
            "{s}[stopped: more than {Bi} of output]",
            .{ line_break, protocol.output_bytes_max },
        ),
        .exited => if (term.success())
            std.fmt.allocPrint(arena, "{s}[done]", .{line_break})
        else
            std.fmt.allocPrint(arena, "{s}[{f}]", .{ line_break, term }),
    };
}

/// Keeps the newest output.
const Tail = struct {
    /// Twice what is kept, so most appends only copy the new bytes.
    buffer: [2 * output_bytes_kept]u8 = undefined,
    bytes_len: u32 = 0,
    bytes_total: u32 = 0,

    fn append(self: *Tail, bytes: []const u8) void {
        assert(bytes.len <= output_bytes_kept);
        assert(self.bytes_len <= self.buffer.len);
        if (bytes.len > self.buffer.len - self.bytes_len) {
            const kept = self.text();
            @memmove(self.buffer[0..kept.len], kept);
            self.bytes_len = @intCast(kept.len);
        }
        assert(bytes.len <= self.buffer.len - self.bytes_len);
        @memcpy(self.buffer[self.bytes_len..][0..bytes.len], bytes);
        self.bytes_len += @intCast(bytes.len);
        self.bytes_total += @intCast(bytes.len);
    }

    fn text(self: *const Tail) []const u8 {
        assert(self.bytes_len <= self.buffer.len);
        assert(self.bytes_len <= self.bytes_total);
        return self.buffer[self.bytes_len -| output_bytes_kept..self.bytes_len];
    }
};

/// Copies output until the command exits. Watching the process as well as its pipe ends the
/// command when a background child keeps the pipe open, or when it closes its own stdout.
fn pump(agent: *const Agent, tail: *Tail, output: posix.fd_t, pid: posix.pid_t) !Outcome {
    assert(pid > 0);
    assert(tail.bytes_total == 0);
    const opened = linux.pidfd_open(pid, 0);
    if (linux.errno(opened) != .SUCCESS) return error.PidfdOpenFailed;
    const pidfd: posix.fd_t = @intCast(opened);
    assert(pidfd != output);
    defer _ = linux.close(pidfd); // Closing a pidfd has no error to act on.

    var fds = [_]posix.pollfd{
        .{ .fd = output, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = agent.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
    };
    // Every pass reads output, which is limited, closes the pipe, or returns. A silent command
    // may run for as long as the person lets it, and they can stop it at any time.
    while (true) {
        _ = try posix.poll(&fds, -1);
        // The shell sends nothing after its request, so any event means it hung up.
        if (fds[1].revents != 0) return .stopped;
        if (fds[0].revents & posix.POLL.IN != 0) {
            var buffer: [output_read_bytes_max]u8 = undefined;
            const len = try posix.read(output, &buffer);
            assert(tail.bytes_total <= protocol.output_bytes_max);
            if (len > protocol.output_bytes_max - tail.bytes_total) return .flooded;
            tail.append(buffer[0..len]);
            agent.send(.output, buffer[0..len]) catch |err| {
                std.log.info("the shell left a running command: {t}", .{err});
                return .stopped;
            };
            continue;
        }
        if (fds[0].revents != 0) fds[0].fd = -1;
        if (fds[2].revents != 0) return .exited;
    }
}

fn kill_group(pid: posix.pid_t) void {
    // Zero or one would signal oozed's own group or every process.
    assert(pid > 1);
    posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => std.log.err("cannot stop a command: {t}", .{err}),
    };
}

/// Command output is arbitrary bytes; this replaces invalid UTF-8 with U+FFFD.
fn valid_utf8(arena: Allocator, bytes: []const u8) ![]const u8 {
    const text = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(bytes)});
    assert(std.unicode.utf8ValidateSlice(text));
    return text;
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
            .name = model.tool_name,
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
        .{ .id = "a", .name = model.tool_name, .arguments = good[0 .. good.len - 1] },
        .{ .id = "a", .name = model.tool_name, .arguments = "{\"command\":\"b\"}" },
        .{ .id = "a", .name = model.tool_name, .arguments = "" },
    };
    for (&calls) |*call| {
        try std.testing.expect(try problem_with(arena.allocator(), call) != null);
    }
}

// Goal: a new request closes one that was stopped or failed, so the model does not take it up
// again, and leaves an answered one alone. Method: end a turn in each way, then ask again.
test "asking again closes a request that got no answer" {
    const io = std.testing.io;
    const call: session_mod.ToolCall = .{
        .id = "a",
        .function = .{ .name = model.tool_name, .arguments = "{}" },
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
        .function = .{ .name = model.tool_name, .arguments = "{}" },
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

// Goal: the kept output is always the newest bytes, in order. Method: append numbered bytes
// in chunks that do not divide the buffer, and compare with the full history.
test "the tail is the end of everything appended" {
    var history: [5 * output_bytes_kept]u8 = undefined;
    for (&history, 0..) |*byte, index| byte.* = @truncate(index *% 31 +% index / 256);
    for ([_]u32{ 1, 1000, 4096, output_bytes_kept }) |chunk_bytes| {
        var tail: Tail = .{};
        var offset: u32 = 0;
        while (offset < history.len) {
            const len = @min(chunk_bytes, history.len - offset);
            tail.append(history[offset..][0..len]);
            offset += @intCast(len);
            const expected = history[offset -| output_bytes_kept..offset];
            try std.testing.expectEqualSlices(u8, expected, tail.text());
        }
        try std.testing.expectEqual(history.len, tail.bytes_total);
    }
}

test {
    _ = protocol;
    _ = session_mod;
    _ = model;
}
