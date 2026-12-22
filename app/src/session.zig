//! The saved conversation: one chat message per line, in the JSON the model API takes, so
//! a request is the newest lines joined with commas.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const linux = std.os.linux;

/// How much of the conversation the model sees.
pub const window_bytes_max: u32 = 96 * 1024;
/// No longer than the window, so the window always reaches back to a whole line. `open`
/// relies on this to find where a line cut short by a power cut began.
const line_bytes_max: u32 = window_bytes_max;
const user_line_prefix = "{\"role\":\"user\"";

pub const Message = struct {
    // First, so `user_line_prefix` matches.
    role: enum { user, assistant, tool },
    content: ?[]const u8 = null,
    tool_calls: ?[]const ToolCall = null,
    tool_call_id: ?[]const u8 = null,
};

pub const ToolCall = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: struct { name: []const u8, arguments: []const u8 },
};

pub const Session = struct {
    file: Io.File,
    bytes_len: u64,

    pub fn open(io: Io, arena: Allocator, dir: Io.Dir, path: []const u8) !Session {
        assert(path.len > 0);
        const file = try dir.createFile(io, path, .{
            .read = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        errdefer file.close(io);

        var self: Session = .{ .file = file, .bytes_len = try file.length(io) };
        // A power cut can leave part of a line at the end.
        const tail = try self.read_tail(io, arena);
        const whole = if (std.mem.findScalarLast(u8, tail, '\n')) |index| index + 1 else 0;
        assert(whole <= tail.len);
        self.bytes_len -= tail.len - whole;
        try file.setLength(io, self.bytes_len);
        return self;
    }

    pub fn append(self: *Session, io: Io, arena: Allocator, message: *const Message) !void {
        if (message.role == .tool) assert(message.tool_call_id != null);
        if (message.role != .assistant) assert(message.content != null);
        if (message.tool_calls) |calls| {
            assert(message.role == .assistant);
            assert(calls.len == 1);
        }
        var writer: Io.Writer = .fixed(try arena.alloc(u8, line_bytes_max));
        writer.print("{f}\n", .{
            std.json.fmt(message.*, .{ .emit_null_optional_fields = false }),
        }) catch |err| switch (err) {
            // A fixed writer fails only when it is full.
            error.WriteFailed => return error.MessageTooLong,
        };
        const line = writer.buffered();
        assert(line[line.len - 1] == '\n');
        assert(std.mem.countScalar(u8, line, '\n') == 1);

        try self.file.writePositionalAll(io, line, self.bytes_len);
        self.bytes_len += line.len;
        // Flushes the whole filesystem, so files a command wrote also survive a power cut.
        if (linux.errno(linux.syncfs(self.file.handle)) != .SUCCESS) return error.SyncFailed;
    }

    /// The newest lines that fit the window, starting with something the person said.
    pub fn window(self: *const Session, io: Io, arena: Allocator) ![]const u8 {
        var lines = try self.read_tail(io, arena);
        if (lines.len < self.bytes_len) lines = after_line(lines);
        // Each pass drops at least one byte.
        while (lines.len > 0) {
            if (std.mem.startsWith(u8, lines, user_line_prefix)) break;
            lines = after_line(lines);
        }
        if (lines.len == 0 and self.bytes_len > 0) return error.TaskTooLong;
        assert(lines.len <= window_bytes_max);
        return lines;
    }

    /// The messages since the person last asked for something.
    pub fn last_turn(self: *const Session, io: Io, arena: Allocator) ![]const Message {
        const lines = try self.window(io, arena);
        const start = if (std.mem.findLast(u8, lines, "\n" ++ user_line_prefix)) |index|
            index + 1
        else
            0;
        const turn = lines[start..];
        const messages = try arena.alloc(Message, std.mem.countScalar(u8, turn, '\n'));
        var iterator = std.mem.tokenizeScalar(u8, turn, '\n');
        for (messages) |*message| {
            const line = iterator.next().?; // Counted above, and no line is empty.
            message.* = try std.json.parseFromSliceLeaky(Message, arena, line, .{});
        }
        assert(iterator.next() == null);
        if (messages.len > 0) assert(messages[0].role == .user);
        return messages;
    }

    /// The call that ends the log is the one still waiting for approval.
    pub fn pending(self: *const Session, io: Io, arena: Allocator) !?ToolCall {
        const last = try self.last_message(io, arena) orelse return null;
        const calls = last.tool_calls orelse return null;
        assert(calls.len == 1);
        return calls[0];
    }

    /// Whether the last request ended without an answer, because the person stopped it, it
    /// failed or the power went out. A call waiting for approval also counts.
    pub fn unanswered(self: *const Session, io: Io, arena: Allocator) !bool {
        const last = try self.last_message(io, arena) orelse return false;
        if (last.role != .assistant) return true;
        return last.tool_calls != null;
    }

    /// Unlike `last_turn`, this works when the turn has outgrown the window, so the person can
    /// still move on to something new.
    fn last_message(self: *const Session, io: Io, arena: Allocator) !?Message {
        const lines = try self.read_tail(io, arena);
        if (lines.len == 0) return null;
        // `append` limits a line to the window, so the last one is always here in full.
        assert(lines[lines.len - 1] == '\n');
        const body = lines[0 .. lines.len - 1];
        const start = if (std.mem.findScalarLast(u8, body, '\n')) |index| index + 1 else 0;
        assert(start < body.len);
        return try std.json.parseFromSliceLeaky(Message, arena, body[start..], .{});
    }

    fn read_tail(self: *const Session, io: Io, arena: Allocator) ![]const u8 {
        const len: u32 = @intCast(@min(self.bytes_len, window_bytes_max));
        const buffer = try arena.alloc(u8, len);
        const read_len = try self.file.readPositionalAll(io, buffer, self.bytes_len - len);
        // Only oozed writes this file, so it cannot have shrunk.
        assert(read_len == len);
        return buffer;
    }
};

fn after_line(lines: []const u8) []const u8 {
    assert(lines.len > 0);
    const end = std.mem.findScalar(u8, lines, '\n') orelse return "";
    assert(end < lines.len);
    return lines[end + 1 ..];
}

const TestSession = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() TestSession {
        return .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator) };
    }

    fn deinit(self: *TestSession) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn open(self: *TestSession) !Session {
        return Session.open(std.testing.io, self.arena.allocator(), self.tmp.dir, "log");
    }
};

const test_call: ToolCall = .{
    .id = "call_1",
    .function = .{ .name = "run_command", .arguments = "{}" },
};

// Goal: only an unanswered call waits for approval, across a restart. Method: reopen the log
// after each message of one turn.
test "a call is pending until something answers it" {
    var context = TestSession.init();
    defer context.deinit();
    const io = std.testing.io;
    const arena = context.arena.allocator();
    const steps = [_]struct { message: Message, pending: bool }{
        .{ .message = .{ .role = .user, .content = "one\ntwo" }, .pending = false },
        .{ .message = .{ .role = .assistant, .tool_calls = &.{test_call} }, .pending = true },
        .{
            .message = .{ .role = .tool, .tool_call_id = "call_1", .content = "ok" },
            .pending = false,
        },
    };
    for (steps, 1..) |step, message_count| {
        {
            var session = try context.open();
            defer session.file.close(io);
            try session.append(io, arena, &step.message);
        }
        var session = try context.open();
        defer session.file.close(io);
        try std.testing.expectEqual(step.pending, try session.pending(io, arena) != null);
        const messages = try session.last_turn(io, arena);
        try std.testing.expectEqual(message_count, messages.len);
        try std.testing.expectEqualStrings("one\ntwo", messages[0].content.?);
    }
}

// Goal: a power cut loses at most the line being written. Method: cut the last of two lines
// at both ends and in the middle, for a short line and for the longest one allowed.
test "a line cut short is dropped and the log stays usable" {
    const io = std.testing.io;
    const overhead = "{\"role\":\"user\",\"content\":\"\"}\n".len;
    for ([_]u32{ 1, line_bytes_max - overhead }) |content_len| {
        for ([_]u32{ 1, 20, @intCast(content_len + overhead - 1) }) |cut_len| {
            var context = TestSession.init();
            defer context.deinit();
            const arena = context.arena.allocator();
            const content = try arena.alloc(u8, content_len);
            @memset(content, 'a');
            {
                var session = try context.open();
                defer session.file.close(io);
                try session.append(io, arena, &.{ .role = .user, .content = "first" });
                const first_len = session.bytes_len;
                try session.append(io, arena, &.{ .role = .user, .content = content });
                try std.testing.expectEqual(content_len + overhead, session.bytes_len - first_len);
                try session.file.setLength(io, session.bytes_len - cut_len);
            }
            var session = try context.open();
            defer session.file.close(io);
            const kept = try session.last_turn(io, arena);
            try std.testing.expectEqualStrings("first", kept[0].content.?);
            try session.append(io, arena, &.{ .role = .user, .content = "next" });
            const next = try session.last_turn(io, arena);
            try std.testing.expectEqualStrings("next", next[0].content.?);
        }
    }
}

// Goal: an oversized message is refused without touching the log. The longest that fits is
// covered above; this is one byte more.
test "a message longer than the window is refused" {
    var context = TestSession.init();
    defer context.deinit();
    const io = std.testing.io;
    const arena = context.arena.allocator();
    var session = try context.open();
    defer session.file.close(io);
    const overhead = "{\"role\":\"user\",\"content\":\"\"}\n".len;
    const content = try arena.alloc(u8, line_bytes_max - overhead + 1);
    @memset(content, 'a');
    try std.testing.expectError(
        error.MessageTooLong,
        session.append(io, arena, &.{ .role = .user, .content = content }),
    );
    try std.testing.expectEqual(0, session.bytes_len);
}

// Goal: the model never sees half a turn. Method: fill more than a window with one turn's
// messages, then ask something new.
test "the window starts at a request, and a turn that outgrows it fails" {
    var context = TestSession.init();
    defer context.deinit();
    const io = std.testing.io;
    const arena = context.arena.allocator();
    var session = try context.open();
    defer session.file.close(io);
    const content = try arena.alloc(u8, window_bytes_max / 2);
    @memset(content, 'a');
    try session.append(io, arena, &.{ .role = .user, .content = "long" });
    for (0..2) |_| {
        try session.append(io, arena, &.{ .role = .assistant, .content = content });
    }
    try std.testing.expectError(error.TaskTooLong, session.window(io, arena));

    try session.append(io, arena, &.{ .role = .user, .content = "new" });
    const window = try session.window(io, arena);
    try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":\"new\"}\n", window);
}
