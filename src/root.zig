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
pub const detect = @import("platform/detect.zig");
pub const uring = @import("platform/uring.zig");

pub const RunResult = walker.RunResult;

pub fn scan(allocator: std.mem.Allocator, cfg: config.Config) !RunResult {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;

    var effective_cfg = cfg;
    if (effective_cfg.auto_threads) {
        effective_cfg.threads = chooseAdaptiveThreadCount(effective_cfg.paths);
    }

    var scanner = walker.Scanner.init(allocator, effective_cfg);
    defer scanner.deinit();
    return scanner.scanPaths(cfg.paths);
}

fn chooseAdaptiveThreadCount(paths: []const []const u8) usize {
    const default_threads = config.defaultThreadCount();
    for (paths) |path| {
        if (detect.isRotational(path)) return 1;
    }
    return default_threads;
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

test "max depth emits directory aggregates up to requested depth" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("alpha/deep");
    try tmp.dir.makePath("beta");
    try tmp.dir.writeFile(.{ .sub_path = "alpha/a.bin", .data = "aaaaaaaaaaaaaaaa" });
    try tmp.dir.writeFile(.{ .sub_path = "alpha/deep/b.bin", .data = "bbbbbbbbbbbbbbbb" });
    try tmp.dir.writeFile(.{ .sub_path = "beta/c.bin", .data = "cccccccccccccccc" });

    const root_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(root_path);
    const alpha_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/alpha", .{root_path});
    defer std.testing.allocator.free(alpha_path);
    const deep_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/alpha/deep", .{root_path});
    defer std.testing.allocator.free(deep_path);
    const beta_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/beta", .{root_path});
    defer std.testing.allocator.free(beta_path);

    const cfg_depth1 = config.Config{
        .filter_mode = .no_filters,
        .threads = 2,
        .max_depth = 1,
        .paths = &.{root_path},
    };
    var depth1 = try scan(std.testing.allocator, cfg_depth1);
    defer depth1.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), depth1.results.len);
    try std.testing.expect(findResult(depth1.results, root_path) != null);
    try std.testing.expect(findResult(depth1.results, alpha_path) != null);
    try std.testing.expect(findResult(depth1.results, beta_path) != null);
    try std.testing.expect(findResult(depth1.results, deep_path) == null);

    const cfg_depth2 = config.Config{
        .filter_mode = .no_filters,
        .threads = 2,
        .max_depth = 2,
        .paths = &.{root_path},
    };
    var depth2 = try scan(std.testing.allocator, cfg_depth2);
    defer depth2.deinit(std.testing.allocator);

    try std.testing.expect(findResult(depth2.results, deep_path) != null);
}

test "max depth includes inaccessible directories and matches summary totals" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("visible");
    try tmp.dir.makePath("locked");
    try tmp.dir.writeFile(.{ .sub_path = "visible/file.txt", .data = "visible-visible-visible" });

    defer std.posix.fchmodat(tmp.dir.fd, "locked", 0o755, 0) catch {};
    try std.posix.fchmodat(tmp.dir.fd, "locked", 0, 0);

    const root_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(root_path);
    const locked_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/locked", .{root_path});
    defer std.testing.allocator.free(locked_path);

    const summary_cfg = config.Config{
        .filter_mode = .no_filters,
        .threads = 2,
        .paths = &.{root_path},
    };
    var summary = try scan(std.testing.allocator, summary_cfg);
    defer summary.deinit(std.testing.allocator);

    const depth_cfg = config.Config{
        .filter_mode = .no_filters,
        .threads = 2,
        .max_depth = 1,
        .paths = &.{root_path},
    };
    var depth = try scan(std.testing.allocator, depth_cfg);
    defer depth.deinit(std.testing.allocator);

    try std.testing.expect(summary.had_errors);
    try std.testing.expect(depth.had_errors);

    const summary_root = findResult(summary.results, root_path).?;
    const depth_root = findResult(depth.results, root_path).?;
    try std.testing.expectEqual(summary_root.stats.bytes_allocated, depth_root.stats.bytes_allocated);
    try std.testing.expect(findResult(depth.results, locked_path) != null);
}

fn findResult(results: []const types.ScanResult, path: []const u8) ?types.ScanResult {
    for (results) |result| {
        if (std.mem.eql(u8, result.path, path)) return result;
    }
    return null;
}
