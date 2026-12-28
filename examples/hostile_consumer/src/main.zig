//! Treats punch badly: texts that try to break the output, buffers that are too
//! small, and garbage. Any wrong result is an error, so the exit code is the
//! result of the test.

const std = @import("std");
const punch = @import("punch");
const projection = punch.projection;
const Registry = punch.registry.Registry;

const ROUNDS = 1_000;
const formats = [_]projection.Format{ .agents_md, .llms_txt };

/// Every description has all that could end a line, cell, span, or comment.
const nasty = "\xff\xc3 " ++ nasty_utf8;
/// A manifest is JSON, so only this one can be in it.
const nasty_utf8 = "# a|b\\| `demo list` ```\n\n## x\r\n<!-- <b> --nope --> [a](b) \x00\x1b[31m\x7f \u{2028}\u{202E}| --- |\n\n    demo list\n~~~";
/// The same, and it cites what does not exist.
const stale = nasty ++ "\n~~~\n<!-- `demo nope` --nope ";

const demo: Registry = .{
    .name = "demo",
    .description = nasty,
    .commands = &.{
        .{ .name = "demo.add", .path = "add", .description = nasty, .capabilities = null, .flags = &.{
            .{ .name = "url", .description = nasty, .type = "a|b", .default = nasty, .required = false, .repeatable = true },
        } },
        .{ .name = "demo.list", .path = "list", .description = "List all", .capabilities = &.{.read_only}, .flags = &.{} },
        // Names like these cannot come from a type.
        .{ .name = stale, .path = stale, .description = null, .capabilities = &.{}, .flags = &.{
            .{ .name = stale, .description = null, .type = stale, .default = null, .required = true, .repeatable = false },
        } },
    },
    .tools = &.{.{ .name = stale, .description = nasty, .capabilities = null, .operations = &.{
        .{ .name = stale, .description = nasty, .capabilities = null },
    } }},
    .exit_codes = &.{.{ .code = 0, .description = nasty }},
    .error_codes = &.{},
};

const Command = union(enum) {
    add: struct {
        url: []const []const u8,
        level: enum { low, high } = .low,

        pub const descriptions = .{ .url = nasty_utf8, .level = nasty_utf8 };
    },
    list,

    pub const descriptions = .{ .add = nasty_utf8, .list = nasty_utf8 };
    pub const capabilities = .{ .add = .{ .network, .mutating } };
};

const Operation = union(enum) {
    put: struct { name: []const u8 },

    pub const descriptions = .{ .put = nasty_utf8 };
};

const program: punch.registry.Program = .{
    .name = "demo",
    .description = nasty_utf8,
    .Command = Command,
    .tools = &.{.{ .name = "items", .description = nasty_utf8, .Input = struct { ops: []const Operation } }},
    .exit_codes = &.{.{ .code = 255, .description = nasty_utf8 }},
};

pub fn main() !void {
    try manifest();
    for (formats) |format| {
        for ([_]Registry{ demo, comptime punch.registry.of(program) }) |registry| {
            var buffer: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
            const text = try projection.write(registry, .{ .format = format }, &buffer);
            try structure(registry, format, text);
            try sizes(registry, format, text);
            try documents(registry, format, text);
            try garbage(registry, format, text);
        }
        try staleDescription(format);
    }
}

fn manifest() !void {
    const text = comptime punch.manifest.json(program);
    // Its strings have no byte that could end the line.
    try expect(text[text.len - 1] == '\n');
    for (text[0 .. text.len - 1]) |byte| try expect(byte >= ' ');
    var memory: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const value = try std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), text, .{});
    try expect(std.mem.eql(u8, value.object.get("description").?.string, nasty_utf8));

    // The flag counts only alone, and its text needs no buffer.
    const flag = punch.manifest.FLAG;
    var buffer: [punch.cli.MAX_USAGE_BYTES]u8 = undefined;
    switch (punch.manifest.start(program, &.{flag}, &.{})) {
        .run => return error.HostileCallPassed,
        .exit => |exit| try expect(exit.code == 0 and std.mem.eql(u8, exit.text, text)),
    }
    const too_many: [punch.cli.MAX_ARGS + 1][:0]const u8 = @splat(flag);
    for ([_][]const [:0]const u8{
        &.{},                 &too_many,            &.{ flag, flag }, &.{ flag, "list" }, &.{ "list", flag },
        &.{ flag, "--help" }, &.{flag ++ "=true"},  &.{flag ++ " "},  &.{"--agent"},      &.{"\xff\x01"},
        &.{""},               &.{ "add", "--url" },
    }) |args| for ([_][]u8{ &.{}, buffer[0..1], &buffer }) |out| {
        switch (punch.manifest.start(program, args, out)) {
            .run => return error.HostileCallPassed,
            .exit => |exit| try expect(exit.code == 2 and exit.text.len <= out.len),
        }
    };
}

fn structure(registry: Registry, format: projection.Format, text: []const u8) !void {
    try expect(std.unicode.utf8ValidateSlice(text));
    try expect(text[text.len - 1] == '\n' and text[text.len - 2] != '\n');
    for (text) |byte| try expect(byte == '\n' or !std.ascii.isControl(byte));
    try expect(projection.checkReferences(registry, text) == null);

    var expected: usize = 4;
    for (registry.commands) |command| {
        if (format == .agents_md and command.flags.len > 0) expected += 1;
    }
    // Nothing but punch starts a heading, a code block, or a row.
    var headings: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "#")) headings += 1;
        try expect(!std.mem.startsWith(u8, line, "    "));
        try expect(!std.mem.startsWith(u8, line, "```") and !std.mem.startsWith(u8, line, "~~~"));
        if (std.mem.startsWith(u8, line, "|")) try expect(std.mem.endsWith(u8, line, " |"));
    }
    try expect(headings == expected);
    try expect(std.mem.find(u8, text, "not declared") != null);
}

/// The text stays whole, and an equal file does not hide the citation.
fn staleDescription(format: projection.Format) !void {
    var registry = demo;
    registry.description = stale;
    var buffer: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    var out: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    const text = try projection.write(registry, .{ .format = format }, &buffer);
    try structure(registry, format, text);
    try expect(projection.checkDescriptions(demo) == null);
    const broken = projection.checkDescriptions(registry) orelse return error.HostileCallPassed;
    try expect(broken.owner == .program and std.mem.eql(u8, broken.reference.text, "demo nope"));
    const exit = projection.gate(registry, .{ .format = format }, "a", text, &out);
    try expect(exit.code == 1);
    try expect(std.mem.eql(u8, exit.text, "a: description of demo: unknown command: demo nope\n"));
}

fn sizes(registry: Registry, format: projection.Format, text: []const u8) !void {
    var buffer: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    const exact: projection.Options = .{ .format = format, .max_bytes = text.len };
    try expect(projection.size(registry, format) == text.len);
    try expect(std.mem.eql(u8, text, try projection.write(registry, exact, buffer[0..text.len])));
    // Every smaller buffer fails, and nothing is written after its end.
    for (0..text.len) |len| {
        buffer[len] = 0xaa;
        try expectError(error.NoSpaceLeft, projection.write(registry, exact, buffer[0..len]));
        try expect(buffer[len] == 0xaa);
    }
    for ([_]usize{ 0, 1, text.len - 1 }) |max_bytes| {
        const small: projection.Options = .{ .format = format, .max_bytes = max_bytes };
        try expectError(error.OverBudget, projection.write(registry, small, &buffer));
        try expectError(error.OverBudget, projection.write(registry, small, &.{}));
        try expect(projection.gate(registry, small, "a", text, &buffer).code == 1);
        try expect(projection.gate(registry, small, "a", text, &.{}).code == 1);
    }
}

fn documents(registry: Registry, format: projection.Format, text: []const u8) !void {
    const options: projection.Options = .{ .format = format };
    var out: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    var copy: [2 * projection.DEFAULT_MAX_BYTES]u8 = undefined;
    try expect(projection.gate(registry, options, "a", text, &out).code == 0);

    for (0..text.len) |len| {
        const drift = projection.check(text, text[0..len]) orelse return error.HostileCallPassed;
        try expect(drift.offset == len and drift.ended == .actual);
        try expect(projection.gate(registry, options, "a", text[0..len], &out).code == 1);
    }
    @memcpy(copy[0..text.len], text);
    for (copy[0..text.len], 0..) |*byte, i| {
        byte.* ^= 1;
        defer byte.* ^= 1;
        const drift = projection.check(text, copy[0..text.len]) orelse return error.HostileCallPassed;
        try expect(drift.offset == i and drift.ended == .neither);
    }

    // What an editor may do to a file.
    var len: usize = 0;
    for (text) |byte| {
        if (byte == '\n') {
            copy[len] = '\r';
            len += 1;
        }
        copy[len] = byte;
        len += 1;
    }
    try expect(projection.gate(registry, options, "a", copy[0..len], &out).code == 1);
    @memcpy(copy[0..3], "\u{FEFF}");
    @memcpy(copy[3..][0..text.len], text);
    try expect(projection.gate(registry, options, "a", copy[0 .. text.len + 3], &out).code == 1);
}

fn garbage(registry: Registry, format: projection.Format, text: []const u8) !void {
    var prng: std.Random.DefaultPrng = .init(0x70756e6368);
    const random = prng.random();
    var out: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    var copy: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    for (0..ROUNDS) |_| {
        const bytes = copy[0..random.uintLessThan(usize, 256)];
        random.bytes(bytes);
        try expect(projection.check(text, bytes) != null);
        try references(registry, bytes);

        // Parts of the real text in a random order.
        var len: usize = 0;
        while (len < 256) {
            const start = random.uintLessThan(usize, text.len);
            const part = text[start..][0..@min(random.uintLessThan(usize, 48), text.len - start)];
            @memcpy(copy[len..][0..part.len], part);
            len += part.len;
        }
        try references(registry, copy[0..len]);
        const exit = projection.gate(registry, .{ .format = format }, "a", copy[0..len], &out);
        try expect(exit.code == 1 and std.mem.countScalar(u8, exit.text, '\n') == 1);
    }
}

/// The result of `checkReferences` must be a part of `text`.
fn references(registry: Registry, text: []const u8) !void {
    const broken = projection.checkReferences(registry, text) orelse return;
    try expect(broken.text.len > 0);
    try expect(broken.text.ptr == text[broken.offset..].ptr);
    try expect(broken.offset + broken.text.len <= text.len);
    try expect(broken.line == 1 + std.mem.countScalar(u8, text[0..broken.offset], '\n'));
}

fn expect(ok: bool) !void {
    if (!ok) return error.HostileCallPassed;
}

fn expectError(expected: anyerror, result: anytype) !void {
    if (result) |_| return error.HostileCallPassed else |err| if (err != expected) return err;
}
