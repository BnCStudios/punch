//! Must not compile: `assertDocumented` lists every part of a program that has
//! no description or capabilities. `zig build check-undocumented` expects that.

const punch = @import("punch");

const Operation = union(enum) {
    /// Read a file
    read,
    write,

    pub const descriptions = punch.docs(@embedFile("undocumented.zig"), "Operation");
    pub const capabilities = .{ .read = .{.read_only} };
};

const Command = union(enum) {
    /// Serve a directory
    serve: struct { root: []const u8 },
    stop,

    pub const descriptions = punch.docs(@embedFile("undocumented.zig"), "Command");
    pub const capabilities = .{ .stop = .{.mutating} };
};

comptime {
    punch.manifest.assertDocumented(.{
        .name = "demo",
        .Command = Command,
        .tools = &.{.{ .name = "files", .description = " ", .Input = struct { ops: []const Operation } }},
    });
}
