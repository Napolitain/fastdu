const std = @import("std");
const posix = std.posix;
const types = @import("../fs/types.zig");

pub const Task = struct {
    fd: posix.fd_t,
    data: usize = 0,
};

pub const WorkerQueue = struct {
    mutex: std.Thread.Mutex = .{},
    tasks: std.ArrayList(Task) = .empty,
    stats: types.SizeStats = .{},

    pub fn init(_: std.mem.Allocator) WorkerQueue {
        return .{};
    }

    pub fn deinit(self: *WorkerQueue, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.tasks.items) |task| posix.close(task.fd);
        self.tasks.deinit(allocator);
    }

    pub fn push(self: *WorkerQueue, allocator: std.mem.Allocator, task: Task) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.tasks.append(allocator, task);
    }

    pub fn popLocal(self: *WorkerQueue) ?Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.tasks.items.len == 0) return null;
        return self.tasks.pop();
    }

    pub fn stealOldest(self: *WorkerQueue) ?Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.tasks.items.len == 0) return null;
        return self.tasks.orderedRemove(0);
    }
};

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    workers: []WorkerQueue,
    active_tasks: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    fatal_seen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fatal_mutex: std.Thread.Mutex = .{},
    fatal_error: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator, worker_count: usize) !Scheduler {
        const count = @max(@as(usize, 1), worker_count);
        const workers = try allocator.alloc(WorkerQueue, count);
        errdefer allocator.free(workers);

        for (workers) |*worker| {
            worker.* = WorkerQueue.init(allocator);
        }

        return .{
            .allocator = allocator,
            .workers = workers,
        };
    }

    pub fn deinit(self: *Scheduler) void {
        for (self.workers) |*worker| worker.deinit(self.allocator);
        self.allocator.free(self.workers);
        self.* = undefined;
    }

    pub fn seed(self: *Scheduler, worker_index: usize, task: Task) !void {
        try self.workers[worker_index].push(self.allocator, task);
        self.active_tasks.store(1, .release);
    }

    pub fn spawnTask(self: *Scheduler, worker_index: usize, task: Task) !void {
        try self.workers[worker_index].push(self.allocator, task);
        _ = self.active_tasks.fetchAdd(1, .release);
    }

    pub fn claimTask(self: *Scheduler, worker_index: usize) ?Task {
        if (self.workers[worker_index].popLocal()) |task| return task;

        var offset: usize = 1;
        while (offset < self.workers.len) : (offset += 1) {
            const victim = (worker_index + offset) % self.workers.len;
            if (self.workers[victim].stealOldest()) |task| return task;
        }

        return null;
    }

    pub fn finishTask(self: *Scheduler) usize {
        const previous = self.active_tasks.fetchSub(1, .acq_rel);
        return previous - 1;
    }

    pub fn pendingTasks(self: *Scheduler) usize {
        return self.active_tasks.load(.acquire);
    }

    pub fn recordFatal(self: *Scheduler, err: anyerror) void {
        self.fatal_mutex.lock();
        defer self.fatal_mutex.unlock();

        if (self.fatal_error == null) {
            self.fatal_error = err;
            self.fatal_seen.store(true, .release);
        }
    }

    pub fn hasFatal(self: *Scheduler) bool {
        return self.fatal_seen.load(.acquire);
    }

    pub fn takeFatal(self: *Scheduler) ?anyerror {
        self.fatal_mutex.lock();
        defer self.fatal_mutex.unlock();
        return self.fatal_error;
    }
};
