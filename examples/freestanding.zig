//! Uses every module without an operating system. Build it with
//! `zig build check-wasm`.

const std = @import("std");
const punch = @import("punch");

const Tag = struct { name: []const u8, weight: f32 = 1 };
const Item = struct { id: u32, title: []const u8, score: f64 = 0, flags: [2]bool = .{ false, true }, tags: []const Tag = &.{} };

const PutItem = punch.http.Route(.{
    .method = .PUT,
    .path = "/items/:id",
    .Params = struct { id: u32 },
    .Query = struct { tag: []const []const u8 = &.{}, near: ?struct { lat: f64, lon: f64 } = null },
    .Request = Item,
    .Response = Item,
});

const Upload = punch.http.Route(.{
    .method = .POST,
    .path = "/uploads",
    .Form = struct { item: Item, file: punch.http.File },
});

const Operation = union(enum) {
    /// Store an item
    put: Item,
    clear,

    pub const descriptions = punch.docs(@embedFile("freestanding.zig"), "Operation");
};
const Batch = struct { ops: []const Operation };

const tools = [_]punch.mcp.Tool{.{ .name = "items", .description = "Items", .Input = Batch }};

const Command = union(enum) {
    put: struct { id: u32 = 1, tag: []const Tag },
    clear,

    pub const capabilities = .{ .put = .{.mutating}, .clear = .{.mutating} };
};

const program: punch.registry.Program = .{ .name = "items", .Command = Command, .tools = &tools };

// The same text as on every other target.
comptime {
    @setEvalBranchQuota(10_000);
    const start =
        \\{"commands":[{"capabilities":["mutating"],"description":null,"flags":[],"name":"items.clear","path":"clear"},
    ++
        \\{"capabilities":["mutating"],"description":null,"flags":[
    ++
        \\{"default":"1","description":null,"name":"--id","repeatable":false,"required":false,"type":"u32"},
    ++
        \\{"default":null,"description":null,"name":"--tag","repeatable":true,"required":false,"type":"json"}],
    ;
    std.debug.assert(std.mem.startsWith(u8, punch.manifest.json(program), start));
}

var input: [4096]u8 = undefined;
var output: [4096]u8 = undefined;
var storage: [4096]u8 = undefined;

export fn inputPointer() [*]u8 {
    return &input;
}

/// Decodes and encodes an `Item`. Returns the output size, or 0 on failure.
export fn roundTrip(len: usize) usize {
    if (len > input.len) return 0;
    const item = PutItem.decodeRequest(input[0..len], &storage) catch return 0;
    return (PutItem.encodeResponse(item, &output) catch return 0).len;
}

/// Decodes the target of a request and encodes it again.
export fn target(method_len: usize, len: usize) usize {
    if (method_len > len or len > input.len) return 0;
    const method = punch.http.Method.fromString(input[0..method_len]) orelse return 0;
    const text = input[method_len..len];
    const params = (PutItem.match(method, text, &.{}) catch return 0) orelse return 0;
    const query = PutItem.parseQuery(text, &storage) catch return 0;
    return (PutItem.formatTarget(params, query, &output) catch return 0).len;
}

/// Decodes a form whose boundary is `b` and encodes it again.
export fn form(len: usize) usize {
    if (len > input.len) return 0;
    const value = Upload.decodeForm("multipart/form-data; boundary=b", input[0..len], &storage) catch return 0;
    return (Upload.encodeForm(value, "b", &output) catch return 0).len;
}

/// Runs a command with one argument, which must be zero-terminated. Without
/// that argument, returns the size of the manifest.
export fn command(len: usize) usize {
    if (len >= input.len or input[len] != 0) return 0;
    const args = [_][:0]const u8{ "put", input[0..len :0] };
    const outcome = if (len == 0)
        punch.manifest.start(program, &.{punch.manifest.FLAG}, &storage)
    else
        punch.manifest.start(program, &args, &storage);
    return switch (outcome) {
        .run => |chosen| chosen.put.tag.len,
        .exit => |exit| exit.text.len,
    };
}

/// Compares a file with the text for agents, and checks what the file cites.
/// Returns the size of the reason, or 0 when all is right.
export fn check(len: usize) usize {
    if (len > input.len) return 0;
    const registry = comptime punch.registry.of(program);
    const file = punch.projection.gate(registry, .{}, "AGENTS.md", input[0..len], &output);
    return file.text.len + punch.projection.gateReferences(registry, "README.md", input[0..len], &output).text.len;
}

/// Decodes a tool call. Returns the number of operations, or the size of the
/// schemas when it is not valid.
export fn call(len: usize) usize {
    if (len > input.len) return 0;
    const batch = punch.json.parse(Batch, input[0..len], &storage) catch {
        const detail = punch.mcp.describe(Operation, input[0..len]) orelse "";
        return detail.len + (comptime punch.mcp.toolList(&tools, .full)).len;
    };
    return batch.ops.len;
}
