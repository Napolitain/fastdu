const std = @import("std");
const config = @import("config.zig");
const types = @import("fs/types.zig");

pub fn printResults(writer: anytype, cfg: config.Config, results: []const types.ScanResult) !void {
    for (results) |result| {
        const value = switch (cfg.output_units) {
            .kibibytes => result.stats.kibibytes(),
            .bytes => result.stats.bytes_allocated,
        };
        try writer.print("{d}\t{s}\n", .{ value, result.path });
    }
}
