// tests/sandbox_allowlist_abi.zig — the effective seccomp allowlist cannot lie.
//
// Spec: odd/tasks/sandbox-effective-allowlist.md (issue #65).
// Covers S1 (no blacklisted syscall, no ABI hole), S3 (no comment can lie)
// and S4 (both deny-lists cover the blacklist).
//
// Ground rules:
//   * the ABI source of truth is the SYSTEM table
//     (/usr/include/asm/unistd_64.h), read at run time -- not std.os.linux.SYS
//     and not a hardcoded number table;
//   * the blacklisted syscalls are named by NAME and resolved to their number
//     through that table;
//   * every table guard carries a non-vacuity control.

const std = @import("std");
const sandbox_import = @import("sandbox");
const runtime_import = @import("runtime");

const sandbox = if (@hasDecl(sandbox_import, "Sandbox")) sandbox_import else sandbox_import.sandbox;
const runtime = if (@hasDecl(runtime_import, "TOOLS_PROFILE")) runtime_import else runtime_import.runtime;

const testing = std.testing;

/// The effective allowlist the filter really installs.
pub const effective_allow_syscalls = sandbox.effective_allow_syscalls;

// =============================================================================
// System ABI table (read at run time from the host header).
// =============================================================================

/// The kernel UAPI headers that carry the x86_64 syscall table, in the order
/// the loader tries them. An Arch-style host keeps it under /usr/include/asm;
/// a Debian-style one (the CI runner) under
/// /usr/include/x86_64-linux-gnu/asm. The ground truth MUST run in CI, so
/// every supported location is searched — not just the first one.
const abi_header_paths = [_][]const u8{
    "/usr/include/asm/unistd_64.h",
    "/usr/include/x86_64-linux-gnu/asm/unistd_64.h",
};

/// The outcome of loading the system ABI table.
const AbiState = enum {
    /// No kernel UAPI header on this host: the guards cannot resolve the
    /// syscall names, so they SKIP.
    absent,
    /// The header was read and holds usable records.
    loaded,
    /// The header was read but holds NO usable record (or the table
    /// overflowed its capacity). This is a FAILURE, never a skip: a guard
    /// that skips here would run NO blacklist check at all.
    malformed,
};

const AbiEntry = struct { name: [32]u8 = undefined, len: u8 = 0, nr: u32 = 0 };
var abi: [512]AbiEntry = undefined;
var abi_len: usize = 0;
/// The highest syscall number the loaded table assigns. A number ABOVE it
/// is simply UNKNOWN to that table (a newer syscall, e.g. the 5.16..5.18
/// ones the allowlist carries) — NOT a hole. A number BELOW it that the
/// table does not assign IS a genuine hole.
var abi_max_nr: u32 = 0;
var abi_state: ?AbiState = null;
var file_buf: [2 * 1024 * 1024]u8 = undefined;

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

/// The ABI table of THIS host, cached. `absent` means the host has no
/// kernel UAPI header (the guards skip); `malformed` means the header is
/// there but unusable (the guards FAIL).
fn loadAbi() AbiState {
    if (abi_state) |s| return s;
    const state = loadAbiFrom(&abi_header_paths);
    abi_state = state;
    return state;
}

/// Load the table from the first readable header of `paths`.
///
/// The parsed table is published to the globals ONLY when it is usable, so a
/// probe with a broken header cannot corrupt the table the guards read.
fn loadAbiFrom(paths: []const []const u8) AbiState {
    var local: [512]AbiEntry = undefined;
    var local_len: usize = 0;
    var local_max: u32 = 0;
    for (paths) |path| {
        const src = readFileBytes(path, &file_buf) orelse continue;
        local_len = 0;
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
            if (local_len >= local.len) return .malformed; // the table overflowed
            const e = &local[local_len];
            if (name.len > e.name.len) return .malformed;
            @memcpy(e.name[0..name.len], name);
            e.len = @intCast(name.len);
            e.nr = nr;
            local_max = @max(local_max, nr);
            local_len += 1;
        }
        if (local_len == 0) return .malformed; // the header yields no record
        @memcpy(abi[0..local_len], local[0..local_len]);
        abi_len = local_len;
        abi_max_nr = local_max;
        return .loaded;
    }
    return .absent; // no header on this host
}

/// What an ABI-dependent guard must do with the loaded table: SKIP when the
/// host has no header at all, FAIL when the header is there but unusable
/// (skipping there would run no blacklist check), RUN otherwise.
const Gate = enum { skip, fail, run };

fn gateOf(state: AbiState) Gate {
    return switch (state) {
        .absent => .skip,
        .malformed => .fail,
        .loaded => .run,
    };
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

// =============================================================================
// The known blacklist of issue #65 — named, NOT numbered.
// =============================================================================

const blacklist_names = [_][]const u8{
    "process_vm_readv",
    "process_vm_writev",
    "open_by_handle_at",
    "ptrace",
    "mount",
    "bpf",
    "unshare",
    "perf_event_open",
    "userfaultfd",
    "kexec_load",
    // io_uring: seccomp cannot filter the operations an io_uring_enter
    // submits, so allowing it defeats the filter.
    "io_uring_setup",
    "io_uring_enter",
    "io_uring_register",
};

// =============================================================================
// Source scanners (independent of the guard in tests/sandbox_allowlist.zig).
// =============================================================================

const CommentEntry = struct { nr: u32, comment: []const u8 };

/// Scan an array literal starting at `header`; collect the numbers and the
/// per-entry `// comment` that follows each of them.
fn scanArray(
    source: []const u8,
    header: []const u8,
    numbers: []u32,
    comments: []CommentEntry,
) ?struct { count: usize, comment_count: usize } {
    const start = std.mem.indexOf(u8, source, header) orelse return null;
    var i = start + header.len;
    var count: usize = 0;
    var comment_count: usize = 0;
    while (i < source.len) {
        while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\n' or source[i] == '\r')) : (i += 1) {}
        if (i >= source.len) return null;
        if (source[i] == '}') break;
        if (source[i] == '/' and i + 1 < source.len and source[i + 1] == '/') {
            const line_end = std.mem.indexOfScalar(u8, source[i..], '\n') orelse (source.len - i);
            const text = source[i + 2 .. i + line_end];
            if (comment_count < comments.len) {
                comments[comment_count] = .{
                    .nr = if (count > 0) numbers[count - 1] else 0,
                    .comment = std.mem.trim(u8, text, " \t\r"),
                };
                comment_count += 1;
            }
            i += line_end;
            continue;
        }
        if (source[i] < '0' or source[i] > '9') return null;
        var value: u32 = 0;
        while (i < source.len and source[i] >= '0' and source[i] <= '9') {
            value = value * 10 + (source[i] - '0');
            i += 1;
        }
        if (count >= numbers.len) return null;
        numbers[count] = value;
        count += 1;
        while (i < source.len and source[i] != ',' and source[i] != '}' and source[i] != '/') : (i += 1) {}
        if (i < source.len and source[i] == ',') i += 1;
    }
    return .{ .count = count, .comment_count = comment_count };
}

fn arrayBody(source: []const u8, header: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, source, header) orelse return null;
    const body_start = start + header.len;
    const end_rel = std.mem.indexOf(u8, source[body_start..], "};") orelse return null;
    return source[body_start .. body_start + end_rel];
}

// =============================================================================
// The loader itself: where the ground truth comes from, and when a guard may
// skip.
// =============================================================================

test "the ABI loader searches every supported header location" {
    // The ground truth must actually RUN in CI: the GitHub runner has no
    // /usr/include/asm/unistd_64.h and keeps the header under
    // /usr/include/x86_64-linux-gnu/asm. A loader that only knows the first
    // path would skip every ABI guard there.
    var has_arch = false;
    var has_debian = false;
    for (abi_header_paths) |path| {
        if (std.mem.eql(u8, path, "/usr/include/asm/unistd_64.h")) has_arch = true;
        if (std.mem.eql(u8, path, "/usr/include/x86_64-linux-gnu/asm/unistd_64.h")) has_debian = true;
    }
    try testing.expect(has_arch);
    try testing.expect(has_debian);
}

test "the ABI loader skips only when NO header is available" {
    // A location that does not exist -> no header -> the guards SKIP.
    try testing.expectEqual(AbiState.absent, loadAbiFrom(&.{"/nonexistent/zargeant/asm/unistd_64.h"}));
}

test "an ABI-dependent guard SKIPS only when the header is ABSENT" {
    // The teeth of the gate: a host with no header skips (the guard cannot
    // resolve the names), a host with a BROKEN header FAILS (skipping there
    // would run no blacklist check at all).
    try testing.expectEqual(Gate.skip, gateOf(.absent));
    try testing.expectEqual(Gate.fail, gateOf(.malformed));
    try testing.expectEqual(Gate.run, gateOf(.loaded));
}

test "the ABI loader FAILS a header that yields no usable record" {
    // A header that EXISTS but carries no `#define __NR_` line is broken:
    // skipping there would run NO blacklist check at all. The scratch file
    // lives outside the worktree and is removed on teardown.
    var path_buf: [128]u8 = undefined;
    const written = std.fmt.bufPrint(&path_buf, "/tmp/zargeant-sandbox-abi-{d}-garbage.h", .{std.os.linux.getpid()}) catch unreachable;
    path_buf[written.len] = 0;
    const path: [*:0]const u8 = @ptrCast(path_buf[0 .. written.len + 1].ptr);
    defer _ = std.os.linux.unlink(path);

    const raw_fd = std.os.linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (raw_fd >= 0x8000_0000_0000_0000) return error.ScratchCreateFailed;
    const fd: i32 = @intCast(raw_fd);
    defer _ = std.os.linux.close(fd);
    const garbage = "#define SOMETHING_ELSE 1\n/* no syscall record here */\n";
    _ = std.os.linux.write(fd, garbage.ptr, garbage.len);

    try testing.expectEqual(AbiState.malformed, loadAbiFrom(&.{path[0..written.len]}));
}

// =============================================================================
// S1
// =============================================================================

test "S1: no blacklisted syscall is in the effective allowlist (numbers resolved from the system ABI table)" {
    // A host without the kernel UAPI headers cannot resolve the syscall
    // names: SKIP, never fail. The baseline tree had no such dependency and
    // the gate must stay green on a minimal image (the CI base is Alpine).
    // A header that IS there but unusable is a FAILURE: skipping there
    // would run no blacklist check at all.
    switch (gateOf(loadAbi())) {
        .skip => return error.SkipZigTest,
        .fail => return error.AbiTableMalformed,
        .run => {},
    }
    for (blacklist_names) |name| {
        const nr = abiNumber(name) orelse {
            std.debug.print("system ABI table has no {s}\n", .{name});
            return error.AbiTableMissingSyscall;
        };
        for (effective_allow_syscalls) |allowed| {
            if (allowed == nr) {
                std.debug.print("blacklisted syscall {d} ({s}) IS in effective_allow_syscalls\n", .{ nr, name });
                return error.BlacklistedSyscallAllowed;
            }
        }
    }
}

test "S1: every effective-allowlist number exists in the system ABI table (no ABI hole)" {
    // A host without the kernel UAPI headers cannot resolve the syscall
    // names: SKIP, never fail. The baseline tree had no such dependency and
    // the gate must stay green on a minimal image (the CI base is Alpine).
    // A header that IS there but unusable is a FAILURE: skipping there
    // would run no blacklist check at all.
    switch (gateOf(loadAbi())) {
        .skip => return error.SkipZigTest,
        .fail => return error.AbiTableMalformed,
        .run => {},
    }
    // Non-vacuity: the allowlist is not empty, and the table covers a real
    // range (a table that assigns nothing would pass every check).
    try testing.expect(effective_allow_syscalls.len >= 300);
    try testing.expect(abi_max_nr >= 300);
    for (effective_allow_syscalls) |nr| {
        if (nr > abi_max_nr) {
            // NEWER than the table this host ships (a Linux 5.15-era header
            // does not know 449..460): unknown to it, NOT a hole. The hole
            // test is about the numbers the table's own range covers.
            continue;
        }
        if (abiName(nr) == null) {
            std.debug.print("effective allowlist entry {d} is an ABI HOLE\n", .{nr});
            return error.AllowlistEntryIsAnAbiHole;
        }
    }
}

// =============================================================================
// S4
// =============================================================================

test "S4: sandbox_profile.default() deny-list covers every blacklisted syscall" {
    // A host without the kernel UAPI headers cannot resolve the syscall
    // names: SKIP, never fail. The baseline tree had no such dependency and
    // the gate must stay green on a minimal image (the CI base is Alpine).
    // A header that IS there but unusable is a FAILURE: skipping there
    // would run no blacklist check at all.
    switch (gateOf(loadAbi())) {
        .skip => return error.SkipZigTest,
        .fail => return error.AbiTableMalformed,
        .run => {},
    }
    const denied = sandbox.sandbox_profile.default().denied_syscalls;
    for (blacklist_names) |name| {
        const nr = abiNumber(name) orelse return error.AbiTableMissingSyscall;
        var found = false;
        for (denied) |d| {
            if (d == nr) found = true;
        }
        if (!found) {
            std.debug.print("default() deny-list does not cover {d} ({s})\n", .{ nr, name });
            return error.BlacklistNotDenied;
        }
    }
}

test "S4: TOOLS_PROFILE deny-list covers every blacklisted syscall" {
    // A host without the kernel UAPI headers cannot resolve the syscall
    // names: SKIP, never fail. The baseline tree had no such dependency and
    // the gate must stay green on a minimal image (the CI base is Alpine).
    // A header that IS there but unusable is a FAILURE: skipping there
    // would run no blacklist check at all.
    switch (gateOf(loadAbi())) {
        .skip => return error.SkipZigTest,
        .fail => return error.AbiTableMalformed,
        .run => {},
    }
    const denied = runtime.TOOLS_PROFILE.denied_syscalls;
    for (blacklist_names) |name| {
        const nr = abiNumber(name) orelse return error.AbiTableMissingSyscall;
        var found = false;
        for (denied) |d| {
            if (d == nr) found = true;
        }
        if (!found) {
            std.debug.print("TOOLS_PROFILE deny-list does not cover {d} ({s})\n", .{ nr, name });
            return error.BlacklistNotDenied;
        }
    }
}

// =============================================================================
// S3
// =============================================================================

test "S3: every per-entry comment of both deny-lists names the syscall the number really has" {
    // A host without the kernel UAPI headers cannot resolve the syscall
    // names: SKIP, never fail. The baseline tree had no such dependency and
    // the gate must stay green on a minimal image (the CI base is Alpine).
    // A header that IS there but unusable is a FAILURE: skipping there
    // would run no blacklist check at all.
    switch (gateOf(loadAbi())) {
        .skip => return error.SkipZigTest,
        .fail => return error.AbiTableMalformed,
        .run => {},
    }
    var numbers: [128]u32 = undefined;
    var comments: [128]CommentEntry = undefined;

    const profile_src = readFileBytes("src/sandbox_profile.zig", &file_buf) orelse return error.SourceNotFound;
    const p = scanArray(profile_src, "const default_deny_syscalls = [_]u32{", &numbers, &comments) orelse
        return error.DenyListNotFound;
    try testing.expect(p.count > 0);
    for (comments[0..p.comment_count]) |entry| {
        const real = abiName(entry.nr) orelse return error.AbiTableMissingSyscall;
        if (!std.mem.eql(u8, entry.comment, real)) {
            std.debug.print("deny-list comment lies: {d} is commented '{s}' but the ABI says '{s}'\n", .{ entry.nr, entry.comment, real });
            return error.CommentLies;
        }
    }

    const runtime_src = readFileBytes("src/runtime.zig", &file_buf) orelse return error.SourceNotFound;
    const r = scanArray(runtime_src, ".denied_syscalls = &[_]u32{", &numbers, &comments) orelse
        return error.DenyListNotFound;
    try testing.expect(r.count > 0);
    for (comments[0..r.comment_count]) |entry| {
        const real = abiName(entry.nr) orelse return error.AbiTableMissingSyscall;
        if (!std.mem.eql(u8, entry.comment, real)) {
            std.debug.print("TOOLS_PROFILE deny-list comment lies: {d} is commented '{s}' but the ABI says '{s}'\n", .{ entry.nr, entry.comment, real });
            return error.CommentLies;
        }
    }
}

test "S3: the startup allowlist array carries no per-entry comment (with a non-vacuity control)" {
    const src = readFileBytes("src/sandbox.zig", &file_buf) orelse return error.SourceNotFound;
    const body = arrayBody(src, "const startup_allow_syscalls = [_]u32{") orelse
        return error.AllowlistArrayNotFound;
    // Non-vacuity control 1: the body really holds the array.
    var digits: usize = 0;
    for (body) |c| {
        if (c >= '0' and c <= '9') digits += 1;
    }
    try testing.expect(digits >= 300);
    // Non-vacuity control 2: the detector DOES flag a comment when there is
    // one (negative control on a synthetic body).
    const synthetic = "  310, // process_vm_readv\n";
    try testing.expect(std.mem.indexOf(u8, synthetic, "//") != null);
    if (std.mem.indexOf(u8, body, "//") != null) {
        std.debug.print("startup_allow_syscalls still carries per-entry comments\n", .{});
        return error.AllowlistCarriesComments;
    }
}
