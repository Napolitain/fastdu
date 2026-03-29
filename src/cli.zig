const std = @import("std");
const config = @import("config.zig");

pub const ParseError = error{
    HelpRequested,
    InvalidFlag,
    InvalidMaxDepth,
    MissingThreadCount,
    MissingMaxDepth,
    InvalidThreadCount,
};

pub fn parse(allocator: std.mem.Allocator, args: []const [:0]u8) (ParseError || std.mem.Allocator.Error)!config.Config {
    var cfg = config.Config{
        .threads = config.defaultThreadCount(),
    };
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(allocator);

    var u_count: usize = 0;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg: []const u8 = args[index];

        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            while (index < args.len) : (index += 1) {
                try paths.append(allocator, args[index]);
            }
            break;
        }

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return error.HelpRequested;
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bytes")) {
            cfg.output_units = .bytes;
        } else if (std.mem.eql(u8, arg, "-s")) {
            cfg.max_depth = 0;
        } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--max-depth")) {
            index += 1;
            if (index >= args.len) return error.MissingMaxDepth;
            cfg.max_depth = parseMaxDepth(args[index]) catch return error.InvalidMaxDepth;
        } else if (std.mem.startsWith(u8, arg, "--max-depth=")) {
            cfg.max_depth = parseMaxDepth(arg["--max-depth=".len..]) catch return error.InvalidMaxDepth;
        } else if (std.mem.eql(u8, arg, "-u")) {
            u_count = @max(u_count, @as(usize, 1));
        } else if (std.mem.eql(u8, arg, "-uu")) {
            u_count = @max(u_count, @as(usize, 2));
        } else if (std.mem.eql(u8, arg, "-uuu")) {
            u_count = @max(u_count, @as(usize, 3));
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--threads")) {
            index += 1;
            if (index >= args.len) return error.MissingThreadCount;
            cfg.threads = parseThreadCount(args[index]) catch return error.InvalidThreadCount;
            cfg.auto_threads = false;
        } else if (std.mem.startsWith(u8, arg, "--threads=")) {
            cfg.threads = parseThreadCount(arg["--threads=".len..]) catch return error.InvalidThreadCount;
            cfg.auto_threads = false;
        } else if (arg.len > 0 and arg[0] == '-') {
            return error.InvalidFlag;
        } else {
            try paths.append(allocator, arg);
        }
    }

    cfg.filter_mode = config.FilterMode.fromUCount(u_count);

    if (paths.items.len == 0) {
        try paths.append(allocator, ".");
    }

    cfg.paths = try paths.toOwnedSlice(allocator);
    return cfg;
}

fn parseThreadCount(value: []const u8) !usize {
    const parsed = try std.fmt.parseUnsigned(usize, value, 10);
    if (parsed == 0) return error.InvalidThreadCount;
    return parsed;
}

fn parseMaxDepth(value: []const u8) !usize {
    return try std.fmt.parseUnsigned(usize, value, 10);
}

pub fn printHelp(writer: anytype) !void {
    try writer.writeAll(
        \\fastdu - Linux-first du replacement
        \\
        \\Usage:
        \\  fastdu [options] [PATH ...]
        \\
        \\Options:
        \\  -u            include VCS directories such as .git/
        \\  -uu           include hidden entries too
        \\  -uuu          explicit no-filters mode used for du checks/benchmarks
        \\  -d, --max-depth N
        \\                report directories up to depth N
        \\  -j, --threads N
        \\                number of worker threads
        \\  -b, --bytes   print exact allocated bytes
        \\  -s            summary mode (same as --max-depth 0)
        \\  -h, --help    show this help text
        \\
    );
}

pub fn printParseError(writer: anytype, err: ParseError) !void {
    const message = switch (err) {
        error.HelpRequested => return,
        error.InvalidFlag => "unrecognized flag",
        error.InvalidMaxDepth => "invalid max depth",
        error.MissingMaxDepth => "missing max depth after --max-depth/-d",
        error.MissingThreadCount => "missing thread count after --threads/-j",
        error.InvalidThreadCount => "invalid thread count",
    };
    try writer.print("fastdu: {s}\n\n", .{message});
}
