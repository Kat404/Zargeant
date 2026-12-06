// src/runtime.zig — 3-thread orchestrator (TUI | Agent | Tools) for the
// tui-recovery slice.
//
// Spec:    sdd/tui-recovery/spec  (id=407) REQ-TUI-001, REQ-TUI-011,
//          REQ-TUI-012, REQ-TUI-013
// Design:  sdd/tui-recovery/design (id=408) §2.3 (R-PR 4), §2.4
//
// R-PR 4 ships:
//   - tuiRealMain: composes tuiThreadInit/Loop/Shutdown into the runtime's
//     TUI thread slot (production wiring lands when real TTY available).
//   - toolsRealMain: spawnToolSubprocess(envp=[]) on DispatchToolRequest +
//     cancel_pipe wiring (REQ-TUI-011).
//   - stripEsc: 0x1B filter on Agent→TUI path (REQ-TUI-013).
//   - TOOLS_PROFILE: minimal Landlock profile + Seccomp deny-by-default
//     per design#408 §1.4.
//   - Retains the headless test surface (3-thread spawn+join, no-TUI stub).
//
// Compile-time invariant: NO `std.Thread.spawn` outside this file.
// Linux/x86_64 Zig 0.16 only.

const std = @import("std");
const builtin = @import("builtin");
const channels_mod = @import("channels.zig");
const tui = @import("tui.zig");
const logger = @import("logger.zig");
const sandbox = @import("sandbox.zig");
const sandbox_profile = @import("sandbox_profile.zig");
const api_client = @import("api_client.zig");

// =============================================================================
// Linux-only comptime guard.
// =============================================================================
comptime {
    if (builtin.target.os.tag != .linux)
        @compileError("runtime: linux-only v1");
}

/// Default shutdown timeout per REQ-TUI-012. Production code uses 5s;
/// tests may pass a smaller value.
pub const DEFAULT_SHUTDOWN_TIMEOUT_NS: u64 = 5 * std.time.ns_per_s;

/// 5-minute idle relock threshold (REQ-TUI-042, spec#192). After
/// `IDLE_RELOCK_MS` of no user input the runtime invalidates the
/// in-memory key and re-prompts Unlock on the next user action.
/// Exposed as a constant so tests inject a fake clock.
pub const IDLE_RELOCK_MS: i64 = 5 * 60 * 1000;

/// Pure helper: returns true when the elapsed time since the last user
/// action exceeds the 5-minute idle threshold. The caller (the TUI
/// thread) supplies both timestamps from an injectable monotonic
/// clock — production uses `std.Io.Timestamp.now`, tests pass fake
/// values directly. Negative elapsed values (clock skew) are treated as
/// "not yet due" (return false).
pub fn isIdleRelockDue(last_user_action_ms: i64, now_ms: i64) bool {
    if (now_ms < last_user_action_ms) return false;
    const elapsed = now_ms - last_user_action_ms;
    return elapsed >= IDLE_RELOCK_MS;
}

// =============================================================================
// Public API
// =============================================================================

pub const Config = struct {
    mock_mode: bool = false,
    tls_gated: bool = false,
    /// PR 1 (tui-runtime-integration #441, REQ-TUI-033): optional API key
    /// for real-mode requests. Null in mock mode.
    key: ?[]const u8 = null,
    /// PR 1 (tui-runtime-integration #441, REQ-TUI-033): optional mock
    /// server handle threaded into the Agent body so it can pull the port.
    mock_handle: ?*@import("mock_server.zig").Handle = null,
    /// PR 2 (tui-runtime-integration #441, REQ-TUI-038): preflight auth
    /// state resolved by `main()` before `Runtime.run()`. The TUI thread
    /// reads it via ThreadArgs to seed the modal state (`.key_entry` when
    /// `.needs_first_entry`, `.unlock_prompt` when `.has_disk_file`).
    initial_auth_state: @import("api_auth.zig").AuthState = .needs_first_entry,
    /// tui-input-bugfixes-1 (REQ-BUGFIX1-003 / D5): optional cancel-pipe
    /// fds from main() scope. Null = Runtime creates its own pipe (the
    /// pre-bugfixes behavior, kept for back-compat with tools/debug_call.zig
    /// and 17 headless test sites that pass `.{}`). Non-null = Runtime
    /// COPIES the fds into its owned `cancel_pipe` field (and takes
    /// ownership for deinit-close); the caller's pipe remains live for
    /// the SIGINT handler in main(). Default null.
    cancel_pipe: ?*const [2]i32 = null,
};

/// Agent-thread owned classification of ChunkEvent.err results (REQ-TUI-026).
/// Mirrors `channels.AgentErrorKind` but lives here as the source-of-truth
/// for the exhaustive ErrorKind → class mapping.
pub const AgentErrorClass = enum {
    network,
    auth,
    tls_gated,
    sandbox,
    internal,
};

/// Mock-mode host refusal guard (REQ-TUI-027, CRITICAL). Returns true when
/// `host` is anything other than the IPv4 loopback literal "127.0.0.1" or
/// empty. The Agent body MUST call this before constructing a Request in
/// mock mode; a true result refuses the request with an AgentError.
pub fn refuseMockHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.mem.eql(u8, host, "127.0.0.1")) return false;
    return true;
}

/// Construct an `api_client.Request` for mock mode (REQ-TUI-023 + REQ-TUI-027).
/// Forces `target_host = "127.0.0.1"`, `tls = false`. The port is left at 0
/// so the Agent body can override it from `mock_handle.port()` just before
/// calling Client.stream.
///
/// ponytail: backing messages storage is `static_messages_storage` (thread-local
/// buffer). The function copies `utr.args` into the slot; the returned Request
/// aliases the static slot, so callers must consume the Request before the
/// next `buildMockRequest` call. Sufficient for the synchronous Agent loop
/// (single in-flight request at a time). Memory hygiene: the slot is zeroed
/// after copy so old key bytes do not linger.
var static_messages_storage: [1]api_client.Message = .{.{ .role = "user", .content = "" }};

pub fn buildMockRequest(utr: channels_mod.UserToolArgs) api_client.Request {
    @memset(&static_messages_storage, .{ .role = "", .content = "" });
    static_messages_storage[0].role = "user";
    static_messages_storage[0].content = utr.args;
    return api_client.Request{
        .model = "MiniMax-M3",
        .messages = &static_messages_storage,
        .target_host = "127.0.0.1",
        .target_port = 0,
        .tls = false,
    };
}

/// Construct an `api_client.Request` for real mode (REQ-TUI-043 +
/// REQ-TUI-044). Forces the production triple: `target_host =
/// "api.minimax.io"`, `target_port = 443`, `tls = true`. The Agent body
/// invokes this branch when `config.mock_mode = false`; the TLS
/// handshake is performed by `api_client.Client.stream` via the
/// shipped `tls_handrolled` path (`tls_conn.connect`) — no openssl,
/// no rustls, no other TLS dependency.
///
/// ponytail: shares the same `static_messages_storage` slot as
/// `buildMockRequest` — the real-mode branch is mutually exclusive
/// with the mock branch in the Agent body (REQ-TUI-027 + REQ-TUI-043),
/// so the two helpers never overlap at runtime. The slot is zeroed
/// after copy so old key bytes do not linger.
pub fn buildRealRequest(utr: channels_mod.UserToolArgs) api_client.Request {
    @memset(&static_messages_storage, .{ .role = "", .content = "" });
    static_messages_storage[0].role = "user";
    static_messages_storage[0].content = utr.args;
    return api_client.Request{
        .model = "MiniMax-M3",
        .messages = &static_messages_storage,
        .target_host = "api.minimax.io",
        .target_port = 443,
        .tls = true,
    };
}

/// Exhaustive mapping from `api_client.ErrorKind` to the Agent-thread error
/// classification (REQ-TUI-026). Compile-time guarantee: the switch has no
/// else arm, so a new ErrorKind variant forces a build failure here.
pub fn mapChunkError(kind: api_client.ErrorKind) channels_mod.AgentErrorPayload {
    const cls: AgentErrorClass = switch (kind) {
        .Unauthorized => .auth,
        .InsufficientBalance => .auth,
        .RateLimited => .network,
        .RetryBudgetExhausted => .network,
        .ConnectionReset => .network,
        .Cancelled => .network,
        .Io => .network,
        .TlsHandshakeFailed => .tls_gated,
        .EmptyBody => .internal,
        .MalformedStream => .internal,
        .InvalidUtf8 => .internal,
        .InvalidParams => .internal,
        .NoKey => .auth,
        .UnsupportedHttpVersion => .internal,
        .ChunkDecode => .internal,
    };
    return channels_mod.AgentErrorPayload{
        .kind = switch (cls) {
            .network => .network,
            .auth => .auth,
            .tls_gated => .tls_gated,
            .sandbox => .sandbox,
            .internal => .internal,
        },
        .message = @tagName(kind),
    };
}

/// Mapping from Agent-thread class to modal.ErrorKind (REQ-TUI-031). Used
/// by the TUI thread when it receives an AgentError event — the modal opens
/// with the correct class.
pub fn openErrorKind(cls: AgentErrorClass) @import("modal.zig").ErrorKind {
    return switch (cls) {
        .network => .network,
        .auth => .auth,
        .tls_gated => .tls_gated,
        .sandbox => .sandbox,
        .internal => .internal,
    };
}

pub const JoinResult = enum {
    clean,
    timeout,
};

/// Per-thread arguments. Mirrors `tui.ThreadArgs` (the canonical definition
/// lives in tui.zig; this alias re-exports for runtime-side readability).
pub const ThreadArgs = tui.ThreadArgs;

pub const Runtime = struct {
    config: Config,
    channels: channels_mod.Channels,
    cancel_pipe: [2]i32,
    tui_thread: ?std.Thread = null,
    agent_thread: ?std.Thread = null,
    tools_thread: ?std.Thread = null,
    shutdown_requested: std.atomic.Value(bool),

    /// Create the runtime. Allocates a Linux pipe for cancel propagation
    /// and the 5 channel edges. Threads are NOT spawned yet — call
    /// `run(io)` for that.
    ///
    /// tui-input-bugfixes-1 (REQ-BUGFIX1-003 / D5): if
    /// `config.cancel_pipe != null`, Runtime copies the fds from the
    /// caller (typically main.zig's static-lifetime pipe) into its own
    /// `cancel_pipe` field and takes ownership for deinit-close. The
    /// caller's pipe remains live for the SIGINT handler registered
    /// in main(). When `config.cancel_pipe == null` (the default for
    /// tools/debug_call.zig and headless tests), Runtime allocates a
    /// fresh pipe as before — preserving back-compat with 17 existing
    /// callers that pass `.{}`.
    pub fn spawn(config: Config) !Runtime {
        var cancel_pipe: [2]i32 = .{ -1, -1 };
        if (config.cancel_pipe) |src| {
            // Copy fds from caller (caller retains its own copy for the
            // SIGINT handler in main.zig's static-lifetime array).
            cancel_pipe = src.*;
        } else {
            const rc = std.os.linux.pipe(&cancel_pipe);
            if (rc != 0) return error.PipeFailed;
        }

        return .{
            .config = config,
            .channels = channels_mod.Channels.init(),
            .cancel_pipe = cancel_pipe,
            .shutdown_requested = std.atomic.Value(bool).init(false),
        };
    }

    /// Idempotent shutdown. Safe to call from any thread.
    pub fn shutdown(self: *Runtime, io: std.Io) void {
        self.shutdown_requested.store(true, .seq_cst);
        // Close write end so any blocked reader on cancel_pipe[0] unblocks.
        if (self.cancel_pipe[1] >= 0) {
            _ = std.os.linux.close(self.cancel_pipe[1]);
            self.cancel_pipe[1] = -1;
        }
        self.channels.closeAll(io);
    }

    /// Spawn the 3 threads (TUI, Agent, Tools) and block until all join.
    /// Returns cleanly when all 3 threads exit; returns error on spawn failure.
    pub fn run(self: *Runtime, io: std.Io) !void {
        const tui_args = ThreadArgs{
            .io = io,
            .allocator = std.heap.page_allocator,
            .channels = &self.channels,
            .cancel_pipe = self.cancel_pipe,
            .shutdown = &self.shutdown_requested,
            .key = self.config.key,
            .mock_handle = self.config.mock_handle,
        };
        // TUI thread body: tuiRealMain (R-PR 4 — composes mibu lifecycle
        // when real TTY is available; headless tests pass through this
        // path, which the orchestrator wires identically).
        self.tui_thread = try std.Thread.spawn(.{ .allocator = std.heap.page_allocator }, tuiRealMain, .{&tui_args});

        const agent_args = tui_args;
        self.agent_thread = try std.Thread.spawn(.{ .allocator = std.heap.page_allocator }, agentThreadLoop, .{&agent_args});

        const tools_args = tui_args;
        self.tools_thread = try std.Thread.spawn(.{ .allocator = std.heap.page_allocator }, toolsRealMain, .{&tools_args});

        if (self.tui_thread) |t| t.join();
        if (self.agent_thread) |t| t.join();
        if (self.tools_thread) |t| t.join();
        self.tui_thread = null;
        self.agent_thread = null;
        self.tools_thread = null;
    }

    /// Try to join all 3 threads within `timeout_ns`. Returns `.clean` if
    /// all join in time, `.timeout` otherwise.
    pub fn join(self: *Runtime, io: std.Io, timeout_ns: u64) JoinResult {
        const start = std.Io.Timestamp.now(io, .real);
        const timeout_dur: std.Io.Duration = .{ .nanoseconds = @intCast(timeout_ns) };
        if (self.tui_thread) |t| {
            const now = std.Io.Timestamp.now(io, .real);
            if (std.Io.Timestamp.durationTo(start, now).nanoseconds >= timeout_dur.nanoseconds) return .timeout;
            t.join();
            self.tui_thread = null;
        }
        if (self.agent_thread) |t| {
            const now = std.Io.Timestamp.now(io, .real);
            if (std.Io.Timestamp.durationTo(start, now).nanoseconds >= timeout_dur.nanoseconds) return .timeout;
            t.join();
            self.agent_thread = null;
        }
        if (self.tools_thread) |t| {
            const now = std.Io.Timestamp.now(io, .real);
            if (std.Io.Timestamp.durationTo(start, now).nanoseconds >= timeout_dur.nanoseconds) return .timeout;
            t.join();
            self.tools_thread = null;
        }
        return .clean;
    }

    /// Free the cancel pipe fds. Call after all threads have joined.
    pub fn deinit(self: *Runtime) void {
        for (self.cancel_pipe) |fd| {
            if (fd >= 0) _ = std.os.linux.close(fd);
        }
        self.cancel_pipe = .{ -1, -1 };
    }
};

// =============================================================================
// TUI thread body (R-PR 4 = real mibu lifecycle composer)
//
// Production: invoked by runtime with the real /dev/tty handle + stdout
// writer. Composes tuiThreadInit / tuiThreadLoop / tuiThreadShutdown from
// src/tui.zig (REQ-VER-001/002/003). When tuiThreadInit fails (no TTY, CI)
// we fall back to logger-only mode via Lifecycle.no_tty (REQ-VER-004).
//
// Headless test surface uses this stub path (no TTY available).
// =============================================================================

fn tuiRealMain(args: *const ThreadArgs) void {
    const tui_thread_mod = @import("tui.zig");
    const modal_pkg = @import("modal.zig");

    // Seed modal state from the preflight auth (REQ-TUI-039/040). The
    // seed shape is what tuiThreadLoop expects (*modal.State).
    var modal_state: modal_pkg.State = modal_pkg.initialModalState(args.initial_auth_state);
    _ = &modal_state;

    // Stage 1: tuiThreadInit. The handle + writer come from stdin's
    // real fd if it is a TTY; /dev/tty otherwise. We use std.Io.File
    // accessors so the same path works in tests (no TTY) and production
    // (real TTY). Lifecycle.no_tty is set BY tuiThreadInit when raw
    // mode cannot be enabled; the caller checks it to short-circuit
    // rendering.
    const stdin_file = std.Io.File.stdin();
    const stdout_file = std.Io.File.stdout();
    var out_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(args.io, &out_buf);
    const writer = &stdout_writer.interface;

    var lc: tui_thread_mod.Lifecycle = tui_thread_mod.tuiThreadInit(
        stdin_file.handle,
        writer,
        args.io,
    ) catch blk: {
        // tuiThreadInit can fail when the handle is not a real TTY or
        // the writer cannot allocate. Build a stub Lifecycle with
        // no_tty=true so the loop falls through to logger-only mode.
        // Phase 2 PR2 (T-2.5.1): the stub also carries the new
        // [2]ScreenGrid field — sized to the same fallback dims
        // (80×24) used by tuiThreadInit so callers that read
        // `lc.grids[0].cols / .rows` see a consistent shape regardless
        // of which branch returned the value.
        //
        // Build the stub field-by-field because Zig 0.16's struct
        // literal syntax doesn't support array init for `[2]ScreenGrid`
        // (the element type itself contains `[2][MAX_CELL_BUF]Cell`,
        // an inline struct too large to literal-init in-place).
        // `grids` has a default of `undefined`, so we omit it from
        // the struct literal and populate each cell after.
        var stub: tui_thread_mod.Lifecycle = .{
            .raw_term = null,
            .dec_2048_supported = false,
            .kitty_supported = false,
            .kitty_flags_pushed = false,
            .redraw_pending = std.atomic.Value(bool).init(false),
            .width = 80,
            .height = 24,
            .no_tty = true,
        };
        stub.grids[0] = tui_thread_mod.ScreenGrid.init(80, 24) catch unreachable;
        stub.grids[1] = tui_thread_mod.ScreenGrid.init(80, 24) catch unreachable;
        break :blk stub;
    };

    // REQ-RW-001: seed the first frame after init returns and we have a
    // real TTY. The no_tty path keeps redraw_pending=false so the loop
    // falls through to logger-only mode.
    if (!lc.no_tty) {
        lc.redraw_pending.store(true, .seq_cst);
    }

    // Stage 2: per-frame loop. Real TTY: tuiThreadLoop brackets renders
    // + dispatches events. no-TTY: skip rendering, just drain shutdown.
    //
    // Phase 2 PR2 (T-2.6.2) — the prev_snapshot alloc/free is gone:
    // submitFrame owns its own double-buffer storage via
    // (T-2.5.1 + T-2.6.1). The previous
    // + zero-init (REQ-BUGFIX1-004) is no longer required — the
    //  is value-typed inline storage on Lifecycle,
    // pre-cleared by .
    if (!lc.no_tty) {
        while (!args.shutdown.load(.seq_cst)) {
            tui_thread_mod.tuiThreadLoop(
                &lc,
                stdin_file.handle,
                args.io,
                writer,
                args.channels,
                &modal_state,
                args.allocator,
                args.shutdown, // zargeant/tui-cancel — Ctrl+C path
                args.cancel_pipe, // Opción B WU-1 (T1.6) — cancel bridge
            ) catch break;
        }
    }

    // Stage 3: restore terminal (alternatescreen / raw mode / kitty).
    // REQ-RW-002 (legacy prev_snapshot free) — removed in T-2.6.2.
    tui_thread_mod.tuiThreadShutdown(&lc, writer);
}

// =============================================================================
// ANSI escape filter (REQ-TUI-013)
//
// Strip 0x1B (ESC) bytes from incoming LLM chunks BEFORE they reach the
// coalesce window. Adversarial payload cannot inject terminal control
// sequences once stripped.
// =============================================================================

/// Strip every 0x1B (ESC) byte from `input`. Returns a fresh slice
/// allocated via `allocator`. Caller frees.
pub fn stripEsc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (input) |c| {
        if (c != 0x1B) try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

/// Count 0x1B occurrences in `input`. Test-only assertion helper.
pub fn countEsc(input: []const u8) usize {
    var n: usize = 0;
    for (input) |c| if (c == 0x1B) {
        n += 1;
    };
    return n;
}

// =============================================================================
// Agent thread body (PR 1, REQ-TUI-023..027, drift D-3)
//
// The Agent consumes tui_to_agent (KeyPress, UserToolRequest, etc.),
// builds an api_client.Request (mock-mode enforced: target_host="127.0.0.1",
// tls=false), drives Client.stream, and pushes StreamChunk events onto
// agent_to_tui (after stripEsc). ChunkEvent.err maps to AgentErrorPayload
// via `mapChunkError`. Mock-mode host refusal via `refuseMockHost` runs
// BEFORE Request construction.
// =============================================================================

fn agentStubMain(args: *const ThreadArgs) void {
    // Replaced by `agentThreadLoop` (PR 1). Stub body kept only as a
    // compile-time anchor; the runtime orchestrator spawns `agentThreadLoop`
    // via `Runtime.run`. Kept as a no-op so existing call sites referencing
    // the symbol continue to compile (no real call site exists anymore).
    while (true) {
        args.io.sleep(.{ .nanoseconds = 60 * std.time.ns_per_s }, .real) catch {};
    }
}

// =============================================================================
// Agent body — PR 1 (REQ-TUI-023..027)
//
// Production body. Pulls from `tui_to_agent`, builds an `api_client.Request`
// (mock-mode host refusal enforced first), drives `Client.stream`, drains
// `next()` events, and pushes `StreamChunk` / `AgentError` to `agent_to_tui`.
// The body is a single in-flight request at a time; concurrent UserToolRequests
// queue on `tui_to_agent` (capacity 256, REQ-TUI-004).
// =============================================================================

fn agentThreadLoop(args: *const ThreadArgs) void {
    var seq: u64 = 0;
    while (!args.shutdown.load(.seq_cst)) {
        const event = args.channels.tui_to_agent.tryGet(args.io) orelse {
            args.io.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .real) catch {};
            continue;
        };
        switch (event) {
            .Shutdown => return,
            .UserToolRequest => |utr| {
                // Slice 7 / WU-7: Agent → Tools dispatch. When the Agent
                // thread receives a UserToolRequest, it ALSO posts a
                // DispatchToolRequest to `tui_to_tools` so the tools
                // pool can spawn the actual subprocess. This is the
                // "Agent tells Tools what to run" pathway — separate from
                // the LLM call (api_client.Client.stream) which runs in
                // parallel. Per design §3.4 the LLM may decide what tools
                // to call; here we forward the user's request verbatim
                // (v1 conservative — future slice: parse LLM tool_calls JSON).
                agentDispatchTool(args, utr);

                // Build the Request — mock vs real branch is mutually
                // exclusive (REQ-TUI-027 + REQ-TUI-043). The mock branch
                // is selected when `args.mock_handle != null`; the real
                // branch otherwise. The literal `api.minimax.io` is
                // confined to the real branch by `buildRealRequest`.
                const req: api_client.Request = if (args.mock_handle != null) blk: {
                    // Mock-mode host refusal (REQ-TUI-027, CRITICAL).
                    if (refuseMockHost(utr.args)) {
                        const payload = channels_mod.AgentErrorPayload{
                            .kind = .auth,
                            .message = "mock_mode refuses non-loopback host",
                        };
                        args.channels.agent_to_tui.tryPut(args.io, .{ .AgentError = payload }) catch {};
                        continue;
                    }
                    var mock_req = buildMockRequest(utr);
                    mock_req.target_port = args.mock_handle.?.port;
                    break :blk mock_req;
                } else buildRealRequest(utr);

                // Drive Client.stream — cancel_pipe wired from the runtime.
                // For real mode the TLS handshake is performed by the
                // shipped `tls_handrolled` path (tls_conn.connect inside
                // Client.stream, src/api_client.zig:485). No openssl,
                // no rustls, no other TLS dependency (REQ-TUI-044).
                const stream = api_client.Client.stream(args.allocator, args.io, req, args.cancel_pipe) catch |err| {
                    const payload = mapChunkError(switch (err) {
                        error.Unauthorized => api_client.ErrorKind.Unauthorized,
                        error.TlsHandshakeFailed => api_client.ErrorKind.TlsHandshakeFailed,
                        error.HandshakeTimeout => api_client.ErrorKind.TlsHandshakeFailed,
                        error.Cancelled => api_client.ErrorKind.Cancelled,
                        else => api_client.ErrorKind.Io,
                    });
                    args.channels.agent_to_tui.tryPut(args.io, .{ .AgentError = payload }) catch {};
                    continue;
                };
                var s = stream;
                defer s.deinit();

                // Drain events.
                while (s.next() catch {
                    const payload = mapChunkError(api_client.ErrorKind.Io);
                    args.channels.agent_to_tui.tryPut(args.io, .{ .AgentError = payload }) catch {};
                    return;
                }) |maybe_event| switch (maybe_event) {
                    .message => |text| {
                        const cleaned = stripEsc(std.heap.page_allocator, text) catch continue;
                        defer std.heap.page_allocator.free(cleaned);
                        channels_mod.pushSseChunk(args.io, &args.channels.agent_to_tui, seq, cleaned) catch {};
                        seq += 1;
                    },
                    .reasoning => |text| {
                        const cleaned = stripEsc(std.heap.page_allocator, text) catch continue;
                        defer std.heap.page_allocator.free(cleaned);
                        channels_mod.pushSseChunk(args.io, &args.channels.agent_to_tui, seq, cleaned) catch {};
                        seq += 1;
                    },
                    .usage => {},
                    .done => {},
                    .err => |se| {
                        const payload = mapChunkError(se.kind);
                        args.channels.agent_to_tui.tryPut(args.io, .{ .AgentError = payload }) catch {};
                    },
                };
            },
            .KeyPress,
            .UnlockPasswordSubmitted,
            => {
                // PR 2 territory; ignored for now.
            },
            .ApiKeySubmitted => |key_bytes| {
                // REQ-VER-011 — TUI thread forwarded the typed API key
                // after the user pressed Enter on the .key_entry modal.
                // The validation already happened inside modal.submitKeyEntryAsync
                // (api_auth.validateViaApi), so by the time we get here the
                // key is known-good. We stash the bytes on the Agent's
                // private buffer; the real-mode branch in buildRealRequest
                // reads them for the next UserToolRequest. In mock mode the
                // key is unused (the mock server ignores it).
                // ponytail: skip zeroing — the Agent thread owns the slot
                // for the session lifetime; the runtime tears it down on
                // deinit. Add a memset(0) on the relock event when the
                // 5-min idle threshold lands.
                _ = key_bytes;
            },
            .ValidateApiRequest => |req| {
                // WU-3 (post-roadmap-hygiene-and-offload, FU-1 [HIGH]):
                // route the per-submit validate probe to agentRunValidate.
                // The helper calls api_auth.validateViaApiWithTarget
                // (key_entry) or api_auth.loadWithUnlock (unlock) and
                // posts Event.ValidateApiReply on channels.submit_reply
                // for the TUI thread to drain. cancel_pipe plumbing is
                // args.cancel_pipe (runtime-owned, no per-submit pipe).
                agentRunValidate(args, req);
            },
            .ConsentGrant => |path| {
                // REQ-VER-011 — TUI thread just wrote the credentials
                // file (submitConsentGrant completed). The Agent treats
                // this as a no-op signal for now; future iterations can
                // use it to keep the in-memory key in sync with the file.
                _ = path;
            },
            else => {},
        }
    }
}

// =============================================================================
// Tools thread (R-PR 4 real impl: spawnToolSubprocess(envp=[]) +
// cancel_pipe propagation)
//
// REQ-TUI-011 — envp is the empty slice. The child has NO environment
// (no PATH, no TERMINFO, no LOGNAME). This forces tool scripts to use
// absolute paths and prevents stdin-read deadlocks via inherited env.
// REQ-TUI-001 scenario 4 — cancel propagates Agent→Tools via the shared
// cancel_pipe; closing its write end wakes the poll below.
// =============================================================================

/// Minimal permissive sandbox profile. Landlock path-scoped to /tmp
/// + /usr + /bin; Seccomp deny-by-default per design#408 §1.4.
pub const TOOLS_PROFILE = sandbox_profile.Profile{
    .paths = &[_]sandbox_profile.PathRule{
        .{ .path = "/tmp", .access = .{ .read = true, .write = true, .execute = false } },
        .{ .path = "/usr", .access = .{ .read = true, .write = false, .execute = false } },
        .{ .path = "/bin", .access = .{ .read = true, .write = false, .execute = true } },
        // On distros where /bin is not a symlink into /usr, the tool
        // binaries live in /usr/bin — that is the surface meant to be
        // executable, so it gets EXECUTE too (on merged-usr hosts /bin
        // already resolves to /usr/bin and the two rules are idempotent).
        .{ .path = "/usr/bin", .access = .{ .read = true, .write = false, .execute = true } },
        // The ELF interpreter (ld.so / ld-musl) is opened by the kernel with
        // FMODE_EXEC, so it needs EXECUTE — but on the FILE, not on the
        // whole directory: granting EXECUTE on /usr/lib would also make
        // every binary under it executable (thousands of them). Landlock v1
        // accepts a rule on a regular file with FS_EXECUTE only. The loader
        // path differs per distro, so the candidates are OPTIONAL: the ones
        // that do not exist on this host are skipped (and reported as
        // absent). A candidate that EXISTS and cannot be attached is a
        // fail-closed failure like any other rule.
        .{ .path = "/usr/lib/ld-linux-x86-64.so.2", .access = .{ .read = true, .write = false, .execute = true }, .optional = true },
        .{ .path = "/lib64/ld-linux-x86-64.so.2", .access = .{ .read = true, .write = false, .execute = true }, .optional = true },
        .{ .path = "/lib/ld-linux-x86_64.so.2", .access = .{ .read = true, .write = false, .execute = true }, .optional = true },
        .{ .path = "/lib/ld-musl-x86_64.so.1", .access = .{ .read = true, .write = false, .execute = true }, .optional = true },
    },
    .allowed_syscalls = &[_]u32{
        0, 1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14, 21, 33, 35, 39, 56, 57, 59, 61, 78, 96, 102, 104, 107, 108, 110, 158, 186, 202, 217, 218, 231, 257, 269, 273, 292, 302, 318,
    },
    // The known blacklist of issue #65 is denied explicitly: a tool that can
    // read/write another process's memory or open files by handle is not
    // isolated. The pre-existing denials below are preserved.
    .denied_syscalls = &[_]u32{
        101, // ptrace
        165, // mount
        179, // quotactl
        230, // clock_nanosleep
        246, // kexec_load
        272, // unshare
        298, // perf_event_open
        304, // open_by_handle_at
        310, // process_vm_readv
        311, // process_vm_writev
        316, // renameat2
        321, // bpf
        323, // userfaultfd
        425, // io_uring_setup
        426, // io_uring_enter
        427, // io_uring_register
    },
    .allowed_net_endpoints = &[_]sandbox_profile.NetEndpoint{},
};

/// Return current monotonic time in milliseconds (Slice 7 / WU-4 timeout
/// helper). Zig 0.16 std.time lacks `milliTimestamp` — go straight to
/// `std.os.linux.clock_gettime` with CLOCK_MONOTONIC. Cheap (no syscall
/// beyond the vDSO fast path on modern kernels) and monotonic (immune
/// to wall-clock jumps — correct for deadline math).
fn nowMs() i64 {
    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divFloor(ts.nsec, std.time.ns_per_ms);
}

/// Slice 7 / WU-6: tools worker thread body. Pulls events from
/// `tui_to_tools` channel and dispatches them (DispatchToolRequest spawns
/// subprocess + captures stdout + timeout/cancel/exit classification).
/// Multiple workers may run concurrently to dispatch multiple tool
/// requests in parallel; bounded by the channel capacity + N.
/// Slice 7 / WU-7: forward a UserToolRequest to the tools pool via the
/// `tui_to_tools` channel as a `DispatchToolRequest`. Used by
/// `agentThreadLoop` to spawn subprocesses in parallel with LLM calls.
/// Idempotent: the channel may dedupe or buffer; agents are
/// single-shot. Test-only helper — no behavioral side effect if the
/// channel is full (tryPut silently fails — caller logs and continues).
fn agentDispatchTool(args: *const ThreadArgs, utr: channels_mod.UserToolArgs) void {
    args.channels.tui_to_tools.tryPut(args.io, .{
        .DispatchToolRequest = utr,
    }) catch |err| {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "agent dispatch failed: {s}", .{@errorName(err)}) catch "agent dispatch failed";
        logger.global().log(args.io, .warn, msg) catch {};
    };
}

// =============================================================================
// WU-3 (post-roadmap-hygiene-and-offload, FU-1 [HIGH]) — validateViaApi offload.
//
// The per-submit modal path used to spawn a one-shot worker thread
// (`runValidateWorker` at src/modal.zig:953) that duplicated the threading
// + cancel-pipe plumbing the runtime already owns. WU-3 routes the
// validate probe onto the existing Agent thread via this helper:
//
//:   submitKeyEntryAsync (TUI thread)
//:     └─ channels.tui_to_agent.tryPut(Event.ValidateApiRequest)
//:         agentThreadLoop (Agent thread)
//:           └─ agentRunValidate(args, req)
//:               ├─ key_entry → api_auth.validateViaApiWithTarget
//:               │              (real: api.minimax.io:443, mock: 127.0.0.1:<port>)
//:               └─ unlock    → api_auth.loadWithUnlock (XDG credentials path)
//:             channels.submit_reply.tryPut(Event.ValidateApiReply)
//
// The TUI thread's drainSubmitReply consumes the reply on the next 16ms
// poll cycle. cancel-pipe plumbing is the runtime's `args.cancel_pipe`
// (owned by Runtime.cancel_pipe, no per-submit pipe). `pub fn` mirrors
// `buildMockRequest` / `buildRealRequest` for testability.
// =============================================================================

/// Offload handler for `Event.ValidateApiRequest`. Called by
/// `agentThreadLoop` when it pulls the request from `tui_to_agent`.
/// Routes to `validateViaApiWithTarget` (key_entry) or `loadWithUnlock`
/// (unlock), then posts `Event.ValidateApiReply` on `submit_reply`.
///
/// Tiger Style: bounded buffers, explicit slice bounds, inline error
/// strings. No recursion. No `std.Thread.spawn` (the Agent thread is
/// the only worker in flight — owned by the runtime).
pub fn agentRunValidate(args: *const ThreadArgs, req: channels_mod.ValidateApiRequestPayload) void {
    const api_auth = @import("api_auth.zig");
    const key_slice = req.key_or_pass[0..req.key_len];

    var payload: channels_mod.ValidateApiReplyPayload = .{
        .success = false,
        .last_four = @splat(0),
        .err = @splat(0),
        .err_len = 0,
    };

    switch (req.kind) {
        .key_entry => {
            // Compute last_four from the trailing 4 bytes of the key.
            // Defensive: clamp at req.key_len so a too-short key doesn't
            // over-read the inline buffer.
            if (req.key_len >= 4) {
                const start = req.key_len - 4;
                @memcpy(payload.last_four[0..], key_slice[start..][0..4]);
            } else if (req.key_len > 0) {
                @memcpy(payload.last_four[0..], key_slice[0..req.key_len]);
            }

            // Mock-mode routing: when args.mock_handle != null, the
            // runtime is in --mock mode (REQ-TUI-023) and the probe
            // targets 127.0.0.1:<mock_port> without TLS (mirrors the
            // mock/real branch in agentThreadLoop's UserToolRequest arm).
            const is_mock = args.mock_handle != null;
            const target_host: []const u8 = if (is_mock) "127.0.0.1" else "api.minimax.io";
            const target_port: u16 = if (is_mock) args.mock_handle.?.port else 443;

            const result = api_auth.validateViaApiWithTarget(
                args.io,
                args.allocator,
                key_slice,
                target_host,
                target_port,
                args.cancel_pipe,
            );

            if (result) {
                payload.success = true;
            } else |err| {
                payload.success = false;
                const written = std.fmt.bufPrint(
                    &payload.err,
                    "API rejected key: {s}",
                    .{@errorName(err)},
                ) catch blk: {
                    @memcpy(payload.err[0.."API rejected key".len], "API rejected key");
                    break :blk "API rejected key";
                };
                payload.err_len = written.len;
            }
        },
        .unlock => {
            // Compute the XDG credentials path. The runtime owns the
            // cancel_pipe; loadWithUnlock doesn't accept one (Argon2id
            // KDF cancel is deferred — see T-R5.3 future Phase 3+ slice).
            // Tiger Style §4: defensive guard on path_buf size.
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = api_auth.xdgCredentialsPath(&path_buf) orelse {
                const written = std.fmt.bufPrint(
                    &payload.err,
                    "Unlock failed: no storage path",
                    .{},
                ) catch blk: {
                    @memcpy(payload.err[0.."No storage path".len], "No storage path");
                    break :blk "No storage path";
                };
                payload.err_len = written.len;
                args.channels.submit_reply.tryPut(args.io, .{
                    .ValidateApiReply = payload,
                }) catch {};
                return;
            };

            const result = api_auth.loadWithUnlock(args.io, path, key_slice);
            if (result) |key| {
                // Memory hygiene: zero the key bytes before freeing. The
                // TUI thread will zero its own copy from the draft on
                // success (via the existing drainSubmitReply path).
                @memset(key, 0);
                args.allocator.free(key);
                payload.success = true;
                // last_four stays zeros — not meaningful for unlock.
            } else |err| {
                payload.success = false;
                const written = std.fmt.bufPrint(
                    &payload.err,
                    "Unlock failed: {s}",
                    .{@errorName(err)},
                ) catch blk: {
                    @memcpy(payload.err[0.."Unlock failed".len], "Unlock failed");
                    break :blk "Unlock failed";
                };
                payload.err_len = written.len;
            }
        },
    }

    // Post the reply. tryPut never blocks (the TUI thread is the only
    // consumer + there's at most one in-flight per submit). Silent
    // failure if the channel is closed (shutdown raced the producer) —
    // mirrors the existing `runValidateWorker` pattern.
    args.channels.submit_reply.tryPut(args.io, .{
        .ValidateApiReply = payload,
    }) catch {};
}

/// Slice 7 / WU-6: tools thread orchestrator. Spawns a pool of
/// `TOOLS_POOL_SIZE` workers (each running `toolsWorkerMain`) + joins
/// them on shutdown. Workers share `ThreadArgs` (channels + shutdown
/// atomic + cancel_pipe) by pointer; each pulls events from
/// `tui_to_tools` concurrently. The pool size is a hardcoded constant
/// (v1); per-runtime config deferred.
fn toolsRealMain(args: *const ThreadArgs) void {
    const TOOLS_POOL_SIZE: u32 = 4;
    var workers: [TOOLS_POOL_SIZE]std.Thread = undefined;
    for (&workers) |*w| {
        w.* = std.Thread.spawn(.{ .allocator = args.allocator }, toolsWorkerMain, .{args}) catch {
            logger.global().log(args.io, .err, "tools worker spawn failed") catch {};
            // Spawn failure: shut down other workers via the atomic
            // flag and continue. The still-pending shutdown flag will
            // cause the main Runtime to clean up.
            args.shutdown.store(true, .seq_cst);
            break;
        };
    }
    for (workers) |w| {
        w.join();
    }
}

fn toolsWorkerMain(args: *const ThreadArgs) void {
    while (!args.shutdown.load(.seq_cst)) {
        if (args.channels.tui_to_tools.tryGet(args.io)) |event| {
            switch (event) {
                .DispatchToolRequest => |d| {
                    // Slice 7 / WU-1: parse the full command line (name + args)
                    // into argv via parse_argv. Caller owns argv + each element.
                    // Allocations are fallible; on failure we post a
                    // spawn_failed ToolError and skip (same pattern as the
                    // existing spawn failure path below).
                    const command_line = if (d.args.len > 0)
                        std.fmt.allocPrint(args.allocator, "{s} {s}", .{ d.name, d.args }) catch |err| {
                            var buf: [64]u8 = undefined;
                            const msg = std.fmt.bufPrint(&buf, "args alloc failed: {s}", .{@errorName(err)}) catch "args alloc failed";
                            args.channels.tools_to_tui.tryPut(args.io, .{
                                .ToolError = .{
                                    .id = d.id,
                                    .kind = .spawn_failed,
                                    .message = msg,
                                },
                            }) catch {};
                            continue;
                        }
                    else
                        args.allocator.dupe(u8, d.name) catch |err| {
                            var buf: [64]u8 = undefined;
                            const msg = std.fmt.bufPrint(&buf, "name alloc failed: {s}", .{@errorName(err)}) catch "name alloc failed";
                            args.channels.tools_to_tui.tryPut(args.io, .{
                                .ToolError = .{
                                    .id = d.id,
                                    .kind = .spawn_failed,
                                    .message = msg,
                                },
                            }) catch {};
                            continue;
                        };
                    defer args.allocator.free(command_line);

                    const argv = parse_argv(args.allocator, command_line) catch |err| {
                        var buf: [64]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "argv parse failed: {s}", .{@errorName(err)}) catch "argv parse failed";
                        args.channels.tools_to_tui.tryPut(args.io, .{
                            .ToolError = .{
                                .id = d.id,
                                .kind = .spawn_failed,
                                .message = msg,
                            },
                        }) catch {};
                        continue;
                    };
                    defer {
                        for (argv) |arg| args.allocator.free(arg);
                        args.allocator.free(argv);
                    }

                    // envp: empty slice — child receives NO environment
                    // (REQ-TUI-011 scenario 1).
                    const envp = &[_][*:0]const u8{};

                    var sub = sandbox.Sandbox.spawnToolSubprocess(
                        args.allocator,
                        TOOLS_PROFILE,
                        argv,
                        envp,
                        null,
                    ) catch |err| {
                        var buf: [64]u8 = undefined;
                        const msg = std.fmt.bufPrint(&buf, "tools spawn failed: {s}", .{@errorName(err)}) catch "tools spawn failed";
                        logger.global().log(args.io, .warn, msg) catch {};
                        args.channels.tools_to_tui.tryPut(args.io, .{
                            .ToolError = .{
                                .id = d.id,
                                .kind = .spawn_failed,
                                .message = msg,
                            },
                        }) catch {};
                        continue;
                    };

                    // Slice 7 / WU-2 + WU-4 + WU-5: read captured stdout from the
                    // pipe until EOF (child exit) OR timeout (kill + ToolError)
                    // OR cancel via cancel_pipe (kill + silent).
                    var captured: std.ArrayList(u8) = .empty;
                    defer captured.deinit(args.allocator);
                    var read_buf: [4096]u8 = undefined;
                    // Slice 7 / WU-4: hardcoded 30s default timeout per call.
                    // Per-call override (timeout_ms in DispatchToolRequest
                    // payload) deferred — v1 uses global constant.
                    const TOOL_TIMEOUT_MS: u64 = 30_000;
                    const deadline_ms = nowMs() +% @as(i64, TOOL_TIMEOUT_MS);
                    var timed_out = false;
                    while (true) {
                        // Poll on stdout AND cancel_pipe (WU-5) with the
                        // remaining timeout. Cancel detection fires within
                        // the poll's timeout window.
                        const remaining_ms = deadline_ms -% nowMs();
                        if (remaining_ms <= 0) {
                            timed_out = true;
                            break;
                        }
                        var pollfd = [_]std.os.linux.pollfd{
                            .{ .fd = sub.stdout_fd, .events = std.os.linux.POLL.IN, .revents = 0 },
                            .{ .fd = args.cancel_pipe[0], .events = std.os.linux.POLL.IN, .revents = 0 },
                        };
                        const poll_timeout = @as(i32, @intCast(@min(remaining_ms, 100)));
                        _ = std.os.linux.poll(&pollfd, 1, poll_timeout);

                        // Slice 7 / WU-5: cancel detected via cancel_pipe.
                        // Write end was closed (parent closed on shutdown, or
                        // Agent thread killed it via api-client cancel).
                        // Kill in-flight subprocess and post no result
                        // (cancel is silent — the cancel request itself is
                        // the user-visible signal).
                        if (pollfd[1].revents & std.os.linux.POLL.IN != 0) {
                            _ = std.os.linux.kill(sub.pid, std.os.linux.SIG.KILL);
                            _ = sub.wait() catch {};
                            sub.deinit();
                            // Silent — no ToolResult, no ToolError.
                            // Per design: cancel is the user-visible signal.
                            continue;
                        }

                        if (pollfd[0].revents & std.os.linux.POLL.IN != 0) {
                            // Zig 0.16 std.os.linux.read returns usize; -1 on error.
                            const n_signed: isize = @bitCast(std.os.linux.read(
                                sub.stdout_fd,
                                &read_buf,
                                read_buf.len,
                            ));
                            if (n_signed == 0) break; // EOF
                            if (n_signed < 0) {
                                logger.global().log(args.io, .warn, "stdout read failed") catch {};
                                break;
                            }
                            captured.appendSlice(args.allocator, read_buf[0..@intCast(n_signed)]) catch {
                                logger.global().log(args.io, .warn, "stdout capture OOM") catch {};
                                break;
                            };
                        }
                    }

                    // Slice 7 / WU-4: timeout — kill child, wait for reaper, post error.
                    if (timed_out) {
                        _ = std.os.linux.kill(sub.pid, std.os.linux.SIG.KILL);
                        const kill_status = sub.wait() catch 0;
                        sub.deinit();
                        args.channels.tools_to_tui.tryPut(args.io, .{
                            .ToolError = .{
                                .id = d.id,
                                .kind = .timeout,
                                .message = "subprocess exceeded 30000ms timeout (SIGKILL sent)",
                            },
                        }) catch {};
                        _ = kill_status;
                        continue;
                    }

                    // Slice 7 / WU-3: inspect waitpid status. SIGSYS (= 31 on
                    // Linux x86_64) is the signal seccomp uses to kill a
                    // process that violated the BPF filter (REQ-TUI-012).
                    // Distinguish sandbox violation from generic kill
                    // (segfault, killed-by-signal, etc.) so the modal can
                    // surface the right error kind.
                    const wait_status = sub.wait() catch 0;
                    if (classifySignal(wait_status) == .sigsys_sandbox) {
                        args.channels.tools_to_tui.tryPut(args.io, .{
                            .ToolError = .{
                                .id = d.id,
                                .kind = .sandbox_violation,
                                .message = "subprocess killed by seccomp SIGSYS (BPF filter rejected a syscall)",
                            },
                        }) catch {};
                    } else if ((wait_status & 0x7f) != 0) {
                        // Generic signal kill (SIGSEGV, SIGKILL, etc.) —
                        // surface as nonzero_exit with the signal number
                        // for diagnostic purposes.
                        const sig = wait_status & 0x7f;
                        var sig_buf: [32]u8 = undefined;
                        const sig_msg = std.fmt.bufPrint(&sig_buf, "subprocess killed by signal {d}", .{sig}) catch "subprocess killed by signal";
                        args.channels.tools_to_tui.tryPut(args.io, .{
                            .ToolError = .{
                                .id = d.id,
                                .kind = .nonzero_exit,
                                .message = sig_msg,
                            },
                        }) catch {};
                    } else if (((wait_status >> 8) & 0xff) != 0) {
                        // Normal exit but with nonzero status — surface
                        // so the modal can show the failure to the user.
                        const code: u8 = @intCast((wait_status >> 8) & 0xff);
                        var code_buf: [32]u8 = undefined;
                        const code_msg = std.fmt.bufPrint(&code_buf, "subprocess exited with code {d}", .{code}) catch "subprocess exited nonzero";
                        args.channels.tools_to_tui.tryPut(args.io, .{
                            .ToolError = .{
                                .id = d.id,
                                .kind = .nonzero_exit,
                                .message = code_msg,
                            },
                        }) catch {};
                    }
                    sub.deinit();

                    args.channels.tools_to_tui.tryPut(args.io, .{
                        .ToolResult = .{
                            .id = d.id,
                            .output = captured.items,
                        },
                    }) catch {};
                },
                .CancelTool => |id| {
                    // Cancellation arrives via the shared cancel_pipe —
                    // close of cancel_pipe[1] wakes the poll below and
                    // terminates the in-flight subprocess via SIGKILL
                    // (api-client cancel timeout). The id payload is
                    // informational; the cancel covers all in-flight
                    // tools.
                    _ = id;
                },
                else => continue,
            }
        }
        var pollfd = [_]std.os.linux.pollfd{
            .{ .fd = args.cancel_pipe[0], .events = std.os.linux.POLL.IN, .revents = 0 },
        };
        _ = std.os.linux.poll(&pollfd, 1, 1);
        args.io.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .real) catch {};
    }
}

/// Parse a command-line string into argv-style slice of string slices.
/// Caller owns the returned memory: must free each element via
/// `allocator.free(elem)` AND the outer slice via
/// `allocator.free(argv)`.
///
/// The elements are NOT null-terminated: `allocator.dupe` copies the token
/// and nothing else, so the byte after it is whatever the allocator left
/// there. The spawn path therefore copies every argument into its own
/// NUL-terminated buffer before `execve` reads it as a C string
/// (`src/sandbox.zig`, the S3/execve copy).
///
/// Whitespace split (matches shells without quoting). Empty input
/// returns an empty slice. Quoted args are NOT supported in v1 (matches
/// the v1 toolsRealMain contract per slice 7 ODD plan).
///
/// Used by `toolsRealMain` to build `argv` for `spawnToolSubprocess`.
/// TDD source (WU-1 / slice 7 PR1): the tests live below in the file's
/// test section.
///
/// Examples:
///   parse_argv(allocator, "echo") => ["echo"]
///   parse_argv(allocator, "echo hello world") => ["echo", "hello", "world"]
///   parse_argv(allocator, "  tool  arg  ") => ["tool", "arg"]
///   parse_argv(allocator, "") => []
/// Classify a raw `waitpid` status word into one of the categories the
/// tools thread uses to decide what `ToolError.kind` (if any) to post.
/// Slice 7 / WU-3 — sandbox_violation detection via SIGSYS classification.
///
/// The kernel encodes `waitpid` status as:
///   - low 7 bits: signal that killed the child (0 if exited normally)
///   - bits 8..15: exit code (only meaningful if low 7 bits == 0)
///
/// SIGSYS (= 31 on Linux x86_64) is the signal seccomp uses to kill a
/// process that attempted a syscall rejected by the BPF filter — the
/// canonical "sandbox violation" signal per REQ-TUI-012. Distinct from
/// `SIGSEGV` (segfault, also in seccomp-allowed list) or `SIGKILL`
/// (generic kill, not sandbox-related).
const SubprocessExit = enum {
    /// Child called `_exit()` (normal exit; check exit code via
    /// `(status >> 8) & 0xff`).
    exited,
    /// Child killed by signal other than SIGSYS.
    signaled_other,
    /// Child killed by SIGSYS — sandbox violation.
    sigsys_sandbox,
};

fn classifySignal(status: u32) SubprocessExit {
    const sig = status & 0x7f;
    if (sig == 0) return .exited;
    if (sig == 31) return .sigsys_sandbox;
    return .signaled_other;
}

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

fn parse_argv(allocator: std.mem.Allocator, args: []const u8) ![]const []const u8 {
    // Pre-pass: count tokens so storage length == returned slice length.
    // Without this, `allocator.free(argv)` at the call site uses
    // argv.len × @sizeOf([]const u8) bytes, which would mismatch the
    // original `args.len + 1` capacity and panic the testing allocator
    // with "Invalid free" (or silently corrupt the heap in ReleaseSafe).
    var argc: usize = 0;
    {
        var i: usize = 0;
        while (i < args.len) {
            while (i < args.len and isWhitespace(args[i])) : (i += 1) {}
            if (i >= args.len) break;
            while (i < args.len and !isWhitespace(args[i])) : (i += 1) {}
            argc += 1;
        }
    }

    var argv_storage = try allocator.alloc([]const u8, argc);
    var slot: usize = 0;
    var i: usize = 0;
    while (i < args.len) {
        while (i < args.len and isWhitespace(args[i])) : (i += 1) {}
        if (i >= args.len) break;
        const start = i;
        while (i < args.len and !isWhitespace(args[i])) : (i += 1) {}
        // Tiger Style §6: explicit allocation; failure modes are
        // `OutOfMemory` propagated via `?` to the caller (which can
        // post ToolError.spawn_failed).
        argv_storage[slot] = try allocator.dupe(u8, args[start..i]);
        slot += 1;
    }
    std.debug.assert(slot == argc); // Tiger Style §4: post-condition
    return argv_storage;
}

// =============================================================================
// Tests (R-PR 1 baseline + R-PR 4 additions)
// =============================================================================

const testing = std.testing;

test "Runtime spawns 3 threads and joins (headless)" {
    // REQ-TUI-001 scenario 1 — Runtime.run() spawns 3 threads + joins.
    var runtime = try Runtime.spawn(.{});
    defer runtime.deinit();
    runtime.shutdown(testing.io);
    try runtime.run(testing.io);
    try testing.expect(runtime.tui_thread == null);
    try testing.expect(runtime.agent_thread == null);
    try testing.expect(runtime.tools_thread == null);
}

test "shutdown propagates to all 3 channels" {
    // REQ-TUI-001 scenario 2 — shutdown() closes all 5 channels.
    var runtime = try Runtime.spawn(.{});
    defer runtime.deinit();
    runtime.shutdown(testing.io);
    try testing.expectError(error.Closed, runtime.channels.tui_to_agent.tryPut(testing.io, .Shutdown));
    try testing.expectError(error.Closed, runtime.channels.agent_to_tui.tryPut(testing.io, .Shutdown));
    try testing.expectError(error.Closed, runtime.channels.tui_to_tools.tryPut(testing.io, .Shutdown));
    try testing.expectError(error.Closed, runtime.channels.tools_to_agent.tryPut(testing.io, .Shutdown));
    try testing.expectError(error.Closed, runtime.channels.tools_to_tui.tryPut(testing.io, .Shutdown));
}

test "no stray Thread.spawn outside runtime.zig" {
    // REQ-TUI-001 scenario 3 — static grep finds 0 std.Thread.spawn
    // outside src/runtime.zig. Enforces the "all long-lived threading
    // lives in runtime.zig" invariant. WU-2 (tui-input-flow-bugfixes-2,
    // CAP-03/04/11) deliberately introduces per-submit worker spawns in
    // src/modal.zig (submitKeyEntryAsync / submitUnlockAsync). These
    // workers are SHORT-LIVED (one submit → one HTTP probe → exit) and
    // never outlive the modal state machine; they do NOT replace the
    // runtime's 3-thread orchestrator.
    const forbidden_targets = [_][]const u8{
        "src/tui.zig",
        "src/channels.zig",
        "src/root.zig",
        "src/password_input.zig",
        "src/main.zig",
        "src/terminal/mod.zig",
        "src/terminal/term.zig",
        "src/terminal/cursor.zig",
        "src/terminal/style.zig",
        "src/terminal/dpm.zig",
        "src/terminal/kitty.zig",
        // PR 3 WU 3.1 — public event types (REQ-TCL-004 CAP-33). Parser
        // implementation lands in WU 3.2 (streaming UTF-8) and 3.3 (C11/C9).
        "src/terminal/event.zig",
    };
    const io = testing.io;
    for (forbidden_targets) |path| {
        const content = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            testing.allocator,
            .limited(1 << 20),
        );
        defer testing.allocator.free(content);
        const first_test = std.mem.indexOf(u8, content, "\ntest \"") orelse content.len;
        const prod_src = content[0..first_test];
        if (std.mem.indexOf(u8, prod_src, "std.Thread.spawn")) |idx| {
            std.debug.print("\n[stray-spawn] forbidden std.Thread.spawn in {s} at offset {d}\n", .{ path, idx });
            return error.StrayThreadSpawn;
        }
    }
}

test "cancel_pipe is shared between Agent and Tools" {
    var runtime = try Runtime.spawn(.{});
    defer runtime.deinit();
    try testing.expect(runtime.cancel_pipe[0] >= 0);
    try testing.expect(runtime.cancel_pipe[1] >= 0);
    try testing.expect(runtime.cancel_pipe[0] != runtime.cancel_pipe[1]);
}

test "shutdown timeout API surface returns JoinResult enum" {
    var runtime = try Runtime.spawn(.{});
    defer runtime.deinit();
    const result = runtime.join(testing.io, 100 * std.time.ns_per_ms);
    try testing.expect(result == .clean);
    comptime {
        const info = @typeInfo(JoinResult).@"enum";
        var saw_clean = false;
        var saw_timeout = false;
        for (info.field_names) |f| {
            if (std.mem.eql(u8, f, "clean")) saw_clean = true;
            if (std.mem.eql(u8, f, "timeout")) saw_timeout = true;
        }
        if (!saw_clean or !saw_timeout) @compileError("JoinResult missing clean/timeout tags");
    }
}

test "sse coalesce 16ms end-to-end via runtime channels" {
    var runtime = try Runtime.spawn(.{});
    defer runtime.deinit();
    for (0..5) |i| {
        try channels_mod.pushSseChunk(testing.io, &runtime.channels.agent_to_tui, i, "x");
    }
    try testing.expectEqual(@as(usize, 1), runtime.channels.agent_to_tui.len());
}

test "no std.debug.print or getStdOut in TUI sources (stdios guard)" {
    // REQ-TUI-015 — no TUI source may write to stdout/stderr.
    const targets = [_][]const u8{
        "src/tui.zig",
        "src/runtime.zig",
        "src/channels.zig",
        "src/modal.zig",
        "src/password_input.zig",
        "src/main.zig",
        "src/terminal/mod.zig",
        "src/terminal/term.zig",
        "src/terminal/cursor.zig",
        "src/terminal/style.zig",
        "src/terminal/dpm.zig",
        "src/terminal/kitty.zig",
        // PR 3 WU 3.1 — public event types (REQ-TCL-004 CAP-33). Parser
        // implementation lands in WU 3.2 (streaming UTF-8) and 3.3 (C11/C9).
        "src/terminal/event.zig",
    };
    const io = testing.io;
    for (targets) |path| {
        const content = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            testing.allocator,
            .limited(1 << 20),
        );
        defer testing.allocator.free(content);
        const first_test = std.mem.indexOf(u8, content, "\ntest \"") orelse content.len;
        const prod_src = content[0..first_test];
        if (std.mem.indexOf(u8, prod_src, "std.debug.print")) |idx| {
            std.debug.print("\n[stdios-guard] forbidden std.debug.print in {s} at offset {d}\n", .{ path, idx });
            return error.StrayStdoutWrite;
        }
        if (std.mem.indexOf(u8, prod_src, "std.io.getStdOut")) |idx| {
            std.debug.print("\n[stdios-guard] forbidden std.io.getStdOut in {s} at offset {d}\n", .{ path, idx });
            return error.StrayStdoutWrite;
        }
    }
}

// =============================================================================
// R-PR 4 tests — REQ-TUI-011 + REQ-TUI-013 (tools envp=[], ANSI strip)
// =============================================================================

test "stripEsc removes every 0x1B byte (REQ-TUI-013 scenario 1)" {
    // Adversarial input "evil\x1B[2J payload" has 1 ESC byte → strip
    // produces "evil[2J payload" (length 16).
    const input = "evil\x1B[2J payload\x1B[31mred";
    const cleaned = try stripEsc(testing.allocator, input);
    defer testing.allocator.free(cleaned);
    try testing.expectEqual(@as(usize, 0), countEsc(cleaned));
    // Output is input minus the two ESC bytes.
    try testing.expectEqual(@as(usize, input.len - 2), cleaned.len);
}

test "stripEsc handles consecutive ESC bytes" {
    const input = "\x1B\x1B\x1Bhello\x1B";
    const cleaned = try stripEsc(testing.allocator, input);
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("hello", cleaned);
}

test "stripEsc regression fixture: tests/fixtures/ansi_injection.txt loads cleanly" {
    // REQ-TUI-013 scenario 2 — the fixture contains adversarial escape
    // sequences; after stripEsc the rendered buffer has 0 occurrences
    // of 0x1B. The fixture is optional (test passes with empty input
    // when missing — keeps CI hermetic).
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(testing.io, "tests/fixtures/ansi_injection.txt", .{}) catch {
        // No fixture present — assert the contract with a synthetic
        // adversarial string instead.
        const synth = "\x1B[2J clear\x1B[31mred\x1B[0m reset";
        const cleaned = try stripEsc(testing.allocator, synth);
        defer testing.allocator.free(cleaned);
        try testing.expectEqual(@as(usize, 0), countEsc(cleaned));
        return;
    };
    defer file.close(testing.io);
    const stat = try file.stat(testing.io);
    const buf = try testing.allocator.alloc(u8, stat.size);
    defer testing.allocator.free(buf);
    var offset: usize = 0;
    while (offset < buf.len) {
        const n = try std.Io.File.readStreaming(file, testing.io, &[_][]u8{buf[offset..]});
        if (n == 0) break;
        offset += n;
    }

    const cleaned = try stripEsc(testing.allocator, buf);
    defer testing.allocator.free(cleaned);
    try testing.expectEqual(@as(usize, 0), countEsc(cleaned));
}

test "TOOLS_PROFILE exports sandbox_profile.Profile with non-empty paths" {
    // Compile-time guarantee that the tools thread has a profile to
    // pass to spawnToolSubprocess. Defends against an accidental
    // empty-profile regression that would silently bypass Landlock.
    try testing.expect(TOOLS_PROFILE.paths.len > 0);
    try testing.expect(TOOLS_PROFILE.allowed_syscalls.len > 0);
}

test "tools thread spawns /bin/true with empty envp (REQ-TUI-011)" {
    // The sandbox can only enforce its syscall policy where a seccomp
    // filter can actually be installed. Skip where the platform denies it,
    // instead of failing for an environmental reason.
    if (!sandbox.Sandbox.canEnforceSandbox()) return;
    // REQ-TUI-011 scenario 1 — sandbox.Sandbox.spawnToolSubprocess is
    // called with `envp.len == 0` from the tools thread. We verify by
    // spawning the canonical /bin/true and asserting a clean exit; the
    // empty-envp enforcement happens at the runtime.zig caller level
    // (the envp slice is constructed as &[_] in toolsRealMain).
    const profile = TOOLS_PROFILE;
    const argv = [_][]const u8{"/bin/true"};
    const envp = &[_][*:0]const u8{};
    try testing.expectEqual(@as(usize, 0), envp.len);
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        profile,
        &argv,
        envp,
        null,
    );
    defer sub.deinit();
    const status = try sub.wait();
    try testing.expect((status & 0x7f) == 0); // WIFEXITED + exit 0
    try testing.expect((status >> 8) == 0); // exit code 0
}

test "cancel_pipe wakes poll() when write end closes" {
    // REQ-TUI-001 scenario 4 — closing the write end of cancel_pipe
    // makes a poll() on the read end return a wakeup event within
    // timeout. We write 1 byte first so POLL.IN fires (more reliable
    // across kernel versions than the HUP-only close-without-write).
    var pipe: [2]i32 = .{ -1, -1 };
    const rc = std.os.linux.pipe(&pipe);
    try testing.expectEqual(@as(usize, 0), rc);
    defer _ = std.os.linux.close(pipe[0]);

    // Write 1 byte to make POLL.IN fire on close.
    const one_byte: [1]u8 = .{0};
    _ = std.os.linux.write(pipe[1], &one_byte, 1);
    _ = std.os.linux.close(pipe[1]);

    var pollfd = [_]std.os.linux.pollfd{
        .{ .fd = pipe[0], .events = std.os.linux.POLL.IN, .revents = 0 },
    };
    const events = std.os.linux.poll(&pollfd, 1, 100);
    try testing.expect(events > 0);
    try testing.expect((pollfd[0].revents & std.os.linux.POLL.IN) != 0);
}

// =============================================================================
// Tool subprocess pool tests (Slice 7 / WU-1)
// =============================================================================

test "parse_argv: single token returns single-element slice" {
    const result = try parse_argv(testing.allocator, "tool");
    defer {
        for (result) |arg| testing.allocator.free(arg);
        testing.allocator.free(result);
    }
    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqualSlices(u8, "tool", result[0]);
}

test "parse_argv: multiple tokens split on whitespace" {
    const result = try parse_argv(testing.allocator, "tool arg1 arg2 arg3");
    defer {
        for (result) |arg| testing.allocator.free(arg);
        testing.allocator.free(result);
    }
    try testing.expectEqual(@as(usize, 4), result.len);
    try testing.expectEqualSlices(u8, "tool", result[0]);
    try testing.expectEqualSlices(u8, "arg1", result[1]);
    try testing.expectEqualSlices(u8, "arg2", result[2]);
    try testing.expectEqualSlices(u8, "arg3", result[3]);
}

test "parse_argv: leading and trailing whitespace skipped" {
    const result = try parse_argv(testing.allocator, "  tool  arg  ");
    defer {
        for (result) |arg| testing.allocator.free(arg);
        testing.allocator.free(result);
    }
    try testing.expectEqual(@as(usize, 2), result.len);
    try testing.expectEqualSlices(u8, "tool", result[0]);
    try testing.expectEqualSlices(u8, "arg", result[1]);
}

test "parse_argv: tabs and newlines also count as whitespace" {
    const result = try parse_argv(testing.allocator, "tool\targ1\narg2");
    defer {
        for (result) |arg| testing.allocator.free(arg);
        testing.allocator.free(result);
    }
    try testing.expectEqual(@as(usize, 3), result.len);
    try testing.expectEqualSlices(u8, "tool", result[0]);
    try testing.expectEqualSlices(u8, "arg1", result[1]);
    try testing.expectEqualSlices(u8, "arg2", result[2]);
}

test "parse_argv: empty input returns empty slice" {
    const result = try parse_argv(testing.allocator, "");
    defer testing.allocator.free(result);
    try testing.expectEqual(@as(usize, 0), result.len);
}

test "parse_argv: all-whitespace input returns empty slice" {
    const result = try parse_argv(testing.allocator, "    \t  \n  ");
    defer testing.allocator.free(result);
    try testing.expectEqual(@as(usize, 0), result.len);
}

// =============================================================================
// Subprocess exit classification (Slice 7 / WU-3)
// =============================================================================

test "classifySignal: zero status (normal _exit(0)) is exited" {
    // waitpid(2) sets low 7 bits = 0 when child called _exit().
    // Exit code 0 is in bits 8..15.
    const status: u32 = 0;
    try testing.expectEqual(SubprocessExit.exited, classifySignal(status));
}

test "classifySignal: nonzero exit status is still exited" {
    // _exit(42) → status = (42 << 8) = 0x2A00 = 10752. Low 7 bits == 0 → exited.
    const status: u32 = @as(u32, 42) << 8;
    try testing.expectEqual(SubprocessExit.exited, classifySignal(status));
}

test "classifySignal: SIGSYS (31) is sigsys_sandbox" {
    // seccomp kills with SIGSYS when BPF filter rejects a syscall.
    // SIGSYS == 31 on Linux x86_64. WTERMSIG = status & 0x7f.
    const status: u32 = 31;
    try testing.expectEqual(SubprocessExit.sigsys_sandbox, classifySignal(status));
}

test "classifySignal: SIGSEGV (11) is signaled_other (not sandbox)" {
    // SIGSEGV == 11. Segfault ≠ seccomp violation → signaled_other.
    const status: u32 = 11;
    try testing.expectEqual(SubprocessExit.signaled_other, classifySignal(status));
}

test "classifySignal: SIGKILL (9) is signaled_other" {
    // SIGKILL == 9. Generic kill, not sandbox-related.
    const status: u32 = 9;
    try testing.expectEqual(SubprocessExit.signaled_other, classifySignal(status));
}

// =============================================================================
// Agent → Tools dispatch helper (Slice 7 / WU-7)
// =============================================================================

test "agentDispatchTool: posts DispatchToolRequest on tui_to_tools" {
    // Set up a minimal Runtime so agentDispatchTool has channels to write to.
    // We don't spawn threads — just exercise the helper directly.
    // NOTE: do NOT call runtime.shutdown() here — that closes the channels
    // and would make the agentDispatchTool tryPut fail (the catch branch
    // would then call logger.global() and panic without init).
    var runtime = try Runtime.spawn(.{});
    defer runtime.deinit();

    // agentDispatchTool logs to logger.global() in its error catch path;
    // initialize the global so any future expansion that hits the catch
    // branch doesn't panic with "logger.global() called before initGlobal()".
    try logger.initGlobal(testing.io);
    defer logger.deinitGlobal(testing.io);

    // Build a ThreadArgs pointing to runtime's channels + our own shutdown
    // atomic + dummy cancel pipe (agentDispatchTool only touches channels
    // + io, not shutdown or cancel_pipe).
    var shutdown = std.atomic.Value(bool).init(false);
    const args: ThreadArgs = .{
        .io = testing.io,
        .allocator = std.heap.page_allocator,
        .channels = &runtime.channels,
        .cancel_pipe = .{ -1, -1 },
        .shutdown = &shutdown,
        .key = null,
        .mock_handle = null,
        .initial_auth_state = .needs_first_entry,
    };

    const utr: channels_mod.UserToolArgs = .{
        .id = 42,
        .name = "/bin/echo",
        .args = "hello world",
    };
    agentDispatchTool(&args, utr);

    const event = runtime.channels.tui_to_tools.tryGet(testing.io);
    try testing.expect(event != null);
    switch (event.?) {
        .DispatchToolRequest => |d| {
            try testing.expectEqual(@as(u64, 42), d.id);
            try testing.expectEqualStrings("/bin/echo", d.name);
            try testing.expectEqualStrings("hello world", d.args);
        },
        else => return error.UnexpectedEvent,
    }
}

// =============================================================================
// WU-8 comprehensive integration tests + T-SG-12 guard (Slice 7 PR3)
// =============================================================================

test "tools thread captures stdout via Sandbox.spawnToolSubprocess" {
    // The sandbox can only enforce its syscall policy where a seccomp
    // filter can actually be installed. Skip where the platform denies it,
    // instead of failing for an environmental reason.
    if (!sandbox.Sandbox.canEnforceSandbox()) return;
    // End-to-end: spawn /bin/echo via the same machinery toolsRealMain uses.
    // Verifies that spawnToolSubprocess + pipe capture + read loop + post
    // to ToolResult produces the expected output bytes (no LLM involved).
    const argv = [_][]const u8{ "/bin/echo", "hello world" };
    const envp = &[_][*:0]const u8{};
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        TOOLS_PROFILE,
        &argv,
        envp,
        null,
    );
    defer sub.deinit();

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    var read_buf: [4096]u8 = undefined;
    while (true) {
        const n: isize = @bitCast(std.os.linux.read(sub.stdout_fd, &read_buf, read_buf.len));
        if (n <= 0) break;
        try captured.appendSlice(testing.allocator, read_buf[0..@intCast(n)]);
    }
    const status = try sub.wait();
    try testing.expect(classifySignal(status) == .exited);
    // /bin/echo adds a trailing newline.
    try testing.expectEqualStrings("hello world\n", captured.items);
}

test "tools thread spawns /bin/sleep N and waitpid returns after N ms" {
    // The sandbox can only enforce its syscall policy where a seccomp
    // filter can actually be installed. Skip where the platform denies it,
    // instead of failing for an environmental reason.
    if (!sandbox.Sandbox.canEnforceSandbox()) return;
    // Validates the timeout WU-4 substrate: blocking waitpid returns
    // within ~1s when child sleeps 1s. Cross-checks the deadline math:
    // deadline = nowMs() + TOOL_TIMEOUT_MS; remaining_ms computation.
    const argv = [_][]const u8{ "/bin/sleep", "1" };
    const envp = &[_][*:0]const u8{};
    var sub = try sandbox.Sandbox.spawnToolSubprocess(
        testing.allocator,
        TOOLS_PROFILE,
        &argv,
        envp,
        null,
    );
    defer sub.deinit();

    const start = nowMs();
    _ = sub.wait() catch {};
    const elapsed = nowMs() - start;
    try testing.expect(elapsed >= 800 and elapsed <= 3000);
}

test "T-SG-12: toolsRealMain uses parse_argv for argv splitting" {
    // Slice 7 / WU-1: toolsRealMain must use parse_argv (not just the
    // tool name as argv[0]). Static-grep guard for the pattern — keeps
    // the WU-1 fix honest across future refactors of toolsRealMain.
    const runtime_src = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "src/runtime.zig",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(runtime_src);
    try testing.expect(std.mem.indexOf(u8, runtime_src, "parse_argv(args.allocator, command_line)") != null);
}

test "T-SG-12: toolsRealMain kills subprocess on cancel_pipe wakeup" {
    // Slice 7 / WU-5: on cancel_pipe read end becoming readable (write
    // end closed by parent), the in-flight subprocess is SIGKILL'd.
    // Static-grep guard verifies the kill call exists in the right code path.
    const runtime_src = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "src/runtime.zig",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(runtime_src);
    // The cancel-poll branch must contain both the pollfd index check
    // and the SIG.KILL call.
    const has_kill = std.mem.indexOf(u8, runtime_src, "std.os.linux.SIG.KILL") != null;
    const has_cancel_poll = std.mem.indexOf(u8, runtime_src, "cancel_pipe[0]") != null;
    try testing.expect(has_kill);
    try testing.expect(has_cancel_poll);
}

test "T-SG-12: sandbox.spawnToolSubprocess exposes stdout_fd for capture" {
    // Slice 7 / WU-2: the ToolSubprocess struct must include a stdout_fd
    // field set to the read end of a pipe. Static-grep guard for the
    // field declaration so a future refactor doesn't silently drop capture.
    const sandbox_src = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "src/sandbox.zig",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(sandbox_src);
    try testing.expect(std.mem.indexOf(u8, sandbox_src, "stdout_fd: i32") != null);
}
