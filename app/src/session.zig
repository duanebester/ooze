//! The saved conversation: one chat message per line, in the JSON the model API takes, so
//! a request is the newest lines joined with commas.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

const path = "/var/lib/ooze/session.jsonl";
/// How much of the conversation the model sees.
const window_bytes_max = 96 * 1024;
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
    len: u64,

    pub fn open(io: Io, arena: Allocator) !Session {
        const file = try Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        var self: Session = .{ .file = file, .len = try file.length(io) };
        // A power cut can leave half a line at the end.
        const tail = try self.readTail(io, arena);
        const whole = if (std.mem.findScalarLast(u8, tail, '\n')) |at| at + 1 else 0;
        self.len -= tail.len - whole;
        try file.setLength(io, self.len);
        return self;
    }

    pub fn append(self: *Session, io: Io, arena: Allocator, message: Message) !void {
        const line = try std.fmt.allocPrint(arena, "{f}\n", .{
            std.json.fmt(message, .{ .emit_null_optional_fields = false }),
        });
        try self.file.writePositionalAll(io, line, self.len);
        self.len += line.len;
        // Flushes the whole filesystem, so files a command wrote also survive a power cut.
        if (linux.errno(linux.syncfs(self.file.handle)) != .SUCCESS) return error.SyncFailed;
    }

    /// The newest lines that fit the window, starting with something the person said.
    pub fn window(self: *const Session, io: Io, arena: Allocator) ![]const u8 {
        var lines = try self.readTail(io, arena);
        if (lines.len < self.len) lines = afterLine(lines);
        while (lines.len > 0 and !std.mem.startsWith(u8, lines, user_line_prefix)) {
            lines = afterLine(lines);
        }
        if (lines.len == 0 and self.len > 0) return error.TaskTooLong;
        return lines;
    }

    /// The messages since the person last asked for something.
    pub fn lastTurn(self: *const Session, io: Io, arena: Allocator) ![]const Message {
        const lines = try self.window(io, arena);
        const start = if (std.mem.findLast(u8, lines, "\n" ++ user_line_prefix)) |at| at + 1 else 0;
        var messages: std.ArrayList(Message) = .empty;
        var rest = std.mem.tokenizeScalar(u8, lines[start..], '\n');
        while (rest.next()) |line| {
            try messages.append(arena, try std.json.parseFromSliceLeaky(Message, arena, line, .{}));
        }
        return messages.items;
    }

    /// The call that ends the log is the one still waiting for approval.
    pub fn pending(self: *const Session, io: Io, arena: Allocator) !?ToolCall {
        const messages = try self.lastTurn(io, arena);
        if (messages.len == 0) return null;
        const calls = messages[messages.len - 1].tool_calls orelse return null;
        return calls[0];
    }

    fn readTail(self: *const Session, io: Io, arena: Allocator) ![]const u8 {
        const buffer = try arena.alloc(u8, @intCast(@min(self.len, window_bytes_max)));
        const len = try self.file.readPositionalAll(io, buffer, self.len - buffer.len);
        return buffer[0..len];
    }
};

fn afterLine(lines: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, lines, '\n') orelse return "";
    return lines[end + 1 ..];
}
