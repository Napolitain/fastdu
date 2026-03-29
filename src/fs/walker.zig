const std = @import("std");
const config = @import("../config.zig");
const detect = @import("../platform/detect.zig");
const filters = @import("filters.zig");
const hardlinks = @import("hardlinks.zig");
const syscalls = @import("../linux/syscalls.zig");
const types = @import("types.zig");
const uring_mod = @import("../platform/uring.zig");
const workqueue = @import("../runtime/workqueue.zig");

/// Zero-copy pending leaf — name points into the DirReader buffer.
/// Only valid within a single buffer fill (use in flat/serial paths).
const PendingLeaf = struct {
    name: []const u8,
    ino: u64,
};

/// Copied pending leaf — name stored in a separate name_store buffer.
/// Safe across DirReader buffer refills (use in fanout path).
const CopiedPendingLeaf = struct {
    name_off: u32,
    name_len: u16,
    ino: u64,
};

const SummaryScanClass = enum { serial, flat, fanout };

const max_pending_leaves = 1024;
const min_sorted_pending_leaves = 32;
const max_copied_pending_leaves = 4096;
const copied_name_store_size = 64 * 1024;
const fanout_probe_entries = 128;
const fanout_min_directories = 8;

fn sortPendingLeaves(pending: []PendingLeaf) void {
    std.sort.pdq(PendingLeaf, pending, {}, struct {
        fn lessThan(_: void, a: PendingLeaf, b: PendingLeaf) bool {
            return a.ino < b.ino;
        }
    }.lessThan);
}

fn sortCopiedPendingLeaves(pending: []CopiedPendingLeaf) void {
    std.sort.pdq(CopiedPendingLeaf, pending, {}, struct {
        fn lessThan(_: void, a: CopiedPendingLeaf, b: CopiedPendingLeaf) bool {
            return a.ino < b.ino;
        }
    }.lessThan);
}

fn classifySummaryScan(thread_count: usize, reader: *syscalls.DirReader) SummaryScanClass {
    if (thread_count <= 1) return .serial;

    const saved_index = reader.index;
    defer reader.index = saved_index;

    var sampled: usize = 0;
    var directories: usize = 0;
    var leaves: usize = 0;

    while (sampled < fanout_probe_entries) : (sampled += 1) {
        const entry = reader.nextInBuffer() orelse break;
        switch (entry.kind) {
            .directory => directories += 1,
            else => leaves += 1,
        }
    }

    if (directories >= fanout_min_directories and directories >= leaves) return .fanout;
    return .flat;
}

fn appendCopiedPendingLeaf(
    entry: syscalls.DirEntry,
    pending_buf: *[max_copied_pending_leaves]CopiedPendingLeaf,
    pending_len: *usize,
    name_store: *[copied_name_store_size]u8,
    name_len: *usize,
) !bool {
    const needed = entry.name.len + 1;
    if (pending_len.* >= max_copied_pending_leaves or name_len.* + needed > copied_name_store_size) return false;
    @memcpy(name_store[name_len.*..][0..entry.name.len], entry.name);
    name_store[name_len.* + entry.name.len] = 0;
    pending_buf[pending_len.*] = .{
        .name_off = @intCast(name_len.*),
        .name_len = @intCast(entry.name.len),
        .ino = entry.ino,
    };
    pending_len.* += 1;
    name_len.* += needed;
    return true;
}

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
    mutex: std.Thread.Mutex = .{},
    local_stats: types.SizeStats = .{},
    folded_stats: types.SizeStats = .{},
    total_stats: types.SizeStats = .{},

    fn mergeFolded(self: *DirectoryNode, stats: types.SizeStats) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.folded_stats.merge(stats);
    }
};

const ResultTree = struct {
    /// Backing allocator used for the worker_nodes slice and result paths.
    backing: std.mem.Allocator,
    /// Per-worker arenas for node structs and name strings — zero contention
    /// since each worker only touches its own arena. Bulk-freed in deinit.
    worker_arenas: []std.heap.ArenaAllocator,
    worker_nodes: []std.ArrayList(*DirectoryNode),
    merged: std.ArrayList(*DirectoryNode) = .empty,

    fn init(backing: std.mem.Allocator, worker_count: usize) !ResultTree {
        const worker_arenas = try backing.alloc(std.heap.ArenaAllocator, worker_count);
        errdefer backing.free(worker_arenas);
        for (worker_arenas) |*a| a.* = std.heap.ArenaAllocator.init(backing);

        const worker_nodes = try backing.alloc(std.ArrayList(*DirectoryNode), worker_count);
        for (worker_nodes) |*wn| wn.* = .empty;
        return .{
            .backing = backing,
            .worker_arenas = worker_arenas,
            .worker_nodes = worker_nodes,
        };
    }

    fn deinit(self: *ResultTree) void {
        self.merged.deinit(self.backing);
        for (self.worker_nodes) |*wn| wn.deinit(self.backing);
        self.backing.free(self.worker_nodes);
        for (self.worker_arenas) |*a| a.deinit();
        self.backing.free(self.worker_arenas);
        self.* = undefined;
    }

    fn addRoot(self: *ResultTree, worker_index: usize, path: []const u8) !*DirectoryNode {
        return self.addNode(worker_index, null, path, 0);
    }

    fn addChild(self: *ResultTree, worker_index: usize, parent: *DirectoryNode, name: []const u8) !*DirectoryNode {
        return self.addNode(worker_index, parent, name, parent.depth + 1);
    }

    /// Allocate a node via this worker's private arena (no lock needed).
    fn addNode(self: *ResultTree, worker_index: usize, parent: ?*DirectoryNode, name: []const u8, depth: usize) !*DirectoryNode {
        const alloc = self.worker_arenas[worker_index].allocator();
        const owned_name = try alloc.dupe(u8, name);
        const node = try alloc.create(DirectoryNode);

        node.* = .{
            .parent = parent,
            .name = owned_name,
            .depth = depth,
        };

        try self.worker_nodes[worker_index].append(self.backing, node);
        return node;
    }

    /// Merge per-worker lists into a single list and sort by depth descending
    /// so that children are always processed before their parents during aggregation.
    fn mergeAndAggregate(self: *ResultTree) !void {
        var total: usize = 0;
        for (self.worker_nodes) |wn| total += wn.items.len;

        try self.merged.ensureTotalCapacity(self.backing, total);
        for (self.worker_nodes) |*wn| {
            self.merged.appendSliceAssumeCapacity(wn.items);
            wn.clearAndFree(self.backing);
        }

        for (self.merged.items) |node| {
            node.total_stats = node.local_stats;
            node.total_stats.merge(node.folded_stats);
        }

        // Sort deepest-first so children aggregate before parents.
        std.sort.pdq(*DirectoryNode, self.merged.items, {}, struct {
            fn lessThan(_: void, a: *DirectoryNode, b: *DirectoryNode) bool {
                return a.depth > b.depth;
            }
        }.lessThan);

        for (self.merged.items) |node| {
            if (node.parent) |parent| parent.total_stats.merge(node.total_stats);
        }
    }

    fn appendResults(self: *ResultTree, results: *std.ArrayList(types.ScanResult), max_depth: usize) !void {
        for (self.merged.items) |node| {
            if (node.depth > max_depth) continue;

            try results.append(self.backing, .{
                .path = try buildNodePath(self.backing, node),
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

    // Thread count is now determined in root.zig (HDD detection) and
    // per-directory classification happens via classifySummaryScan.


    fn scanDirectory(self: *Scanner, root_path: []const u8, root_fd: std.posix.fd_t) !types.SizeStats {
        errdefer std.posix.close(root_fd);

        var scheduler = try workqueue.Scheduler.init(self.allocator, self.cfg.threads);
        defer scheduler.deinit();

        try scheduler.seed(0, .{ .fd = root_fd });

        const thread_handles = try spawnSummaryWorkers(self, &scheduler, root_path);
        defer self.allocator.free(thread_handles);
        defer joinThreads(thread_handles);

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

        const worker_count = @max(@as(usize, 1), self.cfg.threads);
        var tree = try ResultTree.init(self.allocator, worker_count);
        defer tree.deinit();

        const root_node = try tree.addRoot(0, root_path);

        var scheduler = try workqueue.Scheduler.init(self.allocator, self.cfg.threads);
        defer scheduler.deinit();

        try scheduler.seed(0, .{
            .fd = root_fd,
            .data = @intFromPtr(root_node),
            .kind = .report_node,
        });

        const thread_handles = try spawnReportingWorkers(self, &scheduler, &tree);
        defer self.allocator.free(thread_handles);
        defer joinThreads(thread_handles);

        self.reportingWorkerLoop(&scheduler, 0, &tree);

        if (scheduler.takeFatal()) |err| return err;

        try tree.mergeAndAggregate();
        try tree.appendResults(results, max_depth);
    }

    fn workerMain(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, root_path: []const u8) void {
        self.workerLoop(scheduler, worker_index, root_path);
    }

    fn reportingWorkerMain(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, tree: *ResultTree) void {
        self.reportingWorkerLoop(scheduler, worker_index, tree);
    }

    fn workerLoop(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, root_path: []const u8) void {
        var wait_epoch: usize = 0;
        while (true) {
            if (scheduler.hasFatal()) return;

            if (scheduler.claimTask(worker_index)) |task| {
                self.processTask(scheduler, worker_index, root_path, task) catch |err| {
                    scheduler.recordFatal(err);
                };
                _ = scheduler.finishTask();
                continue;
            }

            if (!scheduler.waitForWork(&wait_epoch)) return;
        }
    }

    fn reportingWorkerLoop(self: *Scanner, scheduler: *workqueue.Scheduler, worker_index: usize, tree: *ResultTree) void {
        var wait_epoch: usize = 0;
        while (true) {
            if (scheduler.hasFatal()) return;

            if (scheduler.claimTask(worker_index)) |task| {
                self.processReportingTask(scheduler, worker_index, task, tree) catch |err| {
                    scheduler.recordFatal(err);
                };
                _ = scheduler.finishTask();
                continue;
            }

            if (!scheduler.waitForWork(&wait_epoch)) return;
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
        const has_buffer = reader.refill() catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportError(root_path, null, err);
                worker_stats.errors += 1;
                return;
            }
            return err;
        };
        if (!has_buffer) return;

        switch (classifySummaryScan(self.cfg.threads, &reader)) {
            .serial => try self.processSerialSummaryTask(scheduler, worker_index, root_path, task.fd, worker_stats, &reader),
            .flat => try self.processFlatSummaryTask(scheduler, worker_index, root_path, task.fd, worker_stats, &reader),
            .fanout => try self.processFanoutSummaryTask(scheduler, worker_index, root_path, task.fd, worker_stats, &reader),
        }
    }

    /// Serial: single-threaded, no batching, no sorting. Lowest overhead.
    fn processSerialSummaryTask(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        root_path: []const u8,
        dir_fd: std.posix.fd_t,
        worker_stats: *types.SizeStats,
        reader: *syscalls.DirReader,
    ) !void {
        while (true) {
            while (reader.nextInBuffer()) |entry| {
                try self.processEntry(scheduler, worker_index, root_path, dir_fd, entry, worker_stats);
            }
            const has_buffer = reader.refill() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(root_path, null, err);
                    worker_stats.errors += 1;
                    return;
                }
                return err;
            };
            if (!has_buffer) return;
        }
    }

    /// Flat: sort by inode within each buffer fill (zero-copy, names point into buffer).
    fn processFlatSummaryTask(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        root_path: []const u8,
        dir_fd: std.posix.fd_t,
        worker_stats: *types.SizeStats,
        reader: *syscalls.DirReader,
    ) !void {
        var pending_buf: [max_pending_leaves]PendingLeaf = undefined;
        while (true) {
            var pending_len: usize = 0;
            while (reader.nextInBuffer()) |entry| {
                switch (entry.kind) {
                    .directory => {
                        if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                            recordSkip(worker_stats, reason);
                            continue;
                        }
                        const name_z = syscalls.nameToZ(entry.name);
                        try self.enqueueDirectory(scheduler, worker_index, root_path, dir_fd, entry.name, name_z, worker_stats);
                    },
                    .unknown => {
                        try self.processEntry(scheduler, worker_index, root_path, dir_fd, entry, worker_stats);
                    },
                    else => {
                        if (filters.shouldSkip(entry.name, false, self.cfg.filter_mode)) |reason| {
                            recordSkip(worker_stats, reason);
                            continue;
                        }
                        if (pending_len < pending_buf.len) {
                            pending_buf[pending_len] = .{ .name = entry.name, .ino = entry.ino };
                            pending_len += 1;
                        } else {
                            try self.flushPendingSummaryLeaves(root_path, dir_fd, pending_buf[0..pending_len], worker_stats);
                            pending_len = 0;
                            pending_buf[0] = .{ .name = entry.name, .ino = entry.ino };
                            pending_len = 1;
                        }
                    },
                }
            }
            // Flush before refill — names point into current buffer
            try self.flushPendingSummaryLeaves(root_path, dir_fd, pending_buf[0..pending_len], worker_stats);

            const has_buffer = reader.refill() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(root_path, null, err);
                    worker_stats.errors += 1;
                    return;
                }
                return err;
            };
            if (!has_buffer) return;
        }
    }

    /// Fanout: copy names into a store for cross-buffer-fill sorting.
    fn processFanoutSummaryTask(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        root_path: []const u8,
        dir_fd: std.posix.fd_t,
        worker_stats: *types.SizeStats,
        reader: *syscalls.DirReader,
    ) !void {
        var pending_buf: [max_copied_pending_leaves]CopiedPendingLeaf = undefined;
        var name_store: [copied_name_store_size]u8 = undefined;
        var pending_len: usize = 0;
        var name_len: usize = 0;

        while (true) {
            while (reader.nextInBuffer()) |entry| {
                switch (entry.kind) {
                    .directory => {
                        if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                            recordSkip(worker_stats, reason);
                            continue;
                        }
                        const name_z = syscalls.nameToZ(entry.name);
                        try self.enqueueDirectory(scheduler, worker_index, root_path, dir_fd, entry.name, name_z, worker_stats);
                    },
                    .unknown => {
                        try self.processEntry(scheduler, worker_index, root_path, dir_fd, entry, worker_stats);
                    },
                    else => {
                        if (filters.shouldSkip(entry.name, false, self.cfg.filter_mode)) |reason| {
                            recordSkip(worker_stats, reason);
                            continue;
                        }
                        if (!try appendCopiedPendingLeaf(entry, &pending_buf, &pending_len, &name_store, &name_len)) {
                            try self.flushCopiedPendingSummaryLeaves(root_path, dir_fd, pending_buf[0..pending_len], &name_store, worker_stats);
                            pending_len = 0;
                            name_len = 0;
                            if (!try appendCopiedPendingLeaf(entry, &pending_buf, &pending_len, &name_store, &name_len)) {
                                const name_z = syscalls.nameToZ(entry.name);
                                const stat = syscalls.statAt(dir_fd, name_z) catch |err| {
                                    if (isRecoverableTraversalError(err)) {
                                        self.reportError(root_path, entry.name, err);
                                        worker_stats.errors += 1;
                                        continue;
                                    }
                                    return err;
                                };
                                try self.countLeaf(worker_stats, stat);
                            }
                        }
                    },
                }
            }

            const has_buffer = reader.refill() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(root_path, null, err);
                    worker_stats.errors += 1;
                    break;
                }
                return err;
            };
            if (!has_buffer) break;
        }

        try self.flushCopiedPendingSummaryLeaves(root_path, dir_fd, pending_buf[0..pending_len], &name_store, worker_stats);
    }

    fn flushPendingSummaryLeaves(
        self: *Scanner,
        root_path: []const u8,
        dir_fd: std.posix.fd_t,
        pending: []PendingLeaf,
        stats: *types.SizeStats,
    ) !void {
        if (pending.len == 0) return;
        if (pending.len >= min_sorted_pending_leaves) sortPendingLeaves(pending);
        for (pending) |leaf| {
            const name_z = syscalls.nameToZ(leaf.name);
            const stat = syscalls.statAt(dir_fd, name_z) catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(root_path, leaf.name, err);
                    stats.errors += 1;
                    continue;
                }
                return err;
            };
            try self.countLeaf(stats, stat);
        }
    }

    fn flushCopiedPendingSummaryLeaves(
        self: *Scanner,
        root_path: []const u8,
        dir_fd: std.posix.fd_t,
        pending: []CopiedPendingLeaf,
        name_store: *const [copied_name_store_size]u8,
        stats: *types.SizeStats,
    ) !void {
        if (pending.len == 0) return;
        sortCopiedPendingLeaves(pending);
        for (pending) |leaf| {
            const name_z: [*:0]const u8 = @ptrCast(&name_store[leaf.name_off]);
            const name = name_store[leaf.name_off..][0..leaf.name_len];
            const stat = syscalls.statAt(dir_fd, name_z) catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportError(root_path, name, err);
                    stats.errors += 1;
                    continue;
                }
                return err;
            };
            try self.countLeaf(stats, stat);
        }
    }

    fn processReportingTask(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        task: workqueue.Task,
        tree: *ResultTree,
    ) !void {
        switch (task.kind) {
            .report_node => try self.processReportingNodeTask(scheduler, worker_index, task, tree),
            .fold_into => try self.processFoldTask(scheduler, worker_index, task),
            .summary => unreachable,
        }
    }

    fn processReportingNodeTask(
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

        var pending_buf: [max_pending_leaves]PendingLeaf = undefined;

        var reader = syscalls.DirReader.init(task.fd);
        while (true) {
            var pending_len: usize = 0;
            while (reader.nextInBuffer()) |entry| {
                switch (entry.kind) {
                    .directory => {
                        if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                            recordSkip(&local_stats, reason);
                            continue;
                        }
                        const name_z = syscalls.nameToZ(entry.name);
                        try self.enqueueReportingDirectory(scheduler, worker_index, node, task.fd, entry.name, name_z, null, tree, &local_stats, node.depth + 1);
                    },
                    .unknown => {
                        try self.processReportingEntry(scheduler, worker_index, node, task.fd, entry, tree, &local_stats);
                    },
                    else => {
                        if (filters.shouldSkip(entry.name, false, self.cfg.filter_mode)) |reason| {
                            recordSkip(&local_stats, reason);
                            continue;
                        }
                        if (pending_len < pending_buf.len) {
                            pending_buf[pending_len] = .{ .name = entry.name, .ino = entry.ino };
                            pending_len += 1;
                        } else {
                            try self.flushPendingReportingLeaves(node, task.fd, pending_buf[0..pending_len], &local_stats);
                            pending_len = 0;
                            pending_buf[0] = .{ .name = entry.name, .ino = entry.ino };
                            pending_len = 1;
                        }
                    },
                }
            }

            try self.flushPendingReportingLeaves(node, task.fd, pending_buf[0..pending_len], &local_stats);

            const has_buffer = reader.refill() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportNodeError(node, null, err);
                    local_stats.errors += 1;
                    break;
                }
                return err;
            };
            if (!has_buffer) break;
        }

        node.local_stats = local_stats;
    }

    fn flushPendingReportingLeaves(
        self: *Scanner,
        node: *const DirectoryNode,
        dir_fd: std.posix.fd_t,
        pending: []PendingLeaf,
        stats: *types.SizeStats,
    ) !void {
        if (pending.len == 0) return;
        if (pending.len >= min_sorted_pending_leaves) sortPendingLeaves(pending);
        for (pending) |leaf| {
            const name_z = syscalls.nameToZ(leaf.name);
            const stat = syscalls.statAt(dir_fd, name_z) catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportNodeError(node, leaf.name, err);
                    stats.errors += 1;
                    continue;
                }
                return err;
            };
            try self.countLeaf(stats, stat);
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
        const child_depth = parent_node.depth + 1;

        switch (entry.kind) {
            .directory => {
                if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                    recordSkip(total, reason);
                    return;
                }
                try self.enqueueReportingDirectory(scheduler, worker_index, parent_node, parent_fd, entry.name, name_z, null, tree, total, child_depth);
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
                    try self.enqueueReportingDirectory(scheduler, worker_index, parent_node, parent_fd, entry.name, name_z, stat, tree, total, child_depth);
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
        child_depth: usize,
    ) !void {
        // If this child exceeds max_depth, fold its stats into the parent
        // instead of creating a result node.
        if (self.cfg.max_depth != null and child_depth > self.cfg.max_depth.?) {
            try self.enqueueFoldedDirectory(
                scheduler,
                worker_index,
                parent_node,
                parent_fd,
                entry_name,
                entry_name_z,
                known_stat,
                parent_stats,
            );
            return;
        }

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

                const child_node = try tree.addChild(worker_index, parent_node, entry_name);
                child_node.local_stats.addStat(child_stat);
                return;
            }
            return err;
        };
        errdefer std.posix.close(child_fd);

        const child_node = try tree.addChild(worker_index, parent_node, entry_name);
        try scheduler.spawnTask(worker_index, .{
            .fd = child_fd,
            .data = @intFromPtr(child_node),
            .kind = .report_node,
        });
    }

    fn enqueueFoldedDirectory(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        target_node: *DirectoryNode,
        parent_fd: std.posix.fd_t,
        entry_name: []const u8,
        entry_name_z: [*:0]const u8,
        known_stat: ?types.EntryStat,
        total: *types.SizeStats,
    ) !void {
        const child_fd = syscalls.openDirAt(parent_fd, entry_name_z) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportNodeError(target_node, entry_name, err);
                total.errors += 1;

                const child_stat = if (known_stat) |stat| stat else blk: {
                    const fallback = syscalls.statAt(parent_fd, entry_name_z) catch |stat_err| {
                        if (isRecoverableTraversalError(stat_err)) {
                            self.reportNodeError(target_node, entry_name, stat_err);
                            total.errors += 1;
                            return;
                        }
                        return stat_err;
                    };
                    break :blk fallback;
                };

                total.addStat(child_stat);
                return;
            }
            return err;
        };
        errdefer std.posix.close(child_fd);

        try scheduler.spawnTask(worker_index, .{
            .fd = child_fd,
            .data = @intFromPtr(target_node),
            .kind = .fold_into,
        });
    }

    fn processFoldTask(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        task: workqueue.Task,
    ) !void {
        defer std.posix.close(task.fd);

        const node: *DirectoryNode = @ptrFromInt(task.data);
        var folded_stats: types.SizeStats = .{};

        const dir_stat = syscalls.statFd(task.fd) catch |err| {
            if (isRecoverableTraversalError(err)) {
                self.reportNodeError(node, null, err);
                folded_stats.errors += 1;
                node.mergeFolded(folded_stats);
                return;
            }
            return err;
        };
        folded_stats.addStat(dir_stat);

        var reader = syscalls.DirReader.init(task.fd);
        while (true) {
            const maybe_entry = reader.next() catch |err| {
                if (isRecoverableTraversalError(err)) {
                    self.reportNodeError(node, null, err);
                    folded_stats.errors += 1;
                    break;
                }
                return err;
            };
            const entry = maybe_entry orelse break;
            try self.processFoldEntry(scheduler, worker_index, node, task.fd, entry, &folded_stats);
        }

        node.mergeFolded(folded_stats);
    }

    fn processFoldEntry(
        self: *Scanner,
        scheduler: *workqueue.Scheduler,
        worker_index: usize,
        target_node: *DirectoryNode,
        parent_fd: std.posix.fd_t,
        entry: syscalls.DirEntry,
        total: *types.SizeStats,
    ) !void {
        const name_z = syscalls.nameToZ(entry.name);

        switch (entry.kind) {
            .directory => {
                if (filters.shouldSkip(entry.name, true, self.cfg.filter_mode)) |reason| {
                    recordSkip(total, reason);
                    return;
                }
                try self.enqueueFoldedDirectory(scheduler, worker_index, target_node, parent_fd, entry.name, name_z, null, total);
            },
            .unknown => {
                const stat = syscalls.statAt(parent_fd, name_z) catch |err| {
                    if (isRecoverableTraversalError(err)) {
                        self.reportNodeError(target_node, entry.name, err);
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
                    try self.enqueueFoldedDirectory(scheduler, worker_index, target_node, parent_fd, entry.name, name_z, stat, total);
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
                        self.reportNodeError(target_node, entry.name, err);
                        total.errors += 1;
                        return;
                    }
                    return err;
                };
                try self.countLeaf(total, stat);
            },
        }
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
    // Collect ancestor chain into a stack buffer (heap fallback for extreme depth).
    var stack_buf: [64]*const DirectoryNode = undefined;
    var depth: usize = 0;
    var current: ?*const DirectoryNode = node;
    while (current) |cursor| {
        depth += 1;
        current = cursor.parent;
    }

    var heap_buf: ?[]*const DirectoryNode = null;
    defer if (heap_buf) |hb| allocator.free(hb);
    const chain: []*const DirectoryNode = if (depth <= stack_buf.len) blk: {
        break :blk stack_buf[0..depth];
    } else blk: {
        heap_buf = try allocator.alloc(*const DirectoryNode, depth);
        break :blk heap_buf.?;
    };

    var i: usize = depth;
    current = node;
    while (current) |cursor| {
        i -= 1;
        chain[i] = cursor;
        current = cursor.parent;
    }

    // Calculate exact path length (root→leaf), accounting for separators.
    var path_len: usize = chain[0].name.len;
    for (chain[1..], 1..) |seg, idx| {
        _ = seg;
        const prev = chain[idx - 1].name;
        if (prev.len == 0 or prev[prev.len - 1] != '/') {
            path_len += 1;
        }
        path_len += chain[idx].name.len;
    }

    // Single allocation, write forward.
    const path = try allocator.alloc(u8, path_len);
    var pos: usize = 0;
    for (chain, 0..) |seg, idx| {
        if (idx > 0) {
            const prev = chain[idx - 1].name;
            if (prev.len == 0 or prev[prev.len - 1] != '/') {
                path[pos] = '/';
                pos += 1;
            }
        }
        @memcpy(path[pos..][0..seg.name.len], seg.name);
        pos += seg.name.len;
    }

    return path;
}

fn freeResultPaths(allocator: std.mem.Allocator, results: []const types.ScanResult) void {
    for (results) |result| allocator.free(result.path);
}
