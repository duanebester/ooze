//! Checks the mechanical rules in AGENTS.md that `zig fmt` does not: lines of at most 100
//! columns, and functions of at most 70 lines without their signature.
const std = @import("std");
const assert = std.debug.assert;
const Ast = std.zig.Ast;

const column_count_max: u32 = 100;
const function_line_count_max: u32 = 70;
const file_bytes_max: u32 = 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var problem_count: u32 = 0;
    var dir = try std.Io.Dir.cwd().openDir(init.io, ".", .{ .iterate = true });
    defer dir.close(init.io);

    for ([_][]const u8{ "build.zig", "tidy.zig" }) |path| {
        problem_count += try check_file(init.io, arena, dir, path);
    }
    var sources = try dir.openDir(init.io, "src", .{ .iterate = true });
    defer sources.close(init.io);

    var iterator = sources.iterate();
    while (try iterator.next(init.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        problem_count += try check_file(init.io, arena, sources, entry.name);
    }
    if (problem_count > 0) std.process.exit(1);
}

fn check_file(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    path: []const u8,
) !u32 {
    assert(path.len > 0);
    const bytes = try dir.readFileAlloc(io, path, arena, .limited(file_bytes_max));
    const source = try arena.dupeSentinel(u8, bytes, 0);
    var problem_count: u32 = 0;

    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_number: u32 = 1;
    while (lines.next()) |line| : (line_number += 1) {
        const column_count = try std.unicode.utf8CountCodepoints(line);
        if (column_count <= column_count_max) continue;
        std.log.err("{s}:{d}: {d} columns", .{ path, line_number, column_count });
        problem_count += 1;
    }

    const ast = try Ast.parse(arena, source, .{ .mode = .zig });
    for (0..ast.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        if (ast.nodeTag(node) != .fn_decl) continue;
        const body = ast.nodeData(node).node_and_node[1];
        const first_line = ast.tokenLocation(0, ast.firstToken(body)).line;
        const last_line = ast.tokenLocation(0, ast.lastToken(body)).line;
        assert(first_line <= last_line);
        const line_count = (last_line - first_line) -| 1;
        if (line_count <= function_line_count_max) continue;
        std.log.err("{s}:{d}: function of {d} lines", .{ path, first_line + 1, line_count });
        problem_count += 1;
    }
    return problem_count;
}
