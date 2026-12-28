//! What a program offers, as one line of JSON for agents and other tools.
//!
//! The text holds all of a `registry.Registry`, sorted at every level, so it
//! only changes when the program does. It is a string constant that is the same
//! for every target and optimize mode.

const std = @import("std");
const cli = @import("cli.zig");
const fields = @import("fields.zig");
const json_text = @import("json.zig");
const registry = @import("registry.zig");
const Program = registry.Program;
const Writer = std.Io.Writer;

/// Grows when a reader of the old form could not read the new one.
pub const SCHEMA_VERSION = 1;

/// The only argument that `start` handles itself.
pub const FLAG = "--agent-manifest";

// The fields are the keys in the order they are written, which is byte order.
const Document = struct {
    commands: []const Command,
    description: []const u8,
    error_codes: []const ErrorCode,
    exit_codes: []const ExitCode,
    name: []const u8,
    schema_version: u32,
    tools: []const Tool,
};

const Command = struct {
    capabilities: ?[]const registry.Capability,
    description: ?[]const u8,
    flags: []const Flag,
    name: []const u8,
    path: []const u8,
};

const Flag = struct {
    default: ?[]const u8,
    description: ?[]const u8,
    /// With the leading `--`.
    name: []const u8,
    repeatable: bool,
    required: bool,
    type: []const u8,
};

const ErrorCode = struct { exit_code: u8, name: []const u8 };
const ExitCode = struct { code: u8, description: []const u8 };

const Tool = struct {
    capabilities: ?[]const registry.Capability,
    description: []const u8,
    name: []const u8,
    operations: []const Operation,
};

const Operation = struct {
    capabilities: ?[]const registry.Capability,
    description: ?[]const u8,
    name: []const u8,
};

/// The manifest of a program: one line of JSON and a line feed. Text that is
/// not UTF-8, or longer than `json.MAX_STRING_BYTES`, is a compile error.
pub fn json(comptime program: Program) []const u8 {
    return comptime text: {
        @setEvalBranchQuota(100_000_000);
        const source = registry.of(program);
        const document: Document = .{
            .commands = list(Command, source.commands),
            .description = source.description,
            .error_codes = list(ErrorCode, source.error_codes),
            .exit_codes = list(ExitCode, source.exit_codes),
            .name = source.name,
            .schema_version = SCHEMA_VERSION,
            .tools = list(Tool, source.tools),
        };
        var counter: Writer.Discarding = .init(&.{});
        json_text.write(Document, document, &counter.writer) catch |err| {
            @compileError("no manifest of " ++ source.name ++ ": " ++ @errorName(err));
        };
        var buffer: [counter.fullCount() + 1]u8 = undefined;
        var writer: Writer = .fixed(&buffer);
        json_text.write(Document, document, &writer) catch unreachable;
        writer.writeByte('\n') catch unreachable;
        const final = buffer;
        break :text &final;
    };
}

/// The items of the registry with their fields in the order of `Item`.
fn list(comptime Item: type, comptime items: anytype) []const Item {
    var result: [items.len]Item = undefined;
    for (items, &result) |item, *out| {
        const info = @typeInfo(Item).@"struct";
        for (info.field_names, info.field_types) |name, Field| {
            const value = @field(item, name);
            @field(out, name) = if (@TypeOf(value) == Field) value else list(std.meta.Elem(Field), value);
        }
        if (Item == Flag) out.name = "--" ++ item.name;
    }
    const final = result;
    return &final;
}

/// Same as `cli.start`, but the single argument `--agent-manifest` gives the
/// manifest with the exit code 0. That text is a constant and needs no
/// `buffer`.
pub fn start(
    comptime program: Program,
    args: []const [:0]const u8,
    buffer: []u8,
) cli.Outcome(CommandOf(program)) {
    const T = CommandOf(program);
    comptime if (takesFlag(T)) @compileError("the program has its own " ++ FLAG ++ ": " ++ @typeName(T));
    if (args.len == 1 and std.mem.eql(u8, args[0], FLAG)) {
        return .{ .exit = .{ .code = 0, .text = comptime json(program) } };
    }
    return cli.start(T, program.name, args, buffer);
}

fn CommandOf(comptime program: Program) type {
    return program.Command orelse @compileError("the program has no command line: " ++ program.name);
}

/// Whether the first argument of a program can be `FLAG`.
fn takesFlag(comptime T: type) bool {
    if (@typeInfo(T) == .@"union") {
        for (cli.commandsOf(T).field_names) |name| {
            if (std.mem.eql(u8, fields.nameOf(name, .flag), FLAG)) return true;
        }
        return false;
    }
    for (fields.leavesOf(T, .flag)) |leaf| if (std.mem.eql(u8, "--" ++ leaf.name, FLAG)) return true;
    return false;
}

/// Makes it a compile error to leave something undocumented, and names all that
/// `missing` finds. Call it in a `comptime` block.
pub fn assertDocumented(comptime program: Program) void {
    comptime {
        const items = missing(program);
        if (items.len == 0) return;
        var text: []const u8 = "undocumented parts of " ++ program.name ++ ":";
        for (items) |item| text = text ++ "\n" ++ item;
        @compileError(text);
    }
}

/// One line for each command, flag, tool, and operation without a description,
/// and for each command, tool, and operation without capabilities. A blank
/// description is a missing one. A tool is not named for its capabilities when
/// they are only missing because one of its operations has none.
///
/// This does not check the arguments of MCP operations, nor commands that only
/// have subcommands.
pub fn missing(comptime program: Program) []const []const u8 {
    return comptime missing: {
        @setEvalBranchQuota(100_000_000);
        const source = registry.of(program);
        var items: []const []const u8 = &.{};
        if (isBlank(source.description)) items = items ++ .{"program " ++ source.name ++ ": description"};
        for (source.commands) |command| {
            const subject = "command " ++ command.name;
            // Without subcommands, the program has the only description.
            if (command.path.len > 0 and isBlank(command.description)) items = items ++ .{subject ++ ": description"};
            if (command.capabilities == null) items = items ++ .{subject ++ ": capabilities"};
            for (command.flags) |flag| {
                if (isBlank(flag.description)) items = items ++ .{"flag " ++ command.name ++ " --" ++ flag.name ++ ": description"};
            }
        }
        for (source.tools) |tool| {
            const subject = "tool " ++ tool.name;
            if (isBlank(tool.description)) items = items ++ .{subject ++ ": description"};
            var undeclared: []const []const u8 = &.{};
            var blank: []const []const u8 = &.{};
            for (tool.operations) |operation| {
                const inner = "operation " ++ tool.name ++ " " ++ operation.name;
                if (isBlank(operation.description)) blank = blank ++ .{inner ++ ": description"};
                if (operation.capabilities == null) undeclared = undeclared ++ .{inner ++ ": capabilities"};
            }
            if (tool.capabilities == null and undeclared.len == 0) items = items ++ .{subject ++ ": capabilities"};
            items = items ++ blank ++ undeclared;
        }
        break :missing items;
    };
}

fn isBlank(comptime description: ?[]const u8) bool {
    return std.mem.trim(u8, description orelse "", " \t\r\n").len == 0;
}

const testing = std.testing;

const Level = enum { debug, info };

const Demo = union(enum) {
    version,
    remote: union(enum) {
        prune,
        add: struct { url: []const u8 },

        pub const capabilities = .{ .add = .{ .network, .mutating }, .prune = .{.mutating} };
    },
    serve: struct {
        verbose: bool,
        root: []const []const u8,
        max_jobs: u16 = 4,
        proxy: ?struct { port: u16 } = null,
        level: Level = .info,
        host: []const u8 = "localhost",

        pub const descriptions = .{ .host = "Say \"hi\"\\\n\r\t\x01\x7f \u{fc} \u{2028}", .root = "Directories" };
    },

    pub const descriptions = .{ .serve = "Serve", .version = "Print the version", .remote = "Manage remotes" };
    pub const capabilities = .{ .serve = .{ .read_only, .network } };
};

const FileOp = union(enum) {
    write: struct { path: []const u8 },
    read: struct { path: []const u8 },

    pub const descriptions = .{ .write = "Write a file", .read = "Read a file" };
    pub const capabilities = .{ .write = .{.mutating}, .read = .{.read_only} };
};

const demo: Program = .{
    .name = "demo",
    .description = "A demo",
    .Command = Demo,
    .tools = &.{
        .{ .name = "files", .description = "Change files", .Input = struct { ops: []const FileOp } },
        .{ .name = "ask", .description = "Ask", .Input = struct { text: []const u8 } },
    },
    .exit_codes = &.{ .{ .code = 9, .description = "Port in use" }, .{ .code = 1, .description = "Failure" } },
    .error_codes = &.{.{ .name = "AddressInUse", .exit_code = 9 }},
};

test "manifest: the whole text" {
    try testing.expectEqualStrings(
        \\{"commands":[
    ++
        \\{"capabilities":["mutating","network"],"description":null,"flags":[
    ++
        \\{"default":null,"description":null,"name":"--url","repeatable":false,"required":true,"type":"string"}
    ++
        \\],"name":"demo.remote.add","path":"remote add"},
    ++
        \\{"capabilities":["mutating"],"description":null,"flags":[],"name":"demo.remote.prune","path":"remote prune"},
    ++
        \\{"capabilities":["network","read_only"],"description":"Serve","flags":[
    ++
        \\{"default":"\"localhost\"","description":"Say \"hi\"\\\n\r\t\u0001
    ++ "\x7f \u{fc} \u{2028}" ++
        \\","name":"--host","repeatable":false,"required":false,"type":"string"},
    ++
        \\{"default":"info","description":null,"name":"--level","repeatable":false,"required":false,"type":"debug|info"},
    ++
        \\{"default":"4","description":null,"name":"--max-jobs","repeatable":false,"required":false,"type":"u16"},
    ++
        \\{"default":null,"description":null,"name":"--proxy.port","repeatable":false,"required":false,"type":"u16"},
    ++
        \\{"default":null,"description":"Directories","name":"--root","repeatable":true,"required":false,"type":"string"},
    ++
        \\{"default":null,"description":null,"name":"--verbose","repeatable":false,"required":false,"type":"bool"}
    ++
        \\],"name":"demo.serve","path":"serve"},
    ++
        \\{"capabilities":null,"description":"Print the version","flags":[],"name":"demo.version","path":"version"}
    ++
        \\],"description":"A demo","error_codes":[
    ++
        \\{"exit_code":9,"name":"AddressInUse"},{"exit_code":2,"name":"ArgTooLong"},{"exit_code":2,"name":"DuplicateFlag"},
    ++
        \\{"exit_code":0,"name":"HelpRequested"},{"exit_code":2,"name":"InvalidValue"},{"exit_code":2,"name":"MissingCommand"},
    ++
        \\{"exit_code":2,"name":"MissingFlag"},{"exit_code":2,"name":"MissingValue"},{"exit_code":2,"name":"NoSpaceLeft"},
    ++
        \\{"exit_code":2,"name":"Overflow"},{"exit_code":2,"name":"TooManyArgs"},{"exit_code":2,"name":"UnexpectedPositional"},
    ++
        \\{"exit_code":2,"name":"UnknownCommand"},{"exit_code":2,"name":"UnknownFlag"}
    ++
        \\],"exit_codes":[{"code":0,"description":"Success, or a text that was asked for"},{"code":1,"description":"Failure"},
    ++
        \\{"code":2,"description":"Mistake in the arguments"},{"code":9,"description":"Port in use"}
    ++
        \\],"name":"demo","schema_version":1,"tools":[
    ++
        \\{"capabilities":null,"description":"Ask","name":"ask","operations":[]},
    ++
        \\{"capabilities":["mutating"],"description":"Change files","name":"files","operations":[
    ++
        \\{"capabilities":["read_only"],"description":"Read a file","name":"read"},
    ++
        \\{"capabilities":["mutating"],"description":"Write a file","name":"write"}]}]}
    ++ "\n", json(demo));
}

fn expectSortedKeys(value: std.json.Value) !void {
    switch (value) {
        .object => |object| {
            for (object.keys(), 0..) |key, i| {
                if (i > 0) try testing.expect(std.mem.lessThan(u8, object.keys()[i - 1], key));
            }
            for (object.values()) |inner| try expectSortedKeys(inner);
        },
        .array => |array| for (array.items) |inner| try expectSortedKeys(inner),
        else => {},
    }
}

test "manifest: other JSON parsers read it, with sorted keys" {
    const text = json(demo);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    try expectSortedKeys(parsed.value);
    try testing.expectEqual(SCHEMA_VERSION, parsed.value.object.get("schema_version").?.integer);
    const serve = parsed.value.object.get("commands").?.array.items[2].object;
    const host = serve.get("flags").?.array.items[0].object;
    try testing.expectEqualStrings(@FieldType(Demo, "serve").descriptions.host, host.get("description").?.string);

    // One line that ends with the only line feed.
    try testing.expectEqual(null, std.mem.findScalar(u8, text, '\r'));
    try testing.expectEqual(text.len - 1, std.mem.findScalar(u8, text, '\n').?);
}

test "manifest: the order of declarations does not show" {
    const one: Program = .{
        .name = "x",
        .Command = union(enum) {
            a: struct { c: u8, d: bool },
            b: union(enum) { e, f },
            pub const capabilities = .{ .a = .{ .network, .mutating } };
        },
        .tools = &.{
            .{ .name = "g", .description = "", .Input = struct { op: union(enum) { h, i } } },
            .{ .name = "j", .description = "", .Input = struct {} },
        },
        .exit_codes = &.{ .{ .code = 3, .description = "k" }, .{ .code = 4, .description = "l" } },
        .error_codes = &.{ .{ .name = "M", .exit_code = 3 }, .{ .name = "N", .exit_code = 4 } },
    };
    const other: Program = .{
        .name = "x",
        .Command = union(enum) {
            b: union(enum) { f, e },
            a: struct { d: bool, c: u8 },
            pub const capabilities = .{ .a = .{ .mutating, .network } };
        },
        .tools = &.{
            .{ .name = "j", .description = "", .Input = struct {} },
            .{ .name = "g", .description = "", .Input = struct { op: union(enum) { i, h } } },
        },
        .exit_codes = &.{ .{ .code = 4, .description = "l" }, .{ .code = 3, .description = "k" } },
        .error_codes = &.{ .{ .name = "N", .exit_code = 4 }, .{ .name = "M", .exit_code = 3 } },
    };
    try testing.expectEqualStrings(json(one), json(other));
}

test "manifest: start answers only the single argument" {
    const text = json(demo);
    const exit = start(demo, &.{FLAG}, &.{}).exit;
    try testing.expectEqual(0, exit.code);
    try testing.expectEqualStrings(text, exit.text);
    try testing.expectEqual(text.ptr, exit.text.ptr);

    var buffer: [cli.MAX_USAGE_BYTES]u8 = undefined;
    var expected_buffer: [cli.MAX_USAGE_BYTES]u8 = undefined;
    const many: [cli.MAX_ARGS + 1][:0]const u8 = @splat(FLAG);
    for ([_][]const [:0]const u8{
        &.{},
        &.{""},
        &.{"--help"},
        &.{"agent-manifest"},
        &.{"-agent-manifest"},
        &.{"--agent_manifest"},
        &.{"--Agent-Manifest"},
        &.{"--agent-manifest "},
        &.{"--agent-manifest="},
        &.{"--agent-manifest=true"},
        &.{ FLAG, FLAG },
        &.{ FLAG, "--help" },
        &.{ FLAG, "version" },
        &.{ "version", FLAG },
        &.{ "serve", FLAG },
        &.{ "serve", "--host", FLAG },
        &many,
    }) |args| {
        const actual = start(demo, args, &buffer).exit;
        const expected = cli.start(Demo, "demo", args, &expected_buffer).exit;
        try testing.expectEqual(expected.code, actual.code);
        try testing.expectEqualStrings(expected.text, actual.text);
    }
    try testing.expectEqualStrings(FLAG, start(demo, &.{ "serve", "--host=" ++ FLAG }, &buffer).run.serve.host);
    try testing.expect(start(demo, &.{"version"}, &.{}).run == .version);
}

test "manifest: a flag of the same name is noticed" {
    try testing.expect(comptime takesFlag(struct { agent_manifest: bool }));
    try testing.expect(comptime takesFlag(struct { @"agent-manifest": ?u8 }));
    try testing.expect(comptime takesFlag(union(enum) { @"--agent-manifest" }));
    try testing.expect(comptime !takesFlag(struct { agent: struct { manifest: bool } }));
    try testing.expect(comptime !takesFlag(union(enum) { agent_manifest, serve: struct { agent_manifest: bool } }));
}

test "manifest: lists all that is missing" {
    const Op = union(enum) {
        a,
        b,
        c,
        pub const descriptions = .{ .a = "A", .b = " " };
        pub const capabilities = .{ .a = .{.read_only}, .b = .{.read_only} };
    };
    const program: Program = .{
        .name = "x",
        .description = " \t",
        .Command = union(enum) {
            run: struct {
                good: u8,
                empty: u8,
                none: u8,
                pub const descriptions = .{ .good = "Good", .empty = "" };
            },
            stop,
            group: union(enum) { inner },
            pub const descriptions = .{ .stop = "Stop" };
            pub const capabilities = .{ .stop = .{.mutating} };
        },
        .tools = &.{
            .{ .name = "t", .description = "", .Input = struct { op: Op } },
            .{ .name = "u", .description = "U", .Input = struct {} },
        },
    };
    const expected = [_][]const u8{
        "program x: description",
        "command x.group.inner: description",
        "command x.group.inner: capabilities",
        "command x.run: description",
        "command x.run: capabilities",
        "flag x.run --empty: description",
        "flag x.run --none: description",
        "tool t: description",
        "operation t b: description",
        "operation t c: description",
        "operation t c: capabilities",
        "tool u: capabilities",
    };
    const actual = missing(program);
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |line, item| try testing.expectEqualStrings(line, item);

    const flat: Program = .{ .name = "y", .Command = struct { a: u8 } };
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "program y: description",
        "command y: capabilities",
        "flag y --a: description",
    }), missing(flat));
}

test "manifest: a documented program passes" {
    comptime assertDocumented(.{
        .name = "x",
        .description = "X",
        .Command = struct {
            a: u8,
            pub const descriptions = .{ .a = "A" };
            pub const capabilities = .{.read_only};
        },
        .tools = &.{.{ .name = "files", .description = "Files", .Input = struct { ops: []const FileOp } }},
    });
}
