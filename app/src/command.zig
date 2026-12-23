//! Runs a shell command the person approved, as `agent`, and ends it with everything it
//! started. oozed.zig runs a command once; pin.zig repeats the one behind a pinned screen.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const linux = std.os.linux;
const posix = std.posix;

const workspace_path = "/var/lib/ooze/workspace";
/// The `agent` user and group. Keep in step with OOZE_USERS in ooze.mk.
const agent_id: u32 = 1000;
/// The end of a command's output, which is what the model gets.
pub const output_bytes_kept: u32 = 8 * 1024;
const output_read_bytes_max: u32 = 4096;

comptime {
    // Root must not run the commands.
    assert(agent_id != 0);
    assert(output_read_bytes_max <= output_bytes_kept);
}

pub const Limits = struct {
    output_bytes_max: u32,
    /// Null when the person is watching and can stop the command.
    time_ms_max: ?u32,
};

pub const Ended = struct {
    how: How,
    term: std.process.Child.Term,

    pub const How = enum { exited, stopped, flooded, timed_out };

    pub fn succeeded(self: *const Ended) bool {
        return self.how == .exited and self.term.success();
    }

    /// How the command ended, on a line of its own after `output`.
    pub fn describe(
        self: *const Ended,
        arena: Allocator,
        limits: *const Limits,
        output: []const u8,
    ) ![]const u8 {
        assert(output.len <= output_bytes_kept);
        if (self.how == .flooded) assert(output.len > 0);
        const at_line_start = output.len == 0 or output[output.len - 1] == '\n';
        const line_break = if (at_line_start) "" else "\n";
        return switch (self.how) {
            .stopped => std.fmt.allocPrint(arena, "{s}[stopped by the person]", .{line_break}),
            .flooded => std.fmt.allocPrint(
                arena,
                "{s}[stopped: more than {Bi} of output]",
                .{ line_break, limits.output_bytes_max },
            ),
            .timed_out => std.fmt.allocPrint(
                arena,
                "{s}[stopped: still running after {d} ms]",
                .{ line_break, limits.time_ms_max.? },
            ),
            .exited => if (self.term.success())
                std.fmt.allocPrint(arena, "{s}[done]", .{line_break})
            else
                std.fmt.allocPrint(arena, "{s}[{f}]", .{ line_break, self.term }),
        };
    }
};

/// Runs `command` until it exits, passes a limit, or `hangup` has an event. Output goes to
/// `sink` as it arrives and its end stays in `tail`.
pub fn run(
    io: Io,
    arena: Allocator,
    command: []const u8,
    limits: *const Limits,
    hangup: posix.fd_t,
    tail: *Tail,
    context: anytype,
    comptime sink: fn (@TypeOf(context), []const u8) anyerror!void,
) !Ended {
    assert(command.len > 0);
    assert(tail.bytes_total == 0);
    const script = try std.fmt.allocPrint(arena, "exec 2>&1\n{s}", .{command});
    var child = try std.process.spawn(io, .{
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
    const output = child.stdout.?.handle;
    const how = pump(io, limits, hangup, output, pid, tail, context, sink) catch |err| {
        kill_group(pid);
        _ = child.wait(io) catch |wait_err| {
            std.log.err("cannot reap a command: {t}", .{wait_err});
        };
        return err;
    };
    // The unreaped child still holds the group id, so this cannot hit an unrelated group.
    kill_group(pid);
    return .{ .how = how, .term = try child.wait(io) };
}

/// Copies output until the command exits. Watching the process as well as its pipe ends the
/// command when a background child keeps the pipe open, or when it closes its own stdout.
fn pump(
    io: Io,
    limits: *const Limits,
    hangup: posix.fd_t,
    output: posix.fd_t,
    pid: posix.pid_t,
    tail: *Tail,
    context: anytype,
    comptime sink: fn (@TypeOf(context), []const u8) anyerror!void,
) !Ended.How {
    assert(pid > 0);
    assert(limits.output_bytes_max > 0);
    const opened = linux.pidfd_open(pid, 0);
    if (linux.errno(opened) != .SUCCESS) return error.PidfdOpenFailed;
    const pidfd: posix.fd_t = @intCast(opened);
    assert(pidfd != output);
    defer _ = linux.close(pidfd); // Closing a pidfd has no error to act on.

    var fds = [_]posix.pollfd{
        .{ .fd = output, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = hangup, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = pidfd, .events = posix.POLL.IN, .revents = 0 },
    };
    const started = Io.Clock.awake.now(io);
    // Every pass reads output, which is limited, closes the pipe, or returns. Without a time
    // limit a silent command runs for as long as the person lets it.
    while (true) {
        var wait_ms: i32 = -1;
        if (limits.time_ms_max) |time_ms_max| {
            const elapsed_ms = started.untilNow(io, .awake).toMilliseconds();
            if (elapsed_ms >= time_ms_max) return .timed_out;
            wait_ms = @intCast(time_ms_max - elapsed_ms);
        }
        _ = try posix.poll(&fds, wait_ms);
        // The shell sends nothing after its request, so any event means it hung up.
        if (fds[1].revents != 0) return .stopped;
        if (fds[0].revents & posix.POLL.IN != 0) {
            var buffer: [output_read_bytes_max]u8 = undefined;
            const len = try posix.read(output, &buffer);
            tail.append(buffer[0..len]);
            if (tail.bytes_total > limits.output_bytes_max) return .flooded;
            sink(context, buffer[0..len]) catch |err| {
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

/// Keeps the newest output.
pub const Tail = struct {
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

    pub fn text(self: *const Tail) []const u8 {
        assert(self.bytes_len <= self.buffer.len);
        assert(self.bytes_len <= self.bytes_total);
        return self.buffer[self.bytes_len -| output_bytes_kept..self.bytes_len];
    }
};

/// Command output is arbitrary bytes; this replaces invalid UTF-8 with U+FFFD.
pub fn valid_utf8(arena: Allocator, bytes: []const u8) ![]const u8 {
    const text = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(bytes)});
    assert(std.unicode.utf8ValidateSlice(text));
    return text;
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
