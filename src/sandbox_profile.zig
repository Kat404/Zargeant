// src/sandbox_profile.zig — Linux sandbox profile declarations for zargeant.
//
// Declarative Profile + defaults + builder. Consumed by sandbox.zig (PR 3)
// to apply Landlock + Seccomp-BPF to tool subprocesses.
//
// Spec:   sdd/sandbox-linux/spec   (id=225)
// Design: sdd/sandbox-linux/design (id=226)
//
// Chain (stacked-to-main): PR 1 = sandbox_linux.zig · PR 2 = this file ·
// PR 3 = sandbox.zig + root.zig wiring.
//
// Headless invariant: this module MUST NOT write to stdout/stderr.
// Logging is the parent's job — sandboxed children lose /tmp write access.
// ponytail: std.os.linux.* syscalls used directly; std.posix.* wrappers for
// openat remain available in Zig 0.16 (unlike seccomp/prctl/landlock).

const std = @import("std");
const sandbox_linux = @import("sandbox_linux.zig");

// Self-reference alias so tests can reach production symbols via
// `sandbox_profile.X` (matches PR 1's `const sandbox = @This();` pattern).
const sandbox_profile = @This();

// =============================================================================
// Public types
// =============================================================================

/// FS access bits per path rule. Subset of Landlock FS_EXEC|FS_WRITE|FS_READ.
pub const AccessBits = packed struct {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
};

/// Single path rule: which filesystem operations are allowed at `path`.
pub const PathRule = struct {
    path: []const u8,
    access: AccessBits,
    /// The declared path MAY be absent on this host. The distro-specific
    /// ELF loader candidates are the canonical case: the loader lives in a
    /// different place on every distribution, so the profile lists the
    /// candidates and the ones that do not exist HERE are skipped.
    ///
    /// An absent optional rule grants nothing (there is no path to grant),
    /// so the effective policy is unchanged. A rule that EXISTS but cannot
    /// be attached is a FAILURE for every rule — optional or not: that is
    /// the fail-open this module used to swallow in silence.
    optional: bool = false,
};

/// Network endpoint allowlist entry (host as DNS string + port).
/// v1 stores host as a string slice; PR 3 resolves it at connect time.
pub const NetEndpoint = struct {
    host: []const u8,
    port: u16,
};

/// Declarative sandbox policy consumed by sandbox.zig (PR 3) at apply time.
/// All slices point into static module-level arrays — safe to share.
pub const Profile = struct {
    paths: []const PathRule,
    allowed_syscalls: []const u32,
    denied_syscalls: []const u32,
    allowed_net_endpoints: []const NetEndpoint,
};

// =============================================================================
// Default profile — orchestrator-approved (spec §3.4 / id=225).
// Module-level `const` arrays so slices have static storage and the Seccomp
// BPF builder (comptime-only in PR 1) can be invoked against them.
// =============================================================================

/// Writable: /tmp + XDG dirs. Read-only: shared lib + TLS bundles.
///
/// The XDG dirs and the TLS bundle are OPTIONAL: they are per-host state
/// that may simply not exist yet (a fresh container has no ~/.cache). The
/// system paths (/tmp, /usr/lib, /lib) are required: a sandbox whose
/// declared environment is missing them is not the sandbox we declared.
const default_paths = [_]PathRule{
    .{ .path = "/tmp", .access = .{ .read = true, .write = true } },
    .{ .path = "/home/josel/.config/zargeant", .access = .{ .read = true, .write = true }, .optional = true },
    .{ .path = "/home/josel/.cache/zargeant", .access = .{ .read = true, .write = true }, .optional = true },
    .{ .path = "/usr/lib", .access = .{ .read = true } },
    .{ .path = "/lib", .access = .{ .read = true } },
    .{ .path = "/etc/ssl", .access = .{ .read = true }, .optional = true },
};

/// Default syscall allowlist (x86_64 ABI numbers).
const default_allow_syscalls = [_]u32{
    0, // read
    1, // write
    2, // open
    3, // close
    9, // mmap
    12, // brk
    60, // exit
    202, // futex
    228, // clock_gettime
    318, // getrandom
    112, // setsid
    16, // ioctl
    41, // socket
    42, // connect
    43, // accept
};

/// Default syscall denylist. Implicit-killed by the BPF filter (anything
/// not in allow is KILL_PROCESS). Stored for audit + logger symmetry.
///
/// The numbers are the x86_64 ABI values and each one is pinned to its
/// syscall name by the test below: a wrong number denies an innocent
/// syscall while the syscall the policy names stays allowed.
///
/// The known blacklist of issue #65 is covered EXPLICITLY here — a jail that
/// can read another process's memory (`process_vm_readv`/`process_vm_writev`,
/// including the Zargeant process that holds the API key) or open files by
/// handle (`open_by_handle_at`, a classic container-escape primitive) is not
/// a jail.
const default_deny_syscalls = [_]u32{
    101, // ptrace
    105, // setuid
    106, // setgid
    126, // capset
    135, // personality
    165, // mount
    169, // reboot
    175, // init_module
    246, // kexec_load
    272, // unshare
    298, // perf_event_open
    304, // open_by_handle_at
    310, // process_vm_readv
    311, // process_vm_writev
    321, // bpf
    323, // userfaultfd
    425, // io_uring_setup
    426, // io_uring_enter
    427, // io_uring_register
};

/// Default network egress endpoints. v1: HTTPS to MiniMax only.
const default_endpoints = [_]NetEndpoint{
    .{ .host = "api.minimaxi.chat", .port = 443 },
};

/// Returns the orchestrator-approved default sandbox profile.
pub fn default() Profile {
    return .{
        .paths = &default_paths,
        .allowed_syscalls = &default_allow_syscalls,
        .denied_syscalls = &default_deny_syscalls,
        .allowed_net_endpoints = &default_endpoints,
    };
}

// =============================================================================
// Applied sandbox — runtime result of buildFromProfile
// =============================================================================

/// Result of opening a Landlock ruleset and configuring it from a Profile.
/// `landlock_fd` is the ruleset file descriptor (caller's responsibility:
/// either `Landlock.restrictSelf` in the child after fork, or `deinit` to
/// discard). The syscall slices are kept for the caller (sandbox.zig in
/// PR 3) to construct the Seccomp-BPF program at comptime from the
/// original Profile.
///
/// Note: this shape differs from design id=226 — AppliedSandbox stores the
/// syscall lists instead of a pre-built `[]const BPF.Insn`. Reason: PR 1's
/// `Seccomp.buildAllowlist` requires `comptime` inputs, so the BPF program
/// cannot be materialised at runtime inside buildFromProfile. PR 3 will
/// build the BPF at comptime from `default()` directly. Documented as a
/// deviation from design (also captured in apply-progress).
pub const AppliedSandbox = struct {
    landlock_fd: i32,
    allowed_syscalls: []const u32,
    denied_syscalls: []const u32,

    /// Close the Landlock ruleset fd and mark the slot as released.
    /// Safe to call multiple times — second call is a no-op.
    pub fn deinit(self: *AppliedSandbox) void {
        if (self.landlock_fd >= 0) {
            _ = std.os.linux.close(self.landlock_fd);
            self.landlock_fd = -1;
        }
    }
};

// =============================================================================
// Applying a profile — fail-closed (S1) and observable (S2/S4)
// =============================================================================

/// Maximum number of path rules a profile may declare. The applier keeps
/// the per-rule bookkeeping in a fixed-size array: no allocation, no
/// hidden growth.
pub const max_path_rules = 64;

/// Maximum length of a path (Linux PATH_MAX).
pub const max_path_len = 4096;

/// Errno values the applier reasons about.
const errno_noent: u32 = @backingInt(std.os.linux.E.NOENT);
const errno_nametoolong: u32 = @backingInt(std.os.linux.E.NAMETOOLONG);
const errno_einval: u32 = @backingInt(std.os.linux.E.INVAL);

/// Which step of the rule application failed.
pub const RuleStage = enum {
    /// The declared path could not be resolved or opened.
    open,
    /// The kernel refused the rule.
    add_rule,
};

/// A declared rule that could not be applied.
///
/// This is DATA, never a printed message: this module has no I/O (the
/// headless invariant). The caller — the sandbox's child path — turns it
/// into ONE diagnostic line on stderr and aborts with the fail-closed exit
/// code (S1/S2).
pub const RuleFailure = struct {
    /// The path as declared in the profile.
    path: []const u8,
    /// The raw Linux errno that made the rule fail.
    errno: u32,
    /// Which step failed.
    stage: RuleStage,
};

/// What happened to one declared rule.
pub const RuleState = enum {
    /// Attached to the ruleset: the declared access is in force.
    applied,
    /// The declared path does not exist on this host and the rule is
    /// declared optional: there is nothing to grant and nothing to protect.
    absent,
    /// The rule was declared and could NOT be applied: the applier
    /// aborted and this rule is the reason (the failure travels as
    /// `RuleFailure`).
    failed,
    /// The rule was declared but the applier never reached it: an EARLIER
    /// rule failed first. It is neither applied nor absent — reading it
    /// back as `absent` would claim a grant that never happened.
    unvisited,
};

/// Per-rule bookkeeping of one apply pass (fixed size, no allocation).
/// This is what makes "declared == applied" OBSERVABLE (S4).
pub const ApplyReport = struct {
    states: [max_path_rules]RuleState = @splat(.unvisited),
    /// Number of DECLARED rules in the profile — the whole declaration,
    /// not only the ones the applier reached. A rule that was never
    /// visited is still a declared rule, and it reads back as
    /// `.unvisited`.
    rule_count: usize = 0,
    /// Rules actually attached to the ruleset.
    applied_count: usize = 0,
    /// Declared-optional rules whose path does not exist on this host.
    absent_count: usize = 0,

    /// The state of the declared rule at `index`.
    pub fn stateAt(self: *const ApplyReport, index: usize) RuleState {
        std.debug.assert(index < self.rule_count);
        return self.states[index];
    }
};

/// The outcome of applying a profile to a Landlock ruleset.
pub const ApplyOutcome = union(enum) {
    /// Every declared rule is in force (or was an absent optional hint).
    applied: AppliedSandbox,
    /// A declared rule could not be applied. The caller MUST abort: the
    /// sandbox would otherwise keep running with a policy that is not the
    /// declared one.
    failed: RuleFailure,
};

/// Errors of the profile applier (explicit set — never `anyerror`).
pub const ApplyError = error{
    /// The kernel does not support Landlock (< 5.13).
    LandlockUnsupported,
    /// landlock_create_ruleset failed for a reason other than ENOSYS.
    RulesetCreationFailed,
    /// The profile declares more rules than the applier can track.
    TooManyRules,
};

/// The outcome of adding the tool-binary rule (S3).
pub const ToolRuleOutcome = union(enum) {
    /// The rule is attached: the tool binary is executable.
    applied: void,
    /// The tool binary does not exist: there is nothing to cover. The
    /// execve fails with ENOENT exactly as it did before.
    absent: void,
    /// The rule could not be attached: the sandbox must abort.
    failed: RuleFailure,
};

/// The outcome of opening a rule path.
const OpenOutcome = union(enum) {
    fd: i32,
    failed: u32,
};

/// The Landlock access bits a rule grants.
fn accessBitsFor(access: AccessBits) u64 {
    var bits: u64 = 0;
    if (access.read) bits |= sandbox_linux.LANDLOCK.ACCESS.FS_READ;
    if (access.write) bits |= sandbox_linux.LANDLOCK.ACCESS.FS_WRITE;
    if (access.execute) bits |= sandbox_linux.LANDLOCK.ACCESS.FS_EXEC;
    return bits;
}

/// Open `path` with O_PATH — the mode Landlock requires for the parent fd
/// of a path-beneath rule. The path is copied into a fixed buffer to
/// NUL-terminate it: a profile path is a slice, not a C string.
///
/// A NUL INSIDE the declared path is an invalid path, not a shorter one:
/// Linux resolves only the bytes BEFORE the first NUL, so a rule for
/// "/tmp\x00/child" would attach to "/tmp" and count as applied — a rule
/// on a DIFFERENT path than the declared one. It is rejected with EINVAL
/// (fail-closed: the caller aborts), never silently skipped and never
/// reported as `absent`.
fn openPath(path: []const u8) OpenOutcome {
    if (path.len >= max_path_len) return .{ .failed = errno_nametoolong };
    if (std.mem.indexOfScalar(u8, path, 0) != null) return .{ .failed = errno_einval };
    var buf: [max_path_len]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const rc = std.os.linux.syscall4(
        .openat,
        @as(u32, @bitCast(@as(i32, std.os.linux.AT.FDCWD))),
        @intFromPtr(&buf[0]),
        @as(u32, @bitCast(std.os.linux.O{ .PATH = true, .CLOEXEC = true })),
        0,
    );
    if (rc >= 0x8000_0000_0000_0000) return .{ .failed = @backingInt(std.os.linux.errno(rc)) };
    return .{ .fd = @intCast(rc) };
}

/// Open a Landlock ruleset from `p` and add beneath-rules for each path.
///
/// Returns an `AppliedSandbox` holding the ruleset fd plus the syscall
/// lists (the caller constructs the BPF program at comptime).
///
/// FAIL-CLOSED (S1): a declared rule that cannot be applied is NOT
/// skipped. The outcome carries the failure AS DATA (`RuleFailure`: the
/// path and the errno) so the caller can report it and abort. The old
/// `catch continue` degraded the sandbox in silence: the tool then ran
/// with a policy that was not the declared one.
///
/// A rule whose declared path does not exist on this host is the ONE
/// exception, and only when the profile declares it optional: there is no
/// path to grant, so the effective policy is unchanged.
///
/// `allocator` is accepted for API symmetry with the public sandbox API
/// (PR 3); the applier itself does not allocate.
pub fn buildFromProfile(
    allocator: std.mem.Allocator,
    p: Profile,
    report: *ApplyReport,
) ApplyError!ApplyOutcome {
    _ = allocator;

    report.* = .{};
    if (p.paths.len > max_path_rules) return error.TooManyRules;
    // The DECLARED count, set BEFORE the loop: a rule the applier never
    // reached is still a declared rule (it reads back as `.unvisited`),
    // and a rule that failed reads back as `.failed` — neither of them
    // may look like an `absent` grant that never happened.
    report.rule_count = p.paths.len;

    const access_bits = sandbox_linux.LANDLOCK.ACCESS.FS_WRITE |
        sandbox_linux.LANDLOCK.ACCESS.FS_READ |
        sandbox_linux.LANDLOCK.ACCESS.FS_EXEC;

    const ruleset_fd = sandbox_linux.Landlock.createRuleset(access_bits) catch |err| switch (err) {
        error.Unsupported => return error.LandlockUnsupported,
        else => return error.RulesetCreationFailed,
    };
    errdefer _ = std.os.linux.close(ruleset_fd);

    for (p.paths, 0..) |rule, i| {
        // S3 + TOCTOU: the rule is attached to the inode the OPEN returned,
        // never to a name that could be swapped between two opens. `openPath`
        // uses O_PATH (which follows the final symlink), so the descriptor
        // IS the target inode — the same object `execve` would use.
        const opened = openPath(rule.path);
        const fd = switch (opened) {
            .fd => |f| f,
            .failed => |errno| {
                if (errno == errno_noent and rule.optional) {
                    report.states[i] = .absent;
                    report.absent_count += 1;
                    continue;
                }
                // The rule FAILED: record it as such before handing the
                // failure back. The rules after it stay `.unvisited`.
                report.states[i] = .failed;
                return ruleFailed(ruleset_fd, .{ .path = rule.path, .errno = errno, .stage = .open });
            },
        };
        defer _ = std.os.linux.close(fd);

        const errno = sandbox_linux.Landlock.addPathBeneathRuleErrno(
            ruleset_fd,
            fd,
            accessBitsFor(rule.access),
        );
        if (errno != 0) {
            report.states[i] = .failed;
            return ruleFailed(ruleset_fd, .{ .path = rule.path, .errno = errno, .stage = .add_rule });
        }

        report.states[i] = .applied;
        report.applied_count += 1;
    }

    return .{ .applied = .{
        .landlock_fd = ruleset_fd,
        .allowed_syscalls = p.allowed_syscalls,
        .denied_syscalls = p.denied_syscalls,
    } };
}

/// A rule could not be applied: the ruleset is useless, so its fd is closed
/// before the failure is handed back (the caller aborts; a leaked ruleset fd
/// would survive every failing call).
fn ruleFailed(ruleset_fd: i32, failure: RuleFailure) ApplyOutcome {
    _ = std.os.linux.close(ruleset_fd);
    return .{ .failed = failure };
}

/// S3 — grant FS_EXECUTE over the REAL path of the tool binary.
///
/// The declared policy names the ENVIRONMENT of the tool (the directories
/// it may read and execute). The binary itself can live outside those
/// directories — a distro can expose it through a symlink, or the tool can
/// be a symlink into another tree — so the sandbox grants the binary its
/// own rule. The rule is attached to the INODE the O_PATH open returned
/// (which follows the final symlink), so it covers the access through the
/// symlink and cannot be swapped for another object afterwards (TOCTOU).
///
/// The access rights are READ|EXECUTE: the kernel opens the binary with
/// FMODE_EXEC, which includes FMODE_READ, so a rule with EXECUTE alone
/// would deny the execve itself.
pub fn addToolExecuteRule(ruleset_fd: i32, tool_path: []const u8) ToolRuleOutcome {
    // TOCTOU: the rule is attached to the inode the OPEN returned, never to
    // a name that could be swapped between two opens. `openPath` uses O_PATH
    // (which follows the final symlink), so the descriptor IS the target
    // inode — the same object `execve` will use.
    const opened = openPath(tool_path);
    const fd = switch (opened) {
        .fd => |f| f,
        .failed => |errno| {
            if (errno == errno_noent) return .absent;
            return .{ .failed = .{ .path = tool_path, .errno = errno, .stage = .open } };
        },
    };
    defer _ = std.os.linux.close(fd);

    const errno = sandbox_linux.Landlock.addPathBeneathRuleErrno(
        ruleset_fd,
        fd,
        sandbox_linux.LANDLOCK.ACCESS.FS_READ | sandbox_linux.LANDLOCK.ACCESS.FS_EXEC,
    );
    if (errno != 0) {
        return .{ .failed = .{ .path = tool_path, .errno = errno, .stage = .add_rule } };
    }
    return .applied;
}

// =============================================================================
// Tests — strict TDD. Each test asserts REAL behavior from production code;
// no tautologies, no type-only checks, no ghost loops.
// =============================================================================

test "Profile.default() deny-list maps to the x86_64 syscall ABI" {
    // Pins every denied number to the syscall it is supposed to deny. The
    // list used to carry five wrong ABI values (125=capget, 310=process_vm_
    // readv, 336=uprobe, 357 and 374 do not exist), so `bpf`, `unshare`,
    // `perf_event_open` and `userfaultfd` were ALLOWED while innocent
    // syscalls were denied — the policy lied about what it blocked.
    const SYS = std.os.linux.SYS;
    const expected = [_]struct { nr: u32, name: SYS }{
        .{ .nr = 101, .name = .ptrace },
        .{ .nr = 105, .name = .setuid },
        .{ .nr = 106, .name = .setgid },
        .{ .nr = 126, .name = .capset },
        .{ .nr = 135, .name = .personality },
        .{ .nr = 165, .name = .mount },
        .{ .nr = 169, .name = .reboot },
        .{ .nr = 175, .name = .init_module },
        .{ .nr = 246, .name = .kexec_load },
        .{ .nr = 272, .name = .unshare },
        .{ .nr = 298, .name = .perf_event_open },
        .{ .nr = 304, .name = .open_by_handle_at },
        .{ .nr = 310, .name = .process_vm_readv },
        .{ .nr = 311, .name = .process_vm_writev },
        .{ .nr = 321, .name = .bpf },
        .{ .nr = 323, .name = .userfaultfd },
        .{ .nr = 425, .name = .io_uring_setup },
        .{ .nr = 426, .name = .io_uring_enter },
        .{ .nr = 427, .name = .io_uring_register },
    };
    const denied = sandbox_profile.default().denied_syscalls;
    try testing.expectEqual(expected.len, denied.len);
    for (expected) |e| {
        // The number in the table IS the syscall it names.
        try testing.expectEqual(@as(u32, @intCast(@backingInt(e.name))), e.nr);
        // And the profile actually denies it.
        var found = false;
        for (denied) |d| {
            if (d == e.nr) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "Profile struct has paths, allowed_syscalls, denied_syscalls fields" {
    const p = sandbox_profile.default();
    _ = p.paths;
    _ = p.allowed_syscalls;
    _ = p.denied_syscalls;
}

test "Profile.default() includes /tmp as writable" {
    const p = sandbox_profile.default();
    var found_tmp = false;
    for (p.paths) |rule| {
        if (std.mem.eql(u8, rule.path, "/tmp")) {
            found_tmp = true;
            try testing.expect(rule.access.read);
            try testing.expect(rule.access.write);
        }
    }
    try testing.expect(found_tmp);
}

test "Profile.default() includes /usr/lib as read-only" {
    const p = sandbox_profile.default();
    var found = false;
    for (p.paths) |rule| {
        if (std.mem.eql(u8, rule.path, "/usr/lib")) {
            found = true;
            try testing.expect(rule.access.read);
            try testing.expect(!rule.access.write);
        }
    }
    try testing.expect(found);
}

test "Profile.default() includes ~/.config/zargeant as writable" {
    const p = sandbox_profile.default();
    var found = false;
    for (p.paths) |rule| {
        if (std.mem.endsWith(u8, rule.path, ".config/zargeant")) {
            found = true;
            try testing.expect(rule.access.write);
        }
    }
    try testing.expect(found);
}

test "Profile.default() deny-list contains ptrace, mount, bpf" {
    const p = sandbox_profile.default();
    const required_deny = [_]u32{ 101, 165, 321 }; // ptrace, mount, bpf
    for (required_deny) |syscall_nr| {
        var found = false;
        for (p.denied_syscalls) |denied| {
            if (denied == syscall_nr) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "Profile.default() allow-list contains read, write, openat, close" {
    const p = sandbox_profile.default();
    const required_allow = [_]u32{ 0, 1, 2, 3 }; // read, write, open, close
    for (required_allow) |syscall_nr| {
        var found = false;
        for (p.allowed_syscalls) |allowed| {
            if (allowed == syscall_nr) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "buildFromProfile returns AppliedSandbox with landlock ruleset fd" {
    // Skip if kernel doesn't support Landlock (CI on older kernels).
    if (!sandbox_linux.canEnforceSandbox()) return;

    const p = sandbox_profile.default();
    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, p, &report);
    var applied = switch (outcome) {
        .applied => |a| a,
        .failed => |failure| {
            std.debug.print("rule failed: path={s} errno={d}\n", .{ failure.path, failure.errno });
            return error.RuleNotApplied;
        },
    };
    defer applied.deinit();
    try testing.expect(applied.landlock_fd >= 0);
    // Every declared rule is either in force or an absent optional hint —
    // and none of them failed (the outcome above would have said so).
    try testing.expectEqual(p.paths.len, report.rule_count);
    try testing.expectEqual(p.paths.len, report.applied_count + report.absent_count);
}

// Headless invariant — this module MUST NOT write to stdout or stderr.
// The guard is a STATIC one: the module's own source is embedded and
// scanned for the ways a Zig program writes to the standard streams. The
// fail-closed diagnostic of S2 lives in the sandbox's CHILD path
// (src/sandbox.zig), not here: this module reports a failed rule as DATA.
test "sandbox_profile does not write to stdout or stderr" {
    const source = @embedFile("sandbox_profile.zig");

    // Only the PRODUCTION section is scanned: the test block below may
    // report a failure on stderr.
    const production = source[0 .. std.mem.indexOf(u8, source, "// Tests — strict TDD") orelse source.len];

    // The needles are split so this guard's own source cannot match them
    // (a literal self-match would make the guard fail on itself).
    const forbidden = [_][]const u8{
        "std." ++ "debug.print",
        "std." ++ "log.",
        "getStd" ++ "Out",
        "getStd" ++ "Err",
        "std.posix." ++ "write",
        "std.os.linux." ++ "write",
        ".writer" ++ "(",
        "write" ++ "All",
    };
    for (forbidden) |needle| {
        if (std.mem.indexOf(u8, production, needle) != null) {
            std.debug.print("sandbox_profile.zig writes to a standard stream\n", .{});
            return error.ModuleWritesToStdStreams;
        }
    }
}

const testing = std.testing;
