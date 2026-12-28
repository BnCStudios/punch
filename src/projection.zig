//! Markdown for agents, written from a `Registry`, and checks that keep such
//! texts true.
//!
//! `write` gives an `AGENTS.md` or an `llms.txt`, and `check` compares one with
//! the file in the repository. `checkReferences` finds commands and flags in any
//! Markdown that the program does not have, and says what counts as one.
//! `checkDescriptions` does the same in the descriptions of the program itself.
//! `gate` and `gateReferences` turn these into the result of a `--check` flag.
//! The caller reads and writes files.

const std = @import("std");
const cli = @import("cli.zig");
const manifest = @import("manifest.zig");
const registries = @import("registry.zig");
const Registry = registries.Registry;
const Writer = std.Io.Writer;

/// Small enough to be in every prompt.
pub const DEFAULT_MAX_BYTES = 6 * 1024;
/// Bytes of a name, or of a cited command or flag, in the text of `gate`.
pub const MAX_SHOWN_BYTES = 80;
/// Backticks around a code span. A longer run is read as text.
pub const MAX_BACKTICKS = 32;

pub const Format = enum {
    /// Headings and tables.
    agents_md,
    /// A title, a summary, and lists, which is shorter.
    llms_txt,
};

pub const Options = struct {
    format: Format = .agents_md,
    /// The largest text that is allowed.
    max_bytes: usize = DEFAULT_MAX_BYTES,
};

pub const WriteError = error{
    /// The text is larger than `max_bytes`. `size` tells how large it is.
    OverBudget,
    /// The text is within `max_bytes` but does not fit into `out`.
    NoSpaceLeft,
};

/// Writes the text into `out` and returns the written part. After an error the
/// contents of `out` are undefined.
///
/// Texts of the registry stay on one line and cannot add structure. Line breaks
/// and tabs become a space, and control characters, invalid UTF-8, and characters
/// that change the direction of the text become U+FFFD. A backslash is put before
/// backslashes, backticks, `|`, the start of a tag or link, the start of a block,
/// and a `--flag` that no command has. `checkDescriptions` reports such a flag.
pub fn write(registry: Registry, options: Options, out: []u8) WriteError![]const u8 {
    var text: Text = .{ .out = out };
    writeAll(registry, options.format, &text);
    return text.finish(options.max_bytes);
}

/// The bytes that `write` needs, whatever `max_bytes` is. The largest `usize`
/// also stands for all that is larger.
pub fn size(registry: Registry, format: Format) usize {
    var text: Text = .{ .out = &.{} };
    writeAll(registry, format, &text);
    return text.len;
}

pub const InvariantError = error{
    /// Larger than `max_bytes`.
    OverBudget,
    /// Not the number of bytes that `size` gives.
    WrongSize,
    /// Not UTF-8, or it has a control character besides line feeds, or does not
    /// end with exactly one of them.
    InvalidText,
    /// It cites what the program does not have.
    BrokenReference,
};

/// Checks what `write` promises about its result `text`, whatever the texts in
/// the registry are. `check` compares the contents.
pub fn assertInvariants(registry: Registry, options: Options, text: []const u8) InvariantError!void {
    if (text.len > options.max_bytes) return error.OverBudget;
    if (text.len != size(registry, options.format)) return error.WrongSize;
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidText;
    var points = view.iterator();
    while (points.nextCodepoint()) |point| if (point != '\n' and isControl(point)) return error.InvalidText;
    if (!std.mem.endsWith(u8, text, "\n") or std.mem.endsWith(u8, text, "\n\n")) return error.InvalidText;
    if (checkReferences(registry, text) != null) return error.BrokenReference;
}

/// Keeps what fits, and counts the rest.
const Text = struct {
    out: []u8,
    len: usize = 0,
    /// More bytes than a `usize` can count, which are over any budget. `len`
    /// is then the largest one.
    is_uncountable: bool = false,

    fn add(text: *Text, bytes: []const u8) void {
        if (text.is_uncountable) return;
        if (text.len < text.out.len) {
            const free = text.out[text.len..];
            const count = @min(free.len, bytes.len);
            @memcpy(free[0..count], bytes[0..count]);
        }
        text.len = std.math.add(usize, text.len, bytes.len) catch {
            text.is_uncountable = true;
            text.len = std.math.maxInt(usize);
            return;
        };
    }

    fn finish(text: Text, max_bytes: usize) WriteError![]const u8 {
        if (text.is_uncountable or text.len > max_bytes) return error.OverBudget;
        if (text.len > text.out.len) return error.NoSpaceLeft;
        return text.out[0..text.len];
    }

    fn addCode(text: *Text, code: u8) void {
        var digits: [3]u8 = undefined;
        text.add(std.fmt.bufPrint(&digits, "{d}", .{code}) catch unreachable);
    }
};

/// Whether a text comes first in its line, where a `#` is a heading.
const Place = enum { line_start, inside };

fn writeAll(registry: Registry, format: Format, text: *Text) void {
    text.add("# ");
    addText(registry, registry.name, .inside, text);
    text.add("\n");
    if (!isBlank(registry.description)) {
        text.add(if (format == .llms_txt) "\n> " else "\n");
        addText(registry, registry.description, .line_start, text);
        text.add("\n");
    }
    switch (format) {
        .agents_md => writeTables(registry, text),
        .llms_txt => writeLists(registry, text),
    }
}

fn writeTables(registry: Registry, text: *Text) void {
    if (registry.commands.len > 0) {
        text.add("\n## Commands\n\n| Command | Capabilities | Description |\n| --- | --- | --- |\n");
        for (registry.commands) |command| {
            text.add("| ");
            addCommand(registry, command, text);
            text.add(" | ");
            addCapabilities(command.capabilities, text);
            addCell(registry, command.description, text);
        }
        text.add("\nEvery command takes `--help`.\n");
        addWarning(registry, text);
    }
    for (registry.commands) |command| {
        if (command.flags.len == 0) continue;
        text.add("\n### ");
        addCommand(registry, command, text);
        text.add("\n\n| Flag | Type | Required | Description |\n| --- | --- | --- | --- |\n");
        for (command.flags) |flag| {
            text.add("| ");
            addFlag(registry, flag, text);
            text.add(" | ");
            addText(registry, flag.type, .inside, text);
            text.add(if (flag.repeatable) ", repeatable | " else " | ");
            text.add(if (flag.required) "yes" else "no");
            addDefault(registry, flag, text);
            addCell(registry, flag.description, text);
        }
    }
    if (registry.tools.len > 0) {
        text.add("\n## Tools\n\n| Tool | Operation | Capabilities | Description |\n| --- | --- | --- | --- |\n");
        for (registry.tools) |tool| {
            text.add("| ");
            addText(registry, tool.name, .inside, text);
            text.add(" | | ");
            addCapabilities(tool.capabilities, text);
            addCell(registry, tool.description, text);
            for (tool.operations) |operation| {
                text.add("| ");
                addText(registry, tool.name, .inside, text);
                text.add(" | ");
                addText(registry, operation.name, .inside, text);
                text.add(" | ");
                addCapabilities(operation.capabilities, text);
                addCell(registry, operation.description, text);
            }
        }
        if (registry.commands.len == 0) addWarning(registry, text);
    }
    if (registry.exit_codes.len > 0) {
        text.add("\n## Exit codes\n\n| Code | Description |\n| --- | --- |\n");
        for (registry.exit_codes) |exit| {
            text.add("| ");
            text.addCode(exit.code);
            addCell(registry, exit.description, text);
        }
    }
}

fn writeLists(registry: Registry, text: *Text) void {
    if (registry.commands.len > 0) {
        text.add("\n## Commands\n\nEvery command takes `--help`.\n");
        addWarning(registry, text);
        text.add("\n");
        for (registry.commands) |command| {
            text.add("- ");
            addCommand(registry, command, text);
            text.add(" (");
            addCapabilities(command.capabilities, text);
            text.add(")");
            addNote(registry, command.description, text);
            for (command.flags) |flag| {
                text.add("  - ");
                addFlag(registry, flag, text);
                text.add(" (");
                addText(registry, flag.type, .inside, text);
                if (flag.repeatable) text.add(", repeatable");
                if (flag.required) text.add(", required");
                addDefault(registry, flag, text);
                text.add(")");
                addNote(registry, flag.description, text);
            }
        }
    }
    if (registry.tools.len > 0) {
        text.add("\n## Tools\n\n");
        if (registry.commands.len == 0 and hasUndeclared(registry)) {
            addWarning(registry, text);
            text.add("\n");
        }
        for (registry.tools) |tool| {
            text.add("- ");
            addText(registry, tool.name, .line_start, text);
            text.add(" (");
            addCapabilities(tool.capabilities, text);
            text.add(")");
            addNote(registry, tool.description, text);
            for (tool.operations) |operation| {
                text.add("  - ");
                addText(registry, operation.name, .line_start, text);
                text.add(" (");
                addCapabilities(operation.capabilities, text);
                text.add(")");
                addNote(registry, operation.description, text);
            }
        }
    }
    if (registry.exit_codes.len > 0) {
        text.add("\n## Exit codes\n\n");
        for (registry.exit_codes) |exit| {
            text.add("- ");
            text.addCode(exit.code);
            addNote(registry, exit.description, text);
        }
    }
}

/// The last cell of a row.
fn addCell(registry: Registry, description: ?[]const u8, text: *Text) void {
    text.add(" | ");
    addText(registry, description orelse "", .inside, text);
    text.add(" |\n");
}

/// The end of a list item.
fn addNote(registry: Registry, description: ?[]const u8, text: *Text) void {
    if (description) |note| if (!isBlank(note)) {
        text.add(": ");
        addText(registry, note, .inside, text);
    };
    text.add("\n");
}

fn addDefault(registry: Registry, flag: registries.Flag, text: *Text) void {
    const default = flag.default orelse return;
    text.add(", default ");
    addText(registry, default, .inside, text);
}

fn addWarning(registry: Registry, text: *Text) void {
    if (hasUndeclared(registry)) text.add("Where capabilities are not declared, expect any of them.\n");
}

fn hasUndeclared(registry: Registry) bool {
    for (registry.commands) |command| if (isUndeclared(command.capabilities)) return true;
    for (registry.tools) |tool| {
        if (isUndeclared(tool.capabilities)) return true;
        for (tool.operations) |operation| if (isUndeclared(operation.capabilities)) return true;
    }
    return false;
}

/// An empty list says nothing either, as every command reads or changes.
fn isUndeclared(capabilities: ?[]const registries.Capability) bool {
    return capabilities == null or capabilities.?.len == 0;
}

fn addCapabilities(capabilities: ?[]const registries.Capability, text: *Text) void {
    if (isUndeclared(capabilities)) return text.add("not declared");
    for (capabilities.?, 0..) |capability, i| {
        if (i > 0) text.add(", ");
        text.add(@tagName(capability));
    }
}

/// A code span, or plain text when a name is not made of words. Only a registry
/// that was written by hand has such commands.
fn addCommand(registry: Registry, command: registries.Command, text: *Text) void {
    const is_code = isWord(registry.name) and (command.path.len == 0 or isPath(command.path));
    if (is_code) text.add("`");
    addText(registry, registry.name, .inside, text);
    if (command.path.len > 0) text.add(" ");
    addText(registry, command.path, .inside, text);
    if (is_code) text.add("`");
}

fn addFlag(registry: Registry, flag: registries.Flag, text: *Text) void {
    const name = flagName(flag.name);
    if (name != null and !name.?.is_prefix and name.?.text.len == flag.name.len) {
        text.add("`--");
        text.add(flag.name);
        return text.add("`");
    }
    text.add("\\--");
    addText(registry, flag.name, .inside, text);
}

/// Adds text of the registry, see `write`.
fn addText(registry: Registry, raw: []const u8, place: Place, text: *Text) void {
    const bytes = std.mem.trim(u8, raw, WHITESPACE);
    const mark = if (place == .line_start) blockMark(bytes) else null;
    var after_break = false;
    var at: usize = 0;
    while (at < bytes.len) {
        const byte = bytes[at];
        if (byte != ' ' and std.mem.findScalar(u8, WHITESPACE, byte) != null) {
            if (!after_break) text.add(" ");
            after_break = true;
            at += 1;
            continue;
        }
        after_break = false;
        const count = characterLength(bytes[at..]) orelse {
            text.add("\u{FFFD}");
            at += 1;
            continue;
        };
        const character = bytes[at..][0..count];
        const next = if (at + 1 < bytes.len) bytes[at + 1] else 0;
        const needs_escape = at == mark or switch (byte) {
            '\\', '`', '|' => true,
            '<' => std.ascii.isAlphabetic(next) or next == '!' or next == '/' or next == '?',
            ']' => next == '(' or next == ':',
            '-' => isUnknownFlag(registry, bytes, at),
            else => false,
        };
        if (needs_escape) text.add("\\");
        text.add(if (isShown(character)) character else "\u{FFFD}");
        at += count;
    }
}

const WHITESPACE = " \t\n\x0b\x0c\r";

/// Whether `addText` adds nothing for `raw`.
fn isBlank(raw: []const u8) bool {
    return std.mem.trim(u8, raw, WHITESPACE).len == 0;
}

/// The byte that would start a heading, list, quote, or other block.
fn blockMark(bytes: []const u8) ?usize {
    if (bytes.len == 0) return null;
    if (std.mem.findScalar(u8, "#>+-*=~", bytes[0]) != null) return 0;
    // A line of nothing else is a break, but a name may start with one.
    if (bytes[0] == '_' and std.mem.trimStart(u8, bytes, "_" ++ WHITESPACE).len == 0) return 0;
    var digits: usize = 0;
    while (digits < bytes.len and std.ascii.isDigit(bytes[digits])) digits += 1;
    if (digits == 0 or digits == bytes.len) return null;
    return if (bytes[digits] == '.' or bytes[digits] == ')') digits else null;
}

/// Bytes in the first character, or null when it is not UTF-8.
fn characterLength(bytes: []const u8) ?usize {
    const count = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (count > bytes.len) return null;
    _ = std.unicode.utf8Decode(bytes[0..count]) catch return null;
    return count;
}

fn isShown(character: []const u8) bool {
    const point = std.unicode.utf8Decode(character) catch return false;
    if (isControl(point)) return false;
    return switch (point) {
        // Line separators, marks of the direction, and the byte order mark.
        0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069, 0xfeff => false,
        else => true,
    };
}

fn isControl(point: u21) bool {
    return switch (point) {
        0...0x1f, 0x7f...0x9f => true,
        else => false,
    };
}

/// Whether `checkReferences` would find a broken flag at `at`.
fn isUnknownFlag(registry: Registry, bytes: []const u8, at: usize) bool {
    if (!std.mem.startsWith(u8, bytes[at..], "--")) return false;
    // A `/` counts after another flag, so it is taken to count always.
    if (at > 0 and bytes[at - 1] != '/' and !canPrecedeFlag(bytes[at - 1])) return false;
    const name = flagName(bytes[at + 2 ..]) orelse return false;
    return !hasFlag(registry, name);
}

/// A position in a text. Lines and columns start at 1, and a column counts
/// bytes.
const Location = struct {
    line: usize,
    column: usize,

    fn of(text: []const u8, offset: usize) Location {
        var location: Location = .{ .line = 1, .column = 1 };
        for (text[0..offset]) |byte| {
            location.column += 1;
            if (byte == '\n') location = .{ .line = location.line + 1, .column = 1 };
        }
        return location;
    }
};

/// The first difference between two texts.
pub const Drift = struct {
    offset: usize,
    line: usize,
    /// In bytes, starting at 1.
    column: usize,
    /// The text that ends here while the other one goes on.
    ended: enum { neither, expected, actual },
};

/// Compares every byte, so other line ends, a byte order mark, and a missing
/// line end at the end are differences. Returns null for equal texts.
pub fn check(expected: []const u8, actual: []const u8) ?Drift {
    const offset = std.mem.findDiff(u8, expected, actual) orelse return null;
    const location: Location = .of(actual, offset);
    return .{
        .offset = offset,
        .line = location.line,
        .column = location.column,
        .ended = if (offset == expected.len) .expected else if (offset == actual.len) .actual else .neither,
    };
}

/// A command or flag in a text that the program does not have.
pub const BrokenReference = struct {
    kind: enum { unknown_command, unknown_flag, flag_of_another_command },
    offset: usize,
    line: usize,
    /// In bytes, starting at 1.
    column: usize,
    /// The part of the checked text, such as `demo remote ad` or `--prot`.
    text: []const u8,
};

/// Finds the first reference in a Markdown text that the program does not have.
/// The text of `write` has no broken ones.
///
/// What counts as a reference, for a program `demo`:
///
/// - Code is a code span, an indented block, or a fenced block without a
///   language or with that of a shell. In a fenced block a `\` at the end of a
///   line continues the command.
/// - Code that starts with `demo`, or `$ demo`, names a command and then flags of
///   that command: `demo remote add --url=a --force`. Values are skipped. A new
///   command starts after `|`, `&`, and `;`, and `#` starts a comment. After
///   `<name>`, `[options]`, `...`, or `*` any command below the ones named so far
///   is meant. `--` ends the flags.
/// - Code that starts with `demo.` and has only letters, digits, `.`, `_`, and
///   `-` is the dotted name of a command, as in `demo.remote.add`, or of a tool.
///   Write a file name like that as `./demo.toml`.
/// - A flag of a command must be a whole word, or have a `=` or `...` after it.
///   So `demo add --url-` and `demo add --2fa` are not flags of any command.
/// - A `--flag` in the text, or at the start of code, is a flag of any command.
///   `--server.*` stands for every flag that starts so. Write `\--flag` in the
///   text for a flag of another program, or for a word after a dash.
/// - `--help` and `-h` belong to every command. `--agent-manifest` is only for
///   the program, as its single argument: `demo --agent-manifest`.
///
/// All other code, such as `zig build --summary all`, and HTML comments are
/// skipped. Links and other HTML are read as text.
///
/// A doc comment follows the same rules. To cite a flag of another program there,
/// write its command line as a code span, such as `git push --force`.
pub fn checkReferences(registry: Registry, text: []const u8) ?BrokenReference {
    var scan: Scan = .{ .registry = registry, .text = text };
    const broken = scan.run() orelse return null;
    const location: Location = .of(text, broken.start);
    return .{
        .kind = broken.kind,
        .offset = broken.start,
        .line = location.line,
        .column = location.column,
        .text = text[broken.start..broken.end],
    };
}

/// A description in the registry that cites what the program does not have.
pub const BrokenDescription = struct {
    owner: Owner,
    /// The location is the one in the description.
    reference: BrokenReference,

    /// What is described, by its names in the registry.
    pub const Owner = union(enum) {
        program: []const u8,
        /// The program and the path of the command.
        command: [2][]const u8,
        /// The same, and the flag.
        flag: [3][]const u8,
        tool: []const u8,
        /// The tool and the operation.
        operation: [2][]const u8,
        exit_code: u8,
    };
};

/// Finds the first description whose references do not exist. `write` escapes
/// them, so its text does not show them to `checkReferences`.
pub fn checkDescriptions(registry: Registry) ?BrokenDescription {
    const program = registry.name;
    if (checkDescription(registry, registry.description, .{ .program = program })) |broken| return broken;
    for (registry.commands) |command| {
        if (checkDescription(registry, command.description, .{ .command = .{ program, command.path } })) |broken| return broken;
        for (command.flags) |flag| {
            const owner: BrokenDescription.Owner = .{ .flag = .{ program, command.path, flag.name } };
            if (checkDescription(registry, flag.description, owner)) |broken| return broken;
        }
    }
    for (registry.tools) |tool| {
        if (checkDescription(registry, tool.description, .{ .tool = tool.name })) |broken| return broken;
        for (tool.operations) |operation| {
            const owner: BrokenDescription.Owner = .{ .operation = .{ tool.name, operation.name } };
            if (checkDescription(registry, operation.description, owner)) |broken| return broken;
        }
    }
    for (registry.exit_codes) |exit| {
        if (checkDescription(registry, exit.description, .{ .exit_code = exit.code })) |broken| return broken;
    }
    return null;
}

fn checkDescription(registry: Registry, description: ?[]const u8, owner: BrokenDescription.Owner) ?BrokenDescription {
    const reference = checkReferences(registry, description orelse return null) orelse return null;
    return .{ .owner = owner, .reference = reference };
}

const Broken = struct {
    kind: @FieldType(BrokenReference, "kind"),
    start: usize,
    end: usize,
};

/// Reads blocks line by line. This is a subset of CommonMark: a list has one
/// level of indentation, and a table is a line that starts with `|`.
const Scan = struct {
    registry: Registry,
    text: []const u8,
    shell: Shell = .{},
    fence: ?Fence = null,
    /// The indentation of the text of a list item.
    list_indent: usize = 0,
    /// No `-->` follows, so a `<!--` is not searched for its end again.
    has_no_comment_end: bool = false,

    fn run(scan: *Scan) ?Broken {
        const text = scan.text;
        var at: usize = if (std.mem.startsWith(u8, text, "\u{FEFF}")) 3 else 0;
        while (at < text.len) {
            const end = lineEnd(text, at);
            const next = @min(end + 1, text.len);
            if (scan.fence) |fence| {
                const line: Line = .of(text, at, end, fence.quotes);
                // A quote ends without its `>`, and so does the fence in it.
                if (line.quotes == fence.quotes) {
                    if (fence.isClosedBy(text[line.start..end])) {
                        scan.fence = null;
                        scan.shell = .{};
                    } else if (fence.is_shell) {
                        if (scan.codeLine(line.start, end)) |broken| return broken;
                    }
                    at = next;
                    continue;
                }
                scan.fence = null;
                scan.shell = .{};
            }

            const line: Line = .of(text, at, end, std.math.maxInt(usize));
            if (line.start == end) {
                at = next;
                continue;
            }
            // A paragraph is read to its end, so this line does not continue one.
            if (line.indent >= scan.list_indent + 4) {
                if (scan.codeLine(line.start, end)) |broken| return broken;
                at = next;
                continue;
            }
            scan.shell = .{};
            scan.list_indent = @min(scan.list_indent, line.indent);
            var start = line.start;
            while (listMark(text[start..end])) |count| {
                start += count;
                scan.list_indent = line.indent + (start - line.start);
            }
            if (Fence.of(text[start..end], line.quotes)) |fence| {
                scan.fence = fence;
                at = next;
                continue;
            }
            const is_one_line = start < end and (text[start] == '#' or text[start] == '|');
            const limit = if (is_one_line) next else paragraphEnd(text, next, line.quotes);
            switch (scan.paragraph(start, limit)) {
                .broken => |broken| return broken,
                .next => |after| at = @max(after, limit),
            }
        }
        return null;
    }

    fn codeLine(scan: *Scan, start: usize, end: usize) ?Broken {
        const line_end = if (end > start and scan.text[end - 1] == '\r') end - 1 else end;
        const is_continued = line_end > start and scan.text[line_end - 1] == '\\';
        const broken = scan.shell.read(scan.registry, scan.text, start, if (is_continued) line_end - 1 else line_end);
        if (!is_continued) scan.shell = .{};
        return broken;
    }

    /// Reads text with code spans and comments. A comment may end after
    /// `limit`, and reading goes on from there.
    fn paragraph(scan: *Scan, start: usize, limit: usize) union(enum) { broken: Broken, next: usize } {
        const text = scan.text;
        // Lengths of backticks that have no other end in this paragraph.
        var is_unpaired: [MAX_BACKTICKS + 1]bool = @splat(false);
        var flag_end: ?usize = null;
        var at = start;
        while (at < limit) switch (text[at]) {
            '\\' => at += 2,
            '`' => {
                const count = runLength(text[at..limit]);
                at += count;
                if (count > MAX_BACKTICKS or is_unpaired[count]) continue;
                const end = spanEnd(text, at, limit, count) orelse {
                    is_unpaired[count] = true;
                    continue;
                };
                var shell: Shell = .{};
                if (shell.read(scan.registry, text, at, end)) |broken| return .{ .broken = broken };
                at = end + count;
            },
            '<' => {
                if (!scan.has_no_comment_end and std.mem.startsWith(u8, text[at..], "<!--")) {
                    // `<!-->` is a whole comment.
                    if (std.mem.findPos(u8, text, at + 2, "-->")) |end| {
                        at = end + 3;
                        continue;
                    }
                    scan.has_no_comment_end = true;
                }
                at += 1;
            },
            '-' => {
                const count = runLength(text[at..limit]);
                const flag = at;
                at += count;
                if (count != 2) continue;
                if (flag > start and !canPrecedeFlag(text[flag - 1])) {
                    // `--on/--off` are two flags, but a path has none.
                    if (text[flag - 1] != '/' or flag_end != flag - 1) continue;
                }
                const name = flagName(text[at..limit]) orelse continue;
                at += name.text.len;
                flag_end = at;
                if (!hasFlag(scan.registry, name)) return .{ .broken = .{ .kind = .unknown_flag, .start = flag, .end = at } };
            },
            else => at += 1,
        };
        return .{ .next = at };
    }
};

const Line = struct {
    /// After quote marks and indentation, or the end of a blank line.
    start: usize,
    /// In columns, where a tab goes to the next multiple of 4.
    indent: usize,
    quotes: usize,

    fn of(text: []const u8, start: usize, end: usize, max_quotes: usize) Line {
        var line: Line = .{ .start = start, .indent = 0, .quotes = 0 };
        while (line.start < end) : (line.start += 1) switch (text[line.start]) {
            ' ' => line.indent += 1,
            '\t' => line.indent += 4 - line.indent % 4,
            '\r' => if (line.start + 1 != end) break,
            '>' => {
                if (line.quotes == max_quotes or line.indent >= 4) break;
                line.quotes += 1;
                line.indent = 0;
                if (line.start + 1 < end and text[line.start + 1] == ' ') line.start += 1;
            },
            else => break,
        };
        return line;
    }
};

const Fence = struct {
    byte: u8,
    count: usize,
    quotes: usize,
    is_shell: bool,

    fn of(line: []const u8, quotes: usize) ?Fence {
        if (line.len == 0 or (line[0] != '`' and line[0] != '~')) return null;
        const count = runLength(line);
        if (count < 3) return null;
        const info = std.mem.trim(u8, line[count..], WHITESPACE);
        // This is a code span.
        if (line[0] == '`' and std.mem.findScalar(u8, info, '`') != null) return null;
        const language = info[0 .. std.mem.findAny(u8, info, " \t,{") orelse info.len];
        return .{ .byte = line[0], .count = count, .quotes = quotes, .is_shell = isShell(language) };
    }

    fn isClosedBy(fence: Fence, line: []const u8) bool {
        if (line.len == 0 or line[0] != fence.byte) return false;
        const count = runLength(line);
        return count >= fence.count and std.mem.trim(u8, line[count..], WHITESPACE).len == 0;
    }

    fn isShell(language: []const u8) bool {
        for ([_][]const u8{
            "",        "sh",    "bash",       "zsh",  "fish", "shell", "shell-session", "shellsession",
            "console", "ps1",   "powershell", "pwsh", "bat",  "batch", "cmd",           "terminal",
            "text",    "plain", "plaintext",  "txt",
        }) |name| if (std.ascii.eqlIgnoreCase(language, name)) return true;
        return false;
    }
};

fn lineEnd(text: []const u8, at: usize) usize {
    return std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
}

/// The start of the next line that is blank or begins another block.
fn paragraphEnd(text: []const u8, start: usize, quotes: usize) usize {
    var at = start;
    while (at < text.len) {
        const end = lineEnd(text, at);
        const line: Line = .of(text, at, end, std.math.maxInt(usize));
        const rest = text[line.start..end];
        if (rest.len == 0 or line.quotes > quotes or rest[0] == '#' or rest[0] == '|') break;
        if (listMark(rest) != null or Fence.of(rest, 0) != null) break;
        at = @min(end + 1, text.len);
    }
    return at;
}

/// Bytes in the mark of a list item and the blank after it.
fn listMark(line: []const u8) ?usize {
    if (line.len < 2) return null;
    var end: usize = 0;
    if (std.mem.findScalar(u8, "-+*", line[0]) == null) {
        while (end < line.len and end < 9 and std.ascii.isDigit(line[end])) end += 1;
        if (end == 0 or end == line.len or (line[end] != '.' and line[end] != ')')) return null;
    }
    end += 1;
    return if (end < line.len and (line[end] == ' ' or line[end] == '\t')) end + 1 else null;
}

/// How often the first byte is repeated.
fn runLength(text: []const u8) usize {
    var count: usize = 1;
    while (count < text.len and text[count] == text[0]) count += 1;
    return count;
}

/// The start of the next run of exactly `count` backticks.
fn spanEnd(text: []const u8, start: usize, limit: usize, count: usize) ?usize {
    var at = start;
    while (std.mem.findScalarPos(u8, text[0..limit], at, '`')) |found| {
        const run = runLength(text[found..limit]);
        if (run == count) return found;
        at = found + run;
    }
    return null;
}

/// Reads code word by word, as a shell would.
const Shell = struct {
    state: enum {
        /// Before the first word of a command.
        start,
        /// In a command of another program.
        other,
        /// In the words that name a command of this program.
        command,
        /// After the first flag, where other words are values.
        flags,
        /// In flags without a command.
        lone_flags,
    } = .start,
    has_prompt: bool = false,
    /// Where the name of the program starts.
    start: usize = 0,
    /// The words of the command so far, as in `Command.path`.
    path: []const u8 = "",
    /// Any command below `path` is meant.
    is_open: bool = false,
    /// The next word is a value.
    is_value: bool = false,
    /// A `-h` was given, which no command has to follow.
    has_help: bool = false,
    /// Where an `--agent-manifest` is, which must be the only argument.
    manifest: ?usize = null,

    fn read(shell: *Shell, registry: Registry, text: []const u8, start: usize, end: usize) ?Broken {
        var at = start;
        while (at < end) switch (text[at]) {
            ' ', '\t', '\n', '\x0b', '\x0c', '\r' => at += 1,
            '#' => break,
            '|', '&', ';' => {
                shell.* = .{};
                at += 1;
            },
            '<', '>' => {
                if (placeholderEnd(text[0..end], at)) |after| {
                    if (shell.state == .command and !shell.is_value) shell.is_open = true;
                    shell.is_value = false;
                    at = after;
                    continue;
                }
                while (at < end and std.mem.findScalar(u8, "<>&", text[at]) != null) at += 1;
                shell.is_value = true;
            },
            else => {
                // In a table, a `|` has a backslash.
                if (std.mem.startsWith(u8, text[at..end], "\\|")) {
                    shell.* = .{};
                    at += 2;
                    continue;
                }
                const word = at;
                at = wordEnd(text[0..end], at);
                // The number of a stream, as in `2>errors.txt`.
                if (at < end and (text[at] == '>' or text[at] == '<') and isNumber(text[word..at])) continue;
                if (shell.readWord(registry, text, word, at)) |broken| return broken;
            },
        };
        return null;
    }

    fn readWord(shell: *Shell, registry: Registry, text: []const u8, word_start: usize, word_end: usize) ?Broken {
        const opened = std.mem.trimStart(u8, text[word_start..word_end], "[({");
        const start = word_end - opened.len;
        const word = std.mem.trimEnd(u8, opened, "])}");
        const is_flag = std.mem.startsWith(u8, word, "--");
        const is_value = shell.is_value;
        shell.is_value = false;
        if (is_value and !is_flag) return null;

        if (shell.state == .start) {
            if (!shell.has_prompt and std.mem.eql(u8, word, "$")) {
                shell.has_prompt = true;
                return null;
            }
            shell.start = start;
            if (word.len > 0 and std.mem.eql(u8, word, registry.name)) {
                shell.state = .command;
                return null;
            }
            if (isDotted(registry.name, word)) {
                if (isTool(registry, word)) {
                    shell.state = .other;
                    return null;
                }
                shell.state = .command;
                shell.path = dottedPath(registry, word) orelse
                    return .{ .kind = .unknown_command, .start = start, .end = start + word.len };
                return null;
            }
            shell.state = if (is_flag) .lone_flags else .other;
        }
        if (shell.state == .other) return null;
        if (shell.manifest) |flag| {
            return .{ .kind = .flag_of_another_command, .start = flag, .end = flag + manifest.FLAG.len };
        }

        if (std.mem.eql(u8, word, "--")) {
            shell.state = .other;
            return null;
        }
        if (is_flag) return shell.readFlag(registry, text, start, start + word.len);
        if (shell.state == .lone_flags) return null;
        if (word.len > 1 and word[0] == '-' and std.ascii.isAlphabetic(word[1])) {
            if (std.mem.eql(u8, word, "-h")) {
                shell.has_help = true;
                return null;
            }
            return .{ .kind = .unknown_flag, .start = start, .end = start + word.len };
        }
        if (shell.state == .flags or shell.is_open) return null;
        const is_placeholder = start > word_start or std.mem.eql(u8, word, "*") or
            std.mem.startsWith(u8, word, "...") or std.mem.startsWith(u8, word, "\u{2026}");
        if (is_placeholder) {
            shell.is_open = true;
            return null;
        }
        shell.path = step(registry, shell.path, word) orelse
            return .{ .kind = .unknown_command, .start = shell.start, .end = start + word.len };
        return null;
    }

    fn readFlag(shell: *Shell, registry: Registry, text: []const u8, start: usize, end: usize) ?Broken {
        const is_lone = shell.state == .lone_flags;
        const is_first = shell.state == .command and shell.path.len == 0 and !shell.is_open and !shell.has_help;
        if (!is_lone) shell.state = .flags;
        const word = text[start + 2 .. end];
        const found = flagName(word);
        const rest = if (found) |name| word[name.text.len + @intFromBool(name.is_prefix) ..] else word;
        // Alone, or as a line of dashes, this may be something else than a flag.
        if (found == null and (is_lone or std.mem.trimStart(u8, word, "-").len == 0)) return null;
        if (found == null or (!is_lone and !canFollowFlag(rest))) {
            const name_len = std.mem.findScalar(u8, word, '=') orelse word.len;
            return .{ .kind = .unknown_flag, .start = start, .end = start + 2 + name_len };
        }
        const name = found.?;
        const name_end = start + 2 + name.text.len;
        if (name.matches(HELP_FLAG)) return null;
        const is_manifest = name.matches(MANIFEST_FLAG);
        if (is_manifest and is_lone) return null;
        if (is_manifest and is_first and name_end == end) {
            shell.manifest = start;
            return null;
        }
        var kind: @FieldType(Broken, "kind") = if (is_manifest) .flag_of_another_command else .unknown_flag;
        for (registry.commands) |command| {
            const flag = findFlag(command, name) orelse continue;
            const is_meant = is_lone or if (shell.is_open)
                below(command.path, shell.path) != null
            else
                std.mem.eql(u8, command.path, shell.path);
            if (!is_meant) {
                kind = .flag_of_another_command;
                continue;
            }
            const is_switch = std.mem.eql(u8, flag.type, "bool") and !flag.repeatable;
            shell.is_value = !is_switch and !std.mem.startsWith(u8, rest, "=") and !std.mem.startsWith(u8, rest, "[=");
            return null;
        }
        return .{ .kind = kind, .start = start, .end = name_end };
    }
};

/// Whether `rest` may stand between the name of a flag and the end of a word: a
/// value, as in `--a=1` and `--a[=1]`, a repetition, as in `--a...` and `[--a]...`,
/// or the `|` of a table.
fn canFollowFlag(rest: []const u8) bool {
    const after = std.mem.trimStart(u8, rest, "])}");
    if (after.len == 0) return true;
    for ([_][]const u8{ "=", "[=", "\\|" }) |start| if (std.mem.startsWith(u8, after, start)) return true;
    return std.mem.eql(u8, after, "...") or std.mem.eql(u8, after, "\u{2026}");
}

/// The end of `<name>`, which is not a file to read from.
fn placeholderEnd(text: []const u8, at: usize) ?usize {
    if (text[at] != '<' or at + 1 == text.len or !std.ascii.isAlphabetic(text[at + 1])) return null;
    const end = std.mem.findAnyPos(u8, text, at + 1, "<>\n") orelse return null;
    return if (text[end] == '>') end + 1 else null;
}

fn wordEnd(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len) switch (text[at]) {
        ' ', '\t', '\n', '\x0b', '\x0c', '\r', '|', '&', ';', '<', '>' => break,
        '\\' => at = @min(at + 2, text.len),
        '"', '\'' => |quote| {
            const end = std.mem.findScalarPos(u8, text, at + 1, quote) orelse return text.len;
            at = end + 1;
        },
        else => at += 1,
    };
    return at;
}

fn isNumber(word: []const u8) bool {
    for (word) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// The part of `path` after `parent`, or null when it is not below it.
fn below(path: []const u8, parent: []const u8) ?[]const u8 {
    if (parent.len == 0) return path;
    const rest = std.mem.cutPrefix(u8, path, parent) orelse return null;
    if (rest.len == 0) return rest;
    return if (rest[0] == ' ') rest[1..] else null;
}

/// `path` with one more word, or null when no command starts so.
fn step(registry: Registry, path: []const u8, word: []const u8) ?[]const u8 {
    if (word.len == 0) return null;
    for (registry.commands) |command| {
        const rest = below(command.path, path) orelse continue;
        if (!std.mem.startsWith(u8, rest, word)) continue;
        if (rest.len > word.len and rest[word.len] != ' ') continue;
        return command.path[0 .. command.path.len - rest.len + word.len];
    }
    return null;
}

/// Whether `word` has the form of `demo.remote.add`.
fn isDotted(program: []const u8, word: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, word, program) orelse return false;
    if (program.len == 0 or rest.len < 2 or rest[0] != '.') return false;
    return isWord(rest[1..]) and rest[rest.len - 1] != '.';
}

fn isTool(registry: Registry, name: []const u8) bool {
    for (registry.tools) |tool| if (std.mem.eql(u8, tool.name, name)) return true;
    return false;
}

/// The path of a dotted name, which may stop before the end of a command.
fn dottedPath(registry: Registry, word: []const u8) ?[]const u8 {
    for (registry.commands) |command| {
        const rest = std.mem.cutPrefix(u8, command.name, word) orelse continue;
        if (rest.len == 0) return command.path;
        if (rest[0] == '.' and rest.len <= command.path.len) return command.path[0 .. command.path.len - rest.len];
    }
    return null;
}

const FlagName = struct {
    text: []const u8,
    /// A `*` follows, so this is how several names start.
    is_prefix: bool = false,

    fn matches(name: FlagName, other: []const u8) bool {
        return if (name.is_prefix) std.mem.startsWith(u8, other, name.text) else std.mem.eql(u8, other, name.text);
    }
};

/// Reads the name after a `--`, up to the first byte that is not part of it.
/// Dots and underscores at the end belong to the text around it.
fn flagName(text: []const u8) ?FlagName {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return null;
    var end: usize = 1;
    while (end < text.len and isWordByte(text[end])) end += 1;
    const last = text[end - 1];
    if (end < text.len and text[end] == '*' and (last == '.' or last == '-')) {
        return .{ .text = text[0..end], .is_prefix = true };
    }
    // This is a dash on both sides of a phrase.
    if (last == '-') return null;
    return .{ .text = std.mem.trimEnd(u8, text[0..end], "._") };
}

/// Whether a `--` after `byte` can start a flag, and is not in the middle of a
/// word, path, address, or arrow. A backslash makes it plain text.
fn canPrecedeFlag(byte: u8) bool {
    return !std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "-\\/.!<#=?&%", byte) == null;
}

const HELP_FLAG = "help";
const MANIFEST_FLAG = manifest.FLAG["--".len..];

fn hasFlag(registry: Registry, name: FlagName) bool {
    if (name.matches(HELP_FLAG) or name.matches(MANIFEST_FLAG)) return true;
    for (registry.commands) |command| if (findFlag(command, name) != null) return true;
    return false;
}

fn findFlag(command: registries.Command, name: FlagName) ?registries.Flag {
    for (command.flags) |flag| if (name.matches(flag.name)) return flag;
    return null;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
}

fn isWord(word: []const u8) bool {
    if (word.len == 0 or !std.ascii.isAlphanumeric(word[0])) return false;
    for (word) |byte| if (!isWordByte(byte)) return false;
    return true;
}

fn isPath(path: []const u8) bool {
    var words = std.mem.splitScalar(u8, path, ' ');
    while (words.next()) |word| if (!isWord(word)) return false;
    return true;
}

/// The result of a `--check` flag for a file that `write` made. `current` is the
/// contents of the file `name`, and `out` must have room for the text and must
/// not overlap `current`. The code is 0 without a text when they are equal and
/// every reference exists, also in the descriptions of the registry. Otherwise it
/// is 1 with one line that tells where and why, such as `AGENTS.md:12:3: ...` or
/// `AGENTS.md: description of demo add --url: ...`, cut if `out` is too small.
pub fn gate(registry: Registry, options: Options, name: []const u8, current: []const u8, out: []u8) cli.Exit {
    // The source comes first, as a new file would not help.
    if (checkDescriptions(registry)) |broken| return failDescription(name, broken, out);
    const expected = write(registry, options, out) catch |err| {
        const needed = size(registry, options.format);
        return switch (err) {
            error.OverBudget => fail(out, "{s}: {d} bytes, more than the limit of {d}\n", .{ name, needed, options.max_bytes }),
            error.NoSpaceLeft => fail(out, "{s}: {d} bytes, more than the buffer of {d}\n", .{ name, needed, out.len }),
        };
    };
    const drift = check(expected, current) orelse return gateReferences(registry, name, current, out);
    return fail(out, "{s}:{d}:{d}: {s}\n", .{ name, drift.line, drift.column, switch (drift.ended) {
        .neither => "differs from the program",
        .expected => "has more text than the program gives",
        .actual => "ends too early",
    } });
}

/// Same as `gate`, for a text that is written by hand, such as a README. It
/// checks only the references.
pub fn gateReferences(registry: Registry, name: []const u8, text: []const u8, out: []u8) cli.Exit {
    const broken = checkReferences(registry, text) orelse return .{ .code = 0, .text = "" };
    return fail(out, "{s}:{d}:{d}: {s}: {s}\n", .{ name, broken.line, broken.column, reason(broken), shown(broken.text) });
}

fn failDescription(name: []const u8, broken: BrokenDescription, out: []u8) cli.Exit {
    const why = reason(broken.reference);
    const text = shown(broken.reference.text);
    return switch (broken.owner) {
        .program => |program| fail(out, "{s}: description of {s}: {s}: {s}\n", .{ name, shown(program), why, text }),
        .command => |names| fail(out, "{s}: description of {s}{s}{s}: {s}: {s}\n", .{
            name, shown(names[0]), if (names[1].len > 0) " " else "", shown(names[1]), why, text,
        }),
        .flag => |names| fail(out, "{s}: description of {s}{s}{s} --{s}: {s}: {s}\n", .{
            name, shown(names[0]), if (names[1].len > 0) " " else "", shown(names[1]), shown(names[2]), why, text,
        }),
        .tool => |tool| fail(out, "{s}: description of tool {s}: {s}: {s}\n", .{ name, shown(tool), why, text }),
        .operation => |names| fail(out, "{s}: description of tool {s} {s}: {s}: {s}\n", .{ name, shown(names[0]), shown(names[1]), why, text }),
        .exit_code => |code| fail(out, "{s}: description of exit code {d}: {s}: {s}\n", .{ name, code, why, text }),
    };
}

fn reason(broken: BrokenReference) []const u8 {
    return switch (broken.kind) {
        .unknown_command => "unknown command",
        .unknown_flag => "unknown flag",
        .flag_of_another_command => "flag of another command",
    };
}

fn shown(text: []const u8) []const u8 {
    return text[0..@min(text.len, MAX_SHOWN_BYTES)];
}

/// `format` ends with a line end, and the texts in it cannot add another one.
fn fail(out: []u8, comptime format: []const u8, args: anytype) cli.Exit {
    var writer: Writer = .fixed(out);
    writer.print(format, args) catch {};
    const text = writer.buffered();
    for (text, 0..) |*byte, i| {
        if (std.ascii.isControl(byte.*) and !(byte.* == '\n' and i == text.len - 1)) byte.* = ' ';
    }
    return .{ .code = 1, .text = text };
}

const testing = std.testing;

const demo: Registry = .{
    .name = "demo",
    .description = "Shares directories.",
    .commands = &.{
        .{ .name = "demo.remote.add", .path = "remote add", .description = "Add a remote", .capabilities = &.{ .mutating, .network }, .flags = &.{
            .{ .name = "force", .description = null, .type = "bool", .default = null, .required = false, .repeatable = false },
            .{ .name = "url", .description = "Where it is", .type = "string", .default = null, .required = true, .repeatable = false },
        } },
        .{ .name = "demo.remote.list", .path = "remote list", .description = null, .capabilities = &.{.read_only}, .flags = &.{} },
        .{ .name = "demo.serve", .path = "serve", .description = "Serve a directory", .capabilities = null, .flags = &.{
            .{ .name = "level", .description = null, .type = "debug|info", .default = "info", .required = false, .repeatable = false },
            .{ .name = "listen.host", .description = null, .type = "string", .default = "\"localhost\"", .required = false, .repeatable = false },
            .{ .name = "listen.port", .description = "Port", .type = "u16", .default = "8080", .required = false, .repeatable = false },
            .{ .name = "root", .description = null, .type = "string", .default = null, .required = false, .repeatable = true },
        } },
    },
    .tools = &.{.{ .name = "files", .description = "Change files", .capabilities = &.{.mutating}, .operations = &.{
        .{ .name = "rename", .description = "Rename a file", .capabilities = &.{.mutating} },
        .{ .name = "stat", .description = null, .capabilities = null },
    } }},
    .exit_codes = &.{ .{ .code = 0, .description = "Success" }, .{ .code = 2, .description = "Wrong arguments" } },
    .error_codes = &.{},
};

const demo_agents_md =
    \\# demo
    \\
    \\Shares directories.
    \\
    \\## Commands
    \\
    \\| Command | Capabilities | Description |
    \\| --- | --- | --- |
    \\| `demo remote add` | mutating, network | Add a remote |
    \\| `demo remote list` | read_only |  |
    \\| `demo serve` | not declared | Serve a directory |
    \\
    \\Every command takes `--help`.
    \\Where capabilities are not declared, expect any of them.
    \\
    \\### `demo remote add`
    \\
    \\| Flag | Type | Required | Description |
    \\| --- | --- | --- | --- |
    \\| `--force` | bool | no |  |
    \\| `--url` | string | yes | Where it is |
    \\
    \\### `demo serve`
    \\
    \\| Flag | Type | Required | Description |
    \\| --- | --- | --- | --- |
    \\| `--level` | debug\|info | no, default info |  |
    \\| `--listen.host` | string | no, default "localhost" |  |
    \\| `--listen.port` | u16 | no, default 8080 | Port |
    \\| `--root` | string, repeatable | no |  |
    \\
    \\## Tools
    \\
    \\| Tool | Operation | Capabilities | Description |
    \\| --- | --- | --- | --- |
    \\| files | | mutating | Change files |
    \\| files | rename | mutating | Rename a file |
    \\| files | stat | not declared |  |
    \\
    \\## Exit codes
    \\
    \\| Code | Description |
    \\| --- | --- |
    \\| 0 | Success |
    \\| 2 | Wrong arguments |
    \\
;

const demo_llms_txt =
    \\# demo
    \\
    \\> Shares directories.
    \\
    \\## Commands
    \\
    \\Every command takes `--help`.
    \\Where capabilities are not declared, expect any of them.
    \\
    \\- `demo remote add` (mutating, network): Add a remote
    \\  - `--force` (bool)
    \\  - `--url` (string, required): Where it is
    \\- `demo remote list` (read_only)
    \\- `demo serve` (not declared): Serve a directory
    \\  - `--level` (debug\|info, default info)
    \\  - `--listen.host` (string, default "localhost")
    \\  - `--listen.port` (u16, default 8080): Port
    \\  - `--root` (string, repeatable)
    \\
    \\## Tools
    \\
    \\- files (mutating): Change files
    \\  - rename (mutating): Rename a file
    \\  - stat (not declared)
    \\
    \\## Exit codes
    \\
    \\- 0: Success
    \\- 2: Wrong arguments
    \\
;

test "projection: writes both formats" {
    var out: [DEFAULT_MAX_BYTES]u8 = undefined;
    try testing.expectEqualStrings(demo_agents_md, try write(demo, .{}, &out));
    try testing.expectEqualStrings(demo_llms_txt, try write(demo, .{ .format = .llms_txt }, &out));
}

test "projection: leaves out what a program does not have" {
    var out: [512]u8 = undefined;
    const empty: Registry = .{ .name = "demo", .description = "", .commands = &.{}, .tools = &.{}, .exit_codes = &.{}, .error_codes = &.{} };
    try testing.expectEqualStrings("# demo\n", try write(empty, .{}, &out));
    try testing.expectEqualStrings("# demo\n", try write(empty, .{ .format = .llms_txt }, &out));

    var tools = empty;
    tools.tools = &.{.{ .name = "files", .description = "", .capabilities = &.{}, .operations = &.{} }};
    try testing.expectEqualStrings(
        \\# demo
        \\
        \\## Tools
        \\
        \\Where capabilities are not declared, expect any of them.
        \\
        \\- files (not declared)
        \\
    , try write(tools, .{ .format = .llms_txt }, &out));
}

test "projection: a blank description is like none" {
    var blank_out: [DEFAULT_MAX_BYTES]u8 = undefined;
    var none_out: [DEFAULT_MAX_BYTES]u8 = undefined;
    const codes = [_]registries.ExitCode{ .{ .code = 0, .description = "" }, .{ .code = 2, .description = "" } };
    var none: Registry = .{ .name = "demo", .description = "", .commands = &.{}, .tools = &.{}, .exit_codes = &codes, .error_codes = &.{} };
    for ([_][]const u8{ " ", WHITESPACE }) |description| {
        var blank = none;
        blank.description = description;
        blank.exit_codes = &.{ .{ .code = 0, .description = description }, .{ .code = 2, .description = description } };
        for ([_]Format{ .agents_md, .llms_txt }) |format| {
            const options: Options = .{ .format = format };
            const text = try write(blank, options, &blank_out);
            try testing.expectEqualStrings(try write(none, options, &none_out), text);
            try assertInvariants(blank, options, text);
        }
    }
    none.description = " ";
    none.exit_codes = &.{};
    try testing.expectEqualStrings("# demo\n", try write(none, .{}, &none_out));
}

test "projection: allows exactly max_bytes" {
    var out: [DEFAULT_MAX_BYTES]u8 = undefined;
    for ([_]Format{ .agents_md, .llms_txt }) |format| {
        const needed = size(demo, format);
        const full = try write(demo, .{ .format = format }, &out);
        try testing.expectEqual(needed, full.len);

        const exact: Options = .{ .format = format, .max_bytes = needed };
        const short: Options = .{ .format = format, .max_bytes = needed - 1 };
        var other: [DEFAULT_MAX_BYTES]u8 = undefined;
        try testing.expectEqualStrings(full, try write(demo, exact, other[0..needed]));
        try testing.expectError(error.NoSpaceLeft, write(demo, exact, other[0 .. needed - 1]));
        try testing.expectError(error.NoSpaceLeft, write(demo, exact, &.{}));
        try testing.expectError(error.OverBudget, write(demo, short, &other));
        try testing.expectError(error.OverBudget, write(demo, short, other[0 .. needed - 1]));
        try testing.expectError(error.OverBudget, write(demo, .{ .format = format, .max_bytes = 0 }, &.{}));
    }
}

test "projection: more bytes than a usize can count are over any budget" {
    const max = std.math.maxInt(usize);
    var out: [4]u8 = @splat('.');
    var text: Text = .{ .out = &out, .len = max - 2 };
    text.add("ab");
    try testing.expectEqual(max, text.len);
    try testing.expectError(error.NoSpaceLeft, text.finish(max));
    text.add("c");
    try testing.expectError(error.OverBudget, text.finish(max));
    // The count does not start again, which would write over the text.
    text.add("defg");
    try testing.expectEqual(max, text.len);
    try testing.expectError(error.OverBudget, text.finish(max));
    try testing.expectEqualStrings("....", &out);
}

test "projection: escapes text that would be structure" {
    const Case = struct { raw: []const u8, inside: []const u8, line_start: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .raw = "", .inside = "" },
        .{ .raw = "Plain text, (1 + 2) * 3 & more_words [optional]", .inside = "Plain text, (1 + 2) * 3 & more_words [optional]" },
        .{ .raw = "Gr\u{fc}\u{df}e \u{1F600}", .inside = "Gr\u{fc}\u{df}e \u{1F600}" },
        .{ .raw = "a|b", .inside = "a\\|b" },
        .{ .raw = "a\\|b\\", .inside = "a\\\\\\|b\\\\" },
        .{ .raw = "use `x`", .inside = "use \\`x\\`" },
        .{ .raw = "```sh", .inside = "\\`\\`\\`sh" },
        .{ .raw = "one\ntwo\r\n\r\nthree\tfour\n", .inside = "one two three four" },
        .{ .raw = "\x00a\x1b[0m\x7f", .inside = "\u{FFFD}a\u{FFFD}[0m\u{FFFD}" },
        .{ .raw = "a\u{85}b\u{2028}c\u{202E}d\u{FEFF}", .inside = "a\u{FFFD}b\u{FFFD}c\u{FFFD}d\u{FFFD}" },
        .{ .raw = "a\xffb\xe2\x82", .inside = "a\u{FFFD}b\u{FFFD}\u{FFFD}" },
        .{ .raw = "\xed\xa0\x80\xc0\xaf", .inside = "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}" },
        .{ .raw = "<!-- x --> <b> </b> <?x a < b <= c", .inside = "\\<!-- x --> \\<b> \\</b> \\<?x a < b <= c" },
        .{ .raw = "[a](b) ![c](d)", .inside = "[a\\](b) ![c\\](d)" },
        .{ .raw = "# a", .inside = "# a", .line_start = "\\# a" },
        .{ .raw = " \n> a", .inside = "> a", .line_start = "\\> a" },
        .{ .raw = "- a", .inside = "- a", .line_start = "\\- a" },
        .{ .raw = "---", .inside = "---", .line_start = "\\---" },
        .{ .raw = "___", .inside = "___", .line_start = "\\___" },
        .{ .raw = " _ _\n_ ", .inside = "_ _ _", .line_start = "\\_ _ _" },
        .{ .raw = "_name_ of __it__", .inside = "_name_ of __it__" },
        .{ .raw = "a\u{61C}b\u{200E}c\u{200F}d", .inside = "a\u{FFFD}b\u{FFFD}c\u{FFFD}d" },
        .{ .raw = "~~~", .inside = "~~~", .line_start = "\\~~~" },
        .{ .raw = "12. a", .inside = "12. a", .line_start = "12\\. a" },
        .{ .raw = "12 a.", .inside = "12 a." },
        .{ .raw = "[a]: b", .inside = "[a\\]: b" },
        .{ .raw = "a -- b, a--b, --- c", .inside = "a -- b, a--b, --- c" },
        .{ .raw = "see --url, --listen.* and --help.", .inside = "see --url, --listen.* and --help." },
        .{ .raw = "see --nope/--nada", .inside = "see \\--nope/\\--nada" },
        .{ .raw = "--nope", .inside = "\\--nope" },
    };
    for (cases) |case| {
        for ([_]Place{ .inside, .line_start }) |place| {
            var out: [256]u8 = undefined;
            var text: Text = .{ .out = &out };
            addText(demo, case.raw, place, &text);
            const expected = if (place == .line_start) case.line_start orelse case.inside else case.inside;
            try testing.expectEqualStrings(expected, out[0..text.len]);
        }
    }
}

/// A registry whose every text is the same.
const Hostile = struct {
    flags: [1]registries.Flag,
    commands: [1]registries.Command,
    operations: [1]registries.Operation,
    tools: [1]registries.Tool,
    exit_codes: [1]registries.ExitCode,

    fn init(all: *Hostile, text: []const u8) Registry {
        all.flags = .{.{ .name = text, .description = text, .type = text, .default = text, .required = true, .repeatable = true }};
        all.commands = .{.{ .name = text, .path = text, .description = text, .capabilities = null, .flags = &all.flags }};
        all.operations = .{.{ .name = text, .description = text, .capabilities = null }};
        all.tools = .{.{ .name = text, .description = text, .capabilities = null, .operations = &all.operations }};
        all.exit_codes = .{.{ .code = 255, .description = text }};
        return .{ .name = text, .description = text, .commands = &all.commands, .tools = &all.tools, .exit_codes = &all.exit_codes, .error_codes = &.{} };
    }
};

const hostile_texts = [_][]const u8{
    "",          " ",          "a|b",      "`",           "``` x",        "a\n\n# b\n",      "\r",
    "# a",       "<!--",       "-->",      "\xff\x00",    "\\",           "|\\|",            "--nope",
    "`demo no`", "    --nope", "demo.no",  "demo",        "a.b",          "[a]: --b",        "~~~\n--x",
    "x --a/--b", "\\--nope",   "$",        "-",           "--",           "a-",              "a_",
    "...",       "<a>",        "[--nope]", "a  b",        "demo\\\n--no", "\u{2028}--nope*", "--listen.*",
    "1. --x",    "\t--x",      "'",        "\" --x \" `", "--x=<!-- -->", "help",            "___",
    "_ _ _",     "\u{61C}a",
};

test "projection: keeps its structure with any text" {
    for (hostile_texts) |text| try expectStructure(text);
    // The text of `write` is a text like any other.
    try expectStructure(demo_agents_md[0..512]);
}

fn expectStructure(raw: []const u8) !void {
    var all: Hostile = undefined;
    var plain: Hostile = undefined;
    // Once in every place, and once in the descriptions of a normal program.
    var flag = demo.commands[0].flags[0];
    flag.description = raw;
    flag.default = raw;
    var command = demo.commands[0];
    command.description = raw;
    command.flags = &.{flag};
    var described = demo;
    described.description = raw;
    described.commands = &.{command};

    for ([_]Format{ .agents_md, .llms_txt }) |format| {
        const options: Options = .{ .format = format, .max_bytes = 32 * 1024 };
        var out: [32 * 1024]u8 = undefined;
        for ([_]Registry{ described, all.init(raw) }) |registry| {
            const text = try write(registry, options, &out);
            errdefer std.debug.print("{any} gives:\n{s}\n", .{ raw, text });
            try assertInvariants(registry, options, text);
        }
        if (std.mem.trim(u8, raw, WHITESPACE).len == 0) continue;
        // The lines and cells are the same as with a plain text.
        const actual = shape(try write(all.init(raw), options, &out));
        try testing.expectEqual(shape(try write(plain.init("x"), options, &out)), actual);
    }
}

test "projection: assertInvariants finds each broken promise" {
    const minimal: Registry = .{ .name = "demo", .description = "", .commands = &.{}, .tools = &.{}, .exit_codes = &.{}, .error_codes = &.{} };
    try assertInvariants(minimal, .{}, "# demo\n");
    try testing.expectError(error.OverBudget, assertInvariants(minimal, .{ .max_bytes = 6 }, "# demo\n"));
    try testing.expectError(error.WrongSize, assertInvariants(minimal, .{}, "# demo"));
    for ([_][]const u8{ "# dem\xff\n", "# dem\r\n", "# demo.", "# dem\n\n", "# de\u{85}\n", "# de\u{9f}\n" }) |text| {
        try testing.expectError(error.InvalidText, assertInvariants(minimal, .{}, text));
    }
    try testing.expectError(error.BrokenReference, assertInvariants(minimal, .{}, "a --bc\n"));
}

/// Lines, and separators of cells.
fn shape(text: []const u8) [2]usize {
    var count: [2]usize = .{ 0, 0 };
    var at: usize = 0;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\\' => at += 1,
        '\n' => count[0] += 1,
        '|' => count[1] += 1,
        else => {},
    };
    return count;
}

test "projection: check finds the first difference" {
    const Case = struct { expected: []const u8, actual: []const u8, drift: ?Drift };
    const cases = [_]Case{
        .{ .expected = "", .actual = "", .drift = null },
        .{ .expected = "a\nb\n", .actual = "a\nb\n", .drift = null },
        .{ .expected = "a\nbc\n", .actual = "a\nbd\n", .drift = .{ .offset = 3, .line = 2, .column = 2, .ended = .neither } },
        .{ .expected = "a\n", .actual = "", .drift = .{ .offset = 0, .line = 1, .column = 1, .ended = .actual } },
        .{ .expected = "", .actual = "a", .drift = .{ .offset = 0, .line = 1, .column = 1, .ended = .expected } },
        .{ .expected = "a\nb\n", .actual = "a\nb", .drift = .{ .offset = 3, .line = 2, .column = 2, .ended = .actual } },
        .{ .expected = "a\n", .actual = "a\n\n", .drift = .{ .offset = 2, .line = 2, .column = 1, .ended = .expected } },
        .{ .expected = "a\nb\n", .actual = "a\r\nb\r\n", .drift = .{ .offset = 1, .line = 1, .column = 2, .ended = .neither } },
        .{ .expected = "a\n", .actual = "\u{FEFF}a\n", .drift = .{ .offset = 0, .line = 1, .column = 1, .ended = .neither } },
        .{ .expected = "a\n", .actual = "a \n", .drift = .{ .offset = 1, .line = 1, .column = 2, .ended = .neither } },
    };
    for (cases) |case| try testing.expectEqualDeep(case.drift, check(case.expected, case.actual));
}

test "projection: accepts references that exist" {
    for ([_][]const u8{
        "",
        "`demo`",
        "`demo remote`, `demo remote add` and `$ demo serve`",
        "`demo remote add --url a --force`",
        "`demo remote add --url=a --url --force`",
        "`demo serve --root nope --root=--nope --level debug`",
        "`demo serve --root 'a; demo nope' --listen.port 80`",
        "`demo serve --listen.port -1 --root -x`",
        "`demo --help` `demo -h` `demo remote --help` `demo serve -h` `demo serve --root a --help`",
        "`demo --agent-manifest` `$ demo --agent-manifest > demo.json` `demo [--agent-manifest]` `--agent-manifest` --agent-manifest",
        "`demo --agent-manifest | jq .name` `demo --agent-manifest # all`",
        "`demo.remote.add` `demo.remote` `demo.serve --root a`",
        "`demo.run()` `./demo.toml` `demo.` `demos nope` `demo-x nope` `demo: unknown command: nope`",
        "`demo <command> --root` `demo [options]` `demo ... --url` `demo remote * --url` `demo serve [--root <dir>]`",
        "`demo remote <name> <other> --url`",
        "`demo serve --root... [--root <dir>]... [--root]... --root\u{2026} --level[=debug] --listen.*=1`",
        "| `demo remote add --force\\|--url` |",
        "```\ndemo ---> serve\ndemo serve ----- x\n```\n",
        "`--2fa` `--url-` --2fa",
        "`demo -h` `demo -h | demo --agent-manifest` `demo serve --root -h`",
        "`demo serve -- --nope`",
        "`demo serve | grep --nope` `demo serve > nope 2>nope` `demo serve 2>&1 # --nope`",
        "| a | `demo serve \\| grep --nope` |",
        "--url, (--force) \"--root\" **--level** *--listen.** --listen.port. --url=x --force/--url | --level|",
        "`--url` `--url nope` `--listen.port=80 --force`",
        "`demo\nserve`",
        "--- a -- b a--b a--so to say--b <!-- --nope --> <!----nope--> --> <-- <--x",
        "| --- | :---: |\n|---|---|\n",
        "---\ntitle: --url\n---\n",
        "Title\n-----\n",
        "https://example.com/a--b/--nope?x=--nope#--nope",
        "\\--nope and \\`demo nope\\`",
        "`zig build --summary all` and `git commit --amend`",
        "``zig ` --nope``",
        "demo is a tool, and demo nope is text",
        "text\n    demo is still text\n",
        "- item\n\n    demo is a paragraph of the item\n",
        "<!-- a\n\n`demo nope`\n\n--> `demo serve`",
        "```sh\nzig build \\\n  --summary all\n$ demo serve \\\n  --root a \\\n  --level=info\n```\n",
        "```zig\nconst demo = --nope;\ndemo nope\n```\n",
        "```c\n--i;\n```\n",
        "~~~json\n```\ndemo nope\n~~~\n",
        "> ```diff\n> --nope\n> ```\n",
        "```\nUsage: demo nope\n  --url <string> (required)\n      Text\n```\n",
        "\u{FEFF}# demo\r\n\r\n    demo serve\r\n",
        "````",
        "`demo nope",
        "<!--",
        "\\",
        "--",
    }) |text| {
        const broken = checkReferences(demo, text) orelse continue;
        std.debug.print("{t} '{s}' in: {s}\n", .{ broken.kind, broken.text, text });
        return error.TestUnexpectedResult;
    }
}

test "projection: finds references that do not exist" {
    const Kind = @FieldType(BrokenReference, "kind");
    const Case = struct { Kind, []const u8, []const u8, usize, usize };
    for ([_]Case{
        .{ .unknown_command, "`demo nope`", "demo nope", 1, 2 },
        .{ .unknown_command, "a\n\nb `$ demo remote nope --url`", "demo remote nope", 3, 6 },
        .{ .unknown_command, "`demo remot`", "demo remot", 1, 2 },
        .{ .unknown_command, "`demo remotes`", "demo remotes", 1, 2 },
        .{ .unknown_command, "`demo serve nope`", "demo serve nope", 1, 2 },
        .{ .unknown_command, "`demo.nope`", "demo.nope", 1, 2 },
        .{ .unknown_command, "`demo.remote.ad`", "demo.remote.ad", 1, 2 },
        .{ .unknown_command, "`demo.remote nope`", "demo.remote nope", 1, 2 },
        .{ .unknown_command, "`demo remote\nnope`", "demo remote\nnope", 1, 2 },
        .{ .unknown_command, "`` demo nope ``", "demo nope", 1, 4 },
        .{ .unknown_command, "`zig build && demo nope`", "demo nope", 1, 15 },
        .{ .unknown_command, "``x `demo nope`", "demo nope", 1, 6 },
        .{ .unknown_command, "| ` |\n| `demo nope` |", "demo nope", 2, 4 },
        .{ .unknown_command, "- a ` b\n- `demo nope`", "demo nope", 2, 4 },
        .{ .unknown_command, "<!-- `demo nope`", "demo nope", 1, 7 },
        .{ .unknown_command, "<!-- a --> `demo nope`", "demo nope", 1, 13 },
        .{ .unknown_command, "a\n\n    demo nope\n", "demo nope", 3, 5 },
        .{ .unknown_command, "\tdemo nope", "demo nope", 1, 2 },
        .{ .unknown_command, "# a\n    demo nope\n", "demo nope", 2, 5 },
        .{ .unknown_command, "- a\n\n      demo nope\n", "demo nope", 3, 7 },
        .{ .unknown_command, "- a\n\nb\n\n    demo nope\n", "demo nope", 5, 5 },
        .{ .unknown_command, "1. a\n\n   ```sh\n   demo nope\n   ```\n", "demo nope", 4, 4 },
        .{ .unknown_command, "- ```\n  demo nope\n", "demo nope", 2, 3 },
        .{ .unknown_command, "> ```\n> demo nope\n", "demo nope", 2, 3 },
        .{ .unknown_command, "> ```zig\n> x\n\n`demo nope`", "demo nope", 4, 2 },
        .{ .unknown_command, "```\r\ndemo nope\r\n```\r\n", "demo nope", 2, 1 },
        .{ .unknown_command, "```zig\n```\n`demo nope`", "demo nope", 3, 2 },
        .{ .unknown_command, "```Bash title=x\ndemo nope\n```", "demo nope", 2, 1 },
        .{ .unknown_flag, "`demo serve --nope`", "--nope", 1, 13 },
        .{ .unknown_flag, "`demo serve --root a --nope=1`", "--nope", 1, 22 },
        .{ .unknown_flag, "`demo serve --root --nope`", "--nope", 1, 20 },
        .{ .unknown_flag, "`demo serve [--nope]`", "--nope", 1, 14 },
        .{ .unknown_flag, "`demo serve -v`", "-v", 1, 13 },
        .{ .unknown_flag, "`demo <command> --nope`", "--nope", 1, 17 },
        .{ .unknown_flag, "`demo serve --root[=a] --nope`", "--nope", 1, 24 },
        .{ .unknown_command, "`demo serve -h nope`", "demo serve -h nope", 1, 2 },
        .{ .unknown_flag, "`demo serve --root-`", "--root-", 1, 13 },
        .{ .unknown_flag, "`demo serve --root-=a`", "--root-", 1, 13 },
        .{ .unknown_flag, "`demo serve --2fa`", "--2fa", 1, 13 },
        .{ .unknown_flag, "`demo serve --root --2fa=1`", "--2fa", 1, 20 },
        .{ .unknown_flag, "`demo serve [--_root]`", "--_root", 1, 14 },
        .{ .unknown_flag, "`demo serve --root.`", "--root.", 1, 13 },
        .{ .unknown_flag, "`demo serve --root,--level=info`", "--root,--level", 1, 13 },
        .{ .unknown_flag, "`demo serve --root\u{e9}`", "--root\u{e9}", 1, 13 },
        .{ .unknown_flag, "`demo serve --help-`", "--help-", 1, 13 },
        .{ .unknown_flag, "`demo --agent-manifest-`", "--agent-manifest-", 1, 7 },
        .{ .unknown_flag, "```\ndemo.serve --root-\n```", "--root-", 2, 12 },
        .{ .unknown_flag, "`demo --nope`", "--nope", 1, 7 },
        .{ .unknown_flag, "`--nope`", "--nope", 1, 2 },
        .{ .unknown_flag, "`--url a --nope`", "--nope", 1, 10 },
        .{ .unknown_flag, "a --nope b", "--nope", 1, 3 },
        .{ .unknown_flag, "a (--listen.prot).", "--listen.prot", 1, 4 },
        .{ .unknown_flag, "--url/--nope", "--nope", 1, 7 },
        .{ .unknown_flag, "**--nope**", "--nope", 1, 3 },
        .{ .unknown_flag, "--nope.*", "--nope.", 1, 1 },
        .{ .unknown_flag, "\u{201C}--nope\u{201D}", "--nope", 1, 4 },
        .{ .unknown_flag, "```\ndemo serve \\\n  --nope\n```", "--nope", 3, 3 },
        .{ .unknown_flag, "```\n  --nope <string>\n```", "--nope", 2, 3 },
        .{ .flag_of_another_command, "`demo serve --url a`", "--url", 1, 13 },
        .{ .flag_of_another_command, "`demo remote --url a`", "--url", 1, 14 },
        .{ .flag_of_another_command, "`demo remote <name> --root a`", "--root", 1, 21 },
        .{ .flag_of_another_command, "`demo.remote.list --force`", "--force", 1, 19 },
        .{ .flag_of_another_command, "`demo --force`", "--force", 1, 7 },
        .{ .flag_of_another_command, "`demo serve --agent-manifest`", "--agent-manifest", 1, 13 },
        .{ .flag_of_another_command, "`demo remote --agent-manifest`", "--agent-manifest", 1, 14 },
        .{ .flag_of_another_command, "`demo.serve --agent-manifest`", "--agent-manifest", 1, 13 },
        .{ .flag_of_another_command, "`demo <command> --agent-manifest`", "--agent-manifest", 1, 17 },
        .{ .flag_of_another_command, "`demo --help --agent-manifest`", "--agent-manifest", 1, 14 },
        .{ .flag_of_another_command, "`demo --agent-manifest --help`", "--agent-manifest", 1, 7 },
        .{ .flag_of_another_command, "`demo -h --agent-manifest`", "--agent-manifest", 1, 10 },
        .{ .flag_of_another_command, "`demo --agent-manifest -h`", "--agent-manifest", 1, 7 },
        .{ .flag_of_another_command, "`demo --agent-manifest serve`", "--agent-manifest", 1, 7 },
        .{ .flag_of_another_command, "`demo --agent-manifest=a`", "--agent-manifest", 1, 7 },
    }) |case| {
        const kind, const text, const expected, const line, const column = case;
        errdefer std.debug.print("in: {s}\n", .{text});
        const broken = checkReferences(demo, text) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(kind, broken.kind);
        try testing.expectEqualStrings(expected, broken.text);
        try testing.expectEqual(line, broken.line);
        try testing.expectEqual(column, broken.column);
        try testing.expectEqualStrings(expected, text[broken.offset..][0..expected.len]);
    }
}

test "projection: reads a program without subcommands" {
    var single = demo;
    single.commands = &.{.{ .name = "demo", .path = "", .description = null, .capabilities = null, .flags = demo.commands[0].flags }};
    try testing.expectEqual(null, checkReferences(single, "`demo` `demo --url a` `demo [options]`"));
    try testing.expectEqual(.unknown_command, checkReferences(single, "`demo serve`").?.kind);
    try testing.expectEqual(.unknown_flag, checkReferences(single, "`demo --root`").?.kind);
}

test "projection: a dotted name may be a tool" {
    var registry = demo;
    var tool = demo.tools[0];
    tool.name = "demo.files";
    registry.tools = &.{tool};
    try testing.expectEqual(null, checkReferences(registry, "`demo.files`"));
    try testing.expectEqual(.unknown_command, checkReferences(registry, "`demo.file`").?.kind);
    try testing.expectEqual(.unknown_command, checkReferences(demo, "`demo.files`").?.kind);
}

test "projection: reads the registry of a type" {
    const Command = union(enum) {
        remote: union(enum) {
            add: struct { url: []const u8, dry_run: bool },

            pub const descriptions = .{ .add = "Undo with `demo remote rm --url a`" };
            pub const capabilities = .{ .add = .{ .network, .mutating } };
        },
        list,
    };
    const registry = comptime registries.of(.{ .name = "demo", .Command = Command });
    var current: [DEFAULT_MAX_BYTES]u8 = undefined;
    var out: [DEFAULT_MAX_BYTES]u8 = undefined;
    const text = try write(registry, .{}, &current);
    try testing.expect(std.mem.find(u8, text, "| `demo list` | not declared |  |\n| `demo remote add` | mutating, network | ") != null);
    try testing.expect(std.mem.find(u8, text, "| `--dry-run` | bool | no |  |\n| `--url` | string | yes |  |\n") != null);
    try testing.expectEqualStrings(
        "AGENTS.md: description of demo remote add: unknown command: demo remote rm\n",
        gate(registry, .{}, "AGENTS.md", text, &out).text,
    );
}

test "projection: reads its own text, and finds what a change broke" {
    var out: [DEFAULT_MAX_BYTES]u8 = undefined;
    var renamed = demo;
    renamed.commands = demo.commands[0..2];
    for ([_]Format{ .agents_md, .llms_txt }) |format| {
        const text = try write(demo, .{ .format = format }, &out);
        try testing.expectEqual(null, checkReferences(demo, text));
        try testing.expectEqualStrings("demo serve", checkReferences(renamed, text).?.text);
    }
}

test "projection: reads any bytes in linear time" {
    // Each of these takes minutes when a part is searched again and again.
    const count = 1 << 19;
    const text = try testing.allocator.alloc(u8, count);
    defer testing.allocator.free(text);
    for ([_][]const u8{ "", "```\ndemo serve ", "    $ ", "| " }) |start| for ([_][]const u8{ "<!--", "` `` ``` ", "`a``b", "\\", "\n", "> ", "- ", "'", "\"a", "<a", "--", "`$ ", "[", "a\n", "    \"\\\n", "--a/", "```\n", "* `\n" }) |pattern| {
        for (text, 0..) |*byte, i| byte.* = pattern[i % pattern.len];
        @memcpy(text[0..start.len], start);
        std.mem.doNotOptimizeAway(checkReferences(demo, text));
    };
    // Runs of backticks of every length, none of which has an end.
    var at: usize = 0;
    var run: usize = 0;
    @memset(text, 'a');
    while (at + run < count) : (at += run + 1) {
        run += 1;
        @memset(text[at..][0..run], '`');
    }
    try testing.expectEqual(null, checkReferences(demo, text));
}

test "projection: reads and writes random text" {
    const parts = [_][]const u8{
        "demo", " ", "\n", "\r\n", "`", "```", "--", "-", "url",  "serve", "remote", "\\",   "|",  "<!--", "-->",     "'",
        "\"",   "$", "#",  "    ", "a", ".",   "<",  ">", "\xff", "\x00",  "[",      "]",    "*",  "=",    "- ",      "sh",
        "nope", "~", "1.", "/",    ";", "&",   "h",  "_", "\t",   "~~~",   "{",      "help", "\\", "root", "listen.", "\u{2026}",
    };
    var prng: std.Random.DefaultPrng = .init(0x70756e6368);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..20_000) |round| {
        var len: usize = 0;
        for (0..random.uintLessThan(usize, 48)) |_| {
            const part = parts[random.uintLessThan(usize, parts.len)];
            @memcpy(buffer[len..][0..part.len], part);
            len += part.len;
        }
        const text = buffer[0..len];
        if (round % 8 == 0) try expectStructure(text);
        const broken = checkReferences(demo, text) orelse continue;
        try testing.expect(broken.text.len > 0);
        try testing.expectEqualStrings(broken.text, text[broken.offset..][0..broken.text.len]);
        try testing.expectEqual(broken.line, 1 + std.mem.countScalar(u8, text[0..broken.offset], '\n'));
        const line_start = if (std.mem.findScalarLast(u8, text[0..broken.offset], '\n')) |end| end + 1 else 0;
        try testing.expectEqual(broken.column, 1 + broken.offset - line_start);
    }
}

test "projection: gate tells what is wrong in one line" {
    var out: [DEFAULT_MAX_BYTES]u8 = undefined;
    const good = gate(demo, .{}, "AGENTS.md", demo_agents_md, &out);
    try testing.expectEqual(0, good.code);
    try testing.expectEqualStrings("", good.text);
    try testing.expectEqual(0, gate(demo, .{ .format = .llms_txt }, "llms.txt", demo_llms_txt, &out).code);

    const Case = struct { options: Options = .{}, current: []const u8, room: usize = DEFAULT_MAX_BYTES, expected: []const u8 };
    const needed = std.fmt.comptimePrint("{d}", .{demo_agents_md.len});
    for ([_]Case{
        .{ .current = "", .expected = "AGENTS.md:1:1: ends too early\n" },
        .{ .current = "# demo\r\n", .expected = "AGENTS.md:1:7: differs from the program\n" },
        .{ .current = demo_agents_md ++ "\n", .expected = "AGENTS.md:46:1: has more text than the program gives\n" },
        .{ .current = demo_llms_txt, .expected = "AGENTS.md:3:1: differs from the program\n" },
        .{ .current = demo_agents_md, .options = .{ .max_bytes = 99 }, .expected = "AGENTS.md: " ++ needed ++ " bytes, more than the limit of 99\n" },
        .{ .current = demo_agents_md, .room = 80, .expected = "AGENTS.md: " ++ needed ++ " bytes, more than the buffer of 80\n" },
        .{ .current = demo_agents_md, .room = 4, .expected = "AGEN" },
        .{ .current = demo_agents_md, .room = 0, .expected = "" },
    }) |case| {
        const exit = gate(demo, case.options, "AGENTS.md", case.current, out[0..case.room]);
        try testing.expectEqual(1, exit.code);
        try testing.expectEqualStrings(case.expected, exit.text);
    }
}

const Described = enum { program, command, flag, tool, operation, exit_code };

/// `demo` with another description in one place.
const Redescribed = struct {
    flags: [2]registries.Flag,
    commands: [3]registries.Command,
    operations: [2]registries.Operation,
    tools: [1]registries.Tool,
    exit_codes: [2]registries.ExitCode,

    fn init(all: *Redescribed, place: Described, text: []const u8) Registry {
        all.flags = demo.commands[0].flags[0..2].*;
        all.commands = demo.commands[0..3].*;
        all.commands[0].flags = &all.flags;
        all.operations = demo.tools[0].operations[0..2].*;
        all.tools = demo.tools[0..1].*;
        all.tools[0].operations = &all.operations;
        all.exit_codes = demo.exit_codes[0..2].*;
        var registry = demo;
        registry.commands = &all.commands;
        registry.tools = &all.tools;
        registry.exit_codes = &all.exit_codes;
        switch (place) {
            .program => registry.description = text,
            .command => all.commands[1].description = text,
            .flag => all.flags[1].description = text,
            .tool => all.tools[0].description = text,
            .operation => all.operations[1].description = text,
            .exit_code => all.exit_codes[1].description = text,
        }
        return registry;
    }
};

test "projection: gate finds a stale description in an equal file" {
    const Case = struct { Described, []const u8 };
    for ([_]Case{
        .{ .program, "demo" },
        .{ .command, "demo remote list" },
        .{ .flag, "demo remote add --url" },
        .{ .tool, "tool files" },
        .{ .operation, "tool files stat" },
        .{ .exit_code, "exit code 2" },
    }) |case| {
        const place, const owner = case;
        const Stale = struct { []const u8, []const u8 };
        for ([_]Stale{
            .{ "Same as --limt", "unknown flag: --limt" },
            .{ "Same as `demo lst --limt`", "unknown command: demo lst" },
            .{ "Same as `demo serve\n --limt`.", "unknown flag: --limt" },
            .{ "Same as `demo serve --url a`", "flag of another command: --url" },
            .{ "See `demo.lst`", "unknown command: demo.lst" },
        }) |stale| {
            const description, const why = stale;
            var all: Redescribed = undefined;
            const registry = all.init(place, description);
            var current: [DEFAULT_MAX_BYTES]u8 = undefined;
            var out: [DEFAULT_MAX_BYTES]u8 = undefined;
            for ([_]Format{ .agents_md, .llms_txt }) |format| {
                const options: Options = .{ .format = format };
                const text = try write(registry, options, &current);
                // Neither the file nor its own references show it.
                try testing.expectEqual(null, check(try write(registry, options, &out), text));
                try testing.expectEqual(null, checkReferences(registry, text));

                var line: [256]u8 = undefined;
                const expected = try std.fmt.bufPrint(&line, "AGENTS.md: description of {s}: {s}\n", .{ owner, why });
                const exit = gate(registry, options, "AGENTS.md", text, &out);
                try testing.expectEqual(1, exit.code);
                try testing.expectEqualStrings(expected, exit.text);
            }
        }
    }
}

test "projection: checkDescriptions tells whose description it is" {
    var all: Redescribed = undefined;
    try testing.expectEqual(null, checkDescriptions(demo));
    const broken = checkDescriptions(all.init(.flag, "One\nTwo --limt")).?;
    try testing.expectEqualDeep(BrokenDescription{
        .owner = .{ .flag = .{ "demo", "remote add", "url" } },
        .reference = .{ .kind = .unknown_flag, .offset = 8, .line = 2, .column = 5, .text = "--limt" },
    }, broken);
}

test "projection: descriptions may cite other programs" {
    for ([_][]const u8{
        "Same as `git push --force`",
        "Same as `demo serve --root a` or --url",
        "Runs `zig build --summary all | tail`",
        "Not \\--limt",
    }) |text| for (std.enums.values(Described)) |place| {
        var all: Redescribed = undefined;
        const registry = all.init(place, text);
        try testing.expectEqual(null, checkDescriptions(registry));
        var current: [DEFAULT_MAX_BYTES]u8 = undefined;
        var out: [DEFAULT_MAX_BYTES]u8 = undefined;
        try testing.expectEqual(0, gate(registry, .{}, "AGENTS.md", try write(registry, .{}, &current), &out).code);
    };
}

test "projection: gate gives one line for any name" {
    var out: [1024]u8 = undefined;
    var all: Hostile = undefined;
    const name = "a\r\nb --nope";
    const registry = all.init(name);
    for ([_][]const u8{ "", "--nope" }) |description| {
        var copy = registry;
        copy.description = description;
        const text = gate(copy, .{}, "a\nb", "", &out).text;
        try testing.expectEqual(text.len - 1, std.mem.findScalar(u8, text, '\n').?);
    }
}

test "projection: gateReferences tells what is wrong in one line" {
    var out: [256]u8 = undefined;
    try testing.expectEqual(0, gateReferences(demo, "README.md", "`demo serve`", &out).code);
    const long: [200]u8 = @splat('n');
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "a\n`demo\nnope`", "README.md:2:2: unknown command: demo nope\n" },
        .{ "a --nope", "README.md:1:3: unknown flag: --nope\n" },
        .{ "`demo serve --url`", "README.md:1:13: flag of another command: --url\n" },
        .{ "--" ++ long, "README.md:1:1: unknown flag: --" ++ long[0 .. MAX_SHOWN_BYTES - 2] ++ "\n" },
    }) |case| {
        const text, const expected = case;
        const exit = gateReferences(demo, "README.md", text, &out);
        try testing.expectEqual(1, exit.code);
        try testing.expectEqualStrings(expected, exit.text);
    }
}
