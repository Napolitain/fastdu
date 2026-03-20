const std = @import("std");
const config = @import("../config.zig");

pub const SkipReason = enum {
    hidden,
    vcs,
};

pub fn isHidden(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

pub fn isVcsDirName(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".hg") or
        std.mem.eql(u8, name, ".svn") or
        std.mem.eql(u8, name, ".bzr");
}

pub fn shouldSkip(name: []const u8, is_directory: bool, mode: config.FilterMode) ?SkipReason {
    return switch (mode) {
        .default_filters => blk: {
            if (is_directory and isVcsDirName(name)) break :blk .vcs;
            if (isHidden(name)) break :blk .hidden;
            break :blk null;
        },
        .include_vcs => blk: {
            if (isHidden(name) and !(is_directory and isVcsDirName(name))) break :blk .hidden;
            break :blk null;
        },
        .include_hidden, .no_filters => null,
    };
}
