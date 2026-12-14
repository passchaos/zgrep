const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const regexz = b.dependency("regexz", .{ .target = target, .optimize = optimize }).module("regexz");
    const module = b.addModule("zgrep", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("regexz", regexz);
    module.addImport("icuz", b.dependency("icuz", .{ .target = target, .optimize = optimize }).module("icuz"));
    module.addImport("fsz_identity", b.dependency("fsz", .{ .target = target, .optimize = optimize }).module("identity"));
    const tests = b.addTest(.{
        .root_module = module,
        .filters = b.option([]const []const u8, "test-filter", "Filter unit tests") orelse &.{},
    });
    b.step("test", "Run library tests").dependOn(&b.addRunArtifact(tests).step);
    const cli_module = b.createModule(.{ .root_source_file = b.path("src/cli/main.zig"), .target = target, .optimize = optimize });
    cli_module.addImport("zgrep", module);
    const cli_tests = b.addTest(.{ .root_module = cli_module, .filters = b.option([]const []const u8, "cli-test-filter", "Filter CLI output tests") orelse &.{} });
    b.step("test-cli", "Run CLI output tests").dependOn(&b.addRunArtifact(cli_tests).step);
    const exe = b.addExecutable(.{ .name = "zgrep", .root_module = cli_module });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the search command").dependOn(&run.step);

    // This benchmark is opt-in: do not add it to the default CLI install or
    // test graph. The main thread builds it separately with -j1.
    const bench_module = b.createModule(.{ .root_source_file = b.path("src/bench/search.zig"), .target = target, .optimize = optimize });
    bench_module.addImport("zgrep", module);
    const bench_exe = b.addExecutable(.{ .name = "zgrep-library-bench", .root_module = bench_module });
    const bench_install = b.addInstallArtifact(bench_exe, .{});
    b.step("bench-lib", "Install the in-process library search benchmark").dependOn(&bench_install.step);
}
