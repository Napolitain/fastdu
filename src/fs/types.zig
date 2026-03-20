const std = @import("std");
const linux = std.os.linux;

pub const EntryKind = enum {
    directory,
    file,
    symlink,
    block_device,
    character_device,
    fifo,
    socket,
    other,
    unknown,
};

pub const FileIdentity = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
};

pub const EntryStat = struct {
    mode: linux.mode_t,
    ino: u64,
    size: u64,
    blocks: u64,
    nlink: u32,
    dev_major: u32,
    dev_minor: u32,

    pub fn fromStatx(stx: linux.Statx) EntryStat {
        return .{
            .mode = stx.mode,
            .ino = stx.ino,
            .size = stx.size,
            .blocks = stx.blocks,
            .nlink = stx.nlink,
            .dev_major = stx.dev_major,
            .dev_minor = stx.dev_minor,
        };
    }

    pub fn kind(self: EntryStat) EntryKind {
        if (linux.S.ISDIR(self.mode)) return .directory;
        if (linux.S.ISREG(self.mode)) return .file;
        if (linux.S.ISLNK(self.mode)) return .symlink;
        if (linux.S.ISBLK(self.mode)) return .block_device;
        if (linux.S.ISCHR(self.mode)) return .character_device;
        if (linux.S.ISFIFO(self.mode)) return .fifo;
        if (linux.S.ISSOCK(self.mode)) return .socket;
        return .other;
    }

    pub fn identity(self: EntryStat) FileIdentity {
        return .{
            .dev_major = self.dev_major,
            .dev_minor = self.dev_minor,
            .ino = self.ino,
        };
    }

    pub fn allocatedBytes(self: EntryStat) u64 {
        return self.blocks * 512;
    }

    pub fn shouldDeduplicate(self: EntryStat) bool {
        return self.nlink > 1 and self.kind() != .directory;
    }
};

pub const SizeStats = struct {
    bytes_allocated: u64 = 0,
    blocks_512: u64 = 0,
    files: u64 = 0,
    dirs: u64 = 0,
    symlinks: u64 = 0,
    skipped_hidden: u64 = 0,
    skipped_vcs: u64 = 0,
    errors: u64 = 0,

    pub fn addStat(self: *SizeStats, stat: EntryStat) void {
        self.blocks_512 += stat.blocks;
        self.bytes_allocated += stat.allocatedBytes();

        switch (stat.kind()) {
            .directory => self.dirs += 1,
            .symlink => self.symlinks += 1,
            else => self.files += 1,
        }
    }

    pub fn merge(self: *SizeStats, other: SizeStats) void {
        self.bytes_allocated += other.bytes_allocated;
        self.blocks_512 += other.blocks_512;
        self.files += other.files;
        self.dirs += other.dirs;
        self.symlinks += other.symlinks;
        self.skipped_hidden += other.skipped_hidden;
        self.skipped_vcs += other.skipped_vcs;
        self.errors += other.errors;
    }

    pub fn kibibytes(self: SizeStats) u64 {
        return (self.blocks_512 + 1) / 2;
    }
};

pub const ScanResult = struct {
    path: []const u8,
    depth: usize = 0,
    stats: SizeStats,
};
