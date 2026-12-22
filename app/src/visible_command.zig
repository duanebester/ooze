//! How the approval panel spells a command.
const std = @import("std");
const assert = std.debug.assert;

/// Shows exactly what will run. Bytes that could look like something else, such as a tab or
/// a Cyrillic letter, are spelled out. Gooey clips a word wider than its box, so long words
/// are broken with an arrow, which a command cannot contain because it is not ASCII.
pub const VisibleCommand = struct {
    bytes: []const u8,

    /// This many of the widest letter fit on an 800-pixel screen.
    const word_bytes_max: u32 = 32;

    pub fn format(self: VisibleCommand, writer: *std.Io.Writer) !void {
        // An escape must fit on a line, or breaking the line would not help.
        comptime assert("\\x00".len <= word_bytes_max);
        var word_bytes: u32 = 0;
        for (self.bytes) |byte| {
            const plain = byte == '\n' or std.ascii.isPrint(byte);
            const shown_bytes: u32 = if (plain) 1 else "\\x00".len;
            if (byte == ' ' or byte == '\n') {
                word_bytes = 0;
            } else {
                if (word_bytes + shown_bytes > word_bytes_max) {
                    try writer.writeAll("\u{21a9}\n");
                    word_bytes = 0;
                }
                word_bytes += shown_bytes;
            }
            assert(word_bytes <= word_bytes_max);
            if (plain) try writer.writeByte(byte) else try writer.print("\\x{x:0>2}", .{byte});
        }
    }
};

test "a command cannot hide what it runs" {
    const word: [VisibleCommand.word_bytes_max]u8 = @splat('w');
    const cases = [_]struct { bytes: []const u8, shown: []const u8 }{
        .{ .bytes = "", .shown = "" },
        .{ .bytes = "ls -la\nid", .shown = "ls -la\nid" },
        .{ .bytes = "a\tb\r\x1b\x7f", .shown = "a\\x09b\\x0d\\x1b\\x7f" },
        // Cyrillic "а" looks like Latin "a".
        .{ .bytes = "c\u{430}t", .shown = "c\\xd0\\xb0t" },
        .{ .bytes = &word, .shown = &word },
        .{ .bytes = word ++ "w", .shown = word ++ "\u{21a9}\nw" },
        .{ .bytes = word ++ " w", .shown = word ++ " w" },
        // An escape is never split across lines.
        .{ .bytes = word[0..29] ++ "\t", .shown = word[0..29] ++ "\u{21a9}\n\\x09" },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const shown = try std.fmt.bufPrint(&buffer, "{f}", .{
            VisibleCommand{ .bytes = case.bytes },
        });
        try std.testing.expectEqualStrings(case.shown, shown);
    }
}
