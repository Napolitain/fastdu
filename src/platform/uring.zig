const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const types = @import("../fs/types.zig");

const RING_SIZE = 128; // SQE entries (must be power of 2)

pub const BatchStatx = struct {
    ring: linux.IoUring,
    valid: bool,

    pub fn init() BatchStatx {
        const ring = linux.IoUring.init(RING_SIZE, 0) catch {
            return .{ .ring = undefined, .valid = false };
        };
        return .{ .ring = ring, .valid = true };
    }

    pub fn deinit(self: *BatchStatx) void {
        if (self.valid) self.ring.deinit();
        self.* = undefined;
    }

    /// Submit batched statx calls for `count` entries and write results into `results`.
    /// `names` are null-terminated path slices relative to `dir_fd`.
    /// Returns the number successfully completed.
    pub fn batchStatx(
        self: *BatchStatx,
        dir_fd: posix.fd_t,
        names: []const [:0]const u8,
        results: []linux.Statx,
    ) usize {
        if (!self.valid) return 0;
        const count = @min(names.len, results.len);
        if (count == 0) return 0;

        const flags: u32 = linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW |
            (if (@hasDecl(linux.AT, "STATX_DONT_SYNC")) linux.AT.STATX_DONT_SYNC else 0);
        const mask: u32 = linux.STATX_TYPE | linux.STATX_MODE | linux.STATX_NLINK |
            linux.STATX_INO | linux.STATX_SIZE | linux.STATX_BLOCKS;

        // Submit in chunks of RING_SIZE
        var completed: usize = 0;
        var submitted: usize = 0;

        while (submitted < count) {
            const chunk = @min(count - submitted, RING_SIZE);

            // Prepare SQEs
            var queued: u32 = 0;
            for (0..chunk) |i| {
                const idx = submitted + i;
                results[idx] = std.mem.zeroes(linux.Statx);
                _ = self.ring.statx(
                    @intCast(idx),
                    dir_fd,
                    names[idx],
                    flags,
                    mask,
                    &results[idx],
                ) catch break;
                queued += 1;
            }

            if (queued == 0) break;

            // Submit and wait for all completions
            _ = self.ring.submit_and_wait(queued) catch {
                // io_uring failed; caller should fall back to sync
                break;
            };

            // Reap completions
            var cqes: [RING_SIZE]linux.io_uring_cqe = undefined;
            const ready = self.ring.copy_cqes(&cqes, queued) catch break;
            for (cqes[0..ready]) |cqe| {
                if (cqe.res == 0) completed += 1;
                // Errors: caller can check results[i].stx_mask == 0 to detect failures
            }

            submitted += chunk;
        }

        return completed;
    }
};
