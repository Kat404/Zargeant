// tests/fixtures/process_vm_readv.zig — minimal probe for S2.
//
// A jailed process that attempts `process_vm_readv` against ANOTHER process
// must die with SIGSYS. This fixture is that attempt: it targets its own
// parent (the test runner) and reads 8 bytes from an address that is mapped
// in no process, so the syscall can only ever FAIL with an errno when it is
// reached — the difference between "reached" and "filtered" is what the test
// measures:
//
//   - outside the sandbox: the syscall is reached, returns -errno, and the
//     fixture exits with `exit_syscall_reached` (no signal).
//   - inside the sandbox: the seccomp filter denies 310, the kernel kills the
//     process with SIGSYS before the syscall runs.
//
// No stdio, no allocation, no arguments: the target pid is `getppid()`.

const std = @import("std");

/// Exit code when `process_vm_readv` was REACHED (the syscall returned).
/// A filtered syscall never gets here: the process dies with SIGSYS first.
pub const exit_syscall_reached: u8 = 42;

/// Address the remote iovec points at. Unmapped in every process, so the
/// read cannot succeed — it can only be reached or filtered.
const unmapped_remote_addr: usize = 0x1000;

pub fn main() void {
    const target_pid = std.os.linux.getppid();

    var local: [8]u8 = undefined;
    var local_iov: std.posix.iovec = .{ .base = &local, .len = local.len };
    var remote_iov: std.posix.iovec = .{ .base = @ptrFromInt(unmapped_remote_addr), .len = local.len };

    // process_vm_readv(pid, local_iov, liovcnt, remote_iov, riovcnt, flags)
    _ = std.os.linux.syscall6(
        .process_vm_readv,
        @as(usize, @intCast(target_pid)),
        @intFromPtr(&local_iov),
        1,
        @intFromPtr(&remote_iov),
        1,
        0,
    );

    // Reaching this line means the filter did NOT stop the syscall.
    std.os.linux.exit_group(exit_syscall_reached);
}
