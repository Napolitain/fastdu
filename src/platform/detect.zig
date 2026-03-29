const std = @import("std");

/// Returns true if the given path resides on a rotational (HDD) device.
/// Falls back to false (assume SSD) if detection fails.
pub fn isRotational(path: []const u8) bool {
    // Stat the path to get the device number.
    const path_c = std.posix.toPosixPath(path) catch return false;
    var stx = std.mem.zeroes(std.os.linux.Statx);
    const rc = std.os.linux.statx(
        std.posix.AT.FDCWD,
        &path_c,
        std.os.linux.AT.NO_AUTOMOUNT,
        std.os.linux.STATX_BASIC_STATS,
        &stx,
    );
    if (std.os.linux.E.init(rc) != .SUCCESS) return false;

    const dev_major = stx.dev_major;
    const dev_minor = stx.dev_minor;

    // Try /sys/dev/block/<major>:<minor>/queue/rotational
    var buf: [128]u8 = undefined;
    const sys_path = std.fmt.bufPrint(&buf, "/sys/dev/block/{d}:{d}/queue/rotational", .{
        dev_major, dev_minor,
    }) catch return false;

    return readRotationalFlag(sys_path) orelse blk: {
        // Try the parent device (for partitions): /sys/dev/block/<major>:<minor>/../queue/rotational
        const parent_path = std.fmt.bufPrint(&buf, "/sys/dev/block/{d}:{d}/../queue/rotational", .{
            dev_major, dev_minor,
        }) catch break :blk false;
        break :blk readRotationalFlag(parent_path) orelse false;
    };
}

fn readRotationalFlag(path: []const u8) ?bool {
    const path_c = std.posix.toPosixPath(path) catch return null;
    const fd = std.posix.openZ(&path_c, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer std.posix.close(fd);

    var val: [4]u8 = undefined;
    const n = std.posix.read(fd, &val) catch return null;
    if (n == 0) return null;
    return val[0] == '1';
}

/// Probes a directory to count how many immediate subdirectories it has.
/// Returns the count, stopping early at `limit`. Uses a single getdents64 pass.
pub fn countSubdirs(fd: std.posix.fd_t, limit: usize) usize {
    const linux = std.os.linux;
    var buffer: [32 * 1024]u8 align(@alignOf(linux.dirent64)) = undefined;
    var count: usize = 0;

    // Read entries (possibly multiple buffers for huge directories)
    while (true) {
        const rc = linux.getdents64(fd, &buffer, buffer.len);
        if (linux.E.init(rc) != .SUCCESS or rc == 0) break;

        var off: usize = 0;
        while (off < rc) {
            const de: *align(1) linux.dirent64 = @ptrCast(&buffer[off]);
            off += de.reclen;
            if (de.type == linux.DT.DIR) {
                const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&de.name)), 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                count += 1;
                if (count >= limit) return count;
            }
        }
    }
    return count;
}
