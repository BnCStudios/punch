//! Keeps `AGENTS.md` and `llms.txt` equal to the types of a program.
//!
//!     notes docs            writes both files
//!     notes docs --check    fails when one of them, or the README, is out of date
//!
//! `zig build docs` and `zig build check-docs` run these.

const std = @import("std");
const punch = @import("punch");
const projection = punch.projection;

const Command = union(enum) {
    /// Add a note
    add: struct {
        /// Text of the note
        text: []const u8,
        /// Words to find it by
        tag: []const []const u8 = &.{},

        pub const descriptions = punch.docs(@embedFile("main.zig"), "Command.add");
    },
    /// List the notes
    list: struct {
        /// Notes to show at most
        limit: u16 = 20,
        /// Which notes come first
        order: enum { newest, oldest } = .newest,

        pub const descriptions = punch.docs(@embedFile("main.zig"), "Command.list");
    },
    /// Write the texts for agents
    docs: struct {
        /// Compare the files instead of writing them
        check: bool,
        /// Directory of the files
        dir: []const u8 = ".",

        pub const descriptions = punch.docs(@embedFile("main.zig"), "Command.docs");
    },

    pub const descriptions = punch.docs(@embedFile("main.zig"), "Command");
    pub const capabilities = .{ .add = .{.mutating}, .list = .{.read_only}, .docs = .{.mutating} };
};

const program: punch.registry.Program = .{
    .name = "notes",
    .description = "Keeps short notes.",
    .Command = Command,
    .exit_codes = &.{.{ .code = 1, .description = "A file is out of date" }},
};

const registry = punch.registry.of(program);

comptime {
    punch.manifest.assertDocumented(program);
}

const README_TOO_LONG = std.fmt.comptimePrint("README.md: more than {d} bytes\n", .{projection.DEFAULT_MAX_BYTES});

const File = struct { name: []const u8, options: projection.Options };

const files = [_]File{
    .{ .name = "AGENTS.md", .options = .{ .format = .agents_md } },
    .{ .name = "llms.txt", .options = .{ .format = .llms_txt } },
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [punch.cli.MAX_USAGE_BYTES]u8 = undefined;
    const command = switch (punch.manifest.start(program, args[1..], &buffer)) {
        .run => |command| command,
        .exit => |exit| {
            const file: std.Io.File = if (exit.code == 0) .stdout() else .stderr();
            try file.writeStreamingAll(init.io, exit.text);
            return exit.code;
        },
    };
    switch (command) {
        .add, .list => {
            try std.Io.File.stdout().writeStreamingAll(init.io, "This example has no notes.\n");
            return 0;
        },
        .docs => |docs| {
            var dir = try std.Io.Dir.cwd().openDir(init.io, docs.dir, .{});
            defer dir.close(init.io);
            return if (docs.check) checkFiles(init.io, dir) else writeFiles(init.io, dir);
        },
    }
}

fn writeFiles(io: std.Io, dir: std.Io.Dir) !u8 {
    for (files) |file| {
        var buffer: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
        const text = try projection.write(registry, file.options, &buffer);
        try dir.writeFile(io, .{ .sub_path = file.name, .data = text });
    }
    return 0;
}

fn checkFiles(io: std.Io, dir: std.Io.Dir) !u8 {
    var code: u8 = 0;
    var out: [projection.DEFAULT_MAX_BYTES]u8 = undefined;
    // One byte more than a file may have, so a longer one is not cut to size.
    var buffer: [projection.DEFAULT_MAX_BYTES + 1]u8 = undefined;
    for (files) |file| {
        const current = try dir.readFile(io, file.name, &buffer);
        const exit = projection.gate(registry, file.options, file.name, current, &out);
        try std.Io.File.stderr().writeStreamingAll(io, exit.text);
        code = @max(code, exit.code);
    }
    // This one is written by hand, so only its commands and flags are checked.
    const readme = try dir.readFile(io, "README.md", &buffer);
    if (readme.len == buffer.len) {
        // The rest was not read, so it could cite anything.
        try std.Io.File.stderr().writeStreamingAll(io, README_TOO_LONG);
        return 1;
    }
    const exit = projection.gateReferences(registry, "README.md", readme, &out);
    try std.Io.File.stderr().writeStreamingAll(io, exit.text);
    return @max(code, exit.code);
}
