const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const punch = b.addModule("punch", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the tests and the quickstart, and check what must and must not compile");
    addTests(b, test_step, punch, target, optimize);

    const freestanding = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm = b.addExecutable(.{ .name = "freestanding", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/freestanding.zig"),
        .target = freestanding,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punchModule(b, freestanding, optimize) }},
    }) });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    b.step("check-wasm", "Compile every module for wasm32-freestanding").dependOn(&wasm.step);
    test_step.dependOn(&wasm.step);

    const audit_step = b.step("audit", "Run the tests in Debug and ReleaseSafe, the freestanding and compile error checks, the texts for agents, and the packages that depend on punch");
    for ([_]std.builtin.Optimize{ .debug, .safe }) |mode| {
        // The module of the chosen mode is shared with the `test` step.
        const module = if (mode == optimize) punch else punchModule(b, target, mode);
        addTests(b, audit_step, module, target, mode);
    }
    audit_step.dependOn(&wasm.step);

    const undocumented = b.addObject(.{ .name = "undocumented", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/undocumented.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punch }},
    }) });
    // The whole message, so that no missing item is left out.
    undocumented.expect_errors = .{ .exact = &.{
        ":?:?: error: undocumented parts of demo:",
        "program demo: description",
        "command demo.serve: capabilities",
        "flag demo.serve --root: description",
        "command demo.stop: description",
        "tool files: description",
        "operation files write: description",
        "operation files write: capabilities",
        ":?:?: note: called at comptime here",
    } };
    b.step("check-undocumented", "Check that an undocumented program does not compile").dependOn(&undocumented.step);
    test_step.dependOn(&undocumented.step);
    audit_step.dependOn(&undocumented.step);

    const bare = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none });
    const purity = b.addTest(.{
        .name = "purity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/purity.zig"),
            .target = bare,
            .optimize = optimize,
            .imports = &.{.{ .name = "punch", .module = punchModule(b, bare, optimize) }},
        }),
        .test_runner = .{ .path = b.path("examples/purity_runner.zig"), .mode = .simple },
        .emit_object = true,
    });
    // Without a request for the output, the compiler skips code generation.
    _ = purity.getEmittedBin();
    b.step("check-purity", "Compile every public declaration for x86_64-freestanding-none").dependOn(&purity.step);
    audit_step.dependOn(&purity.step);

    const notes = b.addExecutable(.{ .name = "notes", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/agent_docs/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punch }},
    }) });
    const check_docs = b.addRunArtifact(notes);
    check_docs.addArgs(&.{ "docs", "--check", "--dir" });
    check_docs.addDirectoryArg(b.path("examples/agent_docs"));
    // The build does not know which files it reads, so it always runs.
    check_docs.has_side_effects = true;
    const check_docs_step = b.step("check-docs", "Check that the texts for agents of an example are up to date");
    check_docs_step.dependOn(&check_docs.step);
    // The last README that fits, and one whose end would not be read.
    check_docs_step.dependOn(checkReadme(b, notes, 6 * 1024, "README.md:1:6139: unknown flag: --nope\n"));
    check_docs_step.dependOn(checkReadme(b, notes, 6 * 1024 + 1, "README.md: more than 6144 bytes\n"));
    audit_step.dependOn(check_docs_step);

    const write_docs = b.addRunArtifact(notes);
    write_docs.addArgs(&.{ "docs", "--dir" });
    write_docs.addDirectoryArg(b.path("examples/agent_docs"));
    write_docs.has_side_effects = true;
    b.step("docs", "Write the texts for agents of the example").dependOn(&write_docs.step);

    const consumer = consumerBuild(b, "examples/consumer_smoke");
    b.step("consumer-smoke", "Build and run a package that depends on punch").dependOn(consumer);
    audit_step.dependOn(consumer);

    const hostile = consumerBuild(b, "examples/hostile_consumer");
    b.step("hostile-consumer", "Build and run a package that treats punch badly, and look for allocators").dependOn(hostile);
    audit_step.dependOn(hostile);

    // `audit` runs this one too, as a part of the unit tests in both modes.
    const chaos = b.addTest(.{ .name = "chaos", .root_module = punch, .filters = &.{"chaos: "} });
    b.step("chaos", "Run only the tests that change registries and texts at random").dependOn(&b.addRunArtifact(chaos).step);

    const auditor = b.addExecutable(.{ .name = "audit", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/audit.zig"),
        .target = b.graph.host,
    }) });
    const auditor_tests = b.addRunArtifact(b.addTest(.{ .name = "audit-tool", .root_module = auditor.root_module }));
    test_step.dependOn(&auditor_tests.step);
    audit_step.dependOn(&auditor_tests.step);
    const boundaries_step = b.step("audit-boundaries", "Check that the files of an open source project are there, and no private ones");
    boundaries_step.dependOn(&runAuditor(b, auditor, "boundaries").step);
    // It reads the caches too, so in `audit` it waits until nothing writes them.
    const last = runAuditor(b, auditor, "boundaries");
    for (audit_step.dependencies.items) |step| last.step.dependOn(step);
    audit_step.dependOn(&last.step);

    const map = runAuditor(b, auditor, "map");
    b.step("audit-map", "Print the modules, build steps, and entrypoints").dependOn(&map.step);
    // Last, so that no step is missing.
    for (b.top_level_steps.values()) |top_level| map.addArgs(&.{ top_level.step.name, top_level.description });
}

/// `tools/audit.zig` reads the repository, so it always runs.
fn runAuditor(b: *std.Build, auditor: *std.Build.Step.Compile, command: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(auditor);
    run.addArg(command);
    run.addDirectoryArg(b.path("."));
    run.has_side_effects = true;
    return run;
}

/// Checks a README of `len` bytes that cites a missing flag at its end, beside
/// texts that are up to date.
fn checkReadme(b: *std.Build, notes: *std.Build.Step.Compile, len: usize, expected: []const u8) *std.Build.Step {
    const readme = b.allocator.alloc(u8, len) catch @panic("OOM");
    @memset(readme, ' ');
    readme[0] = 'a';
    @memcpy(readme[len - "--nope".len ..], "--nope");
    const files = b.addWriteFiles();
    _ = files.add("README.md", readme);
    for ([_][]const u8{ "AGENTS.md", "llms.txt" }) |name| {
        _ = files.addCopyFile(b.path(b.fmt("examples/agent_docs/{s}", .{name})), name);
    }
    const run = b.addRunArtifact(notes);
    run.setName(b.fmt("notes docs --check with a README of {d} bytes", .{len}));
    run.addArgs(&.{ "docs", "--check", "--dir" });
    run.addDirectoryArg(files.getDirectory());
    run.expectStdErrEqual(expected);
    run.expectExitCode(1);
    return &run.step;
}

/// A separate build, so that punch is resolved as a dependency.
fn consumerBuild(b: *std.Build, path: []const u8) *std.Build.Step {
    const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run", "-j1", "--summary", "all" });
    run.setName(path);
    run.setCwd(b.path(path));
    run.has_side_effects = true;
    return &run.step;
}

fn punchModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}

/// Adds the unit tests and the quickstart to `step`.
fn addTests(
    b: *std.Build,
    step: *std.Build.Step,
    punch: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const unit = b.addTest(.{ .name = b.fmt("unit-{t}", .{optimize}), .root_module = punch });
    const quickstart = b.addTest(.{ .name = b.fmt("quickstart-{t}", .{optimize}), .root_module = b.createModule(.{
        .root_source_file = b.path("examples/quickstart.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punch }},
    }) });
    step.dependOn(&b.addRunArtifact(unit).step);
    step.dependOn(&b.addRunArtifact(quickstart).step);
}
