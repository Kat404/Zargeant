// tests/fixtures/syscall_matrix.zig — syscall matrix fixture for the seccomp guard.
//
// argv[1] = the syscall numbers to probe, comma separated ("78,101,310").
//
// The list is RESTRICTED on purpose: a sweep of every number from 0 to 511
// calls syscalls that CHANGE THE HOST — fchmod(0, 0) strips the
// permissions of the inherited stdin, fchown(0, 0) changes the owner of the
// caller's file, msgget can leave a System V queue behind — and a test must
// not leave that mess on the machine that runs it. The probe therefore
// sweeps EXACTLY the numbers the guards need.
//
// stdin is CLOSED before the matrix starts: a descriptor-based syscall would
// otherwise operate on the caller's own file. Every descriptor-based syscall
// then answers EBADF, which still proves the syscall was REACHED.
//
// For every listed number it forks a child that calls syscall(nr) with six
// zero arguments and reports what happened:
//
//   "A <nr> <errno>"  the child RETURNED: the syscall was REACHED.
//                      <errno> is the errno the kernel returned (0 = success).
//   "F <nr> <sig>"    the child was KILLED by signal <sig>:
//                      31 = SIGSYS -> the seccomp filter DENIED the syscall;
//                      14 = SIGALRM -> the syscall blocked (alarm(1) fired),
//                      i.e. it was REACHED and then hung.
//   "S <nr>"          the fixture skipped this number on purpose.

const std = @import("std");

const nr_alarm: u64 = 37;
const errno_cap: u8 = 200;
/// rt_sigreturn (no signal frame -> executes garbage).
const nr_rt_sigreturn: u64 = 15;
/// vfork (the child would share the parent's stack).
const nr_vfork: u64 = 58;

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

pub fn main(init: std.process.Init.Minimal) !void {
    // Close the inherited stdin BEFORE any descriptor-based syscall runs:
    // fchmod(0, 0) would otherwise strip the permissions of the caller's
    // own file. The descriptor-based syscalls then answer EBADF, which still
    // proves they were REACHED.
    _ = std.os.linux.close(0);

    var args_it = std.process.Args.iterate(init.args);
    _ = args_it.next(); // argv[0]
    const spec = args_it.next() orelse {
        // No list: probe NOTHING (a full sweep would change the host).
        std.os.linux.exit_group(2);
    };

    var buf: [64]u8 = undefined;
    var probed: usize = 0;
    var tokens = std.mem.splitScalar(u8, spec, ',');
    while (tokens.next()) |token| {
        if (token.len == 0) continue;
        const nr = std.fmt.parseInt(u64, std.mem.trim(u8, token, " \t\r"), 10) catch {
            std.os.linux.exit_group(2);
        };
        probed += 1;
        if (nr == nr_rt_sigreturn or nr == nr_vfork) {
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
        if (pid >= std.math.maxInt(usize) - 4095) {
            // fork failed: the number was NOT probed, so it must not claim
            // a verdict (the guard would read a map entry that is not there).
            printLine(&buf, "S {d}\n", .{nr});
            continue;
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
    if (probed == 0) {
        // An empty list proves nothing: the guards would read an empty map.
        std.os.linux.exit_group(2);
    }
    std.os.linux.exit_group(0);
}
