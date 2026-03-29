const std = @import("std");
const mem = std.mem;
const linux = std.os.linux;
const posix = std.posix;
const types = @import("../fs/types.zig");

/// Minimal statx mask: only fields fastdu actually uses.
/// Skips uid, gid, atime, mtime, ctime compared to STATX_BASIC_STATS.
const FASTDU_STATX_MASK = linux.STATX_TYPE | linux.STATX_MODE | linux.STATX_NLINK |
    linux.STATX_INO | linux.STATX_SIZE | linux.STATX_BLOCKS;

fn statxPathFlags() u32 {
    var flags: u32 = linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW;
    if (@hasDecl(linux.AT, "STATX_DONT_SYNC")) flags |= linux.AT.STATX_DONT_SYNC;
    return flags;
}

fn statxFdFlags() u32 {
    var flags: u32 = linux.AT.EMPTY_PATH | linux.AT.NO_AUTOMOUNT;
    if (@hasDecl(linux.AT, "STATX_DONT_SYNC")) flags |= linux.AT.STATX_DONT_SYNC;
    return flags;
}

pub const DirEntry = struct {
    name: []const u8,
    kind: types.EntryKind,
    ino: u64,
};

pub const DirIterError = error{
    AccessDenied,
    DirNotFound,
    InvalidDirectoryStream,
    Unexpected,
};

pub const DirReader = struct {
    fd: posix.fd_t,
    buffer: [64 * 1024]u8 align(@alignOf(linux.dirent64)) = undefined,
    index: usize = 0,
    end: usize = 0,
    first_iter: bool = true,

    pub fn init(fd: posix.fd_t) DirReader {
        return .{ .fd = fd };
    }

    /// Fill the buffer with the next batch of directory entries.
    /// Returns false when the directory is exhausted.
    pub fn refill(self: *DirReader) DirIterError!bool {
        if (self.first_iter) {
            posix.lseek_SET(self.fd, 0) catch unreachable;
            self.first_iter = false;
        }

        const rc = linux.getdents64(self.fd, &self.buffer, self.buffer.len);
        switch (linux.E.init(rc)) {
            .SUCCESS => {},
            .BADF => unreachable,
            .FAULT => unreachable,
            .NOTDIR => unreachable,
            .NOENT => return error.DirNotFound,
            .INVAL => return error.InvalidDirectoryStream,
            .ACCES => return error.AccessDenied,
            else => |err| return posix.unexpectedErrno(err),
        }

        if (rc == 0) {
            self.index = 0;
            self.end = 0;
            return false;
        }

        self.index = 0;
        self.end = rc;
        return true;
    }

    /// Return the next entry from the current buffer without refilling.
    /// Names point into the buffer and are valid until the next refill().
    pub fn nextInBuffer(self: *DirReader) ?DirEntry {
        start_over: while (self.index < self.end) {
            const entry = @as(*align(1) linux.dirent64, @ptrCast(&self.buffer[self.index]));
            self.index += entry.reclen;
            const name = mem.sliceTo(@as([*:0]u8, @ptrCast(&entry.name)), 0);

            if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) {
                continue :start_over;
            }

            return .{
                .name = name,
                .kind = kindFromDirentType(entry.type),
                .ino = entry.ino,
            };
        }
        return null;
    }

    /// Combined refill + nextInBuffer for simple iteration.
    pub fn next(self: *DirReader) DirIterError!?DirEntry {
        while (true) {
            if (self.nextInBuffer()) |entry| return entry;
            if (!try self.refill()) return null;
        }
    }
};

pub const StatError = error{
    AccessDenied,
    FileNotFound,
    SystemResources,
    SymLinkLoop,
    Unexpected,
};

pub fn openDirAt(dir_fd: posix.fd_t, path: [*:0]const u8) posix.OpenError!posix.fd_t {
    var flags: posix.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
    };
    if (@hasField(posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(posix.O, "NOFOLLOW")) flags.NOFOLLOW = true;
    return posix.openatZ(dir_fd, path, flags, 0);
}

pub fn openDirPath(path: []const u8) posix.OpenError!posix.fd_t {
    const path_c = try posix.toPosixPath(path);
    return openDirAt(posix.AT.FDCWD, &path_c);
}

pub fn statPath(path: []const u8) (error{NameTooLong} || StatError)!types.EntryStat {
    const path_c = try posix.toPosixPath(path);
    return statAt(posix.AT.FDCWD, &path_c);
}

pub fn statAt(dir_fd: posix.fd_t, path: [*:0]const u8) StatError!types.EntryStat {
    var stx = mem.zeroes(linux.Statx);
    const rc = linux.statx(
        dir_fd,
        path,
        statxPathFlags(),
        FASTDU_STATX_MASK,
        &stx,
    );

    return switch (linux.E.init(rc)) {
        .SUCCESS => types.EntryStat.fromStatx(stx),
        .ACCES => error.AccessDenied,
        .BADF => unreachable,
        .FAULT => unreachable,
        .INVAL => unreachable,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => unreachable,
        .NOENT, .NOTDIR => error.FileNotFound,
        .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}

pub fn statFd(fd: posix.fd_t) StatError!types.EntryStat {
    var stx = mem.zeroes(linux.Statx);
    const rc = linux.statx(
        fd,
        "",
        statxFdFlags(),
        FASTDU_STATX_MASK,
        &stx,
    );

    return switch (linux.E.init(rc)) {
        .SUCCESS => types.EntryStat.fromStatx(stx),
        .ACCES => unreachable,
        .BADF => unreachable,
        .FAULT => unreachable,
        .INVAL => unreachable,
        .LOOP => unreachable,
        .NAMETOOLONG => unreachable,
        .NOENT => error.FileNotFound,
        .NOMEM => error.SystemResources,
        .NOTDIR => unreachable,
        else => |err| posix.unexpectedErrno(err),
    };
}

pub fn nameToZ(name: []const u8) [*:0]const u8 {
    return @as([*:0]const u8, @ptrCast(name.ptr));
}

fn kindFromDirentType(dtype: u8) types.EntryKind {
    return switch (dtype) {
        linux.DT.BLK => .block_device,
        linux.DT.CHR => .character_device,
        linux.DT.DIR => .directory,
        linux.DT.FIFO => .fifo,
        linux.DT.LNK => .symlink,
        linux.DT.REG => .file,
        linux.DT.SOCK => .socket,
        else => .unknown,
    };
}
