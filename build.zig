const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size",
    ) orelse .ReleaseFast;

    const fastdu_mod = b.addModule("fastdu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "fastdu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fastdu", .module = fastdu_mod },
            },
        }),
    });

    // Enable LTO for cross-module inlining of hot paths on Linux (requires LLD).
    if (target.result.os.tag == .linux) {
        exe.want_lto = true;
    }

    // Strip debug symbols in release builds.
    if (optimize != .Debug) {
        exe.root_module.strip = true;
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run fastdu");
    run_step.dependOn(&run_cmd.step);

    const lib_tests = b.addTest(.{
        .root_module = fastdu_mod,
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const du_diff_cmd = b.addSystemCommand(&.{ "python3", "tools/du_diff.py", "--binary" });
    du_diff_cmd.addArtifactArg(exe);
    du_diff_cmd.setCwd(b.path("."));

    const du_diff_step = b.step("du-diff", "Compare fastdu -uuu against du on generated fixtures");
    du_diff_step.dependOn(&du_diff_cmd.step);

    const bench_cmd = b.addSystemCommand(&.{ "python3", "tools/run_bench.py", "--binary" });
    bench_cmd.addArtifactArg(exe);
    bench_cmd.addArgs(&.{ "--output", "bench/latest.json", "--duration-ms", "1000" });
    bench_cmd.setCwd(b.path("."));

    const bench_step = b.step("bench", "Run poop-backed benchmark harness");
    bench_step.dependOn(&bench_cmd.step);

    const check_step = b.step("check", "Run unit tests plus du differential checks");
    check_step.dependOn(&run_lib_tests.step);
    check_step.dependOn(&run_exe_tests.step);
    check_step.dependOn(&du_diff_cmd.step);
}
