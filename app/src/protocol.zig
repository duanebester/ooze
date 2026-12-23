//! What oozed and the shell agree on.
//!
//! The shell connects and sends one line: `history`, `ask <text>`, `approve` or `deny`.
//! oozed replies with frames and closes the connection. Closing it from the shell's side
//! stops the model or the running command.
//!
//! A turn ends when the model answers or proposes a command. `approve` and `deny` act on
//! that proposal and start the next turn.
//!
//! The pinned screen has a socket of its own, so it updates while the agent works. `watch`
//! gets the screen and then its values again and again, until the shell closes the
//! connection, or nothing when no screen is pinned. `unpin` removes it.
const std = @import("std");
const assert = std.debug.assert;

pub const socket_path = "/run/ooze/oozed.sock";
pub const pin_socket_path = "/run/ooze/pin.sock";
pub const history_request = "history";
pub const ask_prefix = "ask ";
pub const approve_request = "approve";
pub const deny_request = "deny";
pub const watch_request = "watch";
pub const unpin_request = "unpin";
pub const ask_bytes_max: u32 = 512;
pub const request_bytes_max: u32 = ask_prefix.len + ask_bytes_max + 1;

/// Short enough for the person to read all of what they approve.
pub const command_bytes_max: u32 = 1000;
pub const command_line_count_max: u32 = 12;
/// Two lines on a small screen. oozed cuts a longer reason.
pub const reason_bytes_max: u32 = 160;
/// One answer from the model. The shell must be able to hold it.
pub const reply_bytes_max: u32 = 32 * 1024;
/// A command that prints more than this is stopped, so a runaway loop cannot fill memory.
pub const output_bytes_max: u32 = 1024 * 1024;

/// How often a pinned screen may update.
pub const pin_seconds_min: u32 = 2;
pub const pin_seconds_max: u32 = 3600;
pub const pin_screen_bytes_max: u32 = 8 * 1024;
/// The statement that carries one refresh's values.
pub const pin_data_bytes_max: u32 = 8 * 1024;

comptime {
    // A proposal and its reason each travel in one frame.
    assert(command_bytes_max <= Frame.bytes_max);
    assert(reason_bytes_max <= Frame.bytes_max);
    assert(history_request.len < request_bytes_max);
    assert(approve_request.len < request_bytes_max);
    assert(deny_request.len < request_bytes_max);
    assert(watch_request.len < request_bytes_max);
    assert(unpin_request.len < request_bytes_max);
    assert(pin_seconds_min > 0);
    assert(pin_seconds_min < pin_seconds_max);
}

pub const Frame = struct {
    kind: Kind,
    len: u16,
    /// Zeroed past `len`.
    bytes: [bytes_max]u8,

    pub const bytes_max: u16 = 1024;
    pub const header_bytes: u16 = 3;
    /// Every frame carries at least one byte, and output is by far the largest part of a
    /// turn, so twice its limit leaves ample room for the rest.
    pub const count_turn_max: u32 = 2 * output_bytes_max;

    /// Longer text arrives as several frames of one kind.
    pub const Kind = enum(u8) {
        /// What the person asked.
        request,
        /// A command that was approved or denied, then its output.
        command,
        output,
        /// A command waiting for approval, and the model's reason for it.
        reason,
        proposal,
        /// The model's answer, as it streams.
        reply,
        /// The model's call could not run, so it tries again. Its reply so far is void.
        retry,
        /// Why the turn, or one refresh of the pinned screen, failed.
        failure,
        /// The seconds between refreshes, as decimal text. Before a proposal it means that
        /// approving pins a screen. It also starts each `watch`.
        interval,
        /// A screen was pinned, so the shell should watch it.
        pinned,
        /// The pinned screen's program.
        screen,
        /// The values for it: one statement, which ends with its only line break.
        data,
    };

    pub fn text(self: *const Frame) []const u8 {
        assert(self.len > 0);
        assert(self.len <= bytes_max);
        return self.bytes[0..self.len];
    }

    /// Writes nothing when `bytes` is empty.
    pub fn write(writer: *std.Io.Writer, kind: Kind, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const len = @min(bytes.len - offset, bytes_max);
            assert(len > 0);
            try writer.writeByte(@backingInt(kind));
            try writer.writeInt(u16, @intCast(len), .little);
            try writer.writeAll(bytes[offset..][0..len]);
            offset += len;
        }
        assert(offset == bytes.len);
        try writer.flush();
    }

    /// Returns false when oozed has closed the connection.
    pub fn read(self: *Frame, reader: *std.Io.Reader) !bool {
        const kind = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return false,
            error.ReadFailed => return err,
        };
        self.kind = std.enums.fromInt(Kind, kind) orelse return error.BadFrame;
        self.len = try reader.takeInt(u16, .little);
        if (self.len == 0) return error.BadFrame;
        if (self.len > bytes_max) return error.BadFrame;

        try reader.readSliceAll(self.bytes[0..self.len]);
        @memset(self.bytes[self.len..], 0);
        assert(self.text().len == self.len);
        return true;
    }
};

// Goal: text of any length survives the socket. Method: write each side of the frame size,
// read it back, and count the frames.
test "text round-trips in as few frames as fit it" {
    const source: [2 * Frame.bytes_max + 1]u8 = @splat('x');
    const cases = [_]struct { len: u32, frame_count: u32 }{
        .{ .len = 0, .frame_count = 0 },
        .{ .len = 1, .frame_count = 1 },
        .{ .len = Frame.bytes_max, .frame_count = 1 },
        .{ .len = Frame.bytes_max + 1, .frame_count = 2 },
        .{ .len = source.len, .frame_count = 3 },
    };
    for (cases) |case| {
        var wire: [source.len + 3 * Frame.header_bytes]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&wire);
        try Frame.write(&writer, .output, source[0..case.len]);

        var reader: std.Io.Reader = .fixed(writer.buffered());
        var frame: Frame = undefined;
        var frame_count: u32 = 0;
        var len: u32 = 0;
        while (try frame.read(&reader)) : (frame_count += 1) {
            try std.testing.expectEqual(Frame.Kind.output, frame.kind);
            try std.testing.expect(std.mem.allEqual(u8, frame.text(), 'x'));
            len += frame.len;
        }
        try std.testing.expectEqual(case.frame_count, frame_count);
        try std.testing.expectEqual(case.len, len);
    }
}

// Goal: a broken peer cannot make the reader overrun its buffer or see an empty frame.
test "malformed frames are refused" {
    const cases = [_]struct { wire: []const u8, err: anyerror }{
        .{ .wire = &.{ 0xff, 1, 0, 'x' }, .err = error.BadFrame },
        .{ .wire = &.{ 0, 0, 0 }, .err = error.BadFrame },
        // 1025 bytes, little-endian: one more than fits.
        .{ .wire = &.{ 0, 0x01, 0x04 }, .err = error.BadFrame },
        .{ .wire = &.{ 0, 2, 0, 'x' }, .err = error.EndOfStream },
        .{ .wire = &.{ 0, 2 }, .err = error.EndOfStream },
    };
    for (cases) |case| {
        var reader: std.Io.Reader = .fixed(case.wire);
        var frame: Frame = undefined;
        try std.testing.expectError(case.err, frame.read(&reader));
    }
}
