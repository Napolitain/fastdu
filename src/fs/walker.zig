const std = @import("std");
const config = @import("../config.zig");
const filters = @import("filters.zig");
const hardlinks = @import("hardlinks.zig");
const syscalls = @import("../linux/syscalls.zig");
const types = @import("types.zig");
const workqueue = @import("../runtime/workqueue.zig");

const RecursiveScanError = std.mem.Allocator.Error || syscalls.DirIterError || syscalls.StatError || std.posix.OpenError;

pub const RunResult = struct {
    results: []types.ScanResult,
    had_errors: bool,

    pub fn deinit(self: *RunResult, allocator: std.mem.Allocator) void {
        freeResultPaths(allocator, self.results);
        allocator.free(self.results);
        self.* = undefined;
    }
};

pub const Scanner = struct {
    allocator: std.mem.Allocator,
    cfg: config.Config,
    hardlink_table: hardlinks.Table,
    stderr_mutex: std.Thread.Mutex = .{},
    had_errors: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(allocator: std.mem.Allocator, cfg: config.Config) Scanner {
        return .{
            .allocator = allocator,
            .cfg = cfg,
            .hardlink_table = hardlinks.Table.init(allocator),
        };
    }

    pub fn deinit(self: *Scanner) void {
        self.hardlink_table.deinit();
        self.* = undefined;
    }

    pub fn scanPaths(self: *Scanner, paths: []const []const u8) !RunResult {
        var results: std.ArrayList(types.ScanResult) = .empty;
        errdefer {
            freeResultPaths(self.allocator, results.items);
            results.deinit(self.allocator);
        }

        for (paths) |path| {
            try self.scanOnePath(path, &results);
        }

        return .{
            .results = try results.toOwnedSlice(self.allocator),
            .had_errors = self.had_errors.load(.acquire),
        };
    }

    fn scanOnePath(self: *Scanner, path: []const u8, results: *std.ArrayList(types.ScanResult)) !void {
        const stat = syscalls.statPath(path) catch |err| {
            return self.handleRootError(path, err);
        };

        if (stat.kind() == .directory) {
            if (self.cfg.max_depth) |max_depth| {
                if (max_depth > 0) {
                    const root_fd = syscalls.openDirPath(path) catch |err| {
                        return self.handleRootError(path, err);
                    };
                    defer std.posix.close(root_fd);
                    _ = try self.scanDirectoryRecursive(path, root_fd, 0, max_depth, results);
                    return;
                }
            }

            const root_fd = syscalls.openDirPath(path) catch |err| {
                return self.handleRootError(path, err);
            };

            const stats = try self.scanDirectory(path, root_fd);
            try self.appendResult(results, path, 0, stats);
            return;
        }

        var stats: types.SizeStats = .{};
        try self.countLeaf(&stats, stat);
        try self.appendResult(results, path, 0, stats);
    }

    fn handleRootError(self: *Scanner, path: []const u8, err: anyerror) !void {
        if (isRecoverableRootError(err)) {
            self.reportError(path, null, err);
            return;
        }
        return err;
    }

    fn scanDirectory(self: *Scanner, root_path: []const u8, root_fd: std.posix.fd_t) !types.SizeStats {
        errdefer std.posix.close(root_fd);
        var scheduler = try workqueue.Scheduler.init(self.allocator, self.cfg.threads);
        defer scheduler.deinit();

        try scheduler.seed(0, .{ .fd = root_fd });

        const extra_threads = scheduler.workers.len - 1;
        const threads = try self.allocator.alloc(std.Thread, extra_threads);
        defer self.allocator.free(threads);

        for (threads, 0..) |*thread, idx| {
            thread.* = try std.Thread.spawn(.{}, workerMain, .{ self, &scheduler, idx + 1, root_path });
        }

        self.workerLoop(&scheduler, 0, root_path);

        for (threads) |thread| thread.join();

        if (scheduler.takeFatal()) |err| return err;

        var total: types.SizeStats = .{};
        for (scheduler.workers) |worker| total.merge(worker.stats);
        return total;
    }

    fn scanDirectoryRecursive(
        self: *Scanner,
        current_path: []const u8,
        dir_fd: std.posix.fd_t,
        depth: usize,
        max_depth: usize,
        results: *std.ArrayList(types.ScanResult),
    ) RecursiveScanError!types.SizeStats {
        var total: types.SizeStats = .{};

        const dir_stat = syscalls.statFd(dir_fd) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportError(current_path, null, err);
                total.errors += 1;
                return total;
            }
            return err;
        };
        total.addStat(dir_stat);

        var reader = syscalls.DirReader.init(dir_fd);
        while (true) {
            const maybe_entry = reader.next() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(current_path, null, err);
                    total.errors += 1;
                    break;
                }
                return err;
            };
            const entry = maybe_entry orelse break;
            try self.processRecursiveEntry(current_path, dir_fd, entry, depth, max_depth, results, &total);
        }

        if (depth <= max_depth) {
            try self.appendResult(results, current_path, depth, total);
        }
        return total;
    }

    fn workerMain(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, root_path: []const u8) void {
        self.workerLoop(scheduler, worker_index, root_path);
    }

    fn workerLoop(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, root_path: []const u8) void {
        while (true) {
            if (scheduler.hasFatal()) return;

            if (scheduler.claimTask(worker_index)) |task| {
                self.processTask(scheduler, worker_index, root_path, task) catch |err| {
                    scheduler.recordFatal(err);
                };
                _ = scheduler.finishTask();
                continue;
            }

            if (scheduler.pendingTasks() == 0) return;
            std.Thread.yield() catch {};
        }
    }

    fn processTask(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, root_path: []const u8, task: workqueue.Task) !void {
        defer std.posix.close(task.fd);

        const worker_stats = &scheduler.workers[worker_index].stats;
        const dir_stat = syscalls.statFd(task.fd) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportError(root_path, null, err);
                worker_stats.errors += 1;
                return;
            }
            return err;
        };
        worker_stats.addStat(dir_stat);

        var reader = syscalls.DirReader.init(task.fd);
        while (true) {
            const maybe_entry = reader.next() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(root_path, null, err);
                    worker_stats.errors += 1;
                    return;
                }
                return err;
            };
            const entry = maybe_entry orelse break;
            try self.processEntry(scheduler, worker_index, root_path, task.fd, entry, worker_stats);
        }
    }

    fn processEntry(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        root_path: []const u8,
        parent_fd: std.posix.fd_t,
        entry: syscalls.DirEntry,
        worker_stats: *types.SizeStats,
    ) !void {
        const name_z = syscalls.nameToZ(entry.name);

        switch (entry.kind) {
            .directory => {
                if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                    recordSkip(worker_stats, reason);
                    return;
                }
                try self.enqueueDirectory(scheduler, worker_index, root_path, parent_fd, entry.name, name_z, worker_stats);
            },
            .unknown => {
                const stat = syscalls.statAt(parent_fd, name_z) catch |err| {
                    if (isRecoverableTraversalError(err)) {
                        self.reportError(root_path, entry.name, err);
                        worker_stats.errors += 1;
                        return;
                    }
                    return err;
                };

                if (filters.shouldSkip(entry.name, stat.kind() == .directory, self.cfg.filter_mode)) |reason| {
                    recordSkip(worker_stats, reason);
                    return;
                }

                if (stat.kind() == .directory) {
                    try self.enqueueDirectory(scheduler, worker_index, root_path, parent_fd, entry.name, name_z, worker_stats);
                } else {
                    try self.countLeaf(worker_stats, stat);
                }
            },
            else => {
                if (filters.shouldSkip(entry.name, false, self.cfg.filter_mode)) |reason| {
                    recordSkip(worker_stats, reason);
                    return;
                }

                const stat = syscalls.statAt(parent_fd, name_z) catch |err| {
                    if (isRecoverableTraversalError(err)) {
                        self.reportError(root_path, entry.name, err);
                        worker_stats.errors += 1;
                        return;
                    }
                    return err;
                };
                try self.countLeaf(worker_stats, stat);
            },
        }
    }

    fn processRecursiveEntry(
        self: *Scanner,
        current_path: []const u8,
        parent_fd: std.posix.fd_t,
        entry: syscalls.DirEntry,
        depth: usize,
        max_depth: usize,
        results: *std.ArrayList(types.ScanResult),
        total: *types.SizeStats,
    ) RecursiveScanError!void {
        const name_z = syscalls.nameToZ(entry.name);

        switch (entry.kind) {
            .directory => {
                if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                    recordSkip(total, reason);
                    return;
                }
                try self.recurseIntoDirectory(current_path, parent_fd, entry.name, name_z, depth, max_depth, results, total);
            },
            .unknown => {
                const stat = syscalls.statAt(parent_fd, name_z) catch |err| {
                    if (isRecoverableTraversalError(err)) {
                        self.reportError(current_path, entry.name, err);
                        total.errors += 1;
                        return;
                    }
                    return err;
                };

                if (filters.shouldSkip(entry.name, stat.kind() == .directory, self.cfg.filter_mode)) |reason| {
                    recordSkip(total, reason);
                    return;
                }

                if (stat.kind() == .directory) {
                    try self.recurseIntoDirectory(current_path, parent_fd, entry.name, name_z, depth, max_depth, results, total);
                } else {
                    try self.countLeaf(total, stat);
                }
            },
            else => {
                if (filters.shouldSkip(entry.name, false, self.cfg.filter_mode)) |reason| {
                    recordSkip(total, reason);
                    return;
                }

                const stat = syscalls.statAt(parent_fd, name_z) catch |err| {
                    if (isRecoverableTraversalError(err)) {
                        self.reportError(current_path, entry.name, err);
                        total.errors += 1;
                        return;
                    }
                    return err;
                };
                try self.countLeaf(total, stat);
            },
        }
    }

    fn enqueueDirectory(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        root_path: []const u8,
        parent_fd: std.posix.fd_t,
        entry_name: []const u8,
        entry_name_z: [*:0]const u8,
        worker_stats: *types.SizeStats,
    ) !void {
        const child_fd = syscalls.openDirAt(parent_fd, entry_name_z) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportError(root_path, entry_name, err);
                worker_stats.errors += 1;
                return;
            }
            return err;
        };
        errdefer std.posix.close(child_fd);

        try scheduler.spawnTask(worker_index, .{ .fd = child_fd });
    }

    fn countLeaf(self: *Scanner, worker_stats: *types.SizeStats, stat: types.EntryStat) !void {
        if (stat.shouldDeduplicate()) {
            const first_seen = try self.hardlink_table.markSeen(stat.identity());
            if (!first_seen) return;
        }
        worker_stats.addStat(stat);
    }

    fn recurseIntoDirectory(
        self: *Scanner,
        current_path: []const u8,
        parent_fd: std.posix.fd_t,
        entry_name: []const u8,
        entry_name_z: [*:0]const u8,
        depth: usize,
        max_depth: usize,
        results: *std.ArrayList(types.ScanResult),
        total: *types.SizeStats,
    ) RecursiveScanError!void {
        const child_fd = syscalls.openDirAt(parent_fd, entry_name_z) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportError(current_path, entry_name, err);
                total.errors += 1;
                return;
            }
            return err;
        };
        defer std.posix.close(child_fd);

        const child_path = try joinPath(self.allocator, current_path, entry_name);
        defer self.allocator.free(child_path);

        const child_total = try self.scanDirectoryRecursive(child_path, child_fd, depth + 1, max_depth, results);
        total.merge(child_total);
    }

    fn appendResult(
        self: *Scanner,
        results: *std.ArrayList(types.ScanResult),
        path: []const u8,
        depth: usize,
        stats: types.SizeStats,
    ) !void {
        try results.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, path),
            .depth = depth,
            .stats = stats,
        });
    }

    fn reportError(self: *Scanner, root_path: []const u8, entry_name: ?[]const u8, err: anyerror) void {
        self.had_errors.store(true, .release);

        self.stderr_mutex.lock();
        defer self.stderr_mutex.unlock();

        var stderr_buffer: [4096]u8 = undefined;
        var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
        const stderr = &stderr_writer.interface;

        if (entry_name) |name| {
            stderr.print("fastdu: {s}: {s}: {s}\n", .{ root_path, name, @errorName(err) }) catch {};
        } else {
            stderr.print("fastdu: {s}: {s}\n", .{ root_path, @errorName(err) }) catch {};
        }
        stderr.flush() catch {};
    }
};

fn recordSkip(stats: *types.SizeStats, reason: filters.SkipReason) void {
    switch (reason) {
        .hidden => stats.skipped_hidden += 1,
        .vcs => stats.skipped_vcs += 1,
    }
}

fn isRecoverableRootError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied,
        error.BadPathName,
        error.FileNotFound,
        error.InvalidUtf8,
        error.NameTooLong,
        error.NoDevice,
        error.NotDir,
        error.PermissionDenied,
        error.SymLinkLoop,
        => true,
        else => false,
    };
}

fn isRecoverableTraversalError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied,
        error.BadPathName,
        error.DirNotFound,
        error.FileNotFound,
        error.InvalidDirectoryStream,
        error.NameTooLong,
        error.NoDevice,
        error.NotDir,
        error.PermissionDenied,
        error.SymLinkLoop,
        => true,
        else => false,
    };
}

test "invalid directory streams are recoverable during traversal" {
    try std.testing.expect(isRecoverableTraversalError(error.InvalidDirectoryStream));
}

fn joinPath(allocator: std.mem.Allocator, parent: []const u8, child: []const u8) ![]u8 {
    if (std.mem.eql(u8, parent, "/")) {
        return try std.fmt.allocPrint(allocator, "/{s}", .{child});
    }
    return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, child });
}

fn freeResultPaths(allocator: std.mem.Allocator, results: []const types.ScanResult) void {
    for (results) |result| allocator.free(result.path);
}
