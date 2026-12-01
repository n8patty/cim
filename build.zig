const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Compile the bundled tree-sitter-zig and tree-sitter-go grammars directly
    // into cim for zero-config native Zig and Go syntax highlighting alongside
    // dynamic .so grammars.
    root_mod.addIncludePath(b.path("vendor/tree-sitter-zig/src"));
    root_mod.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-zig/src/parser.c"),
        .flags = &.{ "-std=c11", "-O3" },
    });
    root_mod.addAnonymousImport("zig_highlights.scm", .{
        .root_source_file = b.path("vendor/tree-sitter-zig/queries/highlights.scm"),
    });
    root_mod.addIncludePath(b.path("vendor/tree-sitter-go/src"));
    root_mod.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-go/src/parser.c"),
        .flags = &.{ "-std=c11", "-O3" },
    });
    root_mod.addAnonymousImport("go_highlights.scm", .{
        .root_source_file = b.path("vendor/tree-sitter-go/queries/highlights.scm"),
    });

    const exe = b.addExecutable(.{
        .name = "cim",
        .root_module = root_mod,
    });

    b.installArtifact(exe);

    // Install libfff_c.so alongside the binary if present in vendor/fff/
    const install_fff = b.addInstallLibFile(b.path("vendor/fff/libfff_c.so"), "libfff_c.so");
    b.getInstallStep().dependOn(&install_fff.step);

    // Run step: `zig build run -- [args]`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run cim");
    run_step.dependOn(&run_cmd.step);

    // Test step: `zig build test`
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addIncludePath(b.path("vendor/tree-sitter-zig/src"));
    test_mod.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-zig/src/parser.c"),
        .flags = &.{ "-std=c11", "-O3" },
    });
    test_mod.addAnonymousImport("zig_highlights.scm", .{
        .root_source_file = b.path("vendor/tree-sitter-zig/queries/highlights.scm"),
    });
    test_mod.addIncludePath(b.path("vendor/tree-sitter-go/src"));
    test_mod.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-go/src/parser.c"),
        .flags = &.{ "-std=c11", "-O3" },
    });
    test_mod.addAnonymousImport("go_highlights.scm", .{
        .root_source_file = b.path("vendor/tree-sitter-go/queries/highlights.scm"),
    });

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
