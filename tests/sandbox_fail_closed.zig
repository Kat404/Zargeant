// tests/sandbox_fail_closed.zig — fail-closed guards for the Landlock sandbox.
//
// Spec: odd/tasks/sandbox-landlock-fail-closed.md (T-1, T-2, T-3).
//
// Specs covered by this file:
//   S1 — a declared rule that cannot be applied ABORTS the child with exit
//        code 125. The sandbox never continues with a policy that is not the
//        declared one (no silent `catch continue`).
//   S2 — the diagnostic names the failed rule AND its errno, in ONE line on
//        stderr (fd 2); the profile module itself writes nothing.
//   S3 — FS_EXECUTE covers the REAL path of the tool binary: a tool reached
//        through a symlinked directory still executes.
//   S4 — the applied policy IS the declared policy: a binary the policy does
//        not authorize cannot be executed, and a declared rule that does not
//        get applied is detected instead of being skipped in silence.
//   S5 — the child that aborts because of a rule never executes the tool.
//
// The `sandbox` import is wired into the build system by the parent (T-4).
// It may point at src/sandbox.zig directly or at the root.zig re-export, so
// the namespace is resolved defensively.
//
// BUILD WIRING (T-4): the test step must provide an import named `sandbox`:
//
//     const m = b.createModule(.{
//         .root_source_file = b.path("tests/sandbox_fail_closed.zig"),
//         .imports = &.{.{ .name = "sandbox", .module = lib_mod }},
//     });
//
// Standalone (no build.zig change needed):
//
//     zig test --dep sandbox -Mroot=tests/sandbox_fail_closed.zig \
//         -Msandbox=src/sandbox.zig

const std = @import("std");
const sandbox_import = @import("sandbox");

const sandbox = if (@hasDecl(sandbox_import, "Sandbox")) sandbox_import else sandbox_import.sandbox;
const sandbox_profile = sandbox.sandbox_profile;

const testing = std.testing;

/// Exit code reserved for "a declared Landlock rule could not be applied".
/// Full map: 1 = buildFromProfile legacy · 123 = seccomp · 124 =
/// landlock_restrict_self · 125 = rule not applied · 126 = NNP · 127 = execve.
const exit_rule_not_applied: u8 = 125;

/// Marker the child writes on stderr when a rule cannot be applied. The
/// profile module must NEVER write it (it is a module without I/O).
const diagnostic_marker = "landlock rule not applied";

// =============================================================================
// Scratch helpers — the tests build their fixtures under the system temp
// dir (never inside the worktree) and remove them on teardown.
// =============================================================================

/// A path held in a fixed buffer, usable both as a Zig slice (the profile
/// rules) and as a C string (the syscalls).
const CPath = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    /// Format the path into the buffer and return the slice (no NUL).
    fn format(self: *CPath, comptime fmt: []const u8, args: anytype) []const u8 {
        const s = std.fmt.bufPrint(&self.buf, fmt, args) catch unreachable;
        std.debug.assert(s.len < self.buf.len - 1);
        self.len = s.len;
        self.buf[s.len] = 0;
        return s;
    }

    /// The NUL-terminated pointer for the syscalls.
    fn cstr(self: *const CPath) [*:0]const u8 {
        return @as([*:0]const u8, @ptrCast(self.buf[0 .. self.len + 1].ptr));
    }
};

/// A scratch tree under /tmp, removed on teardown.
const Scratch = struct {
    root: CPath = .{},

    /// Create a fresh, unique scratch directory under /tmp.
    fn create(self: *Scratch) !void {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        _ = self.root.format(
            "/tmp/zargeant-sandbox-fail-closed-{d}-{d}-{d}",
            .{ std.os.linux.getpid(), ts.sec, ts.nsec },
        );
        if (std.os.linux.mkdir(self.root.cstr(), 0o755) != 0) return error.ScratchCreateFailed;
    }

    /// Remove the scratch tree (the test must not leak state outside the
    /// worktree).
    fn destroy(self: *Scratch) void {
        std.Io.Dir.cwd().deleteTree(testing.io, self.root.buf[0..self.root.len]) catch {};
    }
};

/// mkdir(2).
fn makeDir(path: [*:0]const u8) !void {
    if (std.os.linux.mkdir(path, 0o755) != 0) return error.MkdirFailed;
}

/// symlink(2) — `link_path` points at `target`.
fn makeSymLink(target: [*:0]const u8, link_path: [*:0]const u8) !void {
    if (std.os.linux.symlink(target, link_path) != 0) return error.SymLinkFailed;
}

/// chmod(2).
fn setMode(path: [*:0]const u8, mode: u32) !void {
    if (std.os.linux.chmod(path, mode) != 0) return error.ChmodFailed;
}

/// Write a regular file with the given contents.
fn writeFile(path: [*:0]const u8, data: []const u8) !void {
    const raw_fd = std.os.linux.open(
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o644,
    );
    if (raw_fd >= 0x8000_0000_0000_0000) return error.WriteFailed;
    const fd: i32 = @intCast(raw_fd);
    defer _ = std.os.linux.close(fd);
    var written: usize = 0;
    while (written < data.len) {
        const rc = std.os.linux.write(fd, data[written..].ptr, data.len - written);
        if (rc == 0) return error.WriteFailed;
        written += rc;
    }
}

/// Copy an executable into the scratch tree (used as the "tool" binary).
fn copyExecutable(src: [*:0]const u8, dst: [*:0]const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        std.mem.span(src),
        testing.allocator,
        .limited(8 * 1024 * 1024),
    );
    defer testing.allocator.free(bytes);
    try writeFile(dst, bytes);
    try setMode(dst, 0o755);
}

/// Read everything a child wrote to `fd` until EOF.
fn readToEnd(fd: i32, buf: []u8) usize {
    var total: usize = 0;
    while (total < buf.len) {
        const rc = std.os.linux.read(fd, buf[total..].ptr, buf.len - total);
        if (rc == 0) break; // EOF
        if (rc >= 0x8000_0000_0000_0000) {
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            break;
        }
        total += rc;
    }
    return total;
}

/// Read a whole file into `buf` (used to read back the child's stderr).
fn readFileInto(path: [*:0]const u8, buf: []u8) usize {
    const raw_fd = std.os.linux.open(
        path,
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
        0,
    );
    if (raw_fd >= 0x8000_0000_0000_0000) return 0;
    const fd: i32 = @intCast(raw_fd);
    defer _ = std.os.linux.close(fd);
    return readToEnd(fd, buf);
}

/// Open (create + truncate) a capture file and return its fd.
fn openCapture(path: [*:0]const u8) !i32 {
    const raw_fd = std.os.linux.open(
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o644,
    );
    if (raw_fd >= 0x8000_0000_0000_0000) return error.CaptureOpenFailed;
    return @intCast(raw_fd);
}

/// The base rules every test shares: the system binaries AND the ELF
/// interpreter must be executable, otherwise the tool cannot start and the
/// test would measure the wrong thing.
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

/// A profile built from the given rules.
fn profileOf(rules: []const sandbox_profile.PathRule) sandbox_profile.Profile {
    return .{
        .paths = rules,
        .allowed_syscalls = &[_]u32{},
        .denied_syscalls = &[_]u32{},
        .allowed_net_endpoints = &[_]sandbox_profile.NetEndpoint{},
    };
}

// =============================================================================
// T-1 (S1, S2, S5) — a rule that cannot be applied aborts the child.
// =============================================================================

test "T-1: a rule that cannot be applied aborts the child with 125 and one diagnostic line" {
    // Landlock must EXIST for the ruleset to be created at all: the gate is
    // the ability to create a ruleset, NOT the kernel version (a container
    // can run a 5.13+ kernel and still refuse landlock_create_ruleset).
    // The seccomp filter is NOT required: the rule failure happens before
    // it.
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var real = CPath{};
    var broken = CPath{};
    const broken_rule = broken.format("{s}/real/child", .{scratch.root.buf[0..scratch.root.len]});

    // "real" is a REGULAR FILE: opening "real/child" fails with ENOTDIR.
    // The rule is not an optional hint — it is a declared rule that cannot
    // be applied, which is exactly what must abort the sandbox.
    _ = real.format("{s}/real", .{scratch.root.buf[0..scratch.root.len]});
    try writeFile(real.cstr(), "not a directory");

    var rules: [8]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
    rules[7] = .{ .path = broken_rule, .access = .{ .read = true } };

    const profile = profileOf(&rules);

    // The child inherits stderr (fd 2); point it at a file in the scratch
    // tree so the diagnostic can be read back. A FILE (not a pipe) keeps the
    // test runner's own stderr intact: the runner writes its report after
    // this test returns, and it must reach the terminal.
    var stderr_file = CPath{};
    _ = stderr_file.format("{s}/stderr.txt", .{scratch.root.buf[0..scratch.root.len]});
    const raw_stderr_fd = std.os.linux.open(
        stderr_file.cstr(),
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o644,
    );
    if (raw_stderr_fd >= 0x8000_0000_0000_0000) return error.StderrCaptureFailed;
    const stderr_fd: i32 = @intCast(raw_stderr_fd);
    defer _ = std.os.linux.close(stderr_fd);
    const saved_stderr: i32 = @intCast(std.os.linux.dup(2));
    // dup2(2) returns the NEW descriptor on success (2), not 0.
    const dup_rc = std.os.linux.dup2(stderr_fd, 2);
    if (dup_rc >= 0x8000_0000_0000_0000) return error.StderrRedirectFailed;
    defer {
        _ = std.os.linux.dup2(saved_stderr, 2);
        _ = std.os.linux.close(saved_stderr);
    }

    const argv = [_][]const u8{ "/bin/echo", "TOOL_RAN" };
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profile,
        &argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();

    // Read back what the child wrote to stderr.
    var stderr_buf: [1024]u8 = undefined;
    const stderr_len = readFileInto(stderr_file.cstr(), &stderr_buf);

    var stdout_buf: [256]u8 = undefined;
    const stdout_len = readToEnd(sub.stdout_fd, &stdout_buf);

    // S1: the child aborted with the reserved code instead of running the tool.
    try testing.expect(std.os.linux.W.IFEXITED(status));
    try testing.expectEqual(exit_rule_not_applied, std.os.linux.W.EXITSTATUS(status));

    // S5: the tool never ran.
    try testing.expectEqual(@as(usize, 0), stdout_len);

    // S2: ONE diagnostic line naming the rule and the errno.
    const stderr = stderr_buf[0..stderr_len];
    try testing.expect(std.mem.indexOf(u8, stderr, diagnostic_marker) != null);
    try testing.expect(std.mem.indexOf(u8, stderr, broken_rule) != null);
    try testing.expect(std.mem.indexOf(u8, stderr, "errno=20") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, stderr, "\n"));
}

// =============================================================================
// T-2 (S3) — FS_EXECUTE covers the real path of the tool binary.
// =============================================================================

test "T-2: the tool binary is executable through a symlinked directory" {
    // The tool must RUN to completion, so the child needs BOTH filters
    // (Landlock + a working seccomp install): without seccomp the child
    // aborts with 123 and the test would measure the environment.
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var real = CPath{};
    var link = CPath{};
    var out = CPath{};
    var tool = CPath{};
    var real_tool = CPath{};
    var argv0 = CPath{};
    const link_dir = link.format("{s}/link", .{scratch.root.buf[0..scratch.root.len]});
    // The basename matters: on BusyBox images the executable picks the
    // applet from the basename of argv[0], so a fixture named "tool" would
    // exit 127 with "applet not found" instead of running.
    _ = real_tool.format("{s}/real/true", .{scratch.root.buf[0..scratch.root.len]});
    // argv[0] goes through the DIRECTORY symlink (link -> real) AND the
    // executable symlink (real/true -> ../out/true): one launch, both
    // resolutions. Passing real/true would never traverse the directory
    // symlink at all.
    const argv0_path = argv0.format("{s}/true", .{link_dir});

    // The DECLARED directory is a symlink to the real one, and the binary
    // under it is a symlink to a binary that lives OUTSIDE the declared
    // tree — the layout a distro can expose.
    _ = real.format("{s}/real", .{scratch.root.buf[0..scratch.root.len]});
    _ = out.format("{s}/out", .{scratch.root.buf[0..scratch.root.len]});
    _ = tool.format("{s}/out/true", .{scratch.root.buf[0..scratch.root.len]});
    try makeDir(real.cstr());
    try makeDir(out.cstr());
    try makeSymLink(real.cstr(), link.cstr());
    try copyExecutable("/bin/true", tool.cstr());
    try makeSymLink("../out/true", real_tool.cstr());

    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = link_dir, .access = .{ .read = true, .execute = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    const profile = profileOf(&rules);

    const argv = [_][]const u8{argv0_path};
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profile,
        &argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();

    // The tool ran inside the sandbox (exit 0), reached through the symlinked
    // directory: the EXECUTE coverage follows the REAL path.
    try testing.expect(std.os.linux.W.IFEXITED(status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
}

// =============================================================================
// T-3 (S4) — the applied policy is the declared policy.
// =============================================================================

test "T-3: the sandbox cannot execute a binary the declared policy does not authorize" {
    // The shell must RUN, so the child needs both filters.
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var other = CPath{};
    var tool = CPath{};
    var cmd = CPath{};
    const other_tool = tool.format("{s}/other/true", .{scratch.root.buf[0..scratch.root.len]});
    _ = other.format("{s}/other", .{scratch.root.buf[0..scratch.root.len]});
    try makeDir(other.cstr());
    try copyExecutable("/bin/true", tool.cstr());

    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    const root = scratch.root.buf[0..scratch.root.len];

    // Control: the shell CAN exec a binary the declared policy allows
    // (baseRules grants /bin and /usr/bin for execute). Without this control
    // the assertion below would also pass when the sandbox never started.
    const control_cmd = cmd.format("exec /bin/true", .{});
    const control_argv = [_][]const u8{ "/bin/sh", "-c", control_cmd };
    var control_err = VPath{};
    _ = control_err.format("{s}/t3-control.err", .{root});
    const control = try spawnObserved(&rules, &control_argv, &control_err);
    try testing.expect(std.os.linux.W.IFEXITED(control.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(control.status));

    // The binary is NOT in the declared policy: the exec must be refused.
    var cmd2 = CPath{};
    var err_file = VPath{};
    _ = err_file.format("{s}/t3.err", .{root});
    const shell_cmd = cmd2.format("exec {s}", .{other_tool});
    const argv = [_][]const u8{ "/bin/sh", "-c", shell_cmd };
    const obs = try spawnObserved(&rules, &argv, &err_file);

    var ebuf: [1024]u8 = undefined;
    const elen = readFileInto(err_file.cstr(), &ebuf);
    const estderr = ebuf[0..elen];

    // The shell RAN and reached the exec attempt: its own message is on
    // stderr. A sandbox that failed earlier (seccomp 123, landlock 124, NNP
    // 126) would print nothing here.
    try testing.expect(
        std.mem.indexOf(u8, estderr, "Permission denied") != null or
            std.mem.indexOf(u8, estderr, "not found") != null,
    );
    try testing.expect(std.os.linux.W.IFEXITED(obs.status));
    try testing.expect(std.os.linux.W.EXITSTATUS(obs.status) != 0);
}

test "T-3: a rule that does not get applied is reported as data, not skipped in silence" {
    // The applier only needs a ruleset (no seccomp).
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var real = CPath{};
    var broken = CPath{};
    const broken_rule = broken.format("{s}/real/child", .{scratch.root.buf[0..scratch.root.len]});
    _ = real.format("{s}/real", .{scratch.root.buf[0..scratch.root.len]});
    try writeFile(real.cstr(), "not a directory");

    var rules: [2]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    rules[1] = .{ .path = broken_rule, .access = .{ .read = true } };

    const profile = profileOf(&rules);

    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profile, &report);

    // The broken rule is DETECTED: the applier hands the failure back as
    // data (path + errno) instead of continuing with a weaker policy.
    switch (outcome) {
        .applied => return error.FailedRuleWasNotReported,
        .failed => |failure| {
            try testing.expectEqualStrings(broken_rule, failure.path);
            try testing.expectEqual(@as(u32, 20), failure.errno); // ENOTDIR
        },
    }
}

test "T-3: the applied policy is the declared policy (declared == applied)" {
    // The applier only needs a ruleset (no seccomp).
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var absent = CPath{};
    const absent_path = absent.format("{s}/not-here", .{scratch.root.buf[0..scratch.root.len]});

    var rules: [3]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    rules[1] = .{ .path = "/tmp", .access = .{ .read = true, .write = true } };
    // Optional: the path does not exist here, so the rule grants nothing
    // and the effective policy is unchanged — but it is REPORTED as absent.
    rules[2] = .{ .path = absent_path, .access = .{ .read = true }, .optional = true };

    const profile = profileOf(&rules);

    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profile, &report);
    switch (outcome) {
        .applied => |applied| {
            var ruleset = applied;
            defer ruleset.deinit();
            // Every declared rule is in force or an absent optional hint —
            // and the two add up to the declared count: nothing was
            // silently dropped.
            try testing.expectEqual(rules.len, report.rule_count);
            try testing.expectEqual(rules.len, report.applied_count + report.absent_count);
            try testing.expectEqual(sandbox_profile.RuleState.applied, report.stateAt(0));
            try testing.expectEqual(sandbox_profile.RuleState.applied, report.stateAt(1));
            try testing.expectEqual(sandbox_profile.RuleState.absent, report.stateAt(2));
            try testing.expectEqual(@as(usize, 1), report.absent_count);
            try testing.expectEqual(@as(usize, 2), report.applied_count);
        },
        .failed => |failure| {
            std.debug.print("unexpected rule failure: path={s} errno={d}\n", .{ failure.path, failure.errno });
            return error.UnexpectedRuleFailure;
        },
    }
}

test "T-3: the profile module reports a failed rule without writing to stdout or stderr" {
    // The module has no I/O (headless invariant): the diagnostic is written
    // by the sandbox's CHILD path, not by the profile applier. Capture both
    // standard streams around the call and assert the diagnostic marker
    // never shows up.
    // The applier only needs a ruleset (no seccomp).
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var real = CPath{};
    var broken = CPath{};
    _ = broken.format("{s}/real/child", .{scratch.root.buf[0..scratch.root.len]});
    _ = real.format("{s}/real", .{scratch.root.buf[0..scratch.root.len]});
    try writeFile(real.cstr(), "not a directory");

    var rules: [2]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    rules[1] = .{ .path = broken.buf[0..broken.len], .access = .{ .read = true } };
    const profile = profileOf(&rules);

    var stdout_path = CPath{};
    var stderr_path = CPath{};
    _ = stdout_path.format("{s}/stdout.txt", .{scratch.root.buf[0..scratch.root.len]});
    _ = stderr_path.format("{s}/stderr.txt", .{scratch.root.buf[0..scratch.root.len]});

    const stdout_fd = try openCapture(stdout_path.cstr());
    defer _ = std.os.linux.close(stdout_fd);
    const stderr_fd = try openCapture(stderr_path.cstr());
    defer _ = std.os.linux.close(stderr_fd);

    const saved_stdout: i32 = @intCast(std.os.linux.dup(1));
    const saved_stderr: i32 = @intCast(std.os.linux.dup(2));
    if (std.os.linux.dup2(stdout_fd, 1) >= 0x8000_0000_0000_0000) return error.RedirectFailed;
    if (std.os.linux.dup2(stderr_fd, 2) >= 0x8000_0000_0000_0000) return error.RedirectFailed;
    defer {
        _ = std.os.linux.dup2(saved_stdout, 1);
        _ = std.os.linux.dup2(saved_stderr, 2);
        _ = std.os.linux.close(saved_stdout);
        _ = std.os.linux.close(saved_stderr);
    }

    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profile, &report);
    switch (outcome) {
        .applied => |applied| {
            var ruleset = applied;
            ruleset.deinit();
        },
        .failed => {},
    }

    _ = std.os.linux.dup2(saved_stdout, 1);
    _ = std.os.linux.dup2(saved_stderr, 2);

    var stdout_buf: [512]u8 = undefined;
    const stdout_len = readFileInto(stdout_path.cstr(), &stdout_buf);
    var stderr_buf: [512]u8 = undefined;
    const stderr_len = readFileInto(stderr_path.cstr(), &stderr_buf);

    // The profile module writes NOTHING: not even an unrelated line. The
    // marker check would pass on any output that does not contain it.
    try testing.expectEqual(@as(usize, 0), stdout_len);
    try testing.expectEqual(@as(usize, 0), stderr_len);
}

test "T-3: the base rules cover the ELF loader of every distribution" {
    // The kernel opens the ELF interpreter with FMODE_EXEC, so a jail that
    // does not grant EXECUTE on the loader's tree cannot start ANY
    // dynamically-linked tool: the child dies with 127 before the tool
    // runs. The loader lives in a different place on every distribution
    // (/lib64 on a Debian-style host, /usr/lib on an Arch-style one), so
    // every candidate must be covered by a granted rule.
    const loaders = [_][]const u8{
        "/usr/lib/ld-linux-x86-64.so.2",
        "/lib64/ld-linux-x86-64.so.2",
        "/usr/lib64/ld-linux-x86-64.so.2",
        "/lib/ld-linux-x86_64.so.2",
        "/lib/ld-musl-x86_64.so.1",
    };
    for (loaders) |loader| {
        var covered = false;
        for (baseRules()) |rule| {
            if (!rule.access.execute) continue;
            if (!std.mem.startsWith(u8, loader, rule.path)) continue;
            // The rule's path must end on a path COMPONENT: "/lib" does not
            // cover "/lib64/...".
            if (loader.len == rule.path.len or loader[rule.path.len] == '/') covered = true;
        }
        try testing.expect(covered);
    }
}

test "T-3: a rule path with an embedded NUL is rejected, not silently truncated" {
    // The applier only needs a ruleset (no seccomp).
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    // The directory the path RESOLVES to when the kernel stops at the
    // first NUL: it EXISTS, so an applier that copies the whole slice
    // would attach the rule HERE and count it as applied.
    var truncated = CPath{};
    _ = truncated.format("{s}/v-nul", .{root});
    try makeDir(truncated.cstr());

    // The DECLARED path carries a NUL in the middle.
    var declared = VPath{};
    _ = declared.format("{s}/v-nul\x00/child", .{root});

    var rules: [2]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    rules[1] = .{ .path = declared.slice(), .access = .{ .read = true } };

    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profileOf(&rules), &report);
    switch (outcome) {
        .applied => return error.NulPathWasSilentlyTruncated,
        .failed => |failure| {
            // EINVAL: an invalid path, NOT an absent optional hint. The
            // rule was DECLARED and could not be applied — a silent skip
            // would be a fail-open, and `absent` would claim a grant that
            // never happened.
            try testing.expectEqual(@as(u32, 22), failure.errno); // EINVAL
            try testing.expectEqualStrings(declared.slice(), failure.path);
        },
    }
}

test "T-3: a failed rule reads back as failed, and an unvisited rule is not absent" {
    // The applier only needs a ruleset (no seccomp).
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    // rules[0] applies, rules[1] fails (ENOTDIR), rules[2] is never
    // reached: the applier stops at the first failure.
    var real = CPath{};
    _ = real.format("{s}/real", .{root});
    try writeFile(real.cstr(), "not a directory");
    var broken = CPath{};
    const broken_path = broken.format("{s}/real/child", .{root});

    var rules: [3]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    rules[1] = .{ .path = broken_path, .access = .{ .read = true } };
    rules[2] = .{ .path = "/tmp", .access = .{ .read = true } };

    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profileOf(&rules), &report);
    switch (outcome) {
        .applied => return error.FailedRuleWasNotReported,
        .failed => |failure| {
            try testing.expectEqualStrings(broken_path, failure.path);
            // The FAILED rule must not read back as `absent`: it was
            // declared and it could NOT be applied.
            try testing.expectEqual(sandbox_profile.RuleState.failed, report.stateAt(1));
            // The rule AFTER the failure was never visited: it must not
            // read back as `absent` either.
            try testing.expectEqual(sandbox_profile.RuleState.unvisited, report.stateAt(2));
            // Only the rule that really applied counts as applied, and
            // nothing was absent.
            try testing.expectEqual(@as(usize, 1), report.applied_count);
            try testing.expectEqual(@as(usize, 0), report.absent_count);
            // The DECLARED count is reported even though the applier
            // stopped early.
            try testing.expectEqual(rules.len, report.rule_count);
        },
    }
}

test "T-3: an argument that is not NUL-terminated still reaches execve intact" {
    // The tool must RUN, so the child needs both filters.
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    // argv[0] as the RUNTIME produces it: a token WITHOUT a sentinel
    // (parse_argv's allocator.dupe). The byte right after the token is
    // NOT NUL, so an execve that reads the slice as a C string would exec
    // "/bin/trueX" — a different path than the one the rule covers.
    var arg: [16]u8 = undefined;
    @memcpy(arg[0..9], "/bin/true");
    arg[9] = 'X';
    const argv = [_][]const u8{arg[0..9]};

    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profileOf(&rules),
        &argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();

    // The tool ran: the exec name was the DECLARED one.
    try testing.expect(std.os.linux.W.IFEXITED(status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
}

// =============================================================================
// Independent-verifier regression guards (S1..S5) — V-R1..V-R7.
//
// Each probe was reproduced against the baseline (7cca3f3) and against the
// branch tip before being written here; they are the verifier's own probes,
// not the writer's. Coverage: V-R1 -> S1+S2+S5 · V-R2 -> S1+S4 ·
// V-R3/V-R4 -> S2 (long paths) · V-R5 -> S1 exit map · V-R6 -> ruleset fd
// leak · V-R7 -> S3.
// =============================================================================

/// A path buffer big enough for a PATH_MAX-ish rule path (CPath is 256).
const VPath = struct {
    buf: [1200]u8 = undefined,
    len: usize = 0,

    fn format(self: *VPath, comptime fmt: []const u8, args: anytype) []const u8 {
        const s = std.fmt.bufPrint(&self.buf, fmt, args) catch unreachable;
        self.len = s.len;
        self.buf[s.len] = 0;
        return s;
    }

    fn cstr(self: *const VPath) [*:0]const u8 {
        return @as([*:0]const u8, @ptrCast(self.buf[0 .. self.len + 1].ptr));
    }

    fn slice(self: *const VPath) []const u8 {
        return self.buf[0..self.len];
    }
};

fn fileExists(path: [*:0]const u8) bool {
    const rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (rc >= 0x8000_0000_0000_0000) return false;
    _ = std.os.linux.close(@as(i32, @intCast(rc)));
    return true;
}

/// True when the path exists on this host. The applier opens it with O_PATH
/// and reports ENOENT as `absent`, so this uses the very same open.
fn pathExists(path: []const u8) bool {
    var buf: [512]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const rc = std.os.linux.open(@ptrCast(&buf), .{ .PATH = true, .CLOEXEC = true }, 0);
    if (rc >= 0x8000_0000_0000_0000) return false;
    _ = std.os.linux.close(@as(i32, @intCast(rc)));
    return true;
}

/// How many of the OPTIONAL rules the applier will report as `absent` on
/// THIS host: every optional rule whose path does not exist here. The count
/// is derived from the host, not hard-coded — the shared base rules carry
/// the optional loader trees, and a host without them has more absent rules
/// than one with them.
fn absentOptionalCount(rules: []const sandbox_profile.PathRule) usize {
    var count: usize = 0;
    for (rules) |rule| {
        if (!rule.optional) continue;
        if (!pathExists(rule.path)) count += 1;
    }
    return count;
}

const Obs = struct { status: u32, stdout_len: usize };

/// Spawn `argv` under `rules` with the child's stderr (fd 2) redirected to
/// `stderr_path`, wait for it, and report the status + captured stdout size.
fn spawnObserved(
    rules: []const sandbox_profile.PathRule,
    argv: []const []const u8,
    stderr_path: *const VPath,
) !Obs {
    const raw = std.os.linux.open(
        stderr_path.cstr(),
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o644,
    );
    if (raw >= 0x8000_0000_0000_0000) return error.StderrCaptureFailed;
    const cap: i32 = @intCast(raw);
    defer _ = std.os.linux.close(cap);
    const saved: i32 = @intCast(std.os.linux.dup(2));
    if (std.os.linux.dup2(cap, 2) >= 0x8000_0000_0000_0000) return error.StderrRedirectFailed;
    defer {
        _ = std.os.linux.dup2(saved, 2);
        _ = std.os.linux.close(saved);
    }

    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profileOf(rules),
        argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();
    var obuf: [512]u8 = undefined;
    const olen = readToEnd(sub.stdout_fd, &obuf);
    return .{ .status = status, .stdout_len = olen };
}

/// The whole fail-closed contract in one assertion block: exit 125, empty
/// stdout, EXACTLY ONE stderr line naming the rule path and the errno, and
/// the tool never ran (S1 + S2 + S5).
///
/// `want_path` is the rule path the diagnostic MUST name (null when the
/// case does not pin it: a path with control bytes is sanitized on the
/// way out, so it cannot be compared verbatim).
fn expectFailClosed(
    root: []const u8,
    name: []const u8,
    rules: []const sandbox_profile.PathRule,
    argv: []const []const u8,
    marker: *const VPath,
    want_errno: []const u8,
    want_path: ?[]const u8,
) !void {
    var sp = VPath{};
    _ = sp.format("{s}/v-{s}.err", .{ root, name });
    const obs = try spawnObserved(rules, argv, &sp);

    var ebuf: [2048]u8 = undefined;
    const elen = readFileInto(sp.cstr(), &ebuf);
    const stderr = ebuf[0..elen];

    try testing.expect(std.os.linux.W.IFEXITED(obs.status));
    try testing.expectEqual(exit_rule_not_applied, std.os.linux.W.EXITSTATUS(obs.status));
    try testing.expectEqual(@as(usize, 0), obs.stdout_len);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, stderr, "\n"));
    // No carriage return either: a diagnostic that sanitizes \n but keeps \r
    // would still overwrite the line on a terminal.
    try testing.expect(std.mem.indexOf(u8, stderr, "\r") == null);
    try testing.expect(std.mem.indexOf(u8, stderr, diagnostic_marker) != null);
    try testing.expect(std.mem.indexOf(u8, stderr, want_errno) != null);
    // The line must NAME the rule that failed: a marker + errno is not
    // enough to tell WHICH rule the operator has to fix.
    if (want_path) |path| {
        try testing.expect(std.mem.indexOf(u8, stderr, path) != null);
    }
    try testing.expect(!fileExists(marker.cstr()));
}

/// The effective capability mask of a /proc/self/status block, or null when
/// the block has no CapEff line (or its value does not parse). Only the
/// CapEff LINE is parsed: the lines that follow it (CapBnd:, CapAmb:) are
/// not part of the value.
fn capEffMask(status: []const u8) ?u64 {
    const start = std.mem.indexOf(u8, status, "CapEff:") orelse return null;
    const rest = status[start + "CapEff:".len ..];
    const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const hex = std.mem.trim(u8, rest[0..line_end], " \t\r");
    return std.fmt.parseInt(u64, hex, 16) catch null;
}

/// True when the capability mask lets the process bypass file permission
/// checks: CAP_DAC_OVERRIDE (bit 1) or CAP_DAC_READ_SEARCH (bit 2).
fn dacBypassMask(cap_eff: u64) bool {
    const cap_dac_override: u64 = 1 << 1;
    const cap_dac_read_search: u64 = 1 << 2;
    return (cap_eff & (cap_dac_override | cap_dac_read_search)) != 0;
}

/// True when the process can bypass file permission checks (CAP_DAC_OVERRIDE
/// or CAP_DAC_READ_SEARCH). Then a mode-000 directory does not block
/// traversal and the EACCES fixture yields ENOENT instead, so the EACCES
/// cases are skipped (the other errno cases still run).
fn dacBypassEffective() bool {
    const raw = std.os.linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (raw >= 0x8000_0000_0000_0000) return false;
    const fd: i32 = @intCast(raw);
    defer _ = std.os.linux.close(fd);
    var buf: [4096]u8 = undefined;
    const n = readToEnd(fd, &buf);
    const cap_eff = capEffMask(buf[0..n]) orelse return false;
    return dacBypassMask(cap_eff);
}

/// The shared fixture set: a regular file (ENOTDIR source), a symlink loop
/// (ELOOP), a mode-000 directory (EACCES) and a missing path (ENOENT).
const VFixtures = struct {
    regular: VPath = .{},
    loop: VPath = .{},
    noperm: VPath = .{},
    missing: VPath = .{},

    fn create(self: *VFixtures, root: []const u8) !void {
        _ = self.regular.format("{s}/v-regular", .{root});
        try writeFile(self.regular.cstr(), "not a directory");
        _ = self.loop.format("{s}/v-loop", .{root});
        try makeSymLink(self.loop.cstr(), self.loop.cstr());
        _ = self.noperm.format("{s}/v-noperm", .{root});
        try makeDir(self.noperm.cstr());
        try setMode(self.noperm.cstr(), 0o000);
        _ = self.missing.format("{s}/v-missing", .{root});
    }

    fn release(self: *VFixtures) void {
        setMode(self.noperm.cstr(), 0o755) catch {};
    }
};

fn markerAndArgv(root: []const u8, name: []const u8, m: *VPath, cmd: *VPath) [3][]const u8 {
    const marker = m.format("{s}/v-marker-{s}", .{ root, name });
    _ = cmd.format("echo RAN > {s}", .{marker});
    return .{ "/bin/sh", "-c", cmd.slice() };
}

test "V-R1 (S1/S2/S5): every errno class of an unappliable rule aborts with 125 and one line" {
    // The child aborts at 125, BEFORE the seccomp filter: a ruleset is
    // all this test needs.
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    var fx = VFixtures{};
    try fx.create(root);
    defer fx.release();

    var p_enotdir = VPath{};
    const s_enotdir = p_enotdir.format("{s}/v-regular/child", .{root});
    var p_eloop = VPath{};
    const s_eloop = p_eloop.format("{s}/v-loop", .{root});
    var p_eacces = VPath{};
    const s_eacces = p_eacces.format("{s}/v-noperm/child", .{root});
    var p_addrule = VPath{};
    const s_addrule = p_addrule.format("{s}/v-regular", .{root});

    const cases = [_]struct {
        name: []const u8,
        path: []const u8,
        errno: []const u8,
        access: sandbox_profile.AccessBits,
        skip_on_dac_bypass: bool = false,
    }{
        // openat failures (stage=open).
        .{ .name = "enotdir", .path = s_enotdir, .errno = "errno=20", .access = .{ .read = true } },
        .{ .name = "eloop", .path = s_eloop, .errno = "errno=40", .access = .{ .read = true } },
        .{ .name = "eacces", .path = s_eacces, .errno = "errno=13", .access = .{ .read = true }, .skip_on_dac_bypass = true },
        .{ .name = "enoent", .path = fx.missing.slice(), .errno = "errno=2", .access = .{ .read = true } },
        // landlock_add_rule failure (stage=add_rule): a rule that grants
        // nothing is rejected by the kernel with ENOMSG.
        .{ .name = "addrule", .path = s_addrule, .errno = "errno=42", .access = .{} },
    };

    for (cases) |c| {
        // A privileged run (root or CAP_DAC_OVERRIDE) cannot produce the
        // EACCES fixture: the mode-000 directory is traversable and the
        // missing child yields ENOENT instead.
        if (c.skip_on_dac_bypass and dacBypassEffective()) continue;
        var rules: [8]sandbox_profile.PathRule = undefined;
        rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
        for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
        rules[7] = .{ .path = c.path, .access = c.access };

        var m = VPath{};
        var cmd = VPath{};
        const argv = markerAndArgv(root, c.name, &m, &cmd);
        try expectFailClosed(root, c.name, &rules, &argv, &m, c.errno, null);
    }
}

test "V-R2 (S1/S4): PathRule.optional never downgrades a REQUIRED failure to absent" {
    // The child aborts at 125 (before seccomp) and the applier only needs
    // a ruleset.
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    var fx = VFixtures{};
    try fx.create(root);
    defer fx.release();

    var p_enotdir = VPath{};
    const s_enotdir = p_enotdir.format("{s}/v-regular/child", .{root});
    var p_eacces = VPath{};
    const s_eacces = p_eacces.format("{s}/v-noperm/child", .{root});

    // An OPTIONAL rule that exists but cannot be attached is still fatal.
    const fatal = [_]struct { name: []const u8, path: []const u8, errno: []const u8 }{
        .{ .name = "opt-enotdir", .path = s_enotdir, .errno = "errno=20" },
        .{ .name = "opt-eloop", .path = fx.loop.slice(), .errno = "errno=40" },
        .{ .name = "opt-eacces", .path = s_eacces, .errno = "errno=13" },
    };
    for (fatal) |c| {
        // Same privileged-run caveat as in V-R1: with DAC bypass the
        // mode-000 fixture yields ENOENT, not EACCES.
        if (std.mem.eql(u8, c.name, "opt-eacces") and dacBypassEffective()) continue;
        var rules: [8]sandbox_profile.PathRule = undefined;
        rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
        for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
        rules[7] = .{ .path = c.path, .access = .{ .read = true }, .optional = true };

        var m = VPath{};
        var cmd = VPath{};
        const argv = markerAndArgv(root, c.name, &m, &cmd);
        try expectFailClosed(root, c.name, &rules, &argv, &m, c.errno, null);
    }

    // The ONLY exception: optional + ENOENT. It is reported as `absent` and
    // the sandbox runs.
    var rules: [8]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
    rules[7] = .{ .path = fx.missing.slice(), .access = .{ .read = true }, .optional = true };

    var report: sandbox_profile.ApplyReport = undefined;
    const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profileOf(&rules), &report);
    switch (outcome) {
        .applied => |a| {
            var ruleset = a;
            defer ruleset.deinit();
            try testing.expectEqual(rules.len, report.applied_count + report.absent_count);
            // The absent rules are exactly the optional ones whose path does
            // not exist on THIS host (the loader trees and the missing path
            // this test declares). A host without the loader trees has more
            // than one: the expectation follows the host, the conservation
            // above does not move.
            try testing.expectEqual(absentOptionalCount(&rules), report.absent_count);
            try testing.expectEqual(sandbox_profile.RuleState.absent, report.stateAt(7));
        },
        .failed => return error.OptionalEnoentMustNotFail,
    }
}

test "V-R3 (S2): a failing rule whose path is 600 bytes long still prints ONE diagnostic line" {
    // The child aborts at 125 (before seccomp): a ruleset is enough.
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    // A NONEXISTENT path of exactly 600 bytes, every component <= 100 bytes
    // so the errno stays ENOENT (not ENAMETOOLONG). Built in a scratch buffer
    // first: formatting a buffer into itself aliases.
    var pad: [700]u8 = undefined;
    var n: usize = 0;
    @memcpy(pad[0..root.len], root);
    n = root.len;
    pad[n] = '/';
    n += 1;
    const chunk: [100]u8 = @splat('z');
    while (n + 101 <= 600) {
        @memcpy(pad[n..][0..100], chunk[0..]);
        n += 100;
        pad[n] = '/';
        n += 1;
    }
    @memcpy(pad[n..][0 .. 600 - n], chunk[0 .. 600 - n]);
    n = 600;
    var long = VPath{};
    _ = long.format("{s}", .{pad[0..n]});
    try testing.expectEqual(@as(usize, 600), long.len);

    var rules: [8]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
    rules[7] = .{ .path = long.slice(), .access = .{ .read = true } };

    var m = VPath{};
    var cmd = VPath{};
    const argv = markerAndArgv(root, "long-rule", &m, &cmd);
    // The long path is BELOW the truncation threshold (1024 bytes), so the
    // diagnostic must name it WHOLE: a line that carries the marker and the
    // errno but not the path leaves the operator with nothing to fix.
    try expectFailClosed(root, "long-rule", &rules, &argv, &m, "errno=2", long.slice());
}

test "V-R4 (S2): a failing TOOL rule with a long argv[0] still prints ONE diagnostic line" {
    // The child aborts at 125 (before seccomp): a ruleset is enough.
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    // A real deep tree (200 bytes per component) whose leaf is a symlink
    // loop: the tool rule fails with ELOOP and a ~650-byte path.
    var deep = VPath{};
    const c1: [200]u8 = @splat('a');
    const c2: [200]u8 = @splat('b');
    const c3: [200]u8 = @splat('c');
    _ = deep.format("{s}/{s}", .{ root, c1[0..] });
    try makeDir(deep.cstr());
    _ = deep.format("{s}/{s}/{s}", .{ root, c1[0..], c2[0..] });
    try makeDir(deep.cstr());
    _ = deep.format("{s}/{s}/{s}/{s}", .{ root, c1[0..], c2[0..], c3[0..] });
    try makeDir(deep.cstr());
    _ = deep.format("{s}/{s}/{s}/{s}/loop", .{ root, c1[0..], c2[0..], c3[0..] });
    try makeSymLink(deep.cstr(), deep.cstr());

    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    var argv = [_][]const u8{deep.slice()};
    var sp = VPath{};
    _ = sp.format("{s}/v-long-argv0.err", .{root});
    const obs = try spawnObserved(&rules, &argv, &sp);

    var ebuf: [2048]u8 = undefined;
    const elen = readFileInto(sp.cstr(), &ebuf);
    const stderr = ebuf[0..elen];

    try testing.expect(std.os.linux.W.IFEXITED(obs.status));
    try testing.expectEqual(exit_rule_not_applied, std.os.linux.W.EXITSTATUS(obs.status));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, stderr, "\n"));
    try testing.expect(std.mem.indexOf(u8, stderr, diagnostic_marker) != null);
    try testing.expect(std.mem.indexOf(u8, stderr, "errno=40") != null);
    // The long tool path is BELOW the truncation threshold (1024 bytes), so
    // the diagnostic must name it WHOLE: the marker and the errno alone do
    // not tell the operator WHICH path failed.
    try testing.expect(std.mem.indexOf(u8, stderr, deep.slice()) != null);
}

test "V-R5 (S1): exit 125 is distinguishable from 127 (execve) and from the tool's own code" {
    // The child reaches execve, so it needs both filters.
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    // argv[0] does not exist: the tool rule is `absent`, execve fails -> 127.
    var gone = VPath{};
    _ = gone.format("{s}/v-no-such-binary", .{root});
    var argv_gone = [_][]const u8{gone.slice()};
    var sp1 = VPath{};
    _ = sp1.format("{s}/v-map-127.err", .{root});
    const obs1 = try spawnObserved(&rules, &argv_gone, &sp1);
    try testing.expect(std.os.linux.W.IFEXITED(obs1.status));
    try testing.expectEqual(@as(u8, 127), std.os.linux.W.EXITSTATUS(obs1.status));

    // argv[0] is a symlink loop: the tool rule FAILS -> 125 + one line.
    var loop = VPath{};
    _ = loop.format("{s}/v-loop", .{root});
    try makeSymLink(loop.cstr(), loop.cstr());
    var argv_loop = [_][]const u8{loop.slice()};
    var sp2 = VPath{};
    _ = sp2.format("{s}/v-map-125.err", .{root});
    const obs2 = try spawnObserved(&rules, &argv_loop, &sp2);
    try testing.expect(std.os.linux.W.IFEXITED(obs2.status));
    try testing.expectEqual(exit_rule_not_applied, std.os.linux.W.EXITSTATUS(obs2.status));
    var ebuf: [1024]u8 = undefined;
    const elen = readFileInto(sp2.cstr(), &ebuf);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ebuf[0..elen], "\n"));
}

fn countOpenFds() usize {
    const rc = std.os.linux.open(
        "/proc/self/fd",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    );
    if (rc >= 0x8000_0000_0000_0000) return 0;
    const fd: i32 = @intCast(rc);
    defer _ = std.os.linux.close(fd);
    var buf: [8192]u8 = undefined;
    var count: usize = 0;
    while (true) {
        const n = std.os.linux.syscall3(.getdents64, @as(usize, @intCast(fd)), @intFromPtr(&buf), buf.len);
        if (n == 0 or n >= 0x8000_0000_0000_0000) break;
        var off: usize = 0;
        while (off + 18 <= n) {
            const reclen = std.mem.readInt(u16, buf[off + 16 ..][0..2], .little);
            if (reclen == 0) break;
            count += 1;
            off += reclen;
        }
    }
    return count;
}

test "V-R6 (S4): a failing buildFromProfile does not leak the Landlock ruleset fd" {
    // The applier only needs a ruleset (no seccomp).
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    var regular = VPath{};
    _ = regular.format("{s}/v-regular", .{root});
    try writeFile(regular.cstr(), "not a directory");
    var broken = VPath{};
    const broken_path = broken.format("{s}/v-regular/child", .{root});

    const rules = [_]sandbox_profile.PathRule{
        .{ .path = root, .access = .{ .read = true, .write = true } },
        .{ .path = broken_path, .access = .{ .read = true } },
    };

    // Warm up so one-off fds (the report, the /proc dir fd) do not count.
    var warm: sandbox_profile.ApplyReport = undefined;
    const first = try sandbox_profile.buildFromProfile(testing.allocator, profileOf(&rules), &warm);
    switch (first) {
        .applied => |a| {
            var r = a;
            r.deinit();
        },
        .failed => {},
    }

    const before = countOpenFds();
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        var report: sandbox_profile.ApplyReport = undefined;
        const outcome = try sandbox_profile.buildFromProfile(testing.allocator, profileOf(&rules), &report);
        switch (outcome) {
            .applied => |a| {
                var r = a;
                r.deinit();
            },
            .failed => {},
        }
    }
    const after = countOpenFds();
    try testing.expectEqual(before, after);
}

test "V-R8 (S2): a rule path with newline and carriage-return bytes still yields ONE line" {
    // The child aborts at 125 (before seccomp): a ruleset is enough.
    if (!sandbox.Sandbox.canCreateLandlockRuleset()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    // A nonexistent path whose components contain \n and \r: the rule cannot
    // be applied (ENOENT) and the diagnostic must stay exactly ONE line.
    var nl = VPath{};
    const nl_path = nl.format("{s}/v-nl\na\rb", .{root});

    var rules: [8]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
    rules[7] = .{ .path = nl_path, .access = .{ .read = true } };

    var m = VPath{};
    var cmd = VPath{};
    const argv = markerAndArgv(root, "nl", &m, &cmd);
    // The path carries control bytes: it is sanitized on the way out, so
    // it CANNOT be compared verbatim.
    try expectFailClosed(root, "nl", &rules, &argv, &m, "errno=2", null);
}

test "V-R9: the DAC-bypass detection parses only the CapEff line" {
    // The lines AFTER CapEff are not part of the value: parsing the whole
    // suffix fails, and then the EACCES cases would not be skipped on a
    // privileged run — exactly where the fixture cannot produce EACCES.
    const block =
        "Name:\tzargeant\n" ++
        "CapInh:\t0000000000000000\n" ++
        "CapPrm:\t0000000000000000\n" ++
        "CapEff:\t0000000000000006\n" ++
        "CapBnd:\t00000000ffffffdf\n" ++
        "CapAmb:\t0000000000000000\n";

    const mask = capEffMask(block) orelse return error.CapEffNotFound;
    try testing.expectEqual(@as(u64, 0x6), mask);
    // CAP_DAC_OVERRIDE (bit 1) or CAP_DAC_READ_SEARCH (bit 2).
    try testing.expect(dacBypassMask(mask));
    try testing.expect(dacBypassMask(0x2));
    try testing.expect(dacBypassMask(0x4));
    try testing.expect(!dacBypassMask(0x0));
    try testing.expect(!dacBypassMask(0x40));
    // A block without a CapEff line yields no mask.
    try testing.expect(capEffMask("Name:\tzargeant\n") == null);
}

test "V-R7 (S3): a symlinked tool binary outside every declared EXECUTE directory runs" {
    // The tool must RUN, so the child needs both filters.
    if (!sandbox.Sandbox.canEnforceSandbox()) return error.SkipZigTest;
    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();
    const root = scratch.root.buf[0..scratch.root.len];

    var out = VPath{};
    _ = out.format("{s}/v-out", .{root});
    try makeDir(out.cstr());
    var tool = VPath{};
    _ = tool.format("{s}/v-out/sh", .{root});
    try copyExecutable("/bin/sh", tool.cstr());
    var link = VPath{};
    // The basename must stay "sh": BusyBox picks the applet from argv[0].
    const link_path = link.format("{s}/v-link/sh", .{root});
    var link_dir = VPath{};
    _ = link_dir.format("{s}/v-link", .{root});
    try makeDir(link_dir.cstr());
    try makeSymLink(tool.cstr(), link.cstr());

    // The declared policy grants NO execute on the tool's directory.
    var rules: [7]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = root, .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    var m = VPath{};
    var cmd = VPath{};
    const marker = m.format("{s}/v-marker-symlink", .{root});
    _ = cmd.format("echo RAN > {s}", .{marker});
    var argv = [_][]const u8{ link_path, "-c", cmd.slice() };

    var sp = VPath{};
    _ = sp.format("{s}/v-symlink.err", .{root});
    const obs = try spawnObserved(&rules, &argv, &sp);
    try testing.expect(std.os.linux.W.IFEXITED(obs.status));
    try testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(obs.status));
    try testing.expect(fileExists(m.cstr()));
}
