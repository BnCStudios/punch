//! Command line flags, JSON, HTTP routes, MCP tool schemas, and a manifest and
//! texts of them for agents, derived at compile time from plain Zig types.
//!
//! Nothing here allocates or does I/O. Every limit is a public `MAX_*`
//! constant, and results are written only to storage supplied by the caller.

const std = @import("std");

pub const cli = @import("cli.zig");
pub const docs = @import("docs.zig").docs;
pub const http = @import("http.zig");
pub const json = @import("json.zig");
pub const manifest = @import("manifest.zig");
pub const mcp = @import("mcp.zig");
pub const projection = @import("projection.zig");
pub const registry = @import("registry.zig");

test {
    _ = cli;
    _ = @import("chaos.zig");
    _ = @import("docs.zig");
    _ = @import("fields.zig");
    _ = http;
    _ = json;
    _ = manifest;
    _ = mcp;
    _ = projection;
    _ = registry;
    _ = @import("multipart.zig");
    _ = @import("percent.zig");
    _ = @import("storage.zig");
}

test "no module depends on the HTTP implementation of the standard library" {
    inline for (.{
        "cli.zig",       "docs.zig",    "fields.zig",     "http.zig",
        "json.zig",      "mcp.zig",     "manifest.zig",   "registry.zig",
        "multipart.zig", "percent.zig", "projection.zig", "root.zig",
        "storage.zig",   "chaos.zig",
    }) |name| {
        try std.testing.expectEqual(null, std.mem.find(u8, @embedFile(name), "std" ++ ".http"));
    }
}
