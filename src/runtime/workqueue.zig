const std = @import("std");
const posix = std.posix;
const types = @import("../fs/types.zig");

pub const TaskKind = enum {
    summary,
    report_node,
    fold_into,
};

pub const Task = struct {
    fd: posix.fd_t,
    data: usize = 0,
    kind: TaskKind = .summary,
};

pub const WorkerQueue = struct {
    mutex: std.Thread.Mutex = .{},
    tasks: TaskDeque = .{},
    stats: types.SizeStats = .{},

    pub fn init(_: std.mem.Allocator) WorkerQueue {
        return .{};
    }

    pub fn deinit(self: *WorkerQueue, allocator: std.mem.Allocator) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.tasks.deinit(allocator);
    }

    pub fn push(self: *WorkerQueue, allocator: std.mem.Allocator, task: Task) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.tasks.push(allocator, task);
    }

    pub fn popLocal(self: *WorkerQueue) ?Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.tasks.popNewest();
    }

    pub fn stealOldest(self: *WorkerQueue) ?Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.tasks.popOldest();
    }
};

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    workers: []WorkerQueue,
    active_tasks: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    fatal_seen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fatal_mutex: std.Thread.Mutex = .{},
    fatal_error: ?anyerror = null,
    wait_mutex: std.Thread.Mutex = .{},
    wait_cond: std.Thread.Condition = .{},
    wait_epoch: usize = 0,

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
        self.broadcastWaiters();
    }

    pub fn spawnTask(self: *Scheduler, worker_index: usize, task: Task) !void {
        try self.workers[worker_index].push(self.allocator, task);
        _ = self.active_tasks.fetchAdd(1, .release);
        self.signalWaiter();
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
        const remaining = previous - 1;
        if (remaining == 0) self.broadcastWaiters();
        return remaining;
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
            self.broadcastWaiters();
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

    /// Block until new work may be available or scanning is complete.
    /// Returns true if the caller should retry claiming work, false to exit.
    pub fn waitForWork(self: *Scheduler, observed_epoch: *usize) bool {
        self.wait_mutex.lock();
        defer self.wait_mutex.unlock();

        while (true) {
            if (self.hasFatal()) return false;
            if (self.pendingTasks() == 0) return false;
            if (self.wait_epoch != observed_epoch.*) {
                observed_epoch.* = self.wait_epoch;
                return true;
            }
            self.wait_cond.wait(&self.wait_mutex);
        }
    }

    fn signalWaiter(self: *Scheduler) void {
        self.wait_mutex.lock();
        defer self.wait_mutex.unlock();

        self.wait_epoch += 1;
        self.wait_cond.signal();
    }

    fn broadcastWaiters(self: *Scheduler) void {
        self.wait_mutex.lock();
        defer self.wait_mutex.unlock();

        self.wait_epoch += 1;
        self.wait_cond.broadcast();
    }
};

const TaskDeque = struct {
    buffer: []Task = &.{},
    start: usize = 0,
    end: usize = 0,

    fn deinit(self: *TaskDeque, allocator: std.mem.Allocator) void {
        var index = self.start;
        while (index < self.end) : (index += 1) {
            posix.close(self.buffer[index].fd);
        }
        if (self.buffer.len != 0) allocator.free(self.buffer);
        self.* = .{};
    }

    fn push(self: *TaskDeque, allocator: std.mem.Allocator, task: Task) !void {
        try self.ensureUnusedCapacity(allocator, 1);
        self.buffer[self.end] = task;
        self.end += 1;
    }

    fn popNewest(self: *TaskDeque) ?Task {
        if (self.end == self.start) return null;
        self.end -= 1;
        const task = self.buffer[self.end];
        if (self.end == self.start) self.reset();
        return task;
    }

    fn popOldest(self: *TaskDeque) ?Task {
        if (self.end == self.start) return null;
        const task = self.buffer[self.start];
        self.start += 1;
        if (self.end == self.start) self.reset();
        return task;
    }

    fn ensureUnusedCapacity(self: *TaskDeque, allocator: std.mem.Allocator, count: usize) !void {
        if (self.buffer.len - self.end >= count) return;

        const current_len = self.len();
        if (self.start > 0) {
            std.mem.copyForwards(Task, self.buffer[0..current_len], self.buffer[self.start..self.end]);
            self.start = 0;
            self.end = current_len;
            if (self.buffer.len - self.end >= count) return;
        }

        const needed = current_len + count;
        var new_capacity: usize = if (self.buffer.len == 0) 8 else self.buffer.len * 2;
        while (new_capacity < needed) new_capacity *= 2;

        const new_buffer = try allocator.alloc(Task, new_capacity);
        errdefer allocator.free(new_buffer);

        if (current_len > 0) {
            std.mem.copyForwards(Task, new_buffer[0..current_len], self.buffer[self.start..self.end]);
        }

        if (self.buffer.len != 0) allocator.free(self.buffer);
        self.buffer = new_buffer;
        self.start = 0;
        self.end = current_len;
    }

    fn len(self: TaskDeque) usize {
        return self.end - self.start;
    }

    fn reset(self: *TaskDeque) void {
        self.start = 0;
        self.end = 0;
    }
};
