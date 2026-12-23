//! One streamed request to an OpenAI-compatible chat completions server.
const std = @import("std");
const protocol = @import("protocol.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const run_tool_name = "run_command";
pub const pin_tool_name = "pin_screen";
const system_prompt = @embedFile("prompt.md");
const answer_tokens_max: u32 = 8192;
const arguments_bytes_max: u32 = 32 * 1024;
const id_bytes_max: u32 = 128;
const name_bytes_max: u32 = 128;
/// One line of the stream.
const event_bytes_max: u32 = 64 * 1024;
/// A parsed event: its strings, which are no longer than the line, and its lists.
const event_memory_bytes_max: u32 = 2 * event_bytes_max;
/// Servers send about one event per token, and blank lines and keep-alives between them.
const line_count_max: u32 = 16 * answer_tokens_max;
/// Everything in a request except the conversation. The prompt and tools are fixed, so a
/// test checks this.
const body_overhead_bytes_max: u32 = 16 * 1024;

comptime {
    assert(run_tool_name.len <= name_bytes_max);
    assert(pin_tool_name.len <= name_bytes_max);
    // A command of the longest size fits its JSON even when every byte needs an escape.
    assert(protocol.command_bytes_max * "\\u0000".len <= arguments_bytes_max);
    // One event can carry a whole answer.
    assert(protocol.reply_bytes_max < event_bytes_max);
}

const tools = [_]struct {
    type: []const u8 = "function",
    function: struct {
        name: []const u8,
        description: []const u8,
        parameters: struct {
            type: []const u8 = "object",
            properties: struct {
                reason: Property,
                command: Property,
                seconds: ?Property = null,
                screen: ?Property = null,
            },
            required: []const []const u8,
        },
    },
}{ .{ .function = .{
    .name = run_tool_name,
    .description = "Run a shell command on the device after the person approves it. " ++
        "Returns its output and how it ended.",
    .parameters = .{
        .properties = .{
            .reason = .{ .description = "One short sentence telling the person why." },
            .command = .{ .description = "The command for BusyBox sh." },
        },
        .required = &.{ "reason", "command" },
    },
} }, .{ .function = .{
    .name = pin_tool_name,
    .description = "Pin a live screen after the person approves it. Ooze repeats the command " ++
        "and updates the screen with the values it prints. It replaces the pinned screen.",
    .parameters = .{
        .properties = .{
            .reason = .{ .description = "One short sentence telling the person why." },
            .command = .{ .description = "A command that prints one name=value per line." },
            .seconds = .{
                .type = "integer",
                .description = std.fmt.comptimePrint("Seconds between updates, {d} to {d}.", .{
                    protocol.pin_seconds_min, protocol.pin_seconds_max,
                }),
            },
            .screen = .{ .description = "The OpenUI Lang program. Values are data.name." },
        },
        .required = &.{ "reason", "command", "seconds", "screen" },
    },
} } };

const Property = struct { type: []const u8 = "string", description: []const u8 };

pub const Answer = struct {
    content: []const u8,
    call: ?Call,

    pub const Call = struct { id: []const u8, name: []const u8, arguments: []const u8 };
};

const Event = struct {
    choices: []const struct { delta: Delta = .{} } = &.{},

    const Delta = struct {
        content: ?[]const u8 = null,
        tool_calls: ?[]const CallDelta = null,
    };

    const CallDelta = struct {
        index: u32 = 0,
        id: ?[]const u8 = null,
        function: struct {
            name: ?[]const u8 = null,
            arguments: ?[]const u8 = null,
        } = .{},
    };
};

/// Sends the conversation and copies the answer to `sink` as it streams. `messages` holds
/// one JSON message per line.
pub fn ask(
    io: Io,
    arena: Allocator,
    base_url: []const u8,
    messages: []const u8,
    context: anytype,
    comptime sink: fn (@TypeOf(context), []const u8) anyerror!void,
) anyerror!Answer {
    assert(base_url.len > 0);
    assert(messages.len > 0);
    const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{base_url});
    const uri = try std.Uri.parse(url);

    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();

    var request = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .redirect_behavior = .unhandled,
    });
    defer request.deinit();

    try request.sendBodyComplete(try encode_body(arena, messages));
    var response = try request.receiveHead(&.{});
    if (response.head.status != .ok) {
        std.log.err("the model server returned {d}", .{@backingInt(response.head.status)});
        return error.ModelRefused;
    }
    const reader = response.reader(try arena.alloc(u8, event_bytes_max));
    return read_answer(arena, reader, context, sink);
}

fn encode_body(arena: Allocator, messages: []const u8) ![]u8 {
    assert(messages[messages.len - 1] == '\n');
    var writer: Io.Writer = .fixed(
        try arena.alloc(u8, messages.len + body_overhead_bytes_max),
    );
    try writer.print("{{\"model\":\"default\",\"stream\":true,\"parallel_tool_calls\":false," ++
        "\"max_tokens\":{d},\"tools\":{f},\"messages\":[{{\"role\":\"system\",\"content\":{f}}}", .{
        answer_tokens_max,
        std.json.fmt(tools, .{ .emit_null_optional_fields = false }),
        std.json.fmt(system_prompt, .{}),
    });
    var lines = std.mem.tokenizeScalar(u8, messages, '\n');
    while (lines.next()) |line| try writer.print(",{s}", .{line});
    try writer.writeAll("]}");
    const body = writer.buffered();
    assert(body.len > messages.len);
    assert(body[0] == '{');
    return body;
}

fn read_answer(
    arena: Allocator,
    reader: *Io.Reader,
    context: anytype,
    comptime sink: fn (@TypeOf(context), []const u8) anyerror!void,
) anyerror!Answer {
    // A line longer than the reader's buffer fails, so the buffer sets the limit on an event.
    assert(reader.buffer.len > 0);
    var partial = try PartialAnswer.init(arena);
    var event_memory: std.heap.FixedBufferAllocator = .init(
        try arena.alloc(u8, event_memory_bytes_max),
    );
    for (0..line_count_max) |_| {
        // The connection closing before `[DONE]` means the answer is incomplete.
        const line = try reader.takeDelimiter('\n') orelse return error.AnswerCutOff;
        const payload = event_payload(line) orelse continue;
        if (std.mem.eql(u8, payload, "[DONE]")) return partial.finish();

        event_memory.reset();
        const event = try std.json.parseFromSliceLeaky(
            Event,
            event_memory.allocator(),
            payload,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        );
        if (event.choices.len == 0) continue;
        const delta = event.choices[0].delta;
        if (delta.content) |text| {
            if (text.len > 0) {
                try append_bounded(&partial.content, text);
                try sink(context, text);
            }
        }
        for (delta.tool_calls orelse &.{}) |*call| try partial.append_call(call);
    }
    return error.AnswerTooLong;
}

/// The data of a server-sent event line, or null for any other line.
fn event_payload(line: []const u8) ?[]const u8 {
    const prefix = "data:";
    const trimmed = std.mem.trim(u8, line, " \r");
    const data = std.mem.cutPrefix(u8, trimmed, prefix) orelse return null;
    const payload = std.mem.trimStart(u8, data, " ");
    assert(payload.len + prefix.len <= line.len);
    return payload;
}

/// The answer so far, in buffers reserved before the stream starts.
const PartialAnswer = struct {
    content: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),

    fn init(arena: Allocator) !PartialAnswer {
        return .{
            .content = try .initCapacity(arena, protocol.reply_bytes_max),
            .arguments = try .initCapacity(arena, arguments_bytes_max),
            .id = try .initCapacity(arena, id_bytes_max),
            .name = try .initCapacity(arena, name_bytes_max),
        };
    }

    fn append_call(self: *PartialAnswer, call: *const Event.CallDelta) !void {
        // One command at a time: ignore calls after the first.
        if (call.index != 0) return;
        assert(self.id.capacity >= id_bytes_max);
        assert(self.name.capacity >= name_bytes_max);
        if (call.id) |text| {
            self.id.clearRetainingCapacity();
            try append_bounded(&self.id, text);
        }
        if (call.function.name) |text| {
            self.name.clearRetainingCapacity();
            try append_bounded(&self.name, text);
        }
        if (call.function.arguments) |text| try append_bounded(&self.arguments, text);
    }

    fn finish(self: *const PartialAnswer) Answer {
        assert(self.content.items.len <= protocol.reply_bytes_max);
        assert(self.arguments.items.len <= arguments_bytes_max);
        if (self.name.items.len == 0) return .{ .content = self.content.items, .call = null };
        return .{ .content = self.content.items, .call = .{
            .id = if (self.id.items.len > 0) self.id.items else "call",
            .name = self.name.items,
            .arguments = self.arguments.items,
        } };
    }
};

fn append_bounded(list: *std.ArrayList(u8), text: []const u8) error{AnswerTooLong}!void {
    assert(list.capacity > 0);
    assert(list.items.len <= list.capacity);
    if (text.len > list.capacity - list.items.len) return error.AnswerTooLong;
    list.appendSliceAssumeCapacity(text);
    assert(std.mem.endsWith(u8, list.items, text));
}

const TestSink = struct {
    bytes_len: usize = 0,

    fn write(self: *TestSink, bytes: []const u8) anyerror!void {
        self.bytes_len += bytes.len;
    }
};

// Goal: pieces of a call join up, and everything that is not data is skipped. The stream
// mixes line endings, a keep-alive, an event without choices, and a second call.
test "a streamed call is assembled from its pieces" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var reader: Io.Reader = .fixed(
        \\: keep-alive
        \\
        \\data: {"choices":[]}
        \\data:{"choices":[{"delta":{"content":"Hi"}}]}
    ++ "\r\n" ++
        \\data: {"choices":[{"delta":{"tool_calls":[{"id":"a"}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"function":{"name":"run_command"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"{\"x\":"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"no"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"1}"}}]}}]}
        \\data: [DONE]
        \\
    );
    var sink: TestSink = .{};
    const answer = try read_answer(arena.allocator(), &reader, &sink, TestSink.write);
    try std.testing.expectEqualStrings("Hi", answer.content);
    try std.testing.expectEqual(2, sink.bytes_len);
    try std.testing.expectEqualStrings("a", answer.call.?.id);
    try std.testing.expectEqualStrings("run_command", answer.call.?.name);
    try std.testing.expectEqualStrings("{\"x\":1}", answer.call.?.arguments);
}

test "a stream that ends early is an error, not a short answer" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var reader: Io.Reader = .fixed("data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n");
    var sink: TestSink = .{};
    try std.testing.expectError(
        error.AnswerCutOff,
        read_answer(arena.allocator(), &reader, &sink, TestSink.write),
    );
}

// Goal: an answer may fill its buffer exactly, and one byte more is refused before the
// shell sees it.
test "an answer fills its limit exactly and no further" {
    const text: [protocol.reply_bytes_max]u8 = @splat('a');
    const full = "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ text ++ "\"}}]}\n";
    const over = "data: {\"choices\":[{\"delta\":{\"content\":\"b\"}}]}\n";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var reader: Io.Reader = .fixed(full ++ "data: [DONE]\n");
    var sink: TestSink = .{};
    const answer = try read_answer(arena.allocator(), &reader, &sink, TestSink.write);
    try std.testing.expectEqual(protocol.reply_bytes_max, answer.content.len);

    reader = .fixed(full ++ over ++ "data: [DONE]\n");
    sink = .{};
    try std.testing.expectError(
        error.AnswerTooLong,
        read_answer(arena.allocator(), &reader, &sink, TestSink.write),
    );
    try std.testing.expectEqual(protocol.reply_bytes_max, sink.bytes_len);
}

test "a request is valid JSON with the prompt before the conversation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lines = "{\"role\":\"user\",\"content\":\"a\"}\n{\"role\":\"user\",\"content\":\"b\"}\n";
    const body = try encode_body(arena.allocator(), lines);
    const Body = struct { messages: []const struct { role: []const u8, content: []const u8 } };
    const parsed = try std.json.parseFromSliceLeaky(Body, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
    });
    try std.testing.expectEqual(3, parsed.messages.len);
    try std.testing.expectEqualStrings(system_prompt, parsed.messages[0].content);
    try std.testing.expectEqualStrings("b", parsed.messages[2].content);
}
