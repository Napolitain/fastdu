const std = @import("std");
const builtin = @import("builtin");
const fastdu = @import("fastdu");

pub fn main() !void {
    // GPA is useful for debugging but adds overhead.
    // In optimized builds, use the faster smp_allocator.
    var gpa_instance: std.heap.GeneralPurposeAllocator(.{}) = .{};
    const allocator = if (builtin.mode == .Debug) blk: {
        break :blk gpa_instance.allocator();
    } else blk: {
        break :blk std.heap.smp_allocator;
    };
    defer if (builtin.mode == .Debug) {
        _ = gpa_instance.deinit();
    };
    var exit_code: u8 = 0;
    defer if (exit_code != 0) std.process.exit(exit_code);

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
    const stderr = &stderr_writer.interface;

    var cfg = fastdu.cli.parse(allocator, args[1..]) catch |err| switch (err) {
        error.HelpRequested => {
            try fastdu.cli.printHelp(stdout);
            try stdout.flush();
            return;
        },
        error.OutOfMemory => return err,
        else => |parse_err| {
            try fastdu.cli.printParseError(stderr, parse_err);
            try fastdu.cli.printHelp(stderr);
            try stderr.flush();
            exit_code = 1;
            return;
        },
    };
    defer cfg.deinit(allocator);

    var run_result = try fastdu.scan(allocator, cfg);
    defer run_result.deinit(allocator);

    try fastdu.output.printResults(stdout, cfg, run_result.results);
    try stdout.flush();

    if (run_result.had_errors) exit_code = 1;
}
