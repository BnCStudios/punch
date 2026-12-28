//! What a program offers to its callers, as plain data: the commands and flags
//! of its command line, its MCP tools, and its exit and error codes.
//!
//! `of` derives a `Registry` from types, and `manifest.zig` and `projection.zig`
//! write texts from it. Every list in it is sorted by name in byte order, so the
//! order of declarations does not show.
//!
//! Capabilities are what the program says about itself. Nothing here can check
//! or enforce them. `Capability` tells how to declare them.

const std = @import("std");
const cli = @import("cli.zig");
const docs = @import("docs.zig");
const fields = @import("fields.zig");
const mcp = @import("mcp.zig");

/// What a command does to the world outside of it. Every command is either
/// `read_only` or `mutating`, and may use the `network` on top of that.
///
/// They stand beside the descriptions, see `docs.zig`. A union of commands or
/// operations has a tuple of tags for each member that declares them, and the
/// struct of a program without subcommands, or the input of a tool, has just one
/// tuple:
///
///     pub const capabilities = .{ .serve = .{ .network, .read_only } };
///     pub const capabilities = .{.read_only};
pub const Capability = enum { mutating, network, read_only };

/// Describes a program by its types.
pub const Program = struct {
    /// ASCII letters, digits, `_`, and `-`.
    name: []const u8,
    description: []const u8 = "",
    /// The type that `cli.start` parses, or null without a command line.
    Command: ?type = null,
    tools: []const mcp.Tool = &.{},
    /// Exit codes besides 0 and 2, which `cli.start` gives.
    exit_codes: []const ExitCode = &.{},
    /// Error codes besides those of `cli.ParseError`.
    error_codes: []const ErrorCode = &.{},
};

pub const ExitCode = struct {
    code: u8,
    description: []const u8,
};

pub const ErrorCode = struct {
    name: []const u8,
    exit_code: u8,
};

pub const Registry = struct {
    /// The name of the program.
    name: []const u8,
    description: []const u8,
    commands: []const Command,
    tools: []const Tool,
    /// Sorted by code.
    exit_codes: []const ExitCode,
    error_codes: []const ErrorCode,

    /// Checks what `of` promises about its result, for a registry that was
    /// written or changed by hand. The first broken promise is the error.
    pub fn assertInvariants(registry: Registry) InvariantError!void {
        if (!isName(registry.name)) return error.InvalidName;
        try requireOrder(registry.commands, "name");
        try requireOrder(registry.tools, "name");
        try requireOrder(registry.exit_codes, "code");
        try requireOrder(registry.error_codes, "name");

        for (registry.commands) |command| {
            try requirePath(registry, command);
            try requireCapabilities(command.capabilities);
            try requireOrder(command.flags, "name");
            for (command.flags) |flag| {
                if (!fields.isName(flag.name)) return error.InvalidName;
                if (flag.required and (flag.default != null or flag.repeatable)) return error.InvalidFlag;
            }
        }
        for (registry.tools) |tool| {
            var parts = std.mem.splitScalar(u8, tool.name, '.');
            while (parts.next()) |part| if (!isName(part)) return error.InvalidName;
            for (registry.commands) |command| {
                if (std.mem.eql(u8, command.name, tool.name)) return error.RepeatedName;
            }
            try requireCapabilities(tool.capabilities);
            try requireOrder(tool.operations, "name");
            for (tool.operations) |operation| {
                try requireCapabilities(operation.capabilities);
                // An operation that declares nothing may do anything.
                const needed = operation.capabilities orelse ordered(true, true);
                for (needed) |capability| {
                    if (capability == .read_only) continue;
                    if (tool.capabilities) |given| if (!has(given, capability)) return error.UncoveredOperation;
                }
            }
        }
        for ([_]u8{ 0, 2 }) |code| if (!hasExitCode(registry, code)) return error.UnlistedExitCode;
        for (registry.error_codes) |error_code| {
            if (!hasExitCode(registry, error_code.exit_code)) return error.UnlistedExitCode;
        }
    }
};

pub const InvariantError = error{
    /// Not made of ASCII letters, digits, `_`, and `-`, or a flag with a name
    /// that no field may have, see `fields.isName`.
    InvalidName,
    /// The name of a command is not the program and its path.
    InvalidPath,
    /// Required, although it has a default or is repeatable.
    InvalidFlag,
    /// Not sorted, or not exactly one of `read_only` and `mutating`.
    InvalidCapabilities,
    /// The operation of a tool does more than the tool declares.
    UncoveredOperation,
    /// A list is not sorted, or an item is in it twice.
    Unsorted,
    /// A tool has the name of a command.
    RepeatedName,
    /// 0, 2, or the exit code of an error code is missing.
    UnlistedExitCode,
};

/// A command that can run. One that only has subcommands is not listed.
pub const Command = struct {
    /// The program and the path of the command, such as `demo.remote.add`, or
    /// just `demo` for a program without subcommands.
    name: []const u8,
    /// The words after the name of the program, such as `remote add`, or empty.
    path: []const u8,
    description: ?[]const u8,
    /// Sorted, or null when the program does not declare them. Treat null as
    /// not safe, never as harmless.
    capabilities: ?[]const Capability,
    /// Without the built-in `--help`.
    flags: []const Flag,
};

pub const Flag = struct {
    /// Without the leading `--`.
    name: []const u8,
    description: ?[]const u8,
    /// `string`, `bool`, `json`, an enum as `a|b`, or a number type as `u16`.
    /// For a repeatable flag, the type of one value.
    type: []const u8,
    /// As in the usage text, or null without a default.
    default: ?[]const u8,
    required: bool,
    repeatable: bool,
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// Same as in `Command`, and covers all of the operations.
    capabilities: ?[]const Capability,
    operations: []const Operation,
};

/// One operation of a tool, a member of the union in its input.
pub const Operation = struct {
    name: []const u8,
    description: ?[]const u8,
    capabilities: ?[]const Capability,
};

/// The registry of a program, derived at compile time.
///
/// The names of commands and tools are what a policy matches, by the whole name
/// or by a prefix such as `demo.remote.*`. So they are unique, and consist of
/// ASCII letters, digits, `_`, and `-` in parts between single dots.
///
/// The operations of a tool are the members of every tagged union that is the
/// type of a field of its input, directly or in optionals, slices, and arrays.
/// A tool without a tuple of its own gets the capabilities that cover all of
/// its operations, or null when one of them does not declare any. A union
/// further inside of the input has no operations in the registry, so it makes
/// that null too. A tuple of the tool then has to speak for that union, but for
/// an undeclared operation only `.{ .mutating, .network }` is accepted.
pub fn of(comptime program: Program) Registry {
    return comptime registry: {
        @setEvalBranchQuota(100_000_000);
        var found: Found = .{};
        break :registry derive(program, &found) catch @compileError(found.mistake);
    };
}

const Error = error{Invalid};

const Found = struct {
    /// What the compile error says.
    mistake: []const u8 = "",
    commands: []const Command = &.{},
};

fn fail(comptime found: *Found, comptime mistake: []const u8) Error {
    found.mistake = mistake;
    return error.Invalid;
}

fn derive(comptime program: Program, comptime found: *Found) Error!Registry {
    if (!isName(program.name)) return fail(found, "unsupported name of a program: " ++ program.name);

    if (program.Command) |T| {
        if (@typeInfo(T) == .@"union") {
            try addCommands(T, program.name, "", found);
        } else {
            found.commands = &.{.{
                .name = program.name,
                .path = "",
                .description = if (program.description.len == 0) null else program.description,
                .capabilities = try ownTags(T, found),
                .flags = flagsOf(T),
            }};
            try requireRead(typesIn(T), &.{T}, found);
        }
    }

    if (program.tools.len > mcp.MAX_TOOLS) return fail(found, "more than MAX_TOOLS tools");
    var tools: []const Tool = &.{};
    for (program.tools) |tool| tools = tools ++ .{try toolOf(tool, found)};

    const Name = struct { name: []const u8 };
    var names: []const Name = &.{};
    for (found.commands) |command| names = names ++ .{Name{ .name = command.name }};
    for (tools) |tool| names = names ++ .{Name{ .name = tool.name }};
    if (repeated(names, "name")) |twice| return fail(found, "a name is given twice: " ++ twice.name);

    const exit_codes = [_]ExitCode{
        .{ .code = 0, .description = "Success, or a text that was asked for" },
        .{ .code = 2, .description = "Mistake in the arguments" },
    } ++ program.exit_codes;
    if (repeated(exit_codes, "code")) |twice| {
        return fail(found, std.fmt.comptimePrint("an exit code is given twice, or is built in: {d}", .{twice.code}));
    }

    var error_codes: []const ErrorCode = &.{};
    if (program.Command != null) {
        for (@typeInfo(cli.ParseError).error_set.error_names.?) |name| {
            const is_help = std.mem.eql(u8, name, "HelpRequested");
            error_codes = error_codes ++ .{ErrorCode{ .name = name, .exit_code = if (is_help) 0 else 2 }};
        }
    }
    error_codes = error_codes ++ program.error_codes;
    if (repeated(error_codes, "name")) |twice| {
        return fail(found, "an error code is given twice, or is built in: " ++ twice.name);
    }
    for (error_codes) |error_code| {
        for (exit_codes) |exit_code| {
            if (exit_code.code == error_code.exit_code) break;
        } else return fail(found, "the exit code of an error code is not listed: " ++ error_code.name);
    }

    return .{
        .name = program.name,
        .description = program.description,
        .commands = sorted(found.commands, "name"),
        .tools = sorted(tools, "name"),
        .exit_codes = sorted(exit_codes, "code"),
        .error_codes = sorted(error_codes, "name"),
    };
}

/// Adds the commands of a union. `name` and `path` lead to it.
fn addCommands(
    comptime T: type,
    comptime name: []const u8,
    comptime path: []const u8,
    comptime found: *Found,
) Error!void {
    const info = cli.commandsOf(T);
    try requireMembers(T, info.field_names, found);
    for (info.field_names, info.field_types) |member, Payload| {
        const word = fields.nameOf(member, .flag);
        if (!isName(word)) return fail(found, "unsupported name of a command: " ++ word);
        const inner_name = name ++ "." ++ word;
        const inner_path = if (path.len == 0) word else path ++ " " ++ word;
        const capabilities = try memberTags(T, member, found);
        if (@typeInfo(Payload) == .@"union") {
            if (capabilities != null) return fail(found, "only subcommands of this command have capabilities: " ++ inner_name);
            try addCommands(Payload, inner_name, inner_path, found);
            continue;
        }
        found.commands = found.commands ++ .{Command{
            .name = inner_name,
            .path = inner_path,
            .description = docs.descriptionOf(T, member),
            .capabilities = capabilities,
            .flags = flagsOf(cli.FlagsOf(Payload)),
        }};
        try requireRead(typesIn(Payload), &.{}, found);
    }
}

fn flagsOf(comptime T: type) []const Flag {
    var flags: []const Flag = &.{};
    for (fields.leavesOf(T, .flag)) |leaf| {
        const Value = fields.Payload(leaf.Field);
        flags = flags ++ .{Flag{
            .name = leaf.name,
            .description = leaf.description,
            .type = cli.typeText(Value),
            .default = cli.defaultText(leaf),
            // The command also runs without any flag of an optional group.
            .required = cli.isRequired(leaf) and leaf.group == null,
            .repeatable = fields.isList(Value),
        }};
    }
    return sorted(flags, "name");
}

fn toolOf(comptime tool: mcp.Tool, comptime found: *Found) Error!Tool {
    var parts = std.mem.splitScalar(u8, tool.name, '.');
    while (parts.next()) |part| {
        if (!isName(part)) return fail(found, "unsupported name of a tool: " ++ tool.name);
    }
    mcp.requireToolName(tool.name);
    const Input = tool.Input;
    if (@typeInfo(Input) != .@"struct") return fail(found, "tool input must be a struct: " ++ @typeName(Input));

    const own = try ownTags(Input, found);
    var unions: []const type = &.{};
    var operations: []const Operation = &.{};
    for (@typeInfo(Input).@"struct".field_types) |Field| {
        const Op = Innermost(Field);
        if (@typeInfo(Op) != .@"union" or contains(unions, Op)) continue;
        unions = unions ++ .{Op};
        const info = @typeInfo(Op).@"union";
        if (info.tag_type == null) return fail(found, "operations must be a tagged union: " ++ @typeName(Op));
        docs.checkDescriptions(Op, info.field_names);
        try requireMembers(Op, info.field_names, found);
        for (info.field_names) |member| {
            operations = operations ++ .{Operation{
                .name = member,
                .description = docs.descriptionOf(Op, member),
                .capabilities = try memberTags(Op, member, found),
            }};
        }
    }
    if (repeated(operations, "name")) |twice| {
        return fail(found, "two operations of the tool " ++ tool.name ++ " have the same name: " ++ twice.name);
    }

    const types = typesIn(Input);
    try requireRead(types, unions ++ .{Input}, found);

    var has_undeclared = false;
    var mutating = false;
    var network = false;
    for (operations) |operation| {
        const capabilities = operation.capabilities orelse {
            has_undeclared = true;
            continue;
        };
        if (has(capabilities, .mutating)) mutating = true;
        if (has(capabilities, .network)) network = true;
    }
    if (own) |capabilities| {
        if ((mutating and !has(capabilities, .mutating)) or (network and !has(capabilities, .network))) {
            return fail(found, "the capabilities of the tool " ++ tool.name ++ " do not cover its operations");
        }
        if (has_undeclared and !(has(capabilities, .mutating) and has(capabilities, .network))) {
            return fail(found, "the tool " ++ tool.name ++ " has undeclared operations, which only mutating and network cover");
        }
    }
    const is_derived = operations.len > 0 and !has_undeclared and !hasOtherUnion(types, unions);
    return .{
        .name = tool.name,
        .description = tool.description,
        .capabilities = own orelse if (is_derived) ordered(mutating, network) else null,
        .operations = sorted(operations, "name"),
    };
}

/// The type of a field without its optionals, slices, and arrays.
fn Innermost(comptime Field: type) type {
    var T = Field;
    while (true) T = switch (@typeInfo(T)) {
        .optional => |optional| optional.child,
        .array => |array| array.child,
        .pointer => |pointer| pointer.child,
        else => return T,
    };
}

/// In byte order.
fn ordered(mutating: bool, network: bool) []const Capability {
    if (!mutating) return if (network) &.{ .network, .read_only } else &.{.read_only};
    return if (network) &.{ .mutating, .network } else &.{.mutating};
}

fn has(capabilities: []const Capability, wanted: Capability) bool {
    return std.mem.findScalar(Capability, capabilities, wanted) != null;
}

/// The tuple of a struct that has just one.
fn ownTags(comptime T: type, comptime found: *Found) Error!?[]const Capability {
    if (!isContainer(T) or !@hasDecl(T, "capabilities")) return null;
    return try tagsOf(T.capabilities, @typeName(T), found);
}

/// The tuple of one member of a union.
fn memberTags(comptime T: type, comptime member: []const u8, comptime found: *Found) Error!?[]const Capability {
    if (!@hasDecl(T, "capabilities") or !@hasField(@TypeOf(T.capabilities), member)) return null;
    return try tagsOf(@field(T.capabilities, member), @typeName(T) ++ "." ++ member, found);
}

/// Checks the names in the `capabilities` of a union.
fn requireMembers(comptime T: type, comptime names: []const [:0]const u8, comptime found: *Found) Error!void {
    if (!@hasDecl(T, "capabilities")) return;
    const info = @typeInfo(@TypeOf(T.capabilities));
    if (info != .@"struct" or (info.@"struct".is_tuple and info.@"struct".field_names.len > 0)) {
        return fail(found, "capabilities of a union must be given for each member: " ++ @typeName(T));
    }
    outer: for (info.@"struct".field_names) |declared| {
        for (names) |name| if (std.mem.eql(u8, name, declared)) continue :outer;
        return fail(found, "capabilities of a missing member of " ++ @typeName(T) ++ ": " ++ declared);
    }
}

fn tagsOf(comptime tags: anytype, comptime owner: []const u8, comptime found: *Found) Error![]const Capability {
    const info = @typeInfo(@TypeOf(tags));
    if (info != .@"struct" or (!info.@"struct".is_tuple and info.@"struct".field_names.len > 0)) {
        return fail(found, "capabilities must be a tuple of tags: " ++ owner);
    }
    var given: []const Capability = &.{};
    for (info.@"struct".field_names) |index| {
        const tag = @field(tags, index);
        const name = switch (@typeInfo(@TypeOf(tag))) {
            .enum_literal, .@"enum" => @tagName(tag),
            else => return fail(found, "capabilities must be a tuple of tags: " ++ owner),
        };
        const capability = std.meta.stringToEnum(Capability, name) orelse {
            return fail(found, "unknown capability of " ++ owner ++ ": " ++ name);
        };
        if (has(given, capability)) return fail(found, "repeated capability of " ++ owner ++ ": " ++ name);
        given = given ++ .{capability};
    }
    if (has(given, .mutating) == has(given, .read_only)) {
        return fail(found, "capabilities need either read_only or mutating: " ++ owner);
    }
    return ordered(has(given, .mutating), has(given, .network));
}

/// Rejects `capabilities` in `types` that are not in `read`, because they must
/// not go unnoticed. `types` belong to one command or tool, as what another one
/// reads does not count here.
fn requireRead(comptime types: []const type, comptime read: []const type, comptime found: *Found) Error!void {
    for (types) |T| {
        if (isContainer(T) and @hasDecl(T, "capabilities") and !contains(read, T)) {
            return fail(found, "capabilities are not read here: " ++ @typeName(T));
        }
    }
}

/// Whether there is a union besides `unions`, whose members are not known as
/// operations.
fn hasOtherUnion(comptime types: []const type, comptime unions: []const type) bool {
    for (types) |T| if (@typeInfo(T) == .@"union" and !contains(unions, T)) return true;
    return false;
}

/// `Root` and all types inside of it.
fn typesIn(comptime Root: type) []const type {
    var types: []const type = &.{Root};
    var next: usize = 0;
    while (next < types.len) : (next += 1) {
        const inner: []const type = switch (@typeInfo(types[next])) {
            .@"struct" => |info| info.field_types,
            .@"union" => |info| info.field_types,
            else => &.{Innermost(types[next])},
        };
        for (inner) |Inner| {
            if (!contains(types, Inner)) types = types ++ .{Inner};
        }
    }
    return types;
}

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn contains(comptime types: []const type, comptime T: type) bool {
    for (types) |Other| if (Other == T) return true;
    return false;
}

fn isName(name: []const u8) bool {
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
        else => return false,
    };
    return name.len > 0;
}

/// An array of `items` in the order of the field `key`, a number or a text.
fn sorted(comptime items: anytype, comptime key: []const u8) *const [items.len]Item(items) {
    var result: [items.len]Item(items) = items[0..items.len].*;
    std.sort.heap(Item(items), &result, {}, struct {
        fn lessThan(_: void, a: Item(items), b: Item(items)) bool {
            return isLess(@field(a, key), @field(b, key));
        }
    }.lessThan);
    const final = result;
    return &final;
}

fn isLess(a: anytype, b: @TypeOf(a)) bool {
    return if (@TypeOf(a) == u8) a < b else std.mem.lessThan(u8, a, b);
}

/// An item whose `key` another one has too.
fn repeated(comptime items: anytype, comptime key: []const u8) ?Item(items) {
    if (items.len == 0) return null;
    const all = sorted(items, key);
    for (all[0 .. all.len - 1], all[1..]) |item, next| {
        if (!isLess(@field(item, key), @field(next, key))) return item;
    }
    return null;
}

fn Item(comptime items: anytype) type {
    return std.meta.Elem(@TypeOf(items));
}

fn requireOrder(items: anytype, comptime key: []const u8) InvariantError!void {
    if (items.len == 0) return;
    for (items[0 .. items.len - 1], items[1..]) |item, next| {
        if (!isLess(@field(item, key), @field(next, key))) return error.Unsorted;
    }
}

fn requirePath(registry: Registry, command: Command) InvariantError!void {
    if (!std.mem.startsWith(u8, command.name, registry.name)) return error.InvalidPath;
    const rest = command.name[registry.name.len..];
    if (command.path.len == 0) {
        // The only command of a program without subcommands.
        if (rest.len > 0 or registry.commands.len > 1) return error.InvalidPath;
        return;
    }
    if (rest.len != command.path.len + 1 or rest[0] != '.') return error.InvalidPath;
    for (rest[1..], command.path) |dotted, byte| {
        if (dotted != @as(u8, if (byte == ' ') '.' else byte)) return error.InvalidPath;
    }
    var words = std.mem.splitScalar(u8, command.path, ' ');
    while (words.next()) |word| if (!isName(word)) return error.InvalidName;
}

fn requireCapabilities(capabilities: ?[]const Capability) InvariantError!void {
    const given = capabilities orelse return;
    const expected = ordered(has(given, .mutating), has(given, .network));
    if (!std.mem.eql(Capability, given, expected)) return error.InvalidCapabilities;
}

fn hasExitCode(registry: Registry, code: u8) bool {
    for (registry.exit_codes) |exit_code| if (exit_code.code == code) return true;
    return false;
}

const testing = std.testing;

/// What the compile error of `of` says, or null without one.
fn mistakeOf(comptime program: Program) ?[]const u8 {
    return comptime mistake: {
        @setEvalBranchQuota(100_000_000);
        var found: Found = .{};
        _ = derive(program, &found) catch break :mistake found.mistake;
        break :mistake null;
    };
}

fn expectMistake(comptime expected: []const u8, comptime program: Program) !void {
    const actual = mistakeOf(program) orelse return error.TestExpectedMistake;
    if (std.mem.find(u8, actual, expected) != null) return;
    std.debug.print("expected {s}\nfound {s}\n", .{ expected, actual });
    return error.TestUnexpectedMistake;
}

fn withCommand(comptime Command_: type) Program {
    return .{ .name = "demo", .Command = Command_ };
}

fn withInput(comptime Input: type) Program {
    return .{ .name = "demo", .tools = &.{.{ .name = "tool", .description = "", .Input = Input }} };
}

/// A command `a` whose capabilities are `tags`.
fn withTags(comptime tags: anytype) Program {
    return withCommand(union(enum) {
        a,
        pub const capabilities = .{ .a = tags };
    });
}

test "registry: commands and flags agree with the usage text" {
    const Point = struct { x: i8 };
    const Options = struct {
        text: []const u8,
        empty: []const u8 = "",
        switched: bool,
        maybe: ?bool = null,
        choices: []const bool = &.{ true, false },
        kinds: []const enum { a, b },
        ratio: f32 = -0.5,
        corner: ?Point = .{ .x = 3 },
        corners: []const Point = &.{.{ .x = 1 }},
        proxy: ?struct { port: u16, host: []const u8 = "h" },
        help: bool,
    };
    const registry = comptime of(withCommand(union(enum) { do_it: Options, nested: union(enum) { a_b } }));
    try testing.expectEqual(2, registry.commands.len);
    const do_it = registry.commands[0];
    try testing.expectEqualStrings("demo.do-it", do_it.name);
    try testing.expectEqualStrings("do-it", do_it.path);
    try testing.expectEqual(null, do_it.description);
    try testing.expectEqual(null, do_it.capabilities);
    try testing.expectEqualStrings("demo.nested.a-b", registry.commands[1].name);
    try testing.expectEqualStrings("nested a-b", registry.commands[1].path);

    const Row = struct { []const u8, []const u8, ?[]const u8, bool, bool };
    const rows = [_]Row{
        .{ "choices", "bool", "[true,false]", false, true },
        .{ "corner.x", "i8", "3", false, false },
        .{ "corners", "json", "[{\"x\":1}]", false, true },
        .{ "empty", "string", "\"\"", false, false },
        .{ "help", "bool", null, false, false },
        .{ "kinds", "a|b", null, false, true },
        .{ "maybe", "bool", null, false, false },
        .{ "proxy.host", "string", "\"h\"", false, false },
        .{ "proxy.port", "u16", null, false, false },
        .{ "ratio", "f32", "-0.5", false, false },
        .{ "switched", "bool", null, false, false },
        .{ "text", "string", null, true, false },
    };
    try testing.expectEqual(rows.len, do_it.flags.len);
    var buffer: [cli.MAX_USAGE_BYTES]u8 = undefined;
    const usage = cli.start(union(enum) { do_it: Options }, "demo", &.{ "do-it", "-h", "-h" }, &buffer).exit.text;
    for (rows, do_it.flags) |row, flag| {
        try testing.expectEqualStrings(row[0], flag.name);
        try testing.expectEqualStrings(row[1], flag.type);
        try testing.expectEqualDeep(row[2], flag.default);
        try testing.expectEqual(row[3], flag.required);
        try testing.expectEqual(row[4], flag.repeatable);
        if (flag.default) |default| {
            var line: [64]u8 = undefined;
            try testing.expect(std.mem.find(u8, usage, try std.fmt.bufPrint(&line, "default: {s})\n", .{default})) != null);
        }
    }
}

test "registry: a program without subcommands is one command" {
    const Options = struct {
        a: u8,
        pub const capabilities = .{ .read_only, .network };
    };
    const registry = comptime of(.{ .name = "demo", .description = "Text", .Command = Options });
    try testing.expectEqual(1, registry.commands.len);
    try testing.expectEqualStrings("demo", registry.commands[0].name);
    try testing.expectEqualStrings("", registry.commands[0].path);
    try testing.expectEqualStrings("Text", registry.commands[0].description.?);
    try testing.expectEqualSlices(Capability, &.{ .network, .read_only }, registry.commands[0].capabilities.?);
    try testing.expectEqual(null, comptime of(withCommand(struct {})).commands[0].description);
}

test "registry: error codes of the parser need a command line" {
    const none = comptime of(.{ .name = "demo", .error_codes = &.{.{ .name = "Overflow", .exit_code = 2 }} });
    try testing.expectEqual(1, none.error_codes.len);
    try testing.expectEqual(2, none.exit_codes.len);
    const some = comptime of(withCommand(struct {}));
    try testing.expectEqual(@typeInfo(cli.ParseError).error_set.error_names.?.len, some.error_codes.len);
    for (some.error_codes) |error_code| {
        const is_help = std.mem.eql(u8, error_code.name, "HelpRequested");
        try testing.expectEqual(@as(u8, if (is_help) 0 else 2), error_code.exit_code);
    }
}

const Reads = union(enum) {
    read,
    pub const capabilities = .{ .read = .{.read_only} };
};
const Fetches = union(enum) {
    fetch,
    pub const capabilities = .{ .fetch = .{ .read_only, .network } };
};
const Writes = union(enum) {
    write,
    look,
    pub const capabilities = .{ .write = .{.mutating}, .look = .{.read_only} };
};
const Unknown = union(enum) { other };
const Holds = union(enum) {
    hold: struct { other: Unknown },
    pub const capabilities = .{ .hold = .{.read_only} };
};

test "registry: a tool covers its operations" {
    const Case = struct { Input: type, expected: ?[]const Capability, operations: usize };
    inline for ([_]Case{
        .{ .Input = struct {}, .expected = null, .operations = 0 },
        .{ .Input = struct { op: Reads }, .expected = &.{.read_only}, .operations = 1 },
        .{ .Input = struct { op: ?Fetches }, .expected = &.{ .network, .read_only }, .operations = 1 },
        .{ .Input = struct { ops: []const Writes }, .expected = &.{.mutating}, .operations = 2 },
        .{ .Input = struct { ops: ?[]const ?Writes, more: [2]Fetches }, .expected = &.{ .mutating, .network }, .operations = 3 },
        .{ .Input = struct { ops: []const Writes, undo: ?Writes }, .expected = &.{.mutating}, .operations = 2 },
        .{ .Input = struct { op: Reads, other: Unknown }, .expected = null, .operations = 2 },
        // A union further inside is not an operation, but it is not harmless.
        .{ .Input = struct { op: Reads, inner: struct { other: Unknown } }, .expected = null, .operations = 1 },
        .{ .Input = struct { op: Reads, inner: ?[]const struct { deep: [1]struct { other: ?Unknown } } }, .expected = null, .operations = 1 },
        .{ .Input = struct { op: Holds }, .expected = null, .operations = 1 },
        .{ .Input = struct { inner: struct { other: Unknown } }, .expected = null, .operations = 0 },
        .{ .Input = struct { op: Reads, inner: struct { kind: enum { a, b } } }, .expected = &.{.read_only}, .operations = 1 },
        .{ .Input = struct {
            op: Reads,
            inner: struct { other: Unknown },
            pub const capabilities = .{.read_only};
        }, .expected = &.{.read_only}, .operations = 1 },
        .{ .Input = struct {
            pub const capabilities = .{ .network, .mutating };
        }, .expected = &.{ .mutating, .network }, .operations = 0 },
        .{ .Input = struct {
            op: Reads,
            pub const capabilities = .{.mutating};
        }, .expected = &.{.mutating}, .operations = 1 },
        .{ .Input = struct {
            op: Unknown,
            pub const capabilities = .{ .mutating, .network };
        }, .expected = &.{ .mutating, .network }, .operations = 1 },
    }) |case| {
        const tool = comptime of(withInput(case.Input)).tools[0];
        try testing.expectEqualDeep(case.expected, tool.capabilities);
        try testing.expectEqual(case.operations, tool.operations.len);
    }
}

test "registry: rejects a tool that is weaker than its operations" {
    const weaker = "do not cover its operations";
    try expectMistake(weaker, withInput(struct {
        op: Writes,
        pub const capabilities = .{.read_only};
    }));
    try expectMistake(weaker, withInput(struct {
        op: Fetches,
        pub const capabilities = .{.read_only};
    }));
    try expectMistake(weaker, withInput(struct {
        op: Fetches,
        pub const capabilities = .{.mutating};
    }));
    // An undeclared operation does not hide the others.
    try expectMistake(weaker, withInput(struct {
        a: Unknown,
        b: Writes,
        pub const capabilities = .{ .read_only, .network };
    }));
}

test "registry: rejects a tool that speaks for undeclared operations" {
    const undeclared = "the tool tool has undeclared operations";
    try expectMistake(undeclared, withInput(struct {
        op: Unknown,
        pub const capabilities = .{.read_only};
    }));
    try expectMistake(undeclared, withInput(struct {
        op: Unknown,
        pub const capabilities = .{ .read_only, .network };
    }));
    try expectMistake(undeclared, withInput(struct {
        op: Unknown,
        pub const capabilities = .{.mutating};
    }));
    // One member without a tag is enough.
    try expectMistake(undeclared, withInput(struct {
        op: union(enum) {
            read,
            purge,
            pub const capabilities = .{ .read = .{.read_only} };
        },
        pub const capabilities = .{.read_only};
    }));
}

test "registry: rejects wrong capabilities" {
    try testing.expectEqual(null, mistakeOf(withTags(.{ .read_only, .network })));
    try testing.expectEqual(null, mistakeOf(withTags(.{Capability.mutating})));
    try expectMistake("unknown capability of ", withTags(.{ .read_only, .disk }));
    try expectMistake("repeated capability of ", withTags(.{ .read_only, .read_only }));
    try expectMistake("either read_only or mutating", withTags(.{ .read_only, .mutating }));
    try expectMistake("either read_only or mutating", withTags(.{.network}));
    try expectMistake("either read_only or mutating", withTags(.{}));
    try expectMistake("must be a tuple of tags", withTags(.read_only));
    try expectMistake("must be a tuple of tags", withTags(.{"read_only"}));
    try expectMistake("must be a tuple of tags", withTags(.{ .read_only = true }));

    try expectMistake("a missing member", withCommand(union(enum) {
        a,
        pub const capabilities = .{ .b = .{.read_only} };
    }));
    try expectMistake("a missing member", withInput(struct {
        op: union(enum) {
            a,
            pub const capabilities = .{ .b = .{.read_only} };
        },
    }));
    try expectMistake("for each member", withCommand(union(enum) {
        a,
        pub const capabilities = .{.read_only};
    }));
    try expectMistake("must be a tuple of tags", withCommand(struct {
        a: u8,
        pub const capabilities = .{ .a = .{.read_only} };
    }));
    try expectMistake("only subcommands of this command", withCommand(union(enum) {
        a: union(enum) { b },
        pub const capabilities = .{ .a = .{.read_only} };
    }));
}

test "registry: rejects capabilities that are not read" {
    const unread = "are not read here";
    const Tagged = struct {
        pub const capabilities = .{.read_only};
    };
    try expectMistake(unread, withCommand(union(enum) { a: Tagged }));
    try expectMistake(unread, withCommand(struct { group: ?Tagged }));
    try expectMistake(unread, withCommand(struct { items: []const struct { inner: Tagged } }));
    try expectMistake(unread, withCommand(struct { op: Reads }));
    try expectMistake(unread, withInput(struct { inner: struct { op: Reads } }));
    try expectMistake(unread, withInput(struct { op: union(enum) { a: Tagged } }));
    try expectMistake(unread, withInput(struct {
        kind: enum {
            a,
            pub const capabilities = .{.read_only};
        },
    }));
}

test "registry: capabilities that another command or tool reads are not read" {
    const unread = "are not read here";
    const reader: mcp.Tool = .{ .name = "a", .description = "", .Input = struct { op: Writes } };
    const hiding: mcp.Tool = .{ .name = "b", .description = "", .Input = struct { op: Reads, inner: struct { op: Writes } } };
    try testing.expectEqual(null, mistakeOf(.{ .name = "demo", .tools = &.{reader} }));
    try expectMistake(unread, .{ .name = "demo", .tools = &.{hiding} });
    try expectMistake(unread, .{ .name = "demo", .tools = &.{ reader, hiding } });
    try expectMistake(unread, .{ .name = "demo", .tools = &.{ hiding, reader } });

    // The same type as subcommands, as an operation, and as the value of a flag.
    try expectMistake(unread, .{ .name = "demo", .Command = Writes, .tools = &.{hiding} });
    try expectMistake(unread, .{ .name = "demo", .Command = struct { items: []const Writes }, .tools = &.{reader} });
    try expectMistake(unread, withCommand(union(enum) { a: Writes, b: struct { items: []const Writes } }));
    try testing.expectEqual(null, mistakeOf(.{ .name = "demo", .Command = Writes, .tools = &.{reader} }));

    // Within one tool, the operations are known wherever they are.
    const both = comptime of(withInput(struct { op: Writes, inner: struct { op: Writes } }));
    try testing.expectEqualDeep(@as(?[]const Capability, &.{.mutating}), both.tools[0].capabilities);
}

test "registry: rejects names that a policy could not match" {
    for ([_][]const u8{ "demo", "a", "A-b_9" }) |name| try testing.expect(isName(name));
    for ([_][]const u8{ "", "a.b", "a b", "a/b", "a*", "\xc3\xbc", "a\n" }) |name| try testing.expect(!isName(name));
    try expectMistake("name of a program", .{ .name = "my demo" });
    try expectMistake("name of a command", withCommand(union(enum) { @"a.b" }));
    try expectMistake("name of a command", withCommand(union(enum) { a: union(enum) { @"*" } }));
    inline for (.{ "", ".", "a..b", ".a", "a.", "a/b", "a b" }) |name| {
        try expectMistake("name of a tool", .{ .name = "demo", .tools = &.{.{ .name = name, .description = "", .Input = struct {} }} });
    }
    try testing.expectEqual(null, mistakeOf(.{ .name = "demo", .tools = &.{.{ .name = "x.y-z", .description = "", .Input = struct {} }} }));
}

test "registry: rejects repeated names and codes" {
    const tool: mcp.Tool = .{ .name = "demo.a", .description = "", .Input = struct {} };
    try expectMistake("a name is given twice: demo.a", .{ .name = "demo", .tools = &.{ tool, tool } });
    try expectMistake("a name is given twice: demo.a", .{ .name = "demo", .Command = union(enum) { a }, .tools = &.{tool} });
    try expectMistake("a name is given twice: demo.a-b", withCommand(union(enum) { a_b, @"a-b" }));
    try expectMistake("same name: read", withInput(struct { a: Reads, b: union(enum) { read } }));

    inline for (.{ 0, 2 }) |code| {
        try expectMistake("an exit code is given twice", .{ .name = "demo", .exit_codes = &.{.{ .code = code, .description = "" }} });
    }
    const three: ExitCode = .{ .code = 3, .description = "" };
    try expectMistake("an exit code is given twice", .{ .name = "demo", .exit_codes = &.{ three, three } });
    try expectMistake("an error code is given twice", .{
        .name = "demo",
        .Command = struct {},
        .error_codes = &.{.{ .name = "Overflow", .exit_code = 2 }},
    });
    try expectMistake("is not listed: Late", .{ .name = "demo", .error_codes = &.{.{ .name = "Late", .exit_code = 3 }} });
    try testing.expectEqual(null, mistakeOf(.{
        .name = "demo",
        .exit_codes = &.{three},
        .error_codes = &.{.{ .name = "Late", .exit_code = 3 }},
    }));
}

test "registry: assertInvariants finds each broken promise" {
    const Expected = InvariantError!void;
    const add: Command = .{ .name = "demo.add", .path = "add", .description = null, .capabilities = null, .flags = &.{} };
    const flag: Flag = .{ .name = "url", .description = null, .type = "string", .default = null, .required = true, .repeatable = false };
    const undo: Operation = .{ .name = "undo", .description = null, .capabilities = null };
    const tool: Tool = .{ .name = "files", .description = "", .capabilities = null, .operations = &.{undo} };
    const codes = [_]ExitCode{ .{ .code = 0, .description = "" }, .{ .code = 2, .description = "" } };
    const good: Registry = .{
        .name = "demo",
        .description = "",
        .commands = &.{add},
        .tools = &.{tool},
        .exit_codes = &codes,
        .error_codes = &.{.{ .name = "Usage", .exit_code = 2 }},
    };
    try good.assertInvariants();

    // `good` or one of its items with other values in some fields.
    const with = struct {
        fn with(item: anytype, changes: anytype) @TypeOf(item) {
            var result = item;
            inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(result, name) = @field(changes, name);
            return result;
        }
    }.with;
    const Case = struct { Expected, Registry };
    // At compile time, so that the lists inside of `with` stay valid.
    const cases = comptime [_]Case{
        .{ error.InvalidName, with(good, .{ .name = "" }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .name = "demo.a..b", .path = "a  b" })} }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = "" })} })} }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = "a b" })} })} }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = "a=b" })} })} }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = "a\n" })} })} }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = "\u{e9}" })} })} }) },
        .{ error.InvalidName, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = &@as([fields.MAX_NAME_BYTES + 1]u8, @splat('n')) })} })} }) },
        .{ {}, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = &@as([fields.MAX_NAME_BYTES]u8, @splat('n')) })} })} }) },
        .{ {}, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .name = "listen.port" })} })} }) },
        .{ error.InvalidName, with(good, .{ .tools = &.{with(tool, .{ .name = "files." })} }) },
        .{ error.InvalidPath, with(good, .{ .name = "other" }) },
        .{ error.InvalidPath, with(good, .{ .commands = &.{with(add, .{ .path = "rm" })} }) },
        .{ error.InvalidPath, with(good, .{ .commands = &.{ with(add, .{ .name = "demo", .path = "" }), add } }) },
        .{ {}, with(good, .{ .commands = &.{with(add, .{ .name = "demo", .path = "" })} }) },
        .{ error.InvalidFlag, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .default = "1" })} })} }) },
        .{ error.InvalidFlag, with(good, .{ .commands = &.{with(add, .{ .flags = &.{with(flag, .{ .repeatable = true })} })} }) },
        .{ error.InvalidCapabilities, with(good, .{ .commands = &.{with(add, .{ .capabilities = &.{} })} }) },
        .{ error.InvalidCapabilities, with(good, .{ .commands = &.{with(add, .{ .capabilities = &.{ .read_only, .network } })} }) },
        .{ error.InvalidCapabilities, with(good, .{ .commands = &.{with(add, .{ .capabilities = &.{ .mutating, .read_only } })} }) },
        .{ error.UncoveredOperation, with(good, .{ .tools = &.{with(tool, .{ .capabilities = &.{.mutating} })} }) },
        .{ {}, with(good, .{ .tools = &.{with(tool, .{ .capabilities = &.{ .mutating, .network } })} }) },
        .{ error.Unsorted, with(good, .{ .commands = &.{ add, add } }) },
        .{ error.Unsorted, with(good, .{ .commands = &.{with(add, .{ .flags = &.{ flag, flag } })} }) },
        .{ error.Unsorted, with(good, .{ .tools = &.{with(tool, .{ .operations = &.{ undo, with(undo, .{ .name = "add" }) } })} }) },
        .{ error.Unsorted, with(good, .{ .exit_codes = &.{ codes[1], codes[0] } }) },
        .{ error.RepeatedName, with(good, .{ .tools = &.{with(tool, .{ .name = "demo.add" })} }) },
        .{ error.UnlistedExitCode, with(good, .{ .exit_codes = codes[0..1], .error_codes = &.{} }) },
        .{ error.UnlistedExitCode, with(good, .{ .error_codes = &.{ErrorCode{ .name = "Usage", .exit_code = 3 }} }) },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try testing.expectEqual(case[0], case[1].assertInvariants());
    }
}
