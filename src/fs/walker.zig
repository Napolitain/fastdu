const std = @import("std");
const config = @import("../config.zig");
const filters = @import("filters.zig");
const hardlinks = @import("hardlinks.zig");
const syscalls = @import("../linux/syscalls.zig");
const types = @import("types.zig");
const workqueue = @import("../runtime/workqueue.zig");

pub const RunResult = struct {
    results: []types.ScanResult,
    had_errors: bool,

    pub fn deinit(self: *RunResult, allocator: std.mem.Allocator) void {
        freeResultPaths(allocator, self.results);
        allocator.free(self.results);
        self.* = undefined;
    }
};

const DirectoryNode = struct {
    parent: ?*DirectoryNode,
    name: []const u8,
    depth: usize,
    local_stats: types.SizeStats = .{},
    total_stats: types.SizeStats = .{},
};

const ResultTree = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    nodes: std.ArrayList(*DirectoryNode) = .empty,

    fn init(allocator: std.mem.Allocator) ResultTree {
        return .{
            .allocator = allocator,
        };
    }

    fn deinit(self: *ResultTree) void {
        for (self.nodes.items) |node| {
            self.allocator.free(node.name);
            self.allocator.destroy(node);
        }
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    fn addRoot(self: *ResultTree, path: []const u8) !*DirectoryNode {
        return self.addNode(null, path, 0);
    }

    fn addChild(self: *ResultTree, parent: *DirectoryNode, name: []const u8) !*DirectoryNode {
        return self.addNode(parent, name, parent.depth + 1);
    }

    fn addNode(self: *ResultTree, parent: ?*DirectoryNode, name: []const u8, depth: usize) !*DirectoryNode {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const node = try self.allocator.create(DirectoryNode);
        errdefer self.allocator.destroy(node);

        node.* = .{
            .parent = parent,
            .name = owned_name,
            .depth = depth,
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        try self.nodes.append(self.allocator, node);
        return node;
    }

    fn aggregate(self: *ResultTree) void {
        for (self.nodes.items) |node| {
            node.total_stats = node.local_stats;
        }

        var index = self.nodes.items.len;
        while (index > 0) {
            index -= 1;
            const node = self.nodes.items[index];
            if (node.parent) |parent| parent.total_stats.merge(node.total_stats);
        }
    }

    fn appendResults(self: *ResultTree, results: *std.ArrayList(types.ScanResult), max_depth: usize) !void {
        var index = self.nodes.items.len;
        while (index > 0) {
            index -= 1;
            const node = self.nodes.items[index];
            if (node.depth > max_depth) continue;

            try results.append(self.allocator, .{
                .path = try buildNodePath(self.allocator, node),
                .depth = node.depth,
                .stats = node.total_stats,
            });
        }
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
                    try self.scanDirectoryWithResults(path, root_fd, max_depth, results);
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

        const threads = try spawnSummaryWorkers(self, &scheduler, root_path);
        defer self.allocator.free(threads);
        defer joinThreads(threads);

        self.workerLoop(&scheduler, 0, root_path);

        if (scheduler.takeFatal()) |err| return err;

        var total: types.SizeStats = .{};
        for (scheduler.workers) |worker| total.merge(worker.stats);
        return total;
    }

    fn scanDirectoryWithResults(
        self: *Scanner,
        root_path: []const u8,
        root_fd: std.posix.fd_t,
        max_depth: usize,
        results: *std.ArrayList(types.ScanResult),
    ) !void {
        errdefer std.posix.close(root_fd);

        var tree = ResultTree.init(self.allocator);
        defer tree.deinit();

        const root_node = try tree.addRoot(root_path);

        var scheduler = try workqueue.Scheduler.init(self.allocator, self.cfg.threads);
        defer scheduler.deinit();

        try scheduler.seed(0, .{
            .fd = root_fd,
            .data = @intFromPtr(root_node),
        });

        const threads = try spawnReportingWorkers(self, &scheduler, &tree);
        defer self.allocator.free(threads);
        defer joinThreads(threads);

        self.reportingWorkerLoop(&scheduler, 0, &tree);

        if (scheduler.takeFatal()) |err| return err;

        tree.aggregate();
        try tree.appendResults(results, max_depth);
    }

    fn workerMain(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, root_path: []const u8) void {
        self.workerLoop(scheduler, worker_index, root_path);
    }

    fn reportingWorkerMain(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, tree: *ResultTree) void {
        self.reportingWorkerLoop(scheduler, worker_index, tree);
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

    fn reportingWorkerLoop(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, tree: *ResultTree) void {
        while (true) {
            if (scheduler.hasFatal()) return;

            if (scheduler.claimTask(worker_index)) |task| {
                self.processReportingTask(scheduler, worker_index, task, tree) catch |err| {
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

    fn processReportingTask(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        task: workqueue.Task,
        tree: *ResultTree,
    ) !void {
        defer std.posix.close(task.fd);

        const node: *DirectoryNode = @ptrFromInt(task.data);
        var local_stats: types.SizeStats = .{};

        const dir_stat = syscalls.statFd(task.fd) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportNodeError(node, null, err);
                local_stats.errors += 1;
                node.local_stats = local_stats;
                return;
            }
            return err;
        };
        local_stats.addStat(dir_stat);

        var reader = syscalls.DirReader.init(task.fd);
        while (true) {
            const maybe_entry = reader.next() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportNodeError(node, null, err);
                    local_stats.errors += 1;
                    break;
                }
                return err;
            };
            const entry = maybe_entry orelse break;
            try self.processReportingEntry(scheduler, worker_index, node, task.fd, entry, tree, &local_stats);
        }

        node.local_stats = local_stats;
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

    fn processReportingEntry(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        parent_node: *DirectoryNode,
        parent_fd: std.posix.fd_t,
        entry: syscalls.DirEntry,
        tree: *ResultTree,
        total: *types.SizeStats,
    ) !void {
        const name_z = syscalls.nameToZ(entry.name);

        switch (entry.kind) {
            .directory => {
                if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                    recordSkip(total, reason);
                    return;
                }
                try self.enqueueReportingDirectory(scheduler, worker_index, parent_node, parent_fd, entry.name, name_z, null, tree, total);
            },
            .unknown => {
                const stat = syscalls.statAt(parent_fd, name_z) catch |err| {
                    if (isRecoverableTraversalError(err)) {
                        self.reportNodeError(parent_node, entry.name, err);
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
                    try self.enqueueReportingDirectory(scheduler, worker_index, parent_node, parent_fd, entry.name, name_z, stat, tree, total);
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
                        self.reportNodeError(parent_node, entry.name, err);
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
                try self.countInaccessibleDirectory(root_path, parent_fd, entry_name, entry_name_z, worker_stats);
                return;
            }
            return err;
        };
        errdefer std.posix.close(child_fd);

        try scheduler.spawnTask(worker_index, .{ .fd = child_fd });
    }

    fn enqueueReportingDirectory(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        parent_node: *DirectoryNode,
        parent_fd: std.posix.fd_t,
        entry_name: []const u8,
        entry_name_z: [*:0]const u8,
        known_stat: ?types.EntryStat,
        tree: *ResultTree,
        parent_stats: *types.SizeStats,
    ) !void {
        const child_fd = syscalls.openDirAt(parent_fd, entry_name_z) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportNodeError(parent_node, entry_name, err);
                parent_stats.errors += 1;

                const child_stat = if (known_stat) |stat| stat else blk: {
                    const fallback = syscalls.statAt(parent_fd, entry_name_z) catch |stat_err| {
                        if (isRecoverableTraversalError(stat_err)) {
                            self.reportNodeError(parent_node, entry_name, stat_err);
                            parent_stats.errors += 1;
                            return;
                        }
                        return stat_err;
                    };
                    break :blk fallback;
                };

                const child_node = try tree.addChild(parent_node, entry_name);
                child_node.local_stats.addStat(child_stat);
                return;
            }
            return err;
        };
        errdefer std.posix.close(child_fd);

        const child_node = try tree.addChild(parent_node, entry_name);
        try scheduler.spawnTask(worker_index, .{
            .fd = child_fd,
            .data = @intFromPtr(child_node),
        });
    }

    fn countLeaf(self: *Scanner, worker_stats: *types.SizeStats, stat: types.EntryStat) !void {
        if (stat.shouldDeduplicate()) {
            const first_seen = try self.hardlink_table.markSeen(stat.identity());
            if (!first_seen) return;
        }
        worker_stats.addStat(stat);
    }

    fn countInaccessibleDirectory(
        self: *Scanner,
        root_path: []const u8,
        parent_fd: std.posix.fd_t,
        entry_name: []const u8,
        entry_name_z: [*:0]const u8,
        stats: *types.SizeStats,
    ) !void {
        const stat = syscalls.statAt(parent_fd, entry_name_z) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportError(root_path, entry_name, err);
                stats.errors += 1;
                return;
            }
            return err;
        };
        stats.addStat(stat);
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

    fn reportNodeError(self: *Scanner, node: *const DirectoryNode, entry_name: ?[]const u8, err: anyerror) void {
        const node_path = buildNodePath(self.allocator, node) catch {
            self.reportError(node.name, entry_name, err);
            return;
        };
        defer self.allocator.free(node_path);
        self.reportError(node_path, entry_name, err);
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

fn spawnSummaryWorkers(self: *Scanner, scheduler: *workqueue.Scheduler, root_path: []const u8) ![]std.Thread {
    const extra_threads = scheduler.workers.len - 1;
    const threads = try self.allocator.alloc(std.Thread, extra_threads);
    errdefer self.allocator.free(threads);

    var spawned: usize = 0;
    errdefer joinThreads(threads[0..spawned]);

    for (threads, 0..) |*thread, idx| {
        thread.* = try std.Thread.spawn(.{}, Scanner.workerMain, .{ self, scheduler, idx + 1, root_path });
        spawned += 1;
    }

    return threads;
}

fn spawnReportingWorkers(self: *Scanner, scheduler: *workqueue.Scheduler, tree: *ResultTree) ![]std.Thread {
    const extra_threads = scheduler.workers.len - 1;
    const threads = try self.allocator.alloc(std.Thread, extra_threads);
    errdefer self.allocator.free(threads);

    var spawned: usize = 0;
    errdefer joinThreads(threads[0..spawned]);

    for (threads, 0..) |*thread, idx| {
        thread.* = try std.Thread.spawn(.{}, Scanner.reportingWorkerMain, .{ self, scheduler, idx + 1, tree });
        spawned += 1;
    }

    return threads;
}

fn joinThreads(threads: []std.Thread) void {
    for (threads) |thread| thread.join();
}

fn buildNodePath(allocator: std.mem.Allocator, node: *const DirectoryNode) ![]u8 {
    var lineage: std.ArrayList(*const DirectoryNode) = .empty;
    defer lineage.deinit(allocator);

    var current: ?*const DirectoryNode = node;
    while (current) |cursor| {
        try lineage.append(allocator, cursor);
        current = cursor.parent;
    }

    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(allocator);

    var index = lineage.items.len;
    while (index > 0) {
        index -= 1;
        const segment = lineage.items[index].name;
        if (path.items.len == 0) {
            try path.appendSlice(allocator, segment);
            continue;
        }
        if (path.items[path.items.len - 1] != '/') {
            try path.append(allocator, '/');
        }
        try path.appendSlice(allocator, segment);
    }

    return try path.toOwnedSlice(allocator);
}

fn freeResultPaths(allocator: std.mem.Allocator, results: []const types.ScanResult) void {
    for (results) |result| allocator.free(result.path);
}
