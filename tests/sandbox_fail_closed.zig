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
    // Landlock must exist for the ruleset to be created at all. The seccomp
    // filter is NOT required: the rule failure happens before it.
    sandbox.Sandbox.checkKernelSupport() catch return;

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

    var rules: [6]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;
    rules[5] = .{ .path = broken_rule, .access = .{ .read = true } };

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
    sandbox.Sandbox.checkKernelSupport() catch return;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var real = CPath{};
    var link = CPath{};
    var out = CPath{};
    var tool = CPath{};
    var real_tool = CPath{};
    const link_dir = link.format("{s}/link", .{scratch.root.buf[0..scratch.root.len]});
    const real_tool_path = real_tool.format("{s}/real/tool", .{scratch.root.buf[0..scratch.root.len]});

    // The DECLARED directory is a symlink to the real one, and the binary
    // under it is a symlink to a binary that lives OUTSIDE the declared
    // tree — the layout a distro can expose.
    _ = real.format("{s}/real", .{scratch.root.buf[0..scratch.root.len]});
    _ = out.format("{s}/out", .{scratch.root.buf[0..scratch.root.len]});
    _ = tool.format("{s}/out/tool", .{scratch.root.buf[0..scratch.root.len]});
    try makeDir(real.cstr());
    try makeDir(out.cstr());
    try makeSymLink(real.cstr(), link.cstr());
    try copyExecutable("/bin/true", tool.cstr());
    try makeSymLink("../out/tool", real_tool.cstr());

    var rules: [5]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = link_dir, .access = .{ .read = true, .execute = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    const profile = profileOf(&rules);

    const argv = [_][]const u8{real_tool_path};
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
    sandbox.Sandbox.checkKernelSupport() catch return;

    var scratch = Scratch{};
    try scratch.create();
    defer scratch.destroy();

    var other = CPath{};
    var tool = CPath{};
    var cmd = CPath{};
    const other_tool = tool.format("{s}/other/tool", .{scratch.root.buf[0..scratch.root.len]});
    _ = other.format("{s}/other", .{scratch.root.buf[0..scratch.root.len]});
    try makeDir(other.cstr());
    try copyExecutable("/bin/true", tool.cstr());

    var rules: [5]sandbox_profile.PathRule = undefined;
    rules[0] = .{ .path = scratch.root.buf[0..scratch.root.len], .access = .{ .read = true, .write = true } };
    for (baseRules(), 0..) |rule, i| rules[i + 1] = rule;

    const profile = profileOf(&rules);

    const shell_cmd = cmd.format("exec {s}", .{other_tool});
    const argv = [_][]const u8{ "/bin/sh", "-c", shell_cmd };
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profile,
        &argv,
        &[_][*:0]const u8{},
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();

    // The binary is NOT in the declared policy: the exec must be refused.
    try testing.expect(std.os.linux.W.IFEXITED(status));
    try testing.expect(std.os.linux.W.EXITSTATUS(status) != 0);
}

test "T-3: a rule that does not get applied is reported as data, not skipped in silence" {
    sandbox.Sandbox.checkKernelSupport() catch return;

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
    sandbox.Sandbox.checkKernelSupport() catch return;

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
    sandbox.Sandbox.checkKernelSupport() catch return;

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

    try testing.expect(std.mem.indexOf(u8, stdout_buf[0..stdout_len], diagnostic_marker) == null);
    try testing.expect(std.mem.indexOf(u8, stderr_buf[0..stderr_len], diagnostic_marker) == null);
}
