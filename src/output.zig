const std = @import("std");
const config = @import("config.zig");
const types = @import("fs/types.zig");

pub fn printResults(writer: anytype, cfg: config.Config, results: []const types.ScanResult) !void {
    for (results) |result| {
        switch (cfg.output_units) {
            .human => try writer.print("{Bi:.1}\t{s}\n", .{ result.stats.bytes_allocated, result.path }),
            .bytes => try writer.print("{d}\t{s}\n", .{ result.stats.bytes_allocated, result.path }),
        }
    }
}
