const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const run_step = b.step("run", "Run the hostile calls, and look for allocators in a freestanding program");

    const exe = b.addExecutable(.{ .name = "hostile-consumer", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    exe.root_module.addImport("punch", b.dependency("punch", .{
        .target = target,
        .optimize = optimize,
    }).module("punch"));
    run_step.dependOn(&b.addRunArtifact(exe).step);

    const symbols = b.createModule(.{
        .root_source_file = b.path("src/symbols.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    run_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "symbols-test", .root_module = symbols })).step);

    const inspect = b.addExecutable(.{ .name = "symbols", .root_module = symbols });
    const bare = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none });
    for ([_]std.builtin.Optimize{ .debug, .safe }) |mode| {
        const punch = b.dependency("punch", .{ .target = bare, .optimize = mode }).module("punch");
        // The second program allocates, which shows that the search finds it.
        // An allocator that is inlined whole has no symbol, but Debug inlines none.
        const inspection = b.addRunArtifact(inspect);
        inspection.setName(b.fmt("symbols {t}", .{mode}));
        inspection.addFileArg(linked(b, punch, bare, mode, false));
        inspection.addFileArg(linked(b, punch, bare, mode, true));
        inspection.expectExitCode(0);
        run_step.dependOn(&inspection.step);
    }
}

fn linked(
    b: *std.Build,
    punch: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    allocates: bool,
) std.Build.LazyPath {
    const options = b.addOptions();
    options.addOption(bool, "allocates", allocates);
    const exe = b.addExecutable(.{
        .name = b.fmt("bare-{t}{s}", .{ optimize, if (allocates) "-allocates" else "" }),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bare.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
            .strip = false,
            .imports = &.{
                .{ .name = "punch", .module = punch },
                .{ .name = "options", .module = options.createModule() },
            },
        }),
    });
    return exe.getEmittedBin();
}
