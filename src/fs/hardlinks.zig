const std = @import("std");
const types = @import("types.zig");

const SHARD_COUNT = 16;

const Shard = struct {
    mutex: std.Thread.Mutex = .{},
    map: std.AutoHashMap(types.FileIdentity, void),

    fn init(allocator: std.mem.Allocator) Shard {
        return .{ .map = std.AutoHashMap(types.FileIdentity, void).init(allocator) };
    }

    fn deinit(self: *Shard) void {
        self.map.deinit();
    }

    fn markSeen(self: *Shard, identity: types.FileIdentity) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        const gop = try self.map.getOrPut(identity);
        if (gop.found_existing) return false;
        gop.value_ptr.* = {};
        return true;
    }
};

pub const Table = struct {
    shards: [SHARD_COUNT]Shard,

    pub fn init(allocator: std.mem.Allocator) Table {
        var shards: [SHARD_COUNT]Shard = undefined;
        for (&shards) |*shard| {
            shard.* = Shard.init(allocator);
        }
        return .{ .shards = shards };
    }

    pub fn deinit(self: *Table) void {
        for (&self.shards) |*shard| {
            shard.deinit();
        }
        self.* = undefined;
    }

    pub fn markSeen(self: *Table, identity: types.FileIdentity) !bool {
        const shard_index = shardFor(identity);
        return self.shards[shard_index].markSeen(identity);
    }

    fn shardFor(identity: types.FileIdentity) usize {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&identity)) % SHARD_COUNT;
    }
};
