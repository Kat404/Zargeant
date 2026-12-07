// tests/sandbox_allowlist.zig — the effective seccomp allowlist cannot lie.
//
// Spec: odd/tasks/sandbox-effective-allowlist.md (issue #65, T-1..T-4).
//
// Specs covered by this file:
//   S1 — no blacklisted syscall is in `effective_allow_syscalls`, and no
//        entry of the allowlist is a number the x86_64 ABI does not assign
//        (a hole grants nothing today and could become a dangerous syscall
//        on a future kernel — removing it is the fail-closed direction).
//   S2 — a jailed process that attempts `process_vm_readv` against another
//        process dies with SIGSYS (fixture: tests/fixtures/process_vm_readv.zig).
//   S3 — the per-entry comments are GONE, so the array cannot claim one thing
//        and do another. Pinned by a static guard over the array's source.
//   S4 — the profile deny-lists (`sandbox_profile.default()` AND
//        `TOOLS_PROFILE`) cover the known blacklist explicitly.
//   S5 — preservation: /bin/true, /bin/echo and a legitimate shell tool still
//        run inside the sandbox.
//
// ABI source of truth for the audit: the system table
// (/usr/include/asm/unistd_64.h, cross-checked with `ausyscall --dump`). The
// in-test reference is Zig's `std.os.linux.SYS` enum, which is generated from
// the same kernel table; the blacklist table below pins every name to its
// number so the table itself cannot drift into a lie.

const std = @import("std");
const builtin = @import("builtin");
const sandbox_import = @import("sandbox");
const runtime_import = @import("runtime");
const build_options = @import("build_options");

const sandbox = if (@hasDecl(sandbox_import, "Sandbox")) sandbox_import else sandbox_import.sandbox;
const sandbox_profile = sandbox.sandbox_profile;
const runtime = if (@hasDecl(runtime_import, "TOOLS_PROFILE")) runtime_import else runtime_import.runtime;

const testing = std.testing;
const SYS = std.os.linux.SYS;

// =============================================================================
// The known blacklist (issue #65), each entry pinned to its x86_64 ABI number.
// =============================================================================

const Blacklisted = struct { nr: u32, name: SYS };

const blacklist = [_]Blacklisted{
    .{ .nr = 310, .name = .process_vm_readv },
    .{ .nr = 311, .name = .process_vm_writev },
    .{ .nr = 304, .name = .open_by_handle_at },
    .{ .nr = 101, .name = .ptrace },
    .{ .nr = 165, .name = .mount },
    .{ .nr = 321, .name = .bpf },
    .{ .nr = 272, .name = .unshare },
    .{ .nr = 298, .name = .perf_event_open },
    .{ .nr = 323, .name = .userfaultfd },
    .{ .nr = 246, .name = .kexec_load },
    // io_uring: seccomp cannot filter the operations an io_uring_enter
    // submits, so allowing it defeats the filter.
    .{ .nr = 425, .name = .io_uring_setup },
    .{ .nr = 426, .name = .io_uring_enter },
    .{ .nr = 427, .name = .io_uring_register },
};

/// Every syscall number the x86_64 ABI assigns. A number outside this set is
/// a HOLE: no syscall exists there today.
const abi_numbers = blk: {
    const info = @typeInfo(SYS).@"enum";
    var arr: [info.field_values.len]u32 = undefined;
    for (info.field_values, 0..) |value, i| arr[i] = value;
    break :blk arr;
};

fn abiHas(nr: u32) bool {
    for (abi_numbers) |value| {
        if (value == nr) return true;
    }
    return false;
}

fn allowlistHas(nr: u32) bool {
    for (sandbox.effective_allow_syscalls) |allowed| {
        if (allowed == nr) return true;
    }
    return false;
}

fn listHas(list: []const u32, nr: u32) bool {
    for (list) |entry| {
        if (entry == nr) return true;
    }
    return false;
}

// =============================================================================
// S1 / S4 — table tests over the effective allowlist and the deny-lists.
// =============================================================================

test "S1: the blacklist table pins every name to its x86_64 ABI number" {
    // The array comments used to name the wrong syscall for a number. This
    // table is the replacement contract: the number IS the named syscall.
    for (blacklist) |entry| {
        try testing.expectEqual(entry.nr, @as(u32, @intCast(@backingInt(entry.name))));
    }
}

test "S1: no blacklisted syscall is in effective_allow_syscalls" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    for (blacklist) |entry| {
        if (allowlistHas(entry.nr)) {
            std.debug.print(
                "blacklisted syscall {d} ({s}) is ALLOWED by the sandbox filter\n",
                .{ entry.nr, @tagName(entry.name) },
            );
            return error.BlacklistedSyscallAllowed;
        }
    }
}

test "S1: every entry of effective_allow_syscalls exists in the x86_64 ABI" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    for (sandbox.effective_allow_syscalls) |nr| {
        if (!abiHas(nr)) {
            std.debug.print(
                "allowlist entry {d} is a HOLE: no syscall with that number in the x86_64 ABI\n",
                .{nr},
            );
            return error.AllowlistEntryIsAnAbiHole;
        }
    }
}

test "S4: sandbox_profile.default() deny-list covers the known blacklist" {
    const denied = sandbox_profile.default().denied_syscalls;
    for (blacklist) |entry| {
        if (!listHas(denied, entry.nr)) {
            std.debug.print(
                "default profile does not deny {d} ({s})\n",
                .{ entry.nr, @tagName(entry.name) },
            );
            return error.BlacklistNotDenied;
        }
    }
}

test "S4: TOOLS_PROFILE deny-list covers the known blacklist" {
    const denied = runtime.TOOLS_PROFILE.denied_syscalls;
    for (blacklist) |entry| {
        if (!listHas(denied, entry.nr)) {
            std.debug.print(
                "TOOLS_PROFILE does not deny {d} ({s})\n",
                .{ entry.nr, @tagName(entry.name) },
            );
            return error.BlacklistNotDenied;
        }
    }
}

// =============================================================================
// S3 — the per-entry comments are gone, so the array cannot lie.
// =============================================================================

test "S3: the startup allowlist array carries no per-entry comments" {
    const source = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "src/sandbox.zig",
        testing.allocator,
        .limited(1024 * 1024),
    );
    defer testing.allocator.free(source);

    const header = "const startup_allow_syscalls = [_]u32{";
    const start = std.mem.indexOf(u8, source, header) orelse return error.AllowlistArrayNotFound;
    const body_start = start + header.len;
    const body_end = std.mem.indexOf(u8, source[body_start..], "};") orelse
        return error.AllowlistArrayNotTerminated;
    const body = source[body_start .. body_start + body_end];

    // A comment inside the array is exactly what made the policy lie: the
    // text claimed a syscall was denied while the number stayed allowed.
    if (std.mem.indexOf(u8, body, "//") != null) {
        std.debug.print("startup_allow_syscalls still carries per-entry comments\n", .{});
        return error.AllowlistCarriesComments;
    }
}

// =============================================================================
// Scratch helpers — mirrored from tests/sandbox_fail_closed.zig.
// =============================================================================

/// A path held in a fixed buffer, usable both as a Zig slice (profile rules,
/// argv) and as a C string (the syscalls).
const CPath = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn format(self: *CPath, comptime fmt: []const u8, args: anytype) []const u8 {
        const s = std.fmt.bufPrint(&self.buf, fmt, args) catch unreachable;
        std.debug.assert(s.len < self.buf.len - 1);
        self.len = s.len;
        self.buf[s.len] = 0;
        return s;
    }

    fn cstr(self: *const CPath) [*:0]const u8 {
        return @as([*:0]const u8, @ptrCast(self.buf[0 .. self.len + 1].ptr));
    }

    fn slice(self: *const CPath) []const u8 {
        return self.buf[0..self.len];
    }
};

/// A scratch tree under /tmp, removed on teardown.
const Scratch = struct {
    root: CPath = .{},

    fn create(self: *Scratch) !void {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        _ = self.root.format(
            "/tmp/zargeant-sandbox-allowlist-{d}-{d}-{d}",
            .{ std.os.linux.getpid(), ts.sec, ts.nsec },
        );
        if (std.os.linux.mkdir(self.root.cstr(), 0o755) != 0) return error.ScratchCreateFailed;
    }

    fn destroy(self: *Scratch) void {
        std.Io.Dir.cwd().deleteTree(testing.io, self.root.buf[0..self.root.len]) catch {};
    }
};

fn fileExists(path: [*:0]const u8) bool {
    const rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (rc >= 0x8000_0000_0000_0000) return false;
    _ = std.os.linux.close(@as(i32, @intCast(rc)));
    return true;
}

fn readToEnd(fd: i32, buf: []u8) usize {
    var total: usize = 0;
    while (total < buf.len) {
        const rc = std.os.linux.read(fd, buf[total..].ptr, buf.len - total);
        if (rc == 0) break;
        if (rc >= 0x8000_0000_0000_0000) {
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            break;
        }
        total += rc;
    }
    return total;
}

/// The base rules every spawn shares: the system binaries AND the ELF
/// interpreter must be readable/executable, otherwise the tool cannot start
/// and the test would measure the wrong thing.
fn baseRules() []const sandbox_profile.PathRule {
    return &[_]sandbox_profile.PathRule{
        .{ .path = "/usr/bin", .access = .{ .read = true, .execute = true } },
        .{ .path = "/bin", .access = .{ .read = true, .execute = true } },
        .{ .path = "/usr/lib", .access = .{ .read = true, .execute = true } },
        .{ .path = "/lib", .access = .{ .read = true, .execute = true } },
        // The ELF loader: the kernel opens it with FMODE_EXEC, so a jail
        // that does not grant it cannot start ANY dynamically-linked tool.
        // The candidates are OPTIONAL: the loader lives in a different
        // place on every distribution (/lib64 on a Debian-style host,
        // /usr/lib on an Arch-style one) and a host without any of them
        // must still pass.
        .{ .path = "/lib64", .access = .{ .read = true, .execute = true }, .optional = true },
        .{ .path = "/usr/lib64", .access = .{ .read = true, .execute = true }, .optional = true },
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

/// Spawn `argv` inside the sandbox and return the raw wait status plus what
/// the child wrote to stdout.
const Observed = struct { status: u32, stdout: [512]u8 = undefined, stdout_len: usize = 0 };

fn spawnObserved(
    rules: []const sandbox_profile.PathRule,
    argv: []const []const u8,
) !Observed {
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profileOf(rules),
        argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();
    var observed = Observed{ .status = status };
    observed.stdout_len = readToEnd(sub.stdout_fd, &observed.stdout);
    return observed;
}

/// The fixture's path, NUL-terminated in a fixed buffer (argv strings must be
/// NUL-terminated: `spawnToolSubprocess` passes `arg.ptr` to execve).
fn fixturePath(buf: *CPath) []const u8 {
    return buf.format("{s}", .{build_options.process_vm_readv_fixture});
}

/// The SIGALRM handler of the wait4 probe. It must NOT restart the
/// interrupted syscall (no SA_RESTART), so wait4 returns EINTR.
fn onAlarm(sig: std.os.linux.SIG) callconv(.c) void {
    _ = sig;
}

/// wait4 with the EINTR retry `ToolSubprocess.wait` performs: a signal
/// caught while the child is still running leaves `status` at its initial
/// zero, and the caller would read exit 0 instead of the child's real
/// code — and the child would stay unreaped.
fn wait4Retry(pid: i32, status: *i32) !void {
    while (true) {
        const rc = std.os.linux.wait4(pid, status, 0, null);
        if (rc >= std.math.maxInt(usize) - 4095) {
            // A raw syscall return encodes -errno as a huge usize.
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            return error.Wait4Failed;
        }
        return;
    }
}

// =============================================================================
// S2 — a jailed process that attempts process_vm_readv dies with SIGSYS.
// =============================================================================

test "S2: the fixture outside the sandbox reaches the syscall and is not killed" {
    // Control: without the sandbox the syscall is REACHED and fails with an
    // errno (the remote address is unmapped). If the fixture died by a signal
    // here, the sandboxed SIGSYS below would prove nothing.
    var path = CPath{};
    _ = fixturePath(&path);

    const pid = std.os.linux.fork();
    if (pid == 0) {
        // The child waits BEFORE the exec so the parent's wait4 is still
        // blocked when the alarm fires: the wait4 must be retried on EINTR
        // (an unreaped child and a zero status would otherwise be read as
        // "the fixture exited 0").
        var ts = std.os.linux.timespec{ .sec = 0, .nsec = 600 * std.time.ns_per_ms };
        _ = std.os.linux.nanosleep(&ts, null);
        var argv_buf = [2]?[*:0]const u8{ path.cstr(), null };
        var empty_envp = [1]?[*:0]const u8{null};
        _ = std.os.linux.execve(
            path.cstr(),
            @as([*:null]const ?[*:0]const u8, @ptrCast(&argv_buf)),
            @as([*:null]const ?[*:0]const u8, @ptrCast(&empty_envp)),
        );
        std.os.linux.exit_group(127);
    }

    // The alarm (no SA_RESTART) interrupts the blocked wait4 with EINTR.
    // The it_value is 300_000: 0.3 s on a host whose setitimer takes the
    // legacy 32-bit (microsecond) timespec, 0.3 ms on a host that takes the
    // 64-bit (nanosecond) one — either way it lands while the child is
    // still running.
    var act = std.os.linux.Sigaction{
        .handler = .{ .handler = &onAlarm },
        .mask = std.mem.zeroes(std.os.linux.sigset_t),
        .flags = 0, // no SA_RESTART -> wait4 returns EINTR
    };
    _ = std.os.linux.sigaction(std.os.linux.SIG.ALRM, &act, null);
    var it = std.os.linux.itimerspec{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = 0, .nsec = 300_000 },
    };
    _ = std.os.linux.setitimer(0, &it, null);

    var status: i32 = 0;
    try wait4Retry(@intCast(pid), &status);
    const raw: u32 = @bitCast(status);

    if (std.os.linux.W.IFSIGNALED(raw)) {
        std.debug.print(
            "fixture died with signal {d} OUTSIDE the sandbox: the probe itself is broken\n",
            .{std.os.linux.W.TERMSIG(raw)},
        );
        return error.FixtureKilledWithoutSandbox;
    }
    try testing.expect(std.os.linux.W.IFEXITED(raw));
    try testing.expectEqual(@as(u8, 42), std.os.linux.W.EXITSTATUS(raw));
}

test "S2: a jailed process that calls process_vm_readv dies with SIGSYS" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var path = CPath{};
    const fixture = fixturePath(&path);

    var rules: [6]sandbox_profile.PathRule = undefined;
    for (baseRules(), 0..) |rule, i| rules[i] = rule;

    const argv = [_][]const u8{fixture};
    const observed = try spawnObserved(&rules, &argv);

    if (!std.os.linux.W.IFSIGNALED(observed.status)) {
        std.debug.print(
            "jailed process_vm_readv was NOT killed: exited={} code={d}\n",
            .{ std.os.linux.W.IFEXITED(observed.status), std.os.linux.W.EXITSTATUS(observed.status) },
        );
        return error.JailedProcessVmReadvSurvived;
    }
    try testing.expectEqual(std.os.linux.SIG.SYS, std.os.linux.W.TERMSIG(observed.status));
}

// =============================================================================
// S5 — preservation: legitimate tools still run inside the sandbox.
// =============================================================================

test "S5: /bin/true still runs inside the sandbox" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var rules: [6]sandbox_profile.PathRule = undefined;
    for (baseRules(), 0..) |rule, i| rules[i] = rule;

    const argv = [_][]const u8{"/bin/true"};
    const observed = try spawnObserved(&rules, &argv);
    try testing.expect(std.os.linux.W.IFEXITED(observed.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(observed.status));
}

test "S5: /bin/echo still writes its output inside the sandbox" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var rules: [6]sandbox_profile.PathRule = undefined;
    for (baseRules(), 0..) |rule, i| rules[i] = rule;

    const argv = [_][]const u8{ "/bin/echo", "PRESERVED" };
    const observed = try spawnObserved(&rules, &argv);
    try testing.expect(std.os.linux.W.IFEXITED(observed.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(observed.status));
    try testing.expectEqualStrings("PRESERVED\n", observed.stdout[0..observed.stdout_len]);
}

test "S5: a legitimate shell tool still runs and writes inside the sandbox" {
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.slice();

    var marker = CPath{};
    const marker_path = marker.format("{s}/preserved-marker", .{root});
    var cmd = CPath{};
    const shell_cmd = cmd.format("echo RAN > {s}", .{marker_path});

    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    const argv = [_][]const u8{ "/bin/sh", "-c", shell_cmd };
    const observed = try spawnObserved(&rules, &argv);
    try testing.expect(std.os.linux.W.IFEXITED(observed.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(observed.status));
    try testing.expect(fileExists(marker.cstr()));
}
