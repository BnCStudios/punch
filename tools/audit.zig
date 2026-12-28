//! Reads the repository for two steps of `build.zig`:
//!
//!     audit map <root> [<step> <description>]...    prints what is where
//!     audit boundaries <root>                       fails when a file is missing or private

const std = @import("std");
const Dir = std.Io.Dir;
const Io = std.Io;

const required_files = [_][]const u8{ "LICENSE", "SECURITY.md", ".gitattributes" };
const private_name = ".ouroboros";
/// Not a part of the repository, so the map leaves them out.
const skipped_names = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg" };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.MissingArgument;
    var root = try Dir.cwd().openDir(init.io, args[2], .{ .iterate = true });
    defer root.close(init.io);

    var text: Io.Writer.Allocating = .init(arena);
    const is_map = std.mem.eql(u8, args[1], "map");
    if (!is_map and !std.mem.eql(u8, args[1], "boundaries")) return error.UnknownCommand;
    const problems = if (is_map)
        try writeMap(arena, init.io, root, args[3..], &text.writer)
    else
        try writeBoundaries(arena, init.io, root, private_name, &text.writer);
    const file: Io.File = if (problems == 0) .stdout() else .stderr();
    try file.writeStreamingAll(init.io, text.written());
    return @intFromBool(problems > 0);
}

/// `private` is the name of a file or directory that may be nowhere in `root`,
/// not even where the map does not look.
fn writeBoundaries(arena: std.mem.Allocator, io: Io, root: Dir, private: []const u8, out: *Io.Writer) !usize {
    var problems: usize = 0;
    for (required_files) |name| {
        const problem = if (root.statFile(io, name, .{})) |stat|
            if (stat.kind != .file) "not a file" else if (stat.size == 0) "empty" else continue
        else |err| switch (err) {
            error.FileNotFound => "missing",
            else => return err,
        };
        try out.print("audit-boundaries: {s}: {s}\n", .{ name, problem });
        problems += 1;
    }
    for (try pathsIn(arena, io, root, &.{})) |path| {
        if (!std.mem.eql(u8, std.fs.path.basenamePosix(path), private)) continue;
        try out.print("audit-boundaries: {s}: must not be in the repository\n", .{path});
        problems += 1;
    }
    if (problems == 0) try out.writeAll("audit-boundaries: ok\n");
    return problems;
}

fn writeMap(arena: std.mem.Allocator, io: Io, root: Dir, steps: []const [:0]const u8, out: *Io.Writer) !usize {
    const paths = try pathsIn(arena, io, root, &skipped_names);
    const public = try publicImportsOf(arena, try read(arena, io, root, "src/root.zig"));

    try out.writeAll("Modules (* is public in src/root.zig)\n");
    for (paths) |path| {
        if (!std.mem.startsWith(u8, path, "src/") or !std.mem.endsWith(u8, path, ".zig")) continue;
        const name = path["src/".len..];
        if (std.mem.eql(u8, name, "root.zig")) continue;
        const is_public = for (public) |import| {
            if (std.mem.eql(u8, import, name)) break true;
        } else false;
        try out.print("  {s} {s}", .{ if (is_public) "*" else " ", path });
        for (try importsOf(arena, try read(arena, io, root, path)), 0..) |import, i| {
            try out.print("{s}{s}", .{ if (i == 0) " -> " else ", ", import });
        }
        try out.writeAll("\n");
    }

    try out.writeAll("\nBuild steps\n");
    var i: usize = 0;
    while (i + 1 < steps.len) : (i += 2) try out.print("  zig build {s}\n      {s}\n", .{ steps[i], steps[i + 1] });

    try out.writeAll("\nEntrypoints\n  src/root.zig: module punch\n");
    for (paths) |path| {
        if (std.mem.startsWith(u8, path, "src/") or !std.mem.endsWith(u8, path, ".zig")) continue;
        const source = try read(arena, io, root, path);
        const kinds = [_][2][]const u8{
            .{ "pub fn build(", "build script" }, .{ "pub fn main(", "program" },
            .{ "export fn ", "exports" },         .{ "test \"", "tests" },
        };
        var count: usize = 0;
        for (kinds) |kind| {
            var lines = std.mem.splitScalar(u8, source, '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, kind[0])) continue;
                if (count == 0) try out.print("  {s}: ", .{path});
                try out.print("{s}{s}", .{ if (count == 0) "" else ", ", kind[1] });
                count += 1;
                break;
            }
        }
        if (count > 0) try out.writeAll("\n");
    }
    return 0;
}

/// The Zig files that `source` imports anywhere, each one once, in the order of
/// their first import.
fn importsOf(arena: std.mem.Allocator, source: [:0]const u8) ![]const []const u8 {
    var imports: std.ArrayList([]const u8) = .empty;
    // Tokens, so that comments and strings do not count.
    var tokens: std.zig.Tokenizer = .init(source);
    var before: [2]std.zig.Token.Tag = .{ .invalid, .invalid };
    var is_import = false;
    outer: while (true) {
        const token = tokens.next();
        const text = source[token.loc.start..token.loc.end];
        defer before = .{ before[1], token.tag };
        switch (token.tag) {
            .eof => return imports.items,
            .builtin => is_import = std.mem.eql(u8, text, "@import"),
            .string_literal => {
                if (!is_import or before[0] != .builtin or before[1] != .l_paren) continue;
                const name = try std.zig.string_literal.parseAlloc(arena, text);
                if (!std.mem.endsWith(u8, name, ".zig")) continue;
                for (imports.items) |import| if (std.mem.eql(u8, import, name)) continue :outer;
                try imports.append(arena, name);
            },
            else => {},
        }
    }
}

/// The Zig files that the public constants of `source` import.
fn publicImportsOf(arena: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    var imports: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "pub const ")) continue;
        const opening = "= @import(\"";
        const at = (std.mem.find(u8, line, opening) orelse continue) + opening.len;
        const end = std.mem.findScalarPos(u8, line, at, '"') orelse continue;
        if (std.mem.endsWith(u8, line[at..end], ".zig")) try imports.append(arena, line[at..end]);
    }
    return imports.items;
}

fn read(arena: std.mem.Allocator, io: Io, root: Dir, path: []const u8) ![:0]const u8 {
    return root.readFileAllocOptions(io, path, arena, .limited(4 * 1024 * 1024), .of(u8), 0);
}

/// Every file and directory, sorted, with `/` between names. Those with a name
/// in `skipped` are left out, with all that is in them.
fn pathsIn(arena: std.mem.Allocator, io: Io, root: Dir, skipped: []const []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try root.walkSelectively(arena);
    defer walker.deinit();
    outer: while (try walker.next(io)) |entry| {
        for (skipped) |name| if (std.mem.eql(u8, entry.basename, name)) continue :outer;
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try paths.append(arena, path);
        if (entry.kind == .directory) walker.enter(io, entry) catch |err| switch (err) {
            // Another build may remove directories of the cache meanwhile.
            error.FileNotFound => {},
            else => return err,
        };
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return paths.items;
}

const testing = std.testing;

test "audit: finds imports in expressions, and public ones apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        \\const std = @import("std");
        \\pub const a = @import("a.zig");
        \\const b = @import("b.zig").b;
        \\// @import("comment.zig")
        \\const text = "@import(\"string.zig\")";
        \\const embedded = @embedFile("embedded.zig");
        \\fn f() void {
        \\    g(&[_]@import("c.zig").C{}, @import("a.zig"));
        \\    _ = @import(
        \\        "d.zig",
        \\    );
        \\}
    ;
    const imports = try importsOf(arena.allocator(), source);
    try testing.expectEqual(4, imports.len);
    for ([_][]const u8{ "a.zig", "b.zig", "c.zig", "d.zig" }, imports) |expected, import| {
        try testing.expectEqualStrings(expected, import);
    }
    const public = try publicImportsOf(arena.allocator(), source);
    try testing.expectEqual(1, public.len);
    try testing.expectEqualStrings("a.zig", public[0]);
}

test "audit: boundaries finds private files where the map does not look" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const io = testing.io;
    // Not `private_name`, as this directory is in the cache of the repository.
    const private = ".private";
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (required_files) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });

    var text: Io.Writer.Allocating = .init(arena.allocator());
    try testing.expectEqual(0, try writeBoundaries(arena.allocator(), io, tmp.dir, private, &text.writer));
    for (skipped_names) |name| {
        try tmp.dir.createDirPath(io, try std.fs.path.join(arena.allocator(), &.{ name, "deep", private }));
    }
    try testing.expectEqual(skipped_names.len, try writeBoundaries(arena.allocator(), io, tmp.dir, private, &text.writer));
    try testing.expectEqual(required_files.len, (try pathsIn(arena.allocator(), io, tmp.dir, &skipped_names)).len);
}
