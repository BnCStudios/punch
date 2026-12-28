//! A complete program without an operating system, a C library, or an
//! allocator. `symbols.zig` reads what the linker kept of it. All input comes
//! from volatile memory, so the calls cannot be computed by the compiler.

const std = @import("std");
const options = @import("options");
const punch = @import("punch");
const projection = punch.projection;

pub const panic = std.debug.FullPanic(stop);

const Command = union(enum) {
    add: struct { url: []const u8, tag: []const []const u8 = &.{}, count: u16 = 1 },
    list,

    pub const capabilities = .{ .add = .{ .mutating, .network } };
};
const program: punch.registry.Program = .{ .name = "demo", .description = "Demo", .Command = Command };

var input: [4096]u8 = @splat(0);
var input_len: usize = 0;
var output: [16 * 1024]u8 = undefined;
var memory: [256]u8 = undefined;
var result: usize = 0;

export fn _start() noreturn {
    const len = @min(@as(*volatile usize, &input_len).*, input.len / 2);
    var copy: [input.len:0]u8 = undefined;
    copy[copy.len] = 0;
    for (copy[0..], 0..) |*byte, i| byte.* = @as(*volatile u8, &input[i]).*;
    keep(run(copy[0..len], copy[copy.len / 2 ..][0..len]));
    keep(derived(copy[len..copy.len :0], copy[0..len]));
    stop("", null);
}

fn stop(_: []const u8, _: ?usize) noreturn {
    while (true) keep(1);
}

fn keep(value: usize) void {
    @as(*volatile usize, &result).* = value;
}

/// The registry and the manifest of a type. An empty `arg` asks for the latter.
fn derived(arg: [:0]const u8, text: []const u8) usize {
    const registry = comptime punch.registry.of(program);
    var sum = projection.gate(registry, .{}, "AGENTS.md", text, &output).text.len;
    sum += projection.gateReferences(registry, "README.md", text, &output).text.len;
    const args = [_][:0]const u8{ if (arg[0] == 0) punch.manifest.FLAG else "add", arg };
    switch (punch.manifest.start(program, args[0 .. 1 + @as(usize, @intFromBool(arg[0] != 0))], &output)) {
        .run => |command| sum += switch (command) {
            .add => |add| add.url.len + add.tag.len + add.count,
            .list => 1,
        },
        .exit => |exit| for (exit.text) |byte| {
            sum += byte;
        },
    }
    return sum;
}

fn run(name: []const u8, text: []const u8) usize {
    const registry: punch.registry.Registry = .{
        .name = name,
        .description = text,
        .commands = &.{.{ .name = name, .path = text, .description = text, .capabilities = null, .flags = &.{
            .{ .name = name, .description = text, .type = text, .default = text, .required = false, .repeatable = true },
        } }},
        .tools = &.{.{ .name = name, .description = text, .capabilities = &.{.read_only}, .operations = &.{
            .{ .name = name, .description = text, .capabilities = null },
        } }},
        .exit_codes = &.{.{ .code = @truncate(text.len), .description = text }},
        .error_codes = &.{},
    };
    var sum: usize = 0;
    if (projection.checkDescriptions(registry)) |broken| sum += broken.reference.offset;
    for ([_]projection.Format{ .agents_md, .llms_txt }) |format| {
        const settings: projection.Options = .{ .format = format, .max_bytes = text.len * 8 };
        sum += projection.size(registry, format);
        sum += if (projection.write(registry, settings, &output)) |written| written.len else |_| 1;
        if (projection.check(name, text)) |drift| sum += drift.offset + drift.line + drift.column;
        if (projection.checkReferences(registry, text)) |broken| sum += broken.offset + broken.text.len;
        sum += projection.gate(registry, settings, name, text, &output).text.len;
        sum += projection.gateReferences(registry, name, text, &output).text.len;
    }
    if (options.allocates) {
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        // Otherwise the compiler inlines the allocator, and no symbol is left.
        var allocator = fixed.allocator();
        const opaque_allocator = @as(*volatile std.mem.Allocator, &allocator).*;
        const copy = opaque_allocator.dupe(u8, text) catch return 0;
        for (copy) |byte| sum += byte;
    }
    return sum;
}
