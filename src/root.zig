const std = @import("std");
const builtin = @import("builtin");

pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const output = @import("output.zig");
pub const filters = @import("fs/filters.zig");
pub const hardlinks = @import("fs/hardlinks.zig");
pub const types = @import("fs/types.zig");
pub const walker = @import("fs/walker.zig");
pub const syscalls = @import("linux/syscalls.zig");
pub const workqueue = @import("runtime/workqueue.zig");

pub const RunResult = walker.RunResult;

pub fn scan(allocator: std.mem.Allocator, cfg: config.Config) !RunResult {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;

    var scanner = walker.Scanner.init(allocator, cfg);
    defer scanner.deinit();
    return scanner.scanPaths(cfg.paths);
}

test "filter progression is monotonic" {
    try std.testing.expect(filters.shouldSkip(".git", true, .default_filters).? == .vcs);
    try std.testing.expect(filters.shouldSkip(".git", true, .include_vcs) == null);
    try std.testing.expect(filters.shouldSkip(".hidden", false, .include_vcs).? == .hidden);
    try std.testing.expect(filters.shouldSkip(".hidden", false, .include_hidden) == null);
    try std.testing.expect(filters.shouldSkip(".hidden", false, .no_filters) == null);
}

test "scan is monotonic across filter modes and stable across thread counts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{ .sub_path = "visible.txt", .data = "visible-data-visible-data" });
    try tmp.dir.writeFile(.{ .sub_path = ".hidden.txt", .data = "hidden-data-hidden-data" });
    try tmp.dir.makePath(".git/objects");
    try tmp.dir.writeFile(.{ .sub_path = ".git/objects/pack", .data = "git-pack-git-pack-git-pack-git-pack" });
    try tmp.dir.makePath("nested");
    try tmp.dir.writeFile(.{ .sub_path = "nested/file.txt", .data = "nested-file-nested-file" });
    try std.posix.linkat(tmp.dir.fd, "visible.txt", tmp.dir.fd, "visible-link.txt", 0);

    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(path);

    const default_result = try scanOne(path, .default_filters, 1);
    const with_vcs = try scanOne(path, .include_vcs, 1);
    const with_hidden = try scanOne(path, .include_hidden, 1);
    const no_filters = try scanOne(path, .no_filters, 1);
    const parallel = try scanOne(path, .no_filters, 2);

    try std.testing.expect(default_result.stats.blocks_512 <= with_vcs.stats.blocks_512);
    try std.testing.expect(with_vcs.stats.blocks_512 <= with_hidden.stats.blocks_512);
    try std.testing.expectEqual(with_hidden.stats.blocks_512, no_filters.stats.blocks_512);
    try std.testing.expectEqual(no_filters.stats.blocks_512, parallel.stats.blocks_512);
}

fn scanOne(path: []const u8, mode: config.FilterMode, threads: usize) !types.ScanResult {
    const cfg = config.Config{
        .filter_mode = mode,
        .threads = threads,
        .paths = &.{path},
    };
    var result = try scan(std.testing.allocator, cfg);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.results.len);
    return result.results[0];
}
