# punch

Most programs describe the same thing several times: once in the code that reads
the flags, again in the help text, and again in the docs, until the copies stop
agreeing. With punch you write one Zig type, and the rest is made from it when
the program compiles, so there is no second copy to go out of date.

Command line flags, JSON, HTTP routes, MCP tool schemas, and a manifest and docs
for agents, derived at compile time from plain Zig types. One type is the parser,
the encoder, the usage text, and the schema.

- No allocation and no I/O: results go into buffers that you pass in.
- No dependencies and no operating system: all of it compiles for
  `wasm32-freestanding`.
- Bounded: every limit is a public `MAX_*` constant, and exceeding one is an
  error, or a compile error when the type itself is too large.

Needs Zig 0.17.1 or newer.

## Install

    zig fetch --save https://github.com/William-BnCRocks/punch/archive/refs/tags/v0.2.0.tar.gz

```zig
// build.zig
exe.root_module.addImport("punch", b.dependency("punch", .{
    .target = target,
    .optimize = optimize,
}).module("punch"));
```

The examples below are from [`examples/quickstart.zig`](examples/quickstart.zig),
which `zig build test` runs.

## Command line

```zig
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
```

- A union is a choice of subcommands. For a program without them, use a struct.
- Slices are repeated flags, nested structs are `--outer.inner`, and other types
  are given as JSON.
- `punch.docs` reads the doc comments of a type at compile time, for usage texts
  and MCP schemas. `pub const descriptions = .{ .port = "..." }` works as well.
- `parse` and `parseInto` return an error instead of a text.

## JSON

```zig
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
```

Parsing is strict: unknown, repeated, and missing fields are errors, and a field
may be left out only when it has a default or is optional. Structs, slices,
arrays, tagged unions, enums, and optionals nest up to `MAX_DEPTH`.

## HTTP

```zig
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
```

- `parseQuery`, `formatQuery`, `parseForm`, and `formatForm` do the same without
  a route. Queries and forms are as strict as JSON, but an absent slice is empty.
- `parseQueryWith` takes `QueryOptions`, which are off by default.
  `.ignore_unknown = true` skips names that are not fields, such as the ones that
  trackers and OAuth servers add. `.empty_is_null = true` reads `?kind=` as null
  when `kind` is optional. Without it that is an empty string, or an error if the
  field is not a string.
- To stream a large upload, use `boundaryOf` and `Part.parseHeaders` on the
  pieces that you read.
- Nothing here opens a connection or uses the HTTP code of the standard library.

## MCP

```zig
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
```

## Agent manifest

`demo --agent-manifest` prints what the program offers, so that an agent does not
have to guess it from usage texts, and a policy can tell which commands are safe.

```zig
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
```

The text is one line of JSON with a line feed at the end. It is the same for
every target and optimize mode. Keys and lists are sorted, and a value that is
missing is `null`, not left out:

| Key | Value |
| :--- | :--- |
| `schema_version` | `1`, and higher after an incompatible change |
| `name`, `description` | of the program |
| `commands` | `name` (`demo.serve`), `path` (`serve`), `description`, `capabilities`, `flags` |
| `commands[].flags` | `name` (`--root`), `type`, `default`, `required`, `repeatable`, `description` |
| `tools` | `name`, `description`, `capabilities`, `operations` |
| `tools[].operations` | `name`, `description`, `capabilities` |
| `exit_codes` | `code`, `description` |
| `error_codes` | `name`, `exit_code` |

- `type` is `string`, `bool`, `json`, an enum as `a|b`, or a number type as `u16`,
  and `default` is a text as in the usage. A flag of an optional struct is not
  `required`, although it may be once another flag of that struct is given.
- Capabilities are `read_only` or `mutating`, and also `network`. `null` means that
  the program does not declare them. Treat that as not safe. They are what the
  program says about itself, and punch does not enforce them.
- A tool without its own `pub const capabilities = .{.read_only};` in its input
  gets the ones that cover its operations, or `null` when one of them, or a union
  further inside of the input, does not declare any. Declaring less than the
  operations do, or a wrong name or tag, is a compile error. So is anything but
  `.{ .mutating, .network }` for a tool with an undeclared operation.
- Names have only ASCII letters, digits, `_`, and `-` between single dots, so a
  policy can match `demo.serve` or `demo.remote.*`.
- `comptime { punch.manifest.assertDocumented(program); }` turns missing
  descriptions and capabilities into one compile error that lists all of them.

## Docs for agents

`punch.projection` writes an `AGENTS.md` or `llms.txt` from the same program, and
checks that it, and the texts you write by hand, stay true.

```zig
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
```

- `write` gives the whole text or an error, never a part. More than `max_bytes`,
  by default 6 KiB, is `error.OverBudget`, and `size` tells how much is needed.
  Descriptions are escaped, so they cannot break the tables.
- `gate` fails with one line, such as `AGENTS.md:12:3: differs from the program`,
  when any byte differs, or when a doc comment cites a command or flag that does
  not exist. `gateReferences` checks only what a text cites. `check`,
  `checkDescriptions`, and `checkReferences` give the same as data.
- Checked are code that starts with the program, as in `demo serve --root a` or
  `demo.serve`, with the flags of that command, and a `--flag` in plain text or
  alone in code, which any command may have. Fenced blocks count when they are
  shell or have no language. Code of other programs, such as `git push --force`,
  is skipped. Write `\--flag` for any other flag, and `./demo.toml` for a file.
- [`examples/agent_docs`](examples/agent_docs/main.zig) is a whole program with
  `docs` and `docs --check` commands.

## Development

- `zig build test` - all tests, the quickstart, and the check below
- `zig build check-wasm` - compile every module for `wasm32-freestanding`
- `zig build audit` - the tests in Debug and ReleaseSafe, the freestanding checks,
  [a program that must not compile](examples/undocumented.zig), and the steps below
- `zig build chaos` - random changes to registries and their texts, with fixed
  seeds. After each one, `assertInvariants` must hold. A failure prints its seed
- `zig build audit-map` - print the modules, build steps, and entrypoints
- `zig build audit-boundaries` - the license, security policy, and attributes are
  there, and no private files
- `zig build consumer-smoke` - [a package that depends on punch](examples/consumer_smoke/src/main.zig)
- `zig build hostile-consumer` - [one that treats it badly](examples/hostile_consumer/src/main.zig),
  and a search for allocators in a linked freestanding program
- `zig build check-docs` - the texts of `examples/agent_docs` are up to date. After
  a change, run `zig build docs` to write them again
- `git config core.hooksPath .githooks` - check commits, and run the audit
  before a push

The supported types are listed in the doc comments of each file in
`src/`. Agents can start at [AGENTS.md](AGENTS.md).

## Security

See [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

MIT, see [LICENSE](LICENSE).
