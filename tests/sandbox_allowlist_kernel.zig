// tests/sandbox_allowlist_kernel.zig — the kernel's verdict on the seccomp
// filter, observed from inside the jail.
//
// Spec: odd/tasks/sandbox-effective-allowlist.md (issue #65).
// Covers S2 (a jailed process that attempts process_vm_readv dies with
// SIGSYS), S5 (preservation) and the io_uring denial.
//
// The verdict comes from the KERNEL (SIGSYS vs. reached), not from a
// re-derived array: the fixture forks a child per syscall number and the
// parent records whether the child returned or was killed.

const std = @import("std");
const sandbox_import = @import("sandbox");
const build_options = @import("build_options");

const sandbox = if (@hasDecl(sandbox_import, "Sandbox")) sandbox_import else sandbox_import.sandbox;
const sandbox_profile = sandbox.sandbox_profile;

const testing = std.testing;
const SIGSYS: u32 = @backingInt(std.os.linux.SIG.SYS);
const abi_header_path = "/usr/include/asm/unistd_64.h";

const AbiEntry = struct { name: [32]u8 = undefined, len: u8 = 0, nr: u32 = 0 };
var abi: [512]AbiEntry = undefined;
var abi_len: usize = 0;
var abi_loaded = false;
var file_buf: [64 * 1024]u8 = undefined;

fn readFileBytes(path: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [512]u8 = undefined;
    if (path.len + 1 > path_buf.len) return null;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const rc = std.os.linux.open(@ptrCast(&path_buf), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (rc >= 0x8000_0000_0000_0000) return null;
    const fd: i32 = @intCast(rc);
    defer _ = std.os.linux.close(fd);
    return buf[0..readAllFd(fd, buf)];
}

fn loadAbi() bool {
    if (abi_loaded) return abi_len > 0;
    const src = readFileBytes(abi_header_path, &file_buf) orelse return false;
    abi_len = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        const prefix = "#define __NR_";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        var rest = line[prefix.len..];
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
        const name = rest[0..sp];
        rest = rest[sp..];
        const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
        const nr = std.fmt.parseInt(u32, std.mem.trim(u8, rest[sp2..], " \t\r"), 10) catch continue;
        if (abi_len >= abi.len) return false;
        const e = &abi[abi_len];
        if (name.len > e.name.len) return false;
        @memcpy(e.name[0..name.len], name);
        e.len = @intCast(name.len);
        e.nr = nr;
        abi_len += 1;
    }
    abi_loaded = true;
    return abi_len > 0;
}

fn abiNumber(name: []const u8) ?u32 {
    for (abi[0..abi_len]) |e| {
        if (std.mem.eql(u8, e.name[0..e.len], name)) return e.nr;
    }
    return null;
}

fn abiName(nr: u32) ?[]const u8 {
    // Index loop: a `for ... |e|` copy would dangle the returned slice.
    var i: usize = 0;
    while (i < abi_len) : (i += 1) {
        if (abi[i].nr == nr) return abi[i].name[0..abi[i].len];
    }
    return null;
}

/// The known blacklist of issue #65 — named, NOT numbered.
const blacklist_names = [_][]const u8{
    "process_vm_readv",  "process_vm_writev", "open_by_handle_at", "ptrace",
    "mount",             "bpf",               "unshare",           "perf_event_open",
    "userfaultfd",       "kexec_load",        "io_uring_setup",    "io_uring_enter",
    "io_uring_register",
};

/// Syscalls that MUST keep working (preservation / non-vacuity of the probe).
const must_be_allowed = [_][]const u8{
    "read",          "write",     "open",   "close",      "mmap",            "mprotect",        "munmap",    "brk",
    "futex",         "execve",    "openat", "arch_prctl", "set_tid_address", "set_robust_list", "prlimit64", "exit_group",
    "clock_gettime", "getrandom", "getpid", "gettid",     "rt_sigaction",    "rt_sigprocmask",
};

/// 337 carries no syscall in the x86_64 ABI (an ABI hole).
const abi_hole: u32 = 337;
const ENOSYS: u32 = 38;

const Argv = struct {
    storage: [8192]u8 = undefined,
    used: usize = 0,
    items: [4][]const u8 = undefined,
    count: usize = 0,
    ptr_array: [5]?[*:0]const u8 = undefined,

    fn add(self: *Argv, text: []const u8) !void {
        if (self.count >= self.items.len) return error.TooManyArgs;
        if (self.used + text.len + 1 > self.storage.len) return error.TooLong;
        @memcpy(self.storage[self.used .. self.used + text.len], text);
        self.storage[self.used + text.len] = 0;
        self.items[self.count] = self.storage[self.used .. self.used + text.len];
        self.used += text.len + 1;
        self.count += 1;
    }

    fn slice(self: *const Argv) []const []const u8 {
        return self.items[0..self.count];
    }

    fn ptrs(self: *Argv) [*:null]const ?[*:0]const u8 {
        for (self.items[0..self.count], 0..) |it, i| {
            self.ptr_array[i] = @as([*:0]const u8, @ptrCast(it.ptr));
        }
        self.ptr_array[self.count] = null;
        return @ptrCast(&self.ptr_array);
    }
};

var jail_out: [256 * 1024]u8 = undefined;
var ctrl_out: [256 * 1024]u8 = undefined;

fn readAllFd(fd: i32, buf: []u8) usize {
    var total: usize = 0;
    while (total < buf.len) {
        const n = std.os.linux.read(fd, buf.ptr + total, buf.len - total);
        if (n == 0) break;
        if (n >= 0x8000_0000_0000_0000) {
            if (std.os.linux.errno(n) == .INTR) continue;
            break;
        }
        total += @intCast(n);
    }
    return total;
}

fn baseRules() []const sandbox_profile.PathRule {
    return &[_]sandbox_profile.PathRule{
        .{ .path = "/usr/bin", .access = .{ .read = true, .execute = true } },
        .{ .path = "/bin", .access = .{ .read = true, .execute = true } },
        .{ .path = "/usr/lib", .access = .{ .read = true, .execute = true } },
        .{ .path = "/lib", .access = .{ .read = true, .execute = true } },
    };
}

fn profileOf(rules: []const sandbox_profile.PathRule) sandbox_profile.Profile {
    return .{
        .paths = rules,
        .allowed_syscalls = &[_]u32{},
        .denied_syscalls = &[_]u32{},
        .allowed_net_endpoints = &[_]sandbox_profile.NetEndpoint{},
    };
}

const Observed = struct { status: u32, out_len: usize };

fn spawnJailed(rules: []const sandbox_profile.PathRule, argv: []const []const u8) !Observed {
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profileOf(rules),
        argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();
    return .{ .status = status, .out_len = readAllFd(sub.stdout_fd, &jail_out) };
}

/// Run the fixture OUTSIDE the sandbox (control).
fn runOutside(argv: *Argv) !Observed {
    var pipe_fds: [2]i32 = undefined;
    if (std.os.linux.pipe(&pipe_fds) != 0) return error.PipeFailed;
    const pid = std.os.linux.fork();
    if (pid == 0) {
        _ = std.os.linux.dup2(pipe_fds[1], 1);
        _ = std.os.linux.close(pipe_fds[1]);
        _ = std.os.linux.close(pipe_fds[0]);
        var envp = [1]?[*:0]const u8{null};
        _ = std.os.linux.execve(
            @as([*:0]const u8, @ptrCast(argv.items[0].ptr)),
            argv.ptrs(),
            @as([*:null]const ?[*:0]const u8, @ptrCast(&envp)),
        );
        std.os.linux.exit_group(127);
    }
    _ = std.os.linux.close(pipe_fds[1]);
    const len = readAllFd(pipe_fds[0], &ctrl_out);
    _ = std.os.linux.close(pipe_fds[0]);
    var status: i32 = 0;
    const rc = std.os.linux.wait4(@intCast(pid), &status, 0, null);
    if (rc >= std.math.maxInt(usize) - 4095) return error.WaitFailed;
    return .{ .status = @bitCast(status), .out_len = len };
}

const Verdict = struct {
    reached: bool = false,
    denied_by_filter: bool = false,
    sig: u32 = 0,
    errno: u32 = 0,
};

/// Parse one line of the fixture's map: "A <nr> <errno>" (reached) or
/// "F <nr> <sig>" (killed; SIGSYS == denied by the seccomp filter).
fn verdictOf(map: []const u8, nr: u32) ?Verdict {
    var buf: [32]u8 = undefined;
    const a = std.fmt.bufPrint(&buf, "A {d} ", .{nr}) catch return null;
    if (std.mem.indexOf(u8, map, a)) |pos| {
        var it = std.mem.splitScalar(u8, map[pos + a.len ..], '\n');
        const line = it.next() orelse return null;
        const e = std.fmt.parseInt(u32, std.mem.trim(u8, line, " \t\r"), 10) catch 0;
        return .{ .reached = true, .errno = e };
    }
    const f = std.fmt.bufPrint(&buf, "F {d} ", .{nr}) catch return null;
    if (std.mem.indexOf(u8, map, f)) |pos| {
        var it = std.mem.splitScalar(u8, map[pos + f.len ..], '\n');
        const line = it.next() orelse return null;
        const s = std.fmt.parseInt(u32, std.mem.trim(u8, line, " \t\r"), 10) catch 0;
        return .{ .reached = (s != SIGSYS), .denied_by_filter = (s == SIGSYS), .sig = s };
    }
    return null;
}

/// The fixture's argv. The storage MUST live in the CALLER's frame: an
/// `Argv` returned BY VALUE leaves `items[0]` pointing into this function's
/// dead stack frame, and the next call (`spawnJailed`) overwrites it — the
/// child then execs a garbage path and exits 127 (measured, not theorised).
fn fixtureArgv(argv: *Argv) !void {
    try argv.add(build_options.syscall_matrix_fixture);
}

test "S2: the jail denies EVERY blacklisted syscall with SIGSYS and keeps the legitimate ones" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;
    // A host without the kernel UAPI headers cannot resolve the syscall
    // names: SKIP, never fail. The baseline tree had no such dependency and
    // the gate must stay green on a minimal image (the CI base is Alpine).
    if (!loadAbi()) return error.SkipZigTest;

    var argv = Argv{};
    try fixtureArgv(&argv);
    const jailed = try spawnJailed(baseRules(), argv.slice());
    try testing.expect(std.os.linux.W.IFEXITED(jailed.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(jailed.status));
    const map = jail_out[0..jailed.out_len];

    // Control OUTSIDE the jail: the same syscalls are REACHED.
    var ctrl_argv = Argv{};
    try fixtureArgv(&ctrl_argv);
    const control = try runOutside(&ctrl_argv);
    try testing.expect(std.os.linux.W.IFEXITED(control.status));
    const ctrl_map = ctrl_out[0..control.out_len];

    for (blacklist_names) |name| {
        const nr = abiNumber(name) orelse return error.AbiTableMissingSyscall;
        const v = verdictOf(map, nr) orelse {
            std.debug.print("no verdict for {d} ({s}) in the jail map\n", .{ nr, name });
            return error.NoVerdict;
        };
        if (!v.denied_by_filter) {
            std.debug.print("jail did NOT deny {d} ({s}) with SIGSYS (reached={} sig={d})\n", .{ nr, name, v.reached, v.sig });
            return error.BlacklistNotDeniedByKernel;
        }
        const c = verdictOf(ctrl_map, nr) orelse return error.NoVerdict;
        if (!c.reached) {
            std.debug.print("outside the jail {d} ({s}) was also killed (sig={d}): the control is broken\n", .{ nr, name, c.sig });
            return error.ControlBroken;
        }
    }

    // The legitimate syscalls must remain REACHABLE: the filter is not a
    // blanket kill, so the observation above is meaningful.
    for (must_be_allowed) |name| {
        const nr = abiNumber(name) orelse return error.AbiTableMissingSyscall;
        const v = verdictOf(map, nr) orelse return error.NoVerdict;
        if (v.denied_by_filter) {
            std.debug.print("jail denied the legitimate syscall {d} ({s})\n", .{ nr, name });
            return error.LegitimateSyscallDenied;
        }
    }
}

test "S5: /bin/true, /bin/echo and /bin/sh still run inside the sandbox" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    const t_argv = [_][]const u8{"/bin/true"};
    const t = try spawnJailed(baseRules(), &t_argv);
    try testing.expect(std.os.linux.W.IFEXITED(t.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(t.status));

    const e_argv = [_][]const u8{ "/bin/echo", "PRESERVED" };
    const e = try spawnJailed(baseRules(), &e_argv);
    try testing.expect(std.os.linux.W.IFEXITED(e.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(e.status));
    try testing.expectEqualStrings("PRESERVED\n", jail_out[0..e.out_len]);

    const s_argv = [_][]const u8{ "/bin/sh", "-c", "echo RAN" };
    const s = try spawnJailed(baseRules(), &s_argv);
    try testing.expect(std.os.linux.W.IFEXITED(s.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(s.status));
    try testing.expectEqualStrings("RAN\n", jail_out[0..s.out_len]);
}

test "policy: a jailed probe of an ABI hole dies with SIGSYS while the same number outside the jail answers ENOSYS" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var argv = Argv{};
    try fixtureArgv(&argv);
    const jailed = try spawnJailed(baseRules(), argv.slice());
    const v = verdictOf(jail_out[0..jailed.out_len], abi_hole) orelse return error.NoVerdict;
    if (!v.denied_by_filter) {
        std.debug.print("jailed probe of the ABI hole {d} was NOT denied (reached={} errno={d})\n", .{ abi_hole, v.reached, v.errno });
        return error.HoleNotDenied;
    }

    var ctrl_argv = Argv{};
    try fixtureArgv(&ctrl_argv);
    const control = try runOutside(&ctrl_argv);
    const c = verdictOf(ctrl_out[0..control.out_len], abi_hole) orelse return error.NoVerdict;
    if (!c.reached or c.errno != ENOSYS) {
        std.debug.print("outside the jail, syscall {d} did not answer ENOSYS: reached={} errno={d}\n", .{ abi_hole, c.reached, c.errno });
        return error.HoleDoesNotAnswerEnosys;
    }
}
