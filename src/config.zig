const std = @import("std");

pub const OutputUnits = enum {
    human,
    bytes,
};

pub const FilterMode = enum(u8) {
    default_filters = 0,
    include_vcs = 1,
    include_hidden = 2,
    no_filters = 3,

    pub fn fromUCount(count: usize) FilterMode {
        return switch (count) {
            0 => .default_filters,
            1 => .include_vcs,
            2 => .include_hidden,
            else => .no_filters,
        };
    }
};

pub const Config = struct {
    filter_mode: FilterMode = .default_filters,
    threads: usize = 1,
    auto_threads: bool = true,
    output_units: OutputUnits = .human,
    max_depth: ?usize = null,
    paths: []const []const u8 = &.{},

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.paths);
        self.* = undefined;
    }
};

pub fn defaultThreadCount() usize {
    return @max(@as(usize, 1), std.Thread.getCpuCount() catch 1);
}
