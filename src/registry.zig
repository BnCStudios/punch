//! What a program offers to its callers, as plain data: the commands and flags
//! of its command line, its MCP tools, and its exit and error codes.
//!
//! `manifest.zig` and `projection.zig` write texts from a `Registry`. Every
//! list in it is sorted by name in byte order, so the order of declarations
//! does not show.

const mcp = @import("mcp.zig");

/// What a command does to the world outside of it. Every command is either
/// `read_only` or `mutating`, and may use the `network` on top of that.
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
