//! The pinned screen: an OpenUI program, and the approved command that feeds it.
//!
//! The command prints `name=value` lines. Each refresh turns them into one OpenUI statement,
//! `data = {name: value}`, which the shell adds to the end of the program, so the model is
//! not involved. Only the exact command the person approved is ever repeated.
//!
//! Refreshes have their own thread, socket and memory, so the screen keeps updating while
//! the agent works. The saved file is all the two threads share, and it changes by rename.
const std = @import("std");
const command = @import("command.zig");
const protocol = @import("protocol.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Frame = protocol.Frame;
const assert = std.debug.assert;
const linux = std.os.linux;
const posix = std.posix;

const file_name = "pin.json";
const file_name_new = "pin.json.new";
/// The command and screen fit even when every byte needs a six-byte escape.
const file_bytes_max: u32 =
    6 * (protocol.command_bytes_max + protocol.pin_screen_bytes_max) + 1024;
const value_count_max: u32 = 32;
const name_bytes_max: u32 = 32;
/// A longer number loses digits as a float, so it stays text.
const number_bytes_max: u32 = 15;
const request_bytes_max: u32 = 16;

/// Nobody watches each refresh, so unlike other commands this one has a time limit.
pub const limits: command.Limits = .{ .output_bytes_max = 2 * 1024, .time_ms_max = 10_000 };

/// The saved pin, read once per connection.
var pin_memory: [3 * file_bytes_max]u8 = undefined;
/// One refresh: the script, its output as UTF-8, the values and the statement.
var refresh_memory: [64 * 1024]u8 = undefined;

comptime {
    // Every value a refresh reads is in the part of the output that is kept.
    assert(limits.output_bytes_max <= command.output_bytes_kept);
    // The shortest line, `a=`, grows from three bytes to seven, and longer ones grow less.
    assert(3 * limits.output_bytes_max < protocol.pin_data_bytes_max);
    assert(protocol.watch_request.len < request_bytes_max);
    assert(protocol.unpin_request.len < request_bytes_max);
}

pub const Pin = struct {
    command: []const u8,
    seconds: u32,
    screen: []const u8,

    pub fn save(self: *const Pin, io: Io, arena: Allocator, dir: Io.Dir) !void {
        assert(self.command.len > 0);
        assert(self.screen.len > 0);
        assert(self.seconds >= protocol.pin_seconds_min);
        assert(self.seconds <= protocol.pin_seconds_max);
        const json = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(self.*, .{})});
        assert(json.len <= file_bytes_max);

        const file = try dir.createFile(io, file_name_new, .{ .permissions = .fromMode(0o600) });
        {
            defer file.close(io);
            try file.writePositionalAll(io, json, 0);
            try file.sync(io);
        }
        try dir.rename(file_name_new, dir, file_name, io);
        try sync(dir);
    }

    /// Null when nothing is pinned.
    fn load(io: Io, arena: Allocator, dir: Io.Dir) !?Pin {
        const limit: Io.Limit = .limited(file_bytes_max + 1);
        const json = dir.readFileAlloc(io, file_name, arena, limit) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const pin = try std.json.parseFromSliceLeaky(Pin, arena, json, .{});
        // Only `save` writes this file.
        assert(pin.command.len > 0);
        assert(pin.seconds >= protocol.pin_seconds_min);
        return pin;
    }

    fn remove(io: Io, dir: Io.Dir) !void {
        dir.deleteFile(io, file_name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        try sync(dir);
    }

    fn sync(dir: Io.Dir) !void {
        if (linux.errno(linux.syncfs(dir.handle)) != .SUCCESS) return error.SyncFailed;
    }
};

/// Why `output` cannot feed `screen`, in words for the model, or null when it can.
pub fn problem_with(arena: Allocator, screen: []const u8, output: []const u8) !?[]const u8 {
    assert(output.len <= command.output_bytes_kept);
    const values = read_values(arena, output) catch |err| switch (err) {
        error.TooManyValues => return std.fmt.comptimePrint(
            "[not pinned: the command may print at most {d} values]",
            .{value_count_max},
        ),
        else => return err,
    };
    if (values.len == 0) return "[not pinned: the command must print name=value lines]";

    const prefix = "data.";
    var rest = screen;
    // Each pass drops at least the prefix.
    while (std.mem.find(u8, rest, prefix)) |index| {
        const joined = index > 0 and is_name_byte(rest[index - 1]);
        rest = rest[index + prefix.len ..];
        const name = rest[0..name_len(rest)];
        if (joined or name.len == 0) continue;
        for (values) |*value| {
            if (std.mem.eql(u8, value.name, name)) break;
        } else return try std.fmt.allocPrint(
            arena,
            "[not pinned: the screen uses data.{s}, which the command did not print]",
            .{name},
        );
    }
    return null;
}

const Value = struct { name: []const u8, text: []const u8 };

/// The `name=value` lines in `output`. Other lines, such as warnings, are skipped.
fn read_values(arena: Allocator, output: []const u8) ![]const Value {
    const values = try arena.alloc(Value, value_count_max);
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const equals = std.mem.findScalar(u8, line, '=') orelse continue;
        const name = line[0..equals];
        if (name.len == 0 or name.len > name_bytes_max) continue;
        if (name_len(name) != name.len) continue;
        if (count == value_count_max) return error.TooManyValues;
        values[count] = .{ .name = name, .text = std.mem.trim(u8, line[equals + 1 ..], " \t\r") };
        count += 1;
    }
    assert(count <= value_count_max);
    return values[0..count];
}

/// How much of the start of `text` is a name.
fn name_len(text: []const u8) usize {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return 0;
    for (text, 0..) |byte, index| {
        if (!is_name_byte(byte)) return index;
    }
    return text.len;
}

fn is_name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// The statement that gives the screen its values. It ends with its only line break.
fn data_statement(arena: Allocator, output: []const u8) ![]const u8 {
    const values = try read_values(arena, output);
    if (values.len == 0) return error.NoValues;
    var writer: Io.Writer = .fixed(try arena.alloc(u8, protocol.pin_data_bytes_max));
    try writer.writeAll("data = {");
    for (values, 0..) |*value, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.print("{s}: ", .{value.name});
        try write_value(&writer, value.text);
    }
    try writer.writeAll("}\n");
    const statement = writer.buffered();
    assert(std.mem.countScalar(u8, statement, '\n') == 1);
    return statement;
}

/// Output is data, so nothing in it may end the string and become code.
fn write_value(writer: *Io.Writer, text: []const u8) !void {
    if (is_number(text)) return writer.writeAll(text);
    try writer.writeByte('"');
    for (text) |byte| {
        if (byte == '"' or byte == '\\') try writer.writeByte('\\');
        try writer.writeByte(if (std.ascii.isControl(byte)) ' ' else byte);
    }
    try writer.writeByte('"');
}

/// Plain decimals only. A leading zero, as in a time or an identifier, makes it text.
fn is_number(text: []const u8) bool {
    if (text.len > number_bytes_max) return false;
    const digits = std.mem.cutPrefix(u8, text, "-") orelse text;
    const point = std.mem.findScalar(u8, digits, '.');
    const whole = digits[0 .. point orelse digits.len];
    if (whole.len == 0) return false;
    if (whole.len > 1 and whole[0] == '0') return false;
    for (whole) |byte| if (!std.ascii.isDigit(byte)) return false;
    const fraction = digits[(point orelse return true) + 1 ..];
    if (fraction.len == 0) return false;
    for (fraction) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// Runs on its own thread for as long as oozed does, for one connection at a time.
pub fn serve_all(io: Io, server: *Io.net.Server, dir: Io.Dir) void {
    // Each pass serves one connection, which ends when the shell closes it.
    while (true) {
        const stream = server.accept(io) catch |err| {
            // init starts oozed again.
            std.log.err("cannot accept a connection for the pinned screen: {t}", .{err});
            std.process.exit(1);
        };
        defer stream.close(io);
        serve(io, dir, stream) catch |err| {
            std.log.err("the pinned screen failed: {t}", .{err});
        };
    }
}

fn serve(io: Io, dir: Io.Dir, stream: Io.net.Stream) !void {
    var buffer: [request_bytes_max]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    const request = try reader.interface.takeDelimiter('\n') orelse return;
    assert(request.len < request_bytes_max);
    if (std.mem.eql(u8, request, protocol.unpin_request)) return Pin.remove(io, dir);
    if (!std.mem.eql(u8, request, protocol.watch_request)) return error.UnknownRequest;

    var arena: std.heap.FixedBufferAllocator = .init(&pin_memory);
    const pin = try Pin.load(io, arena.allocator(), dir) orelse return;
    var seconds_buffer: [16]u8 = undefined;
    const seconds = try std.fmt.bufPrint(&seconds_buffer, "{d}", .{pin.seconds});
    try send(io, stream, .interval, seconds);
    try send(io, stream, .screen, pin.screen);

    var fds = [_]posix.pollfd{
        .{ .fd = stream.socket.handle, .events = posix.POLL.IN, .revents = 0 },
    };
    // Each pass is one refresh, until the shell closes the connection.
    while (try refresh(io, &pin, stream) == .sent) {
        _ = try posix.poll(&fds, @intCast(pin.seconds * std.time.ms_per_s));
        if (fds[0].revents != 0) return;
    }
}

fn refresh(io: Io, pin: *const Pin, stream: Io.net.Stream) !enum { sent, stopped } {
    assert(pin.command.len > 0);
    var memory: std.heap.FixedBufferAllocator = .init(&refresh_memory);
    const arena = memory.allocator();
    var tail: command.Tail = .{};
    const hangup = stream.socket.handle;
    const ended = try command.run(io, arena, pin.command, &limits, hangup, &tail, {}, ignore);
    if (ended.how == .stopped) return .stopped;
    if (!ended.succeeded()) {
        const status = try ended.describe(arena, &limits, "");
        try send(io, stream, .failure, status);
        return .sent;
    }
    const output = try command.valid_utf8(arena, tail.text());
    if (data_statement(arena, output)) |statement| {
        try send(io, stream, .data, statement);
    } else |err| switch (err) {
        error.NoValues => try send(io, stream, .failure, "[the command printed no values]"),
        error.TooManyValues => try send(io, stream, .failure, "[too many values]"),
        else => return err,
    }
    return .sent;
}

fn ignore(_: void, _: []const u8) anyerror!void {}

fn send(io: Io, stream: Io.net.Stream, kind: Frame.Kind, bytes: []const u8) !void {
    assert(bytes.len > 0);
    var buffer: [Frame.bytes_max + Frame.header_bytes]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try Frame.write(&writer.interface, kind, bytes);
}

// Goal: output reaches the screen as values and never as code. Method: numbers at the edges
// of what counts as one, text that tries to close its string, and lines that are not values.
test "output becomes one data statement" {
    const cases = [_]struct { output: []const u8, statement: []const u8 }{
        .{ .output = "a=1", .statement = "data = {a: 1}\n" },
        .{ .output = "a=-1.50\nb_2=0.5\n", .statement = "data = {a: -1.50, b_2: 0.5}\n" },
        .{ .output = "a=007\nb=1.", .statement = "data = {a: \"007\", b: \"1.\"}\n" },
        .{ .output = "a=.5", .statement = "data = {a: \".5\"}\n" },
        .{ .output = "a=1e9\nb=-", .statement = "data = {a: \"1e9\", b: \"-\"}\n" },
        .{ .output = "a=123456789012345", .statement = "data = {a: 123456789012345}\n" },
        .{ .output = "a=1234567890123456", .statement = "data = {a: \"1234567890123456\"}\n" },
        .{ .output = "a=", .statement = "data = {a: \"\"}\n" },
        .{ .output = "a=x=y\r\n", .statement = "data = {a: \"x=y\"}\n" },
        .{ .output = "a=\"}\\\tb", .statement = "data = {a: \"\\\"}\\\\ b\"}\n" },
        .{ .output = "sh: oops\n=1\n2a=1\na b=1\na=1", .statement = "data = {a: 1}\n" },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const statement = try data_statement(arena.allocator(), case.output);
        try std.testing.expectEqualStrings(case.statement, statement);
    }
}

// Goal: the longest output that is accepted always fits its statement. Method: fill the
// output with each kind of line that grows the most.
test "the largest output fits one statement" {
    for ([_][]const u8{ "a=\"", "a=\x01\"\\", "a=\xff" }) |start| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var output: [limits.output_bytes_max]u8 = undefined;
        for (&output, 0..) |*byte, index| {
            byte.* = if (index < start.len) start[index] else start[start.len - 1];
        }
        const text = try command.valid_utf8(arena.allocator(), &output);
        const statement = try data_statement(arena.allocator(), text);
        try std.testing.expect(statement.len <= protocol.pin_data_bytes_max);
    }
}

// Goal: a screen is pinned only when its command feeds it. Method: names that are missing,
// that only look like uses, and one value past the limit.
test "a screen that uses a value its command does not print is refused" {
    const full: [value_count_max][4]u8 = @splat("a=1\n".*);
    const over: [value_count_max + 1][4]u8 = @splat("a=1\n".*);
    const cases = [_]struct { screen: []const u8, output: []const u8, ok: bool }{
        .{ .screen = "root = Stack([Metric(\"A\", data.a)])", .output = "a=1", .ok = true },
        .{ .screen = "root = Stack([Metric(\"A\", data.ab)])", .output = "a=1", .ok = false },
        .{ .screen = "x = data.a + data.b", .output = "a=1", .ok = false },
        .{ .screen = "x = Text(\"No data.\")", .output = "a=1", .ok = true },
        .{ .screen = "x = mydata.b", .output = "a=1", .ok = true },
        .{ .screen = "x = 1", .output = "free 12", .ok = false },
        .{ .screen = "x = 1", .output = std.mem.asBytes(&full), .ok = true },
        .{ .screen = "x = 1", .output = std.mem.asBytes(&over), .ok = false },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const problem = try problem_with(arena.allocator(), case.screen, case.output);
        try std.testing.expectEqual(case.ok, problem == null);
    }
}

// Goal: a pin survives a restart, a new one replaces it, and unpinning is final.
test "a pin is saved, replaced and removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(null, try Pin.load(io, arena, tmp.dir));

    const longest: [protocol.pin_screen_bytes_max]u8 = @splat(1);
    for ([_]Pin{
        .{ .command = "echo a=1", .seconds = 5, .screen = &longest },
        .{ .command = "echo \"a=2\"", .seconds = 60, .screen = "root = 1\n" },
    }) |pin| {
        try pin.save(io, arena, tmp.dir);
        const loaded = (try Pin.load(io, arena, tmp.dir)).?;
        try std.testing.expectEqualStrings(pin.command, loaded.command);
        try std.testing.expectEqualStrings(pin.screen, loaded.screen);
        try std.testing.expectEqual(pin.seconds, loaded.seconds);
    }
    for (0..2) |_| try Pin.remove(io, tmp.dir);
    try std.testing.expectEqual(null, try Pin.load(io, arena, tmp.dir));
}
