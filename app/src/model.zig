//! One streamed request to an OpenAI-compatible chat completions server.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const tool_name = "run_command";
const system_prompt = @embedFile("prompt.md");
/// Less than the shell's OpenUI source limit, so the shell can hold any answer.
const content_bytes_max = 32 * 1024;
const arguments_bytes_max = 8 * 1024;
const event_bytes_max = 64 * 1024;

const tools = [_]struct {
    type: []const u8 = "function",
    function: struct {
        name: []const u8,
        description: []const u8,
        parameters: struct {
            type: []const u8 = "object",
            properties: struct { reason: Property, command: Property },
            required: []const []const u8,
        },
    },
}{.{ .function = .{
    .name = tool_name,
    .description = "Run a shell command on the device after the person approves it. " ++
        "Returns its output and how it ended.",
    .parameters = .{
        .properties = .{
            .reason = .{ .description = "One short sentence telling the person why." },
            .command = .{ .description = "The command for BusyBox sh." },
        },
        .required = &.{ "reason", "command" },
    },
} }};

const Property = struct { type: []const u8 = "string", description: []const u8 };

pub const Answer = struct {
    content: []const u8,
    call: ?Call,

    pub const Call = struct { id: []const u8, name: []const u8, arguments: []const u8 };
};

const Event = struct {
    choices: []const struct {
        delta: struct {
            content: ?[]const u8 = null,
            tool_calls: ?[]const struct {
                index: u32 = 0,
                id: ?[]const u8 = null,
                function: struct {
                    name: ?[]const u8 = null,
                    arguments: ?[]const u8 = null,
                } = .{},
            } = null,
        } = .{},
    } = &.{},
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
    const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{base_url});
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var request = try client.request(.POST, try std.Uri.parse(url), .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .redirect_behavior = .unhandled,
    });
    defer request.deinit();
    try request.sendBodyComplete(try body(arena, messages));
    var response = try request.receiveHead(&.{});
    if (response.head.status != .ok) {
        std.log.err("the model server returned {d}", .{@backingInt(response.head.status)});
        return error.ModelRefused;
    }

    var content: std.ArrayList(u8) = .empty;
    var arguments: std.ArrayList(u8) = .empty;
    var id: []const u8 = "call";
    var name: ?[]const u8 = null;
    const reader = response.reader(try arena.alloc(u8, event_bytes_max));
    while (try reader.takeDelimiter('\n')) |line| {
        const data = std.mem.cutPrefix(u8, std.mem.trim(u8, line, " \r"), "data:") orelse continue;
        const payload = std.mem.trimStart(u8, data, " ");
        if (std.mem.eql(u8, payload, "[DONE]")) {
            return .{
                .content = content.items,
                .call = if (name) |tool| .{
                    .id = id,
                    .name = tool,
                    .arguments = arguments.items,
                } else null,
            };
        }
        const event = try std.json.parseFromSliceLeaky(Event, arena, payload, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (event.choices.len == 0) continue;
        const delta = event.choices[0].delta;
        if (delta.content) |text| if (text.len > 0) {
            if (content.items.len + text.len > content_bytes_max) return error.AnswerTooLong;
            try content.appendSlice(arena, text);
            try sink(context, text);
        };
        for (delta.tool_calls orelse &.{}) |call| {
            // One command at a time: ignore calls after the first.
            if (call.index != 0) continue;
            if (call.id) |text| id = text;
            if (call.function.name) |text| name = text;
            const text = call.function.arguments orelse continue;
            if (arguments.items.len + text.len > arguments_bytes_max) return error.AnswerTooLong;
            try arguments.appendSlice(arena, text);
        }
    }
    // The connection closed before the answer was complete.
    return error.AnswerCutOff;
}

fn body(arena: Allocator, messages: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.print("{{\"model\":\"default\",\"stream\":true,\"parallel_tool_calls\":false," ++
        "\"max_tokens\":8192,\"tools\":{f},\"messages\":[{{\"role\":\"system\",\"content\":{f}}}", .{
        std.json.fmt(tools, .{}), std.json.fmt(system_prompt, .{}),
    });
    var lines = std.mem.tokenizeScalar(u8, messages, '\n');
    while (lines.next()) |line| try writer.print(",{s}", .{line});
    try writer.writeAll("]}");
    return out.written();
}
