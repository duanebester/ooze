//! Runs the agent loop: asks the model, waits for the person to approve each command, runs
//! it, and gives the model the output. See protocol.zig for the exchange with the shell.
//!
//! oozed runs as root so that only root can reach its socket and session. Commands run as
//! `agent`, so a command cannot approve another one or rewrite the conversation.
const std = @import("std");
const model = @import("model.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Frame = protocol.Frame;
const Session = session_mod.Session;
const posix = std.posix;
const linux = std.os.linux;

const workspace_path = "/var/lib/ooze/workspace";
/// The `agent` user and group. Keep in step with OOZE_USERS in ooze.mk.
const agent_id = 1000;
/// A command that prints more than this is stopped, so a runaway loop cannot fill the disk.
const task_output_bytes_max = 1024 * 1024;
/// The end of a command's output, which is what the model gets.
const task_output_bytes_kept = 8 * 1024;
/// How often the model may propose something unusable before the turn fails.
const attempts_max = 3;

const Agent = struct {
    io: Io,
    /// Freed after each request.
    arena: Allocator,
    session: *Session,
    model_url: ?[]const u8,
    stream: Io.net.Stream,

    fn send(self: *const Agent, kind: Frame.Kind, bytes: []const u8) !void {
        var buffer: [Frame.bytes_max + 3]u8 = undefined;
        var writer = self.stream.writer(self.io, &buffer);
        try Frame.write(&writer.interface, kind, bytes);
    }

    fn sendReply(self: *const Agent, bytes: []const u8) anyerror!void {
        try self.send(.reply, bytes);
    }

    fn append(self: *const Agent, message: session_mod.Message) !void {
        try self.session.append(self.io, self.arena, message);
    }

    fn answerCall(self: *const Agent, id: []const u8, content: []const u8) !void {
        try self.append(.{ .role = .tool, .tool_call_id = id, .content = content });
    }
};

/// What the model fills in to propose a command.
const Proposal = struct { reason: []const u8, command: []const u8 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const model_url = try modelUrl(io, init.arena.allocator());
    Io.Dir.cwd().deleteFile(io, protocol.socket_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const address = try Io.net.UnixAddress.init(protocol.socket_path);
    var server = try address.listen(io, .{});

    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    var session = try Session.open(io, arena.allocator());
    while (true) {
        _ = arena.reset(.free_all);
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
            std.log.err("request failed: {t}", .{err});
            agent.send(.failure, explain(err)) catch {};
        };
    }
}

/// The model server comes from the kernel command line: `ooze.model=http://host/v1`.
fn modelUrl(io: Io, arena: Allocator) !?[]const u8 {
    const line = try Io.Dir.cwd().readFileAlloc(io, "/proc/cmdline", arena, .limited(4096));
    var words = std.mem.tokenizeAny(u8, line, " \n");
    while (words.next()) |word| {
        if (std.mem.cutPrefix(u8, word, "ooze.model=")) |url| return url;
    }
    return null;
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.NoModel => "No model server is configured.",
        error.ModelRefused => "The model server refused the request.",
        error.AnswerCutOff => "The model server closed the connection before it finished.",
        error.AnswerTooLong => "The model's answer was too long.",
        error.EmptyAnswer => "The model returned an empty answer.",
        error.BadProposals => "The model kept proposing commands that cannot run.",
        error.TaskTooLong => "This task is too long for the model. Ask for something new.",
        error.NothingPending => "There is no command waiting for approval.",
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
    const request = try agent.arena.dupe(u8, line);
    const pending = try agent.session.pending(agent.io, agent.arena);

    if (std.mem.eql(u8, request, protocol.history_request)) return sendHistory(agent);
    if (std.mem.cutPrefix(u8, request, protocol.ask_prefix)) |text| {
        if (pending) |call| try agent.answerCall(call.id, "[not run: the person moved on]");
        try agent.append(.{ .role = .user, .content = try validUtf8(agent.arena, text) });
    } else if (std.mem.eql(u8, request, protocol.approve_request)) {
        const call = pending orelse return error.NothingPending;
        if (try runCommand(agent, call) == .stopped) return;
    } else if (std.mem.eql(u8, request, protocol.deny_request)) {
        const call = pending orelse return error.NothingPending;
        try agent.answerCall(call.id, "[denied by the person]");
    } else return error.UnknownRequest;

    const Event = union(enum) { hangup: void, turn: anyerror!void };
    var events: [2]Event = undefined;
    var select: Io.Select(Event) = .init(agent.io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.hangup, waitForHangup, .{&reader.interface});
    try select.concurrent(.turn, think, .{agent});
    switch (try select.await()) {
        .hangup => {},
        .turn => |result| try result,
    }
}

/// The shell sends nothing after its request, so this returns when it hangs up.
fn waitForHangup(reader: *Io.Reader) void {
    _ = reader.takeByte() catch {};
}

/// Replays the last turn, so the shell can redraw it after a restart.
fn sendHistory(agent: *const Agent) !void {
    const messages = try agent.session.lastTurn(agent.io, agent.arena);
    for (messages, 0..) |message, index| {
        const content = message.content orelse "";
        switch (message.role) {
            .user => try agent.send(.request, content),
            .tool => try agent.send(.output, content),
            .assistant => if (message.tool_calls) |calls| {
                if (index + 1 == messages.len) {
                    try sendProposal(agent, calls[0]);
                } else if (readProposal(agent.arena, calls[0].function.arguments)) |proposal| {
                    try agent.send(.command, proposal.command);
                } else |_| {}
            } else try agent.send(.reply, content),
        }
    }
}

fn sendProposal(agent: *const Agent, call: session_mod.ToolCall) !void {
    const proposal = try readProposal(agent.arena, call.function.arguments);
    const reason = proposal.reason;
    try agent.send(.reason, reason[0..@min(reason.len, protocol.reason_bytes_max)]);
    try agent.send(.proposal, proposal.command);
}

/// Asks the model until it answers or proposes a command the person can judge.
fn think(agent: *const Agent) anyerror!void {
    const url = agent.model_url orelse return error.NoModel;
    for (0..attempts_max) |_| {
        const messages = try agent.session.window(agent.io, agent.arena);
        const answer = try model.ask(agent.io, agent.arena, url, messages, agent, Agent.sendReply);
        const content = if (answer.content.len > 0) answer.content else null;
        const asked = answer.call orelse {
            if (content == null) return error.EmptyAnswer;
            return agent.append(.{ .role = .assistant, .content = content });
        };

        const problem = problemWith(agent.arena, asked);
        const call: session_mod.ToolCall = .{
            .id = asked.id,
            .function = .{
                .name = model.tool_name,
                // Servers parse saved arguments again, so never save broken JSON.
                .arguments = if (problem == null) asked.arguments else "{}",
            },
        };
        try agent.append(.{ .role = .assistant, .content = content, .tool_calls = &.{call} });
        try agent.answerCall(call.id, problem orelse return sendProposal(agent, call));
    }
    return error.BadProposals;
}

fn problemWith(arena: Allocator, call: model.Answer.Call) ?[]const u8 {
    if (!std.mem.eql(u8, call.name, model.tool_name)) return "[not run: there is no such tool]";
    const proposal = readProposal(arena, call.arguments) catch
        return "[not run: the arguments must be JSON with reason and command]";
    if (std.mem.trim(u8, proposal.command, " \t\r\n").len == 0) return "[not run: empty command]";
    if (proposal.command.len > protocol.command_bytes_max or
        std.mem.countScalar(u8, proposal.command, '\n') >= protocol.command_lines_max)
    {
        return std.fmt.comptimePrint(
            "[not run: a command may have at most {d} bytes and {d} lines]",
            .{ protocol.command_bytes_max, protocol.command_lines_max },
        );
    }
    if (std.mem.findScalar(u8, proposal.command, 0) != null) return "[not run: NUL in command]";
    return null;
}

fn readProposal(arena: Allocator, arguments: []const u8) !Proposal {
    return std.json.parseFromSliceLeaky(Proposal, arena, arguments, .{
        .ignore_unknown_fields = true,
    });
}

const Outcome = enum { exited, stopped, flooded };

fn runCommand(agent: *const Agent, call: session_mod.ToolCall) !Outcome {
    const command = (try readProposal(agent.arena, call.function.arguments)).command;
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
    var tail: Tail = .{};
    const outcome = pump(agent, &tail, child.stdout.?.handle, pid) catch |err| {
        killGroup(pid);
        _ = child.wait(agent.io) catch {};
        return err;
    };
    // The unreaped child still holds the group id, so this cannot hit an unrelated group.
    killGroup(pid);
    const term = try child.wait(agent.io);

    const output = tail.text();
    const line_break = if (output.len == 0 or output[output.len - 1] == '\n') "" else "\n";
    const status = try switch (outcome) {
        .stopped => std.fmt.allocPrint(agent.arena, "{s}[stopped by the person]", .{line_break}),
        .flooded => std.fmt.allocPrint(
            agent.arena,
            "{s}[stopped: more than 1 MiB of output]",
            .{line_break},
        ),
        .exited => if (term.success())
            std.fmt.allocPrint(agent.arena, "{s}[done]", .{line_break})
        else
            std.fmt.allocPrint(agent.arena, "{s}[{f}]", .{ line_break, term }),
    };
    const omitted = if (tail.total > output.len) "[earlier output omitted]\n" else "";
    try agent.answerCall(call.id, try std.mem.concat(agent.arena, u8, &.{
        omitted, try validUtf8(agent.arena, output), status,
    }));
    if (outcome != .stopped) try agent.send(.output, status);
    return outcome;
}

/// Keeps the newest output.
const Tail = struct {
    buffer: [2 * task_output_bytes_kept]u8 = undefined,
    len: usize = 0,
    total: usize = 0,

    fn append(self: *Tail, bytes: []const u8) void {
        if (self.len + bytes.len > self.buffer.len) {
            const kept = self.text();
            @memmove(self.buffer[0..kept.len], kept);
            self.len = kept.len;
        }
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        self.total += bytes.len;
    }

    fn text(self: *const Tail) []const u8 {
        return self.buffer[self.len -| task_output_bytes_kept..self.len];
    }
};

/// Copies output until the command exits. Watching the process as well as its pipe ends the
/// command when a background child keeps the pipe open, or when it closes its own stdout.
fn pump(agent: *const Agent, tail: *Tail, output: posix.fd_t, pid: posix.pid_t) !Outcome {
    const opened = linux.pidfd_open(pid, 0);
    if (linux.errno(opened) != .SUCCESS) return error.PidfdOpenFailed;
    const pidfd: posix.fd_t = @intCast(opened);
    defer _ = linux.close(pidfd);

    var fds = [_]posix.pollfd{
        .{ .fd = output, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = agent.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
    };
    while (true) {
        _ = try posix.poll(&fds, -1);
        // The shell sends nothing after its request, so any event means it hung up.
        if (fds[1].revents != 0) return .stopped;
        if (fds[0].revents & posix.POLL.IN != 0) {
            var buffer: [4096]u8 = undefined;
            const len = try posix.read(output, &buffer);
            if (tail.total + len > task_output_bytes_max) return .flooded;
            tail.append(buffer[0..len]);
            agent.send(.output, buffer[0..len]) catch return .stopped;
            continue;
        }
        if (fds[0].revents != 0) fds[0].fd = -1;
        if (fds[2].revents != 0) return .exited;
    }
}

fn killGroup(pid: posix.pid_t) void {
    posix.kill(-pid, .KILL) catch {};
}

/// Command output is arbitrary bytes; this replaces invalid UTF-8 with U+FFFD.
fn validUtf8(arena: Allocator, bytes: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(bytes)});
}
