// tests/fixtures/syscall_matrix.zig — syscall matrix fixture for the seccomp guard.
//
// Takes NO arguments (a jailed process cannot read /proc, so argv would be
// unreachable). For every syscall number in [0, 511] it forks a child that
// calls syscall(nr) with six zero arguments and reports what happened:
//
//   "A <nr> <errno>"  the child RETURNED: the syscall was REACHED.
//                      <errno> is the errno the kernel returned (0 = success).
//   "F <nr> <sig>"    the child was KILLED by signal <sig>:
//                      31 = SIGSYS -> the seccomp filter DENIED the syscall;
//                      14 = SIGALRM -> the syscall blocked (alarm(1) fired),
//                      i.e. it was REACHED and then hung.
//   "S <nr>"          the fixture skipped this number on purpose.

const std = @import("std");

const first_nr: u64 = 0;
const last_nr: u64 = 511;
const nr_alarm: u64 = 37;
const errno_cap: u8 = 200;

fn rawCall(nr: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (nr),
          [rdi] "{rdi}" (a1),
          [rsi] "{rsi}" (a2),
          [rdx] "{rdx}" (a3),
          [r10] "{r10}" (a4),
          [r8] "{r8}" (a5),
          [r9] "{r9}" (a6),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

fn writeAll(fd: i32, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.os.linux.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

fn printLine(buf: []u8, comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(buf, fmt, args) catch return;
    writeAll(1, s);
}

pub fn main() void {
    var buf: [64]u8 = undefined;
    var nr: u64 = first_nr;
    while (nr <= last_nr) : (nr += 1) {
        if (nr == 15 or nr == 58) {
            // 15 = rt_sigreturn (no signal frame -> executes garbage);
            // 58 = vfork (the child would share the parent's stack).
            printLine(&buf, "S {d}\n", .{nr});
            continue;
        }
        const pid = std.os.linux.fork();
        if (pid == 0) {
            _ = rawCall(nr_alarm, 1, 0, 0, 0, 0, 0); // alarm(1): never hang
            const ret = rawCall(nr, 0, 0, 0, 0, 0, 0);
            const errno: u8 = if (ret < 0 and ret > -4096) @intCast(-ret) else 0;
            std.os.linux.exit_group(@min(errno, errno_cap));
        }
        var status: i32 = 0;
        var raw: u32 = 0;
        while (true) {
            const rc = std.os.linux.wait4(@intCast(pid), &status, 0, null);
            if (rc >= std.math.maxInt(usize) - 4095) {
                if (std.os.linux.errno(rc) == .INTR) continue;
                break;
            }
            raw = @bitCast(status);
            break;
        }
        if (std.os.linux.W.IFSIGNALED(raw)) {
            printLine(&buf, "F {d} {d}\n", .{ nr, std.os.linux.W.TERMSIG(raw) });
        } else {
            printLine(&buf, "A {d} {d}\n", .{ nr, std.os.linux.W.EXITSTATUS(raw) });
        }
    }
    std.os.linux.exit_group(0);
}
