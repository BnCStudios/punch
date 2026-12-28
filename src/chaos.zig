//! Tests that change registries and their texts at random, and check
//! `assertInvariants` after every step. The same seed gives the same steps, and
//! a failure prints its seed. To look at one alone, pass it to `run` or `derive`.

const std = @import("std");
const projection = @import("projection.zig");
const registries = @import("registry.zig");
const Capability = registries.Capability;
const Prng = std.Random.DefaultPrng;
const Registry = registries.Registry;
const testing = std.testing;

const SEEDS = 32;
const STEPS = 250;
/// Programs that are made at compile time, which is slower.
const PROGRAMS = 12;
const MAX_BYTES = 16 * 1024;

const descriptions = [_][]const u8{
    "",             "Plain words",    "a|b\n# c",        "\xff\x00\u{202E}", "``` <!--",
    "See `demo a`", "Not `demo zzz`", "Give --url here", "Not --nope",       "Run `git push --force`",
};

const capability_sets = [_]?[]const Capability{
    null, &.{.read_only}, &.{ .network, .read_only }, &.{.mutating}, &.{ .mutating, .network },
};

const Action = enum {
    toggle_command,
    toggle_flag,
    toggle_tool,
    toggle_operation,
    toggle_exit_code,
    toggle_error_code,
    declare,
    describe,
    write_file,
    damage_file,
};

/// A registry that can change, and the file that was last written from it.
const Model = struct {
    const paths = [_][]const u8{ "a", "a-b", "remote add", "remote list", "serve" };
    const flag_names = [_][]const u8{ "force", "listen.port", "root", "url" };
    const tool_names = [_][]const u8{ "demo.tool", "files", "notes" };
    const operation_names = [_][]const u8{ "add", "rename", "undo" };
    const extra_codes = [_]u8{ 1, 3, 255 };

    random: std.Random,
    description: []const u8 = "",
    commands: [paths.len]Entry(flag_names.len) = @splat(.{}),
    tools: [tool_names.len]Entry(operation_names.len) = @splat(.{}),
    has_code: [extra_codes.len]bool = @splat(false),
    has_error: [extra_codes.len]bool = @splat(false),

    format: projection.Format = .agents_md,
    file: [MAX_BYTES]u8 = undefined,
    file_len: usize = 0,

    /// A command with flags, or a tool with operations.
    fn Entry(comptime count: usize) type {
        return struct {
            is_present: bool = false,
            description: []const u8 = "",
            capabilities: ?[]const Capability = null,
            parts: [count]struct {
                is_present: bool = false,
                description: []const u8 = "",
                capabilities: ?[]const Capability = null,
            } = @splat(.{}),
        };
    }

    fn act(model: *Model, action: Action) !void {
        const random = model.random;
        const command = &model.commands[random.uintLessThan(usize, paths.len)];
        const flag = &command.parts[random.uintLessThan(usize, flag_names.len)];
        const tool = &model.tools[random.uintLessThan(usize, tool_names.len)];
        const operation = &tool.parts[random.uintLessThan(usize, operation_names.len)];
        const code = random.uintLessThan(usize, extra_codes.len);
        switch (action) {
            .toggle_command => command.is_present = !command.is_present,
            .toggle_flag => flag.is_present = !flag.is_present,
            .toggle_tool => tool.is_present = !tool.is_present,
            .toggle_operation => operation.is_present = !operation.is_present,
            .toggle_exit_code => {
                model.has_code[code] = !model.has_code[code];
                model.has_error[code] = false;
            },
            .toggle_error_code => {
                model.has_error[code] = !model.has_error[code];
                model.has_code[code] = true;
            },
            .declare => {
                const capabilities = capability_sets[random.uintLessThan(usize, capability_sets.len)];
                if (random.boolean()) command.capabilities = capabilities else operation.capabilities = capabilities;
            },
            .describe => {
                const text = descriptions[random.uintLessThan(usize, descriptions.len)];
                switch (random.uintLessThan(u8, 5)) {
                    0 => model.description = text,
                    1 => command.description = text,
                    2 => flag.description = text,
                    3 => tool.description = text,
                    else => operation.description = text,
                }
            },
            .write_file => {
                model.format = random.enumValue(projection.Format);
                var view: View = undefined;
                const text = try projection.write(view.of(model), model.options(), &model.file);
                model.file_len = text.len;
            },
            .damage_file => if (model.file_len > 0) {
                const at = random.uintLessThan(usize, model.file_len);
                if (random.boolean()) model.file_len = at else model.file[at] ^= 1;
            },
        }
    }

    fn options(model: *const Model) projection.Options {
        return .{ .format = model.format, .max_bytes = MAX_BYTES };
    }
};

/// The storage of a `Registry` with what is present in a `Model`.
const View = struct {
    flags: [Model.paths.len][Model.flag_names.len]registries.Flag,
    names: [Model.paths.len][32]u8,
    commands: [Model.paths.len]registries.Command,
    operations: [Model.tool_names.len][Model.operation_names.len]registries.Operation,
    tools: [Model.tool_names.len]registries.Tool,
    exit_codes: [Model.extra_codes.len + 2]registries.ExitCode,
    error_codes: [Model.extra_codes.len]registries.ErrorCode,

    fn of(view: *View, model: *const Model) Registry {
        var command_count: usize = 0;
        for (Model.paths, &model.commands, &view.flags, &view.names) |path, *command, *flags, *buffer| {
            if (!command.is_present) continue;
            var flag_count: usize = 0;
            for (Model.flag_names, &command.parts, 0..) |name, part, i| {
                if (!part.is_present) continue;
                flags[flag_count] = .{
                    .name = name,
                    .description = part.description,
                    .type = if (i == 0) "bool" else "string",
                    .default = if (i == 1) "8080" else null,
                    .required = i == 3,
                    .repeatable = i == 2,
                };
                flag_count += 1;
            }
            const name = std.fmt.bufPrint(buffer, "demo.{s}", .{path}) catch unreachable;
            std.mem.replaceScalar(u8, name, ' ', '.');
            view.commands[command_count] = .{
                .name = name,
                .path = path,
                .description = command.description,
                .capabilities = command.capabilities,
                .flags = flags[0..flag_count],
            };
            command_count += 1;
        }

        var tool_count: usize = 0;
        for (Model.tool_names, &model.tools, &view.operations) |tool_name, *tool, *operations| {
            if (!tool.is_present) continue;
            var count: usize = 0;
            for (Model.operation_names, &tool.parts) |name, part| {
                if (!part.is_present) continue;
                operations[count] = .{ .name = name, .description = part.description, .capabilities = part.capabilities };
                count += 1;
            }
            view.tools[tool_count] = .{
                .name = tool_name,
                .description = tool.description,
                .capabilities = coverOf(operations[0..count]),
                .operations = operations[0..count],
            };
            tool_count += 1;
        }

        var code_count: usize = 0;
        var error_count: usize = 0;
        for ([_]u8{ 0, 1, 2, 3, 255 }) |code| {
            if (std.mem.findScalar(u8, &Model.extra_codes, code)) |i| {
                if (!model.has_code[i]) continue;
                if (model.has_error[i]) {
                    view.error_codes[error_count] = .{ .name = ([_][]const u8{ "Busy", "Lost", "Other" })[i], .exit_code = code };
                    error_count += 1;
                }
            }
            view.exit_codes[code_count] = .{ .code = code, .description = "Some code" };
            code_count += 1;
        }
        return .{
            .name = "demo",
            .description = model.description,
            .commands = view.commands[0..command_count],
            .tools = view.tools[0..tool_count],
            .exit_codes = view.exit_codes[0..code_count],
            .error_codes = view.error_codes[0..error_count],
        };
    }
};

/// The capabilities that `registry.of` gives a tool with these operations.
fn coverOf(operations: []const registries.Operation) ?[]const Capability {
    if (operations.len == 0) return null;
    var is_mutating = false;
    var is_network = false;
    for (operations) |operation| {
        for (operation.capabilities orelse return null) |capability| switch (capability) {
            .mutating => is_mutating = true,
            .network => is_network = true,
            .read_only => {},
        };
    }
    return capability_sets[1 + @as(usize, @intFromBool(is_network)) + 2 * @as(usize, @intFromBool(is_mutating))];
}

/// Checks both kinds of texts, and returns the one of `options`, in `out`.
fn expectTexts(registry: Registry, options: projection.Options, out: []u8) ![]const u8 {
    const other: projection.Format = if (options.format == .agents_md) .llms_txt else .agents_md;
    for ([_]projection.Format{ other, options.format }) |format| {
        const these: projection.Options = .{ .format = format, .max_bytes = options.max_bytes };
        try projection.assertInvariants(registry, these, try projection.write(registry, these, out));
    }
    return projection.write(registry, options, out);
}

/// Makes the steps of one seed, and counts the files that `gate` accepts and
/// rejects.
fn run(seed: u64, gated: *[2]usize) !void {
    var prng: Prng = .init(seed);
    var model: Model = .{ .random = prng.random() };
    for (0..STEPS) |step| {
        const action = model.random.enumValue(Action);
        errdefer std.debug.print("chaos: seed {d} fails at step {d}, {t}\n", .{ seed, step, action });
        try model.act(action);

        var view: View = undefined;
        const registry = view.of(&model);
        try registry.assertInvariants();
        var out: [MAX_BYTES]u8 = undefined;
        const text = try expectTexts(registry, model.options(), &out);

        // The file is accepted only while it is what the program gives.
        const file = model.file[0..model.file_len];
        const is_current = std.mem.eql(u8, text, file) and projection.checkDescriptions(registry) == null;
        const exit = projection.gate(registry, model.options(), "AGENTS.md", file, &out);
        try testing.expectEqual(@intFromBool(!is_current), exit.code);
        gated[exit.code] += 1;
    }
}

test "chaos: random changes keep the invariants of registry and projection" {
    var gated: [2]usize = .{ 0, 0 };
    for (0..SEEDS) |seed| try run(seed, &gated);
    // Both results of `gate` were seen often enough to mean something.
    for (gated) |count| try testing.expect(count > 100);
}

/// A number below `count`, which depends on the seed and the place `salt`.
fn pick(comptime seed: u64, comptime salt: u64, comptime count: u64) u64 {
    comptime {
        var prng: Prng = .init(seed * 1000 + salt);
        return prng.next() % count;
    }
}

const tag_tuples = .{ .{.read_only}, .{ .read_only, .network }, .{.mutating}, .{ .network, .mutating } };

fn FlagsOf(comptime seed: u64, comptime salt: u64) type {
    return switch (pick(seed, salt, 4)) {
        0 => void,
        1 => struct { verbose: bool, root: []const []const u8 = &.{} },
        2 => struct { url: []const u8, listen: struct { port: u16 = 80, host: []const u8 = "::" } = .{} },
        else => struct { zone: ?enum { b, a } = null, count: u8, at: ?struct { x: i8, y: i8 = 1 } },
    };
}

fn CommandOf(comptime seed: u64) type {
    const Remote = union(enum) {
        rm: FlagsOf(seed, 1),
        add: FlagsOf(seed, 2),
        pub const capabilities = .{ .rm = tag_tuples[pick(seed, 3, 4)] };
    };
    const Subcommands = union(enum) {
        serve: FlagsOf(seed, 4),
        remote: if (pick(seed, 5, 2) == 0) Remote else FlagsOf(seed, 6),
        add_all: FlagsOf(seed, 7),
        pub const capabilities = .{ .add_all = tag_tuples[pick(seed, 8, 4)] };
    };
    const Flat = struct {
        last: bool,
        first: []const u8 = "",
        pub const capabilities = tag_tuples[pick(seed, 9, 4)];
    };
    return if (pick(seed, 10, 4) == 0) Flat else Subcommands;
}

fn InputOf(comptime seed: u64, comptime salt: u64) type {
    const Operation = union(enum) {
        undo,
        move: struct { to: u8 },
        add: struct { text: []const u8 },
        pub const capabilities = if (pick(seed, salt, 3) == 0) .{
            .undo = tag_tuples[pick(seed, salt + 1, 4)],
        } else .{
            .undo = tag_tuples[pick(seed, salt + 1, 4)],
            .move = tag_tuples[pick(seed, salt + 2, 4)],
            .add = tag_tuples[pick(seed, salt + 3, 4)],
        };
    };
    return struct { ops: []const Operation, dry: bool = false };
}

fn programOf(comptime seed: u64) registries.Program {
    return .{
        .name = "demo",
        .description = descriptions[pick(seed, 11, descriptions.len)],
        .Command = if (pick(seed, 12, 6) == 0) null else CommandOf(seed),
        .tools = (&[_]@import("mcp.zig").Tool{
            .{ .name = "notes", .description = "Notes", .Input = InputOf(seed, 20) },
            .{ .name = "demo.files", .description = "", .Input = InputOf(seed, 30) },
        })[0..pick(seed, 13, 3)],
        .exit_codes = &.{ .{ .code = 9, .description = "Late" }, .{ .code = 1, .description = "Early" } },
        .error_codes = (&[_]registries.ErrorCode{
            .{ .name = "Zero", .exit_code = 9 }, .{ .name = "Again", .exit_code = 1 },
        })[0..pick(seed, 14, 3)],
    };
}

/// Checks the registry of the program that a seed gives.
fn derive(comptime seed: u64) !void {
    errdefer std.debug.print("chaos: seed {d} gives a wrong registry\n", .{seed});
    const registry = comptime registries.of(programOf(seed));
    try registry.assertInvariants();
    var out: [MAX_BYTES]u8 = undefined;
    _ = try expectTexts(registry, .{ .max_bytes = MAX_BYTES }, &out);
}

test "chaos: registries of random programs keep the invariants" {
    inline for (0..PROGRAMS) |seed| try derive(seed);
}
