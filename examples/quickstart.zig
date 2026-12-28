const std = @import("std");
const punch = @import("punch");
const testing = std.testing;

const Command = union(enum) {
    /// Serve a directory
    serve: struct {
        /// Directories to serve
        root: []const []const u8,
        listen: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        verbose: bool,

        pub const descriptions = punch.docs(@embedFile("quickstart.zig"), "Command.serve");
    },
    /// Print the version
    version,

    pub const descriptions = punch.docs(@embedFile("quickstart.zig"), "Command");
    pub const capabilities = .{ .serve = .{ .network, .read_only }, .version = .{.read_only} };
};

test "cli" {
    var buffer: [punch.cli.MAX_USAGE_BYTES]u8 = undefined;
    const args = [_][:0]const u8{ "serve", "--root", "a", "--root", "b", "--listen.port=80" };
    // `.exit` has the text to print and the exit code, for `--help` or a mistake.
    const serve = switch (punch.cli.start(Command, "demo", &args, &buffer)) {
        .run => |command| command.serve,
        .exit => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(2, serve.root.len);
    try testing.expectEqual(80, serve.listen.port);

    const help = punch.cli.start(Command, "demo", &.{ "serve", "--help" }, &buffer).exit;
    try testing.expectEqual(0, help.code);
    try testing.expectEqualStrings(
        \\Usage: demo serve [options]
        \\
        \\Serve a directory
        \\
        \\Options:
        \\  --root <string> (repeatable)
        \\      Directories to serve
        \\  --listen.host <string> (default: "localhost")
        \\  --listen.port <u16> (default: 8080)
        \\  --verbose (optional)
        \\  --help
        \\      Show this text
        \\
    , help.text);
}

const User = struct { id: u64, name: []const u8, tags: []const []const u8 = &.{} };

test "json" {
    var out: [128]u8 = undefined;
    const users: []const User = &.{ .{ .id = 7, .name = "Ann", .tags = &.{"admin"} }, .{ .id = 8, .name = "Bo" } };
    const text = try punch.json.stringify([]const User, users, &out);
    try testing.expectEqualStrings(
        \\[{"id":7,"name":"Ann","tags":["admin"]},{"id":8,"name":"Bo","tags":[]}]
    , text);

    // Strings and slices of the result are stored here.
    var buffer: [256]u8 = undefined;
    try testing.expectEqualDeep(users, try punch.json.parse([]const User, text, &buffer));
}

const ListPosts = punch.http.Route(.{
    .method = .GET,
    .path = "/users/:id/posts",
    .Params = struct { id: u64 },
    .Query = struct { tag: []const []const u8 = &.{}, page: u32 = 1 },
    .Response = []const User,
});

const Upload = punch.http.Route(.{
    .method = .POST,
    .path = "/uploads",
    .Form = struct { owner: User, bundle: punch.http.File },
});

test "http" {
    var out: [512]u8 = undefined;
    var buffer: [256]u8 = undefined;
    // The client builds the target, and the server matches it.
    const target = try ListPosts.formatTarget(.{ .id = 7 }, .{ .tag = &.{ "a", "b c" } }, &out);
    try testing.expectEqualStrings("/users/7/posts?tag=a&tag=b%20c&page=1", target);
    const method = punch.http.Method.fromString("GET").?;
    const params = (try ListPosts.match(method, target, &.{})).?;
    try testing.expectEqual(7, params.id);
    const query = try ListPosts.parseQuery(target, &buffer);
    try testing.expectEqualStrings("b c", query.tag[1]);

    // A multipart form, where the struct `owner` is a JSON part.
    const body = try Upload.encodeForm(.{
        .owner = .{ .id = 7, .name = "Ann" },
        .bundle = .{ .filename = "a.zip", .content_type = "application/zip", .data = "PK" },
    }, "random", &out);
    const form = try Upload.decodeForm("multipart/form-data; boundary=random", body, &buffer);
    try testing.expectEqualStrings("Ann", form.owner.name);
    try testing.expectEqualStrings("a.zip", form.bundle.filename);
}

const Operation = union(enum) {
    /// Rename a file
    rename: struct { from: []const u8, to: []const u8 },
    /// Undo the last change
    undo,

    pub const descriptions = punch.docs(@embedFile("quickstart.zig"), "Operation");
    pub const capabilities = .{ .rename = .{.mutating}, .undo = .{.mutating} };
};

const Edit = struct { ops: []const Operation };

const tools = [_]punch.mcp.Tool{.{ .name = "files", .description = "Change files", .Input = Edit }};

test "mcp" {
    // The result of `tools/list`, as a string constant.
    const list = comptime punch.mcp.toolList(&tools, .compact);
    try testing.expect(std.mem.find(u8, list, "\"rename\"") != null);
    // The arguments of one operation, on demand.
    const rename = punch.mcp.describe(Operation, "rename").?;
    try testing.expect(std.mem.find(u8, rename, "Rename a file") != null);
    // The arguments of a call.
    var buffer: [128]u8 = undefined;
    const edit = try punch.json.parse(Edit,
        \\{"ops":[{"rename":{"from":"a","to":"b"}},{"undo":{}}]}
    , &buffer);
    try testing.expectEqualStrings("b", edit.ops[0].rename.to);
}

const program: punch.registry.Program = .{
    .name = "demo",
    .description = "Serve and change files",
    .Command = Command,
    .tools = &tools,
    .exit_codes = &.{.{ .code = 1, .description = "The port is in use" }},
    .error_codes = &.{.{ .name = "AddressInUse", .exit_code = 1 }},
};

test "manifest" {
    // Same as `punch.cli.start`, but also answers `demo --agent-manifest`.
    const exit = punch.manifest.start(program, &.{"--agent-manifest"}, &.{}).exit;
    try testing.expectEqual(0, exit.code);
    try testing.expectEqualStrings(comptime punch.manifest.json(program), exit.text);

    // The same facts as data.
    const registry = comptime punch.registry.of(program);
    try testing.expectEqualStrings("demo.serve", registry.commands[0].name);
    try testing.expectEqual(.network, registry.commands[0].capabilities.?[0]);
    // The tool covers its operations.
    try testing.expectEqual(.mutating, registry.tools[0].capabilities.?[0]);
}

test "projection" {
    const projection = punch.projection;
    const registry = comptime punch.registry.of(program);
    var buffer: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    var out: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    const text = try projection.write(registry, .{ .format = .agents_md }, &buffer);
    try testing.expect(std.mem.find(u8, text, "| `demo serve` | network, read_only | Serve a directory |") != null);

    // For a `--check` flag: the code is 0 while the file is what `write` gives.
    try testing.expectEqual(0, projection.gate(registry, .{ .format = .agents_md }, "AGENTS.md", text, &out).code);
    // In a text written by hand, the commands and flags must exist.
    const exit = projection.gateReferences(registry, "README.md", "Run `demo serve --prot 80`", &out);
    try testing.expectEqual(1, exit.code);
    try testing.expectEqualStrings("README.md:1:17: unknown flag: --prot\n", exit.text);
}
