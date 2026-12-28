//! Looks for an allocator in the symbols of a linked program. The arguments are
//! a program that must not have one, and the same program with one.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.InvalidArguments;

    for (args[1..], [_]bool{ false, true }) |path, allocates| {
        const program = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(64 * 1024 * 1024));
        // The calls are in the program, so the symbols are those of punch.
        for ([_][]const u8{ "## Exit codes", "flag of another command", "ends too early", "\"schema_version\":1" }) |text| {
            if (std.mem.find(u8, program, text) == null) return error.MissingCode;
        }
        var symbols: Symbols = try .init(program);
        var has_start = false;
        var found: ?[]const u8 = null;
        while (try symbols.next()) |name| {
            has_start = has_start or std.mem.eql(u8, name, "_start");
            if (!isAllocator(name)) continue;
            found = name;
            if (!allocates) std.debug.print("{s}: {s}\n", .{ path, name });
        }
        if (!has_start) return error.MissingSymbols;
        if (allocates and found == null) return error.AllocatorNotFound;
        if (!allocates and found != null) return error.AllocatorFound;
    }
}

/// The names in the symbol table of an ELF file for a 64-bit little-endian
/// machine.
const Symbols = struct {
    table: []const u8,
    names: []const u8,

    const SECTION_BYTES = 64;
    const SYMBOL_BYTES = 24;
    const SYMTAB = 2;

    fn init(file: []const u8) !Symbols {
        if (!std.mem.startsWith(u8, file, "\x7fELF\x02\x01")) return error.InvalidElf;
        const sections = try int(u64, file, 0x28);
        for (0..try int(u16, file, 0x3c)) |i| {
            const section = try slice(file, sections + i * SECTION_BYTES, SECTION_BYTES);
            if (try int(u32, section, 4) != SYMTAB) continue;
            const names = try slice(file, sections + try int(u32, section, 0x28) * @as(u64, SECTION_BYTES), SECTION_BYTES);
            return .{ .table = try contents(file, section), .names = try contents(file, names) };
        }
        return error.MissingSymbols;
    }

    fn next(symbols: *Symbols) !?[]const u8 {
        if (symbols.table.len < SYMBOL_BYTES) return null;
        const start = try int(u32, symbols.table, 0);
        symbols.table = symbols.table[SYMBOL_BYTES..];
        if (start >= symbols.names.len) return error.InvalidElf;
        const rest = symbols.names[start..];
        return rest[0 .. std.mem.findScalar(u8, rest, 0) orelse return error.InvalidElf];
    }

    fn contents(file: []const u8, section: []const u8) ![]const u8 {
        return slice(file, try int(u64, section, 0x18), try int(u64, section, 0x20));
    }

    fn slice(bytes: []const u8, start: u64, len: u64) ![]const u8 {
        if (start > bytes.len or len > bytes.len - start) return error.InvalidElf;
        return bytes[@intCast(start)..][0..@intCast(len)];
    }

    fn int(comptime T: type, bytes: []const u8, start: u64) !T {
        return std.mem.readInt(T, (try slice(bytes, start, @sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

/// Whether a part of the name, such as `heap` in `heap.FixedBufferAllocator.alloc`,
/// belongs to an allocator or to a call that gets memory.
fn isAllocator(name: []const u8) bool {
    // Only the one of C. A Zig function with this name need not free memory.
    if (std.mem.eql(u8, std.mem.trimStart(u8, name, "_"), "free")) return true;
    var start: usize = 0;
    for (name, 0..) |byte, i| {
        if (std.ascii.isAlphanumeric(byte) or byte == '_') continue;
        if (isAllocatorPart(name[start..i])) return true;
        start = i + 1;
    }
    return isAllocatorPart(name[start..]);
}

fn isAllocatorPart(part: []const u8) bool {
    const word = std.mem.trimStart(u8, part, "_");
    for ([_][]const u8{
        "heap", "Allocator", "malloc", "calloc",      "realloc",        "mmap",          "mmap64",
        "brk",  "sbrk",      "mremap", "libc_malloc", "posix_memalign", "aligned_alloc", "munmap",
    }) |other| if (std.mem.eql(u8, word, other)) return true;
    return false;
}

test "symbols: knows the names of allocators" {
    for ([_][]const u8{ "malloc", "free", "heap.FixedBufferAllocator.free", "__libc_malloc", "mmap", "os.linux.mmap", "brk", "heap.FixedBufferAllocator.alloc", "mem.Allocator.dupe__anon_12", "x.f(heap.Page)" }) |name| {
        try std.testing.expect(isAllocator(name));
    }
    for ([_][]const u8{ "", "_start", "storage.Storage.free", "projection.write", "cheap.sort", "memcpy", "mem.eql", "heapsort", "breaks" }) |name| {
        try std.testing.expect(!isAllocator(name));
    }
}

test "symbols: rejects files that are not whole" {
    try std.testing.expectError(error.InvalidElf, Symbols.init(""));
    try std.testing.expectError(error.InvalidElf, Symbols.init("\x7fELF\x02\x01"));
    const zeros: [64]u8 = @splat(0);
    try std.testing.expectError(error.MissingSymbols, Symbols.init("\x7fELF\x02\x01" ++ zeros));
}
