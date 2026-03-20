const std = @import("std");
const types = @import("types.zig");

pub const Table = struct {
    mutex: std.Thread.Mutex = .{},
    map: std.AutoHashMap(types.FileIdentity, void),

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{
            .map = std.AutoHashMap(types.FileIdentity, void).init(allocator),
        };
    }

    pub fn deinit(self: *Table) void {
        self.map.deinit();
        self.* = undefined;
    }

    pub fn markSeen(self: *Table, identity: types.FileIdentity) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        const gop = try self.map.getOrPut(identity);
        if (gop.found_existing) return false;
        gop.value_ptr.* = {};
        return true;
    }
};
