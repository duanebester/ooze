//! What oozed and the shell agree on.
//!
//! The shell connects and sends one line: `history`, `ask <text>`, `approve` or `deny`.
//! oozed replies with frames and closes the connection. Closing it from the shell's side
//! stops the model or the running command.
//!
//! A turn ends when the model answers or proposes a command. `approve` and `deny` act on
//! that proposal and start the next turn.
const std = @import("std");

pub const socket_path = "/run/ooze/oozed.sock";
pub const history_request = "history";
pub const ask_prefix = "ask ";
pub const approve_request = "approve";
pub const deny_request = "deny";
pub const ask_bytes_max = 512;
pub const request_bytes_max = ask_prefix.len + ask_bytes_max + 1;

/// Short enough for the person to read all of what they approve.
pub const command_bytes_max = 1000;
pub const command_lines_max = 12;
/// Two lines on a small screen. oozed cuts a longer reason.
pub const reason_bytes_max = 160;

pub const Frame = struct {
    kind: Kind,
    len: u16,
    bytes: [bytes_max]u8,

    pub const bytes_max = 1024;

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
        /// Why the turn failed.
        failure,
    };

    pub fn text(self: *const Frame) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn write(writer: *std.Io.Writer, kind: Kind, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const len = @min(rest.len, bytes_max);
            try writer.writeByte(@backingInt(kind));
            try writer.writeInt(u16, @intCast(len), .little);
            try writer.writeAll(rest[0..len]);
            rest = rest[len..];
        }
        try writer.flush();
    }

    /// Returns null when oozed has closed the connection.
    pub fn read(reader: *std.Io.Reader) !?Frame {
        const kind = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
        var frame: Frame = .{
            .kind = std.enums.fromInt(Kind, kind) orelse return error.BadFrame,
            .len = try reader.takeInt(u16, .little),
            .bytes = @splat(0),
        };
        if (frame.len > bytes_max) return error.BadFrame;
        try reader.readSliceAll(frame.bytes[0..frame.len]);
        return frame;
    }
};
