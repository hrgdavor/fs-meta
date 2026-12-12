// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! One root, served: a consumer socket, its subscribers, its state machine, and the passes that keep it fresh.
//!
//! ## What "watching" means here
//!
//! A pass is `engine.refresh` — the same composition `fsmeta refresh` runs — so the daemon never reimplements
//! discovery, diffing, publishing or rotation; it decides *when* a pass runs and *who* hears about it.
//!
//! **The event source is `nightwatch`.** A `watching` root holds a recursive watch on its tree; nightwatch's own
//! thread calls the handler, which does nothing but raise a sequence number and a timestamp. `tick` — the
//! scheduler's 100 ms step — then decides *when* that becomes a pass: `watch.Scheduler` (the prototype's
//! self-tuning quiet period) turns a burst of events into one pass, and no event means no pass at all. A root
//! that is idle therefore costs one timer check, not a scan.
//!
//! Three details matter and are easy to get wrong:
//!
//! - **The watcher is armed before the wake scan, not after it.** A change that lands while the scan is running
//!   would otherwise fall between the scan and the watch and be invisible until the next change. Armed first,
//!   the pass sees it, and the event raises the dirty flag for a follow-up pass.
//! - **`.fs-meta` and `.git` events are ignored.** The first is our own output, and feeding it back would make
//!   the daemon publish itself forever; the second is not part of what a trio describes (`FORMAT.md` § 16).
//! - **A sleeping root holds no watcher.** Sleeping is the point of the state machine: no thread, no handles.
//!
//! If the platform refuses to arm a watcher (a watch limit, an unsupported filesystem), the root falls back to
//! passes on `fallback_pass_interval_ms` and says so in `last_error` — a degraded mode that is visible, rather
//! than a root that silently stops seeing changes.
//!
//! ## Locking
//!
//! One mutex per root, and a strict rule: **every write to a subscriber's socket happens under it**, and so does
//! every state transition. Reads happen outside it, in the connection's own task. That is what keeps a batch a
//! transaction (`START_BATCH` … `END_BATCH` with no `STATE` inside it) while several clients are connected, and
//! it is why there is no per-connection queue to reason about. The event handler is the one exception: it touches
//! only atomics, so nightwatch's thread never waits for a pass to finish.
//!
//! A pass holds this root's lock for its whole duration, so a slow scan — or a client that stopped reading,
//! which blocks the write into its socket — delays *this* root and nobody else: each root has its own scheduler
//! task, its own timer and its own lock. The suite pins that with a root deliberately stuck mid-write while
//! another root must still publish.
//!
//! The one thing that is *not* independent is the diagnostic path: `roots list` takes every root's lock in turn
//! (a snapshot has to be consistent), so it waits for a stuck root. That is a deliberate shape — the consumer
//! sockets are the real path and they stay up — and a `busy` flag reported instead of waiting is the natural next
//! diagnostic step, not something this file promises today.

const std = @import("std");
const nightwatch = @import("nightwatch");
const engine = @import("../engine.zig");
const batch_mod = @import("../batch.zig");
const filter_mod = @import("../filter.zig");
const server = @import("../server.zig");
const wire = @import("../wire.zig");
const format = @import("../format.zig");
const watch = @import("../watch.zig");
const gitdir = @import("../gitdir.zig");
const gitwatch = @import("gitwatch.zig");
const hooks = @import("hooks.zig");
const paths = @import("paths.zig");
const registry = @import("registry.zig");
const reaper = @import("reaper.zig");
const state = @import("state.zig");
const safe_dir = @import("../safe_dir.zig");
const socket_security = @import("../socket_security.zig");
const build_config = @import("../build_config.zig");
const stage_mod = @import("../stage.zig");

/// The watcher every root uses: nightwatch's recommended backend for this platform (ReadDirectoryChangesW on
/// Windows, FSEvents/kqueue on macOS, inotify on Linux), all of which deliver from their own thread.
const Watcher = nightwatch.Default;

/// The degraded cadence: how often a `watching` root runs a pass when no watcher could be armed. Slow enough to
/// be cheap, fast enough that a client is not blind, and always accompanied by `last_error` naming the reason.
pub const fallback_pass_interval_ms: i64 = 200;

/// How long a `watching` root may go with no event and no pass before the daemon looks for itself.
///
/// This is the safety net for a watcher that died without telling us. `nightwatch`'s Windows backend ends its
/// thread when `ReadDirectoryChangesW`'s completion fails, and a buffer overflow **is** a failed completion
/// (`ERROR_NOTIFY_ENUM_DIR`) — so an overflow stops the watch silently: no handler call, no error, no future
/// events. There is no overflow callback to count, so the daemon counts *silence* instead: if nothing has happened
/// for a minute while the root is `watching`, one pass runs; if that pass finds changes, the watcher missed them and
/// is re-armed. A pass on a 20 000-name tree is ~70 ms (`doc/benchmark.md`), so the net costs ~0.1% of a core and
/// only while a root is watching.
pub const safety_pass_interval_ms: i64 = 60_000;

/// Whether a watching root is due for a safety pass: `interval_ms` of silence, measured from the later of the last
/// event and the last pass. Pure, so the rule is a unit test rather than a clock argument.
pub fn safetyPassDue(now_ms: i64, last_event_ms: i64, last_pass_ms: i64, interval_ms: i64) bool {
    const since = @max(last_event_ms, last_pass_ms);
    return now_ms - since >= interval_ms;
}

/// How long one app batch may stay open before the daemon drops it. A compiler that crashes mid-batch must not
/// leak its buffered names forever; `FSMETA_APP_BATCH_TIMEOUT_MS` overrides, `0` disables the policy.
pub const app_batch_timeout_default_ms: i64 = 120_000;
/// The most app batches one root tracks at once. Multiple concurrent compiler jobs are the feature; an unbounded
/// map fed by a buggy client is not.
pub const max_app_batches: usize = 64;
/// The most files one app batch may name.
pub const max_app_batch_files: usize = 65_536;
/// The most path bytes one app batch may buffer, so a client cannot turn the name list into unbounded memory.
pub const max_app_batch_name_bytes: usize = 16 * 1024 * 1024;

/// Why a pass ran. The wire only knows `STATE.reason`, which has no "timer" value (and gaining one would be a
/// protocol change), so `event` and `safety` both report `.watcher` there and are told apart by the counters —
/// which is the distinction that matters when a root looks stale.
const PassKind = enum {
    /// The wake after a sleep, or `off`'s on-demand scan: the caller's reason is the machine's.
    wake,
    /// A burst of watcher events became due.
    event,
    /// The safety net: silence for `safety_pass_interval_ms` while watching.
    safety,
    /// An `off` root's on-demand scan, which never arms a watcher.
    scan,

    fn reason(self: PassKind, machine_reason: state.Reason) state.Reason {
        return switch (self) {
            .wake => machine_reason,
            .event, .safety => .watcher,
            .scan => .none,
        };
    }
};

/// How many connections `root status` describes one by one. A root with more is still counted exactly in
/// `Snapshot.connections`; the report is a diagnostic of the first few, not a second source of truth.
pub const max_connection_reports = 8;

/// How much of a subscription's first include/exclude pattern a report carries. The patterns are the client's own
/// words, so a clipped one is marked with an ellipsis and the counts say how many there are.
pub const max_filter_report = 48;

/// `n` zero bytes. Used for the fixed report buffers, so a snapshot is plain data with no allocator and no lifetime.
fn zeroBytes(comptime n: usize) [n]u8 {
    var out: [n]u8 = undefined;
    for (&out) |*byte| byte.* = 0;
    return out;
}

/// What a client calls itself (`CLIENT_INFO`, protocol `0x0108`), in fixed arrays: it is a label that `root status`
/// displays, never a trust input, and fixed arrays keep a snapshot owned by nothing.
pub const ClientIdentity = struct {
    pid: u32 = 0,
    name_len: u8 = 0,
    name: [wire.client_info_max_name]u8 = zeroBytes(wire.client_info_max_name),
    version_len: u8 = 0,
    version: [wire.client_info_max_version]u8 = zeroBytes(wire.client_info_max_version),
};

/// What the kernel said about the peer, in the report's shape. `-1` is "this platform cannot say" — every field on
/// Windows, where `AF_UNIX` has no peer query at all (`socket_security.zig` documents the gap).
pub const PeerInfo = struct {
    uid: i64 = -1,
    gid: i64 = -1,
    pid: i64 = -1,
};

/// One live connection on a root's socket, as `root status` reports it. Host state: it says who is attached and
/// whether that client is listening, and it is never trio content.
pub const ConnectionReport = struct {
    /// The client completed `SUBSCRIBE` and receives batches. **This** is the flag that keeps an `auto` root awake;
    /// a connection that is merely open is reported, not a reason to watch.
    listening: bool = false,
    /// The client acknowledges batches and therefore holds the stage barrier (`FORMAT.socket.md` § BUILD_STAGES).
    builder: bool = false,
    /// The stage the connection subscribed to; `0` for a connection that has not subscribed.
    stage: u16 = 0,
    /// The generation the client asked to resume from (`SUBSCRIBE.from_batch`); `0` for one that has not asked.
    from_batch: u64 = 0,
    /// How long the connection has been open.
    connected_for_ms: i64 = 0,
    /// How long since the client last sent a frame (`PING`, `BUILD_DONE`, an app-batch frame). `-1` means it has
    /// never sent one, which is exactly what a socket that was opened and never spoken on looks like.
    last_frame_for_ms: i64 = -1,
    /// How many frames the client has sent on this connection.
    frames: u64 = 0,
    /// What the client calls itself; empty for a client older than `0x0108` or one that chose not to say.
    client: ClientIdentity = .{},
    /// The kernel's view of the peer (uid/gid, and pid on Linux).
    peer: PeerInfo = .{},
    /// How many include/exclude patterns the subscription carries, and the first of each (clipped at
    /// `max_filter_report`, with an ellipsis when it was cut). A filter is often the clearest hint of what a client is.
    filter_include_count: u16 = 0,
    filter_exclude_count: u16 = 0,
    filter_include: [max_filter_report]u8 = zeroBytes(max_filter_report),
    filter_include_len: u8 = 0,
    filter_exclude: [max_filter_report]u8 = zeroBytes(max_filter_report),
    filter_exclude_len: u8 = 0,
    /// Batches this connection has open right now (`APP_BATCH_*`), and for a builder the newest generation it has
    /// acknowledged. `done_through` stays `0` for a listener, which acknowledges nothing.
    app_batches: u32 = 0,
    done_through: u64 = 0,
};

/// What a client sees about a root, without the lock held. Plain data: the daemon formats it as JSON, and a
/// test asserts the fields rather than parsing the wire.
pub const Snapshot = struct {
    id: []const u8,
    root: []const u8,
    mode: state.Mode,
    phase: state.Phase,
    reason: state.Reason,
    /// The clients that are **listening**: subscribed consumers, the ones that keep an `auto` root awake.
    clients: u32,
    /// Every live connection on this root's socket, subscribed or not. `clients == connections` means every attached
    /// client is listening; `connections > clients` is a client that connected and has not subscribed (or whose
    /// subscription the daemon had to drop), which is the difference `roots list` and `root status` must show.
    connections: u32 = 0,
    /// The first `connection_reports_len` live connections, oldest first, for `root status`.
    connection_reports: [max_connection_reports]ConnectionReport = zeroConnectionReports(),
    connection_reports_len: u8 = 0,
    idle_timeout_ms: u64,
    /// The root's effective scheduler tick, in milliseconds: its record's `tick_ms`, clamped to the registry's range.
    /// A tuning value, not a protocol field — it says how often this root's task checks its timers and event burst.
    tick_ms: u64 = registry.default_tick_ms,
    retention: registry.Retention,
    on_remove: registry.OnRemove,
    /// The root's discovery policy for worktrees of its repository (`plans/worktrees.md` § 5, M6).
    on_worktree: registry.OnWorktree,
    socket: []const u8,
    served_by: []const u8,
    missing: bool,
    head_batch: u64,
    passes: u64,
    wakes: u64,
    /// What the last byte-budget rotation removed. The count rotation is the engine's and is reported by the
    /// archive itself; this is the per-root policy the daemon adds, and the CLI shows it so the trade-off is
    /// visible rather than silent.
    rotated_by_bytes: u64,
    /// How many passes a watcher burst caused, and how many the safety net did. `passes` is their sum plus the
    /// wake scans; these two are the split that tells an idle watcher from a dead one.
    event_passes: u64,
    safety_passes: u64,
    /// **When** the last pass ran: a wall-clock timestamp in milliseconds, not a duration. `last_pass_duration_ms`
    /// beside it is the cost of that pass; one number cannot answer both questions.
    last_pass_ms: i64,
    /// **How long** the last pass took, measured around `engine.refresh` on the wall clock the daemon already
    /// uses. The pair `last_pass_ms` / `last_pass_duration_ms` is deliberately two names, not one overloaded field.
    last_pass_duration_ms: i64,
    /// The number of names the last pass saw (`engine.Outcome.count`): files plus directories.
    last_pass_files: u64,
    /// The number of entries whose content hash the last pass had to take (`engine.Outcome.hashed`). This is the
    /// number a seed is judged by (`plans/worktrees.md` § 5e): a seeded worktree's first diff is small, a cold scan
    /// hashes the whole tree.
    last_pass_hashed: u64,
    /// The bytes the last pass's batch wrote — its `files.meta` + `files.txt` + `files.json` — or `0` when the
    /// pass published no batch (an empty diff does not advance the sequence, and a first generation has no parent).
    last_pass_batch_bytes: u64,
    last_error: []const u8,
    created_at: []const u8,
    /// What git is doing to this root (`plans/worktrees.md` § 5g): the branch (or `detached:<sha8>`), whether HEAD
    /// is detached, and the operation in progress. All empty/none when `gitwatch` is off, because the metadata is
    /// then never read at all — the switch is the promise, not a hint.
    head: gitwatch.Head = .{},
    in_progress: gitwatch.InProgress = .none,
    /// The last `GIT_EVENT` this root emitted (`plans/worktrees.md` § 8.12): its kind, phase and the wall-clock
    /// millisecond it was written. `null`/`0` before the first event and while `gitwatch` is off.
    last_git_kind: ?wire.GitKind = null,
    last_git_phase: ?wire.GitPhase = null,
    last_git_at_ms: i64 = 0,
    /// `GIT_EVENT` frames sent to this root's subscribers, and passes a finish waited for (§ 5d counters).
    git_events: u64 = 0,
    git_passes: u64 = 0,
    /// Stage-batch counters and the current barrier. `stage_blocked` is the lowest stage with a builder that has
    /// not acknowledged its release, or `null` when nothing is waiting.
    stage_batches: u64 = 0,
    stage_scan_failures: u64 = 0,
    stage_timeouts: u64 = 0,
    stage_blocked: ?u16 = null,
    stage_blocked_generation: u64 = 0,
    stage_builders: u32 = 0,
    stage_timeout_ms: i64 = 60_000,
    last_stage_scan_ms: i64 = 0,
    last_stage_scan_duration_ms: i64 = 0,
    last_stage_error: []const u8 = "",
    /// App-published batches (`FORMAT.socket.md` § APP_BATCHES): how many are open now, how many published a
    /// stage batch, how many failed or timed out, and the deadline for an open one.
    app_batches: u32 = 0,
    app_batches_published: u64 = 0,
    app_batch_failures: u64 = 0,
    app_batch_timeouts: u64 = 0,
    app_batch_timeout_ms: i64 = app_batch_timeout_default_ms,
    /// The retained pass arena's capacity: the high-water mark of one scan, and the steady-state memory a root
    /// keeps instead of freeing and re-allocating the tree on every pass.
    pass_arena_bytes: u64 = 0,
    /// This root's own `gitwatch`, reported so a caller that is not the daemon can ask whether a hook spool for it
    /// would ever be read (`fsmeta daemon hooks install` refuses when it would not: `plans/worktrees.md` § 5c, M5).
    gitwatch: bool = true,
    /// This root's `worktrees` handling switch (§ 5h), copied from the record. The scan rule is not affected by it.
    worktrees: bool = true,
    /// Whether this root is a **linked worktree** and the common dir it shares with the other worktrees of its
    /// repository (`plans/worktrees.md` § 5g, M7). Both come from the resolved `self.git` location; `common_dir` is
    /// empty (and `worktree` false) with `gitwatch` off or when the root is not inside a repository. They are host
    /// state, never trio content.
    worktree: bool = false,
    common_dir: []const u8 = "",
};

/// Eight atomic stamps, one per git event kind: the struct default for `git_tree_stamp`/`git_repo_stamp`.
fn zeroStamps() [8]std.atomic.Value(u64) {
    var stamps: [8]std.atomic.Value(u64) = undefined;
    for (&stamps) |*slot| slot.* = std.atomic.Value(u64).init(0);
    return stamps;
}

/// An all-zero report array: the struct default for `Snapshot.connection_reports`.
fn zeroConnectionReports() [max_connection_reports]ConnectionReport {
    var reports: [max_connection_reports]ConnectionReport = undefined;
    for (&reports) |*report| report.* = .{};
    return reports;
}

/// Copy the first pattern of a filter list into a report buffer: verbatim when it fits, otherwise clipped and marked
/// with an ellipsis so a shortened pattern is never mistaken for the whole one. Returns the bytes written.
fn clipPattern(out: []u8, patterns: []const filter_mod.Pattern) u8 {
    if (patterns.len == 0) return 0;
    const bytes = patterns[0].bytes;
    if (bytes.len <= out.len) {
        @memcpy(out[0..bytes.len], bytes);
        return @intCast(bytes.len);
    }
    const keep = out.len - "…".len;
    @memcpy(out[0..keep], bytes[0..keep]);
    @memcpy(out[keep..][0.."…".len], "…");
    return @intCast(out.len);
}

/// Forget every kind in one signal queue. A zero stamp means "not pending" (`takeKinds` exchanges it back to zero).
fn clearStamps(stamps: *[8]std.atomic.Value(u64)) void {
    for (stamps) |*slot| slot.store(0, .release);
}

/// `<common>/worktrees/<id>` from an event path (`.../worktrees/<id>`, or a file below it). Event paths are the only
/// place the watcher's thread can name a worktree without allocating, so the id is recovered from the path the event
/// carried; `arena` owns the result.
fn isWorktreesParent(path: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    return std.mem.eql(u8, std.fs.path.basename(trimmed), "worktrees");
}

fn worktreeMetadataDir(arena: std.mem.Allocator, event_path: []const u8) ?[]const u8 {
    const needle = "worktrees";
    const at = std.mem.indexOf(u8, event_path, needle) orelse return null;
    if (at != 0 and event_path[at - 1] != '/' and event_path[at - 1] != '\\') return null;
    var index = at + needle.len;
    if (index >= event_path.len or (event_path[index] != '/' and event_path[index] != '\\')) return null;
    while (index < event_path.len and (event_path[index] == '/' or event_path[index] == '\\')) index += 1;
    if (index >= event_path.len) return null;
    while (index < event_path.len and event_path[index] != '/' and event_path[index] != '\\') index += 1;
    return arena.dupe(u8, event_path[0..index]) catch null;
}

/// The working tree a metadata directory names: `<metadata>/gitdir` is the absolute path back to the worktree's
/// `.git` file (§ 1), so the worktree is that path without its last segment. `""` when the file is gone (a removal) or
/// unreadable — the frame's `path_len = 0` means exactly "no longer knowable".
fn worktreePathOf(arena: std.mem.Allocator, io: std.Io, metadata_dir: []const u8) []const u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, metadata_dir, .{}) catch return "";
    defer dir.close(io);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const text = dir.readFile(io, "gitdir", &buffer) catch return "";
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return "";
    var end = trimmed.len;
    if (end >= 4 and std.mem.endsWith(u8, trimmed[0..end], ".git")) end -= 4;
    while (end > 0 and (trimmed[end - 1] == '/' or trimmed[end - 1] == '\\')) end -= 1;
    return arena.dupe(u8, trimmed[0..end]) catch "";
}

/// The kinds pending for one flush, in the order they were first seen.
const PendingKinds = struct {
    kinds: [8]u8 = undefined,
    len: u8 = 0,

    fn items(self: *const PendingKinds) []const u8 {
        return self.kinds[0..self.len];
    }
};

/// Take every pending kind out of `stamps`, ordered by first sighting. Called with the root's lock held; the
/// exchange is the consume, so a kind that arrives after this belongs to the next flush.
fn takeKinds(stamps: *[8]std.atomic.Value(u64)) PendingKinds {
    var ordered: [8]struct { kind: u8, stamp: u64 } = undefined;
    var pending = PendingKinds{};
    for (stamps, 0..) |*slot, index| {
        const stamp = slot.swap(0, .acq_rel);
        if (stamp == 0) continue;
        var at: usize = pending.len;
        while (at > 0 and ordered[at - 1].stamp > stamp) : (at -= 1) ordered[at] = ordered[at - 1];
        ordered[at] = .{ .kind = @intCast(index), .stamp = stamp };
        pending.len += 1;
    }
    for (0..pending.len) |index| pending.kinds[index] = ordered[index].kind;
    return pending;
}

/// One connected, subscribed consumer. Owned by the root, freed when the connection ends.
const Subscriber = struct {
    stream: std.Io.net.Stream,
    from_batch: u64,
    /// The staged-build stage (`FORMAT.socket.md` § BUILD_STAGES). The original `SUBSCRIBE` is stage 0; a
    /// subscriber at a later stage receives a batch only after every builder of the previous stage has
    /// acknowledged it.
    stage: u16 = 0,
    /// Whether this subscriber is a builder that acknowledges batches. A listener never blocks the next stage;
    /// a builder must send `BUILD_DONE` (or disconnect) for a generation to release it.
    builder: bool = false,
    /// The newest generation this builder has acknowledged. Monotonic; it never moves backwards. It starts at the
    /// generation the subscriber joined from, so a builder that connects at `LATEST` does not hold the pipeline
    /// at an older generation it will never receive.
    done_through: u64 = 0,
    /// The last generation for which this subscriber was sent `STAGE_READY`. Tracked per connection so a
    /// reconnect receives the current ready signal once, and a repeated pump does not repeat it.
    last_ready: u64 = 0,
    /// The generation the last `BUILD_STARTED` named. Diagnostic; `done_through` is the barrier's only state.
    started_generation: u64 = 0,
    /// When `BUILD_STARTED` arrived, for the builder timeout. 0 means no build is in flight.
    started_ms: i64 = 0,
    /// When work was last delivered to this builder. It is the fallback deadline for a builder that never sent
    /// `BUILD_STARTED`; 0 means no unacknowledged work is outstanding.
    work_since_ms: i64 = 0,
    /// The newest stage batch this subscriber has applied (`SUBSCRIBE_V3`). `null` means the client supplied no
    /// cursor; it starts at the stage head rather than replaying the archive. Stage 0 does not use it.
    from_stage_batch: ?u64 = null,
    /// The compiled server-side name filter (`FORMAT.socket.md` § SUBSCRIBE filter patterns). An 8-byte
    /// `SUBSCRIBE` leaves it pass-all. The pattern bytes live in `filter_storage`, **not** in the
    /// connection arena: the scheduler broadcasts under the root lock, and the connection arena is
    /// freed before `unregister` takes this subscriber out of the list, so an arena-owned filter would
    /// be a use-after-free. The connection task frees both after `unregister` has returned.
    filter: filter_mod.Filter = filter_mod.Filter.passAll(),
    filter_storage: []const u8 = &.{},
    /// Whether this connection completed `SUBSCRIBE` and is therefore *listening*: it is in `RootRuntime.subscribers`
    /// and receives batches. A connection exists from the accept onward, so this flag is what tells a client that is
    /// still asking from one that is listening for changes (`root status`).
    registered: bool = true,
    alive: bool = true,
    /// When the connection was accepted, on the daemon's wall clock. Diagnostic only (`root status`).
    connected_ms: i64 = 0,
    /// What the client calls itself (`CLIENT_INFO`) and what the kernel says about it. Both are displayed by
    /// `root status` and neither decides anything: the peer credentials already decided whether it was served.
    identity: ClientIdentity = .{},
    peer: PeerInfo = .{},
    /// The last frame the client sent and how many it has sent. Atomics because the read loop updates them without
    /// the root lock while a snapshot reads them under it; a frame is proof the client is still there, which is what
    /// a quiet listener and a dead socket are told apart by.
    last_frame_ms: std.atomic.Value(i64) = .init(0),
    frames: std.atomic.Value(u64) = .init(0),

    /// Free the filter and the pattern bytes it matches against. Called by the connection task after
    /// `unregister`, which is the point where no broadcast can be holding this subscriber any more.
    fn deinitFilter(self: *Subscriber, allocator: std.mem.Allocator) void {
        allocator.free(self.filter_storage);
        self.filter.deinit(allocator);
    }
};

/// One file an app named in an open batch. The daemon hashes `upsert` at `APP_BATCH_END`; `delete` removes the
/// name from the stage state (or, for a tracked output, reports a delete without touching the root trio).
const AppFile = struct {
    name: []const u8,
    delete: bool,
};

/// An app-published build batch (`FORMAT.socket.md` § APP_BATCHES): several may be open at once on one
/// connection, which is why `id` is part of every frame. `stage` is the stage the batch **produces**, not the
/// stage the connection subscribed to.
const AppBatch = struct {
    owner: *Subscriber,
    id: u64,
    stage: u16,
    files: std.ArrayListUnmanaged(AppFile) = .empty,
    name_bytes: usize = 0,
    started_ms: i64 = 0,
    last_ms: i64 = 0,

    fn deinit(self: *AppBatch, allocator: std.mem.Allocator) void {
        for (self.files.items) |file| allocator.free(file.name);
        self.files.deinit(allocator);
    }
};

/// One consumer of a streamed stage batch, with the counts the commit frame carries. The counts are per target
/// because each subscriber's filter can hide entries.
const StageTarget = struct {
    subscriber: *Subscriber,
    added: u64 = 0,
    changed: u64 = 0,
    deleted: u64 = 0,
};

/// The live `STAGE_BATCH_START … STAGE_BATCH_END` sink used by both a folder scan and an app batch. It lives at
/// file scope so the two producers share one framing implementation instead of two subtly different ones.
const StageBatchStream = struct {
    root: *RootRuntime,
    producer_stage: u16,
    targets: []StageTarget,
    generation: u64 = 0,
    started: bool = false,
    finished: bool = false,

    fn start(raw: *anyopaque, stage: u16, generation: u64, parent: u64) void {
        const stream: *@This() = @ptrCast(@alignCast(raw));
        _ = parent;
        stream.generation = generation;
        stream.started = true;
        for (stream.targets) |*target| {
            if (!target.subscriber.alive) continue;
            var bytes: [wire.prefix_size + wire.stage_batch_start_size]u8 = undefined;
            (wire.StageBatchStart{
                .stage = stage,
                .generation = generation,
                .parent = if (generation > 0) generation - 1 else 0,
                .started_ns = @intCast(@max(std.Io.Clock.real.now(stream.root.io).nanoseconds, 0)),
            }).write(&bytes);
            writeAll(stream.root.io, target.subscriber.stream, &bytes) catch {
                target.subscriber.alive = false;
            };
        }
    }

    fn change(raw: *anyopaque, item: stage_mod.Change) void {
        const stream: *@This() = @ptrCast(@alignCast(raw));
        for (stream.targets) |*target| {
            if (!target.subscriber.alive or !target.subscriber.filter.matches(item.name)) continue;
            const frame = stream.root.allocator.alloc(u8, wire.prefix_size + format.entry_size + item.name.len) catch return;
            defer stream.root.allocator.free(frame);
            wire.writeChangeEntryAs(frame, .stage_change_entry, item.entry, item.name);
            writeAll(stream.root.io, target.subscriber.stream, frame) catch {
                target.subscriber.alive = false;
                continue;
            };
            switch (item.kind) {
                .added => target.added += 1,
                .changed => target.changed += 1,
                .deleted => target.deleted += 1,
            }
        }
    }

    fn finish(raw: *anyopaque, stage: u16, generation: u64, added: u64, changed: u64, deleted: u64, ok: bool) void {
        _ = added;
        _ = changed;
        _ = deleted;
        const stream: *@This() = @ptrCast(@alignCast(raw));
        stream.finishWith(stage, generation, ok);
    }

    fn finishWith(stream: *@This(), stage: u16, generation: u64, ok: bool) void {
        if (!stream.started or stream.finished) return;
        stream.finished = true;
        for (stream.targets) |*target| {
            if (!target.subscriber.alive) continue;
            if (ok) target.subscriber.from_stage_batch = generation;
            var bytes: [wire.prefix_size + wire.stage_batch_end_size]u8 = undefined;
            (wire.StageBatchEnd{
                .stage = stage,
                .generation = generation,
                .added = target.added,
                .changed = target.changed,
                .deleted = target.deleted,
                .status = if (ok) .ok else .failed,
            }).write(&bytes);
            writeAll(stream.root.io, target.subscriber.stream, &bytes) catch {
                target.subscriber.alive = false;
            };
        }
        stream.root.dropDeadLocked();
    }
};

/// The bridge from nightwatch's thread into the scheduler's atomics.
///
/// It **must not** take the root's mutex: a handler that waited for a pass would stall the watcher, and a pass
/// can take seconds. Raising a sequence number and a timestamp is all this does; `tick` reads them under the
/// lock, which is the only place a pass is decided.
const EventHandler = struct {
    handler: Watcher.Handler,
    root: *RootRuntime,

    const vtable = Watcher.Handler.VTable{ .change = change, .rename = rename, .should_watch = shouldWatch };

    fn change(handler: *Watcher.Handler, path: []const u8, event: nightwatch.EventType, _: nightwatch.ObjectType) error{HandlerFailed}!void {
        const self: *EventHandler = @fieldParentPtr("handler", handler);
        _ = event;
        self.root.noteEvent(path);
    }

    fn rename(handler: *Watcher.Handler, source: []const u8, destination: []const u8, _: nightwatch.ObjectType) error{HandlerFailed}!void {
        const self: *EventHandler = @fieldParentPtr("handler", handler);
        self.root.noteEvent(source);
        self.root.noteEvent(destination);
    }

    /// The arm-time predicate (`plans/worktrees.md` § 5b, G35). A per-directory backend asks it before registering
    /// a directory and before recursing, so a nested repository is never registered — the balloon the field report
    /// measured. It runs on the watcher's thread, so it allocates only from a fixed stack buffer and never takes the
    /// root's mutex.
    fn shouldWatch(handler: *Watcher.Handler, path: []const u8, object_type: nightwatch.ObjectType) bool {
        const self: *EventHandler = @fieldParentPtr("handler", handler);
        var scratch: [8 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        return gitwatch.shouldWatchTree(fba.allocator(), self.root.io, self.root.root_path, path, object_type);
    }
};

/// The daemon's nested-root guard hook (`plans/worktrees.md` § 5, M2).
///
/// A root cannot know which other roots are served — that is the host's list — so the host installs this callback.
/// It runs under the root's lock, before `engine.refresh`, and may append a managed line to this root's
/// `.fs-meta/ignore`; it must not take the host's roots mutex, or the control task's add path (roots mutex, then a
/// parent's root lock) would deadlock against a pass (root lock, then the callback). The host's callback reads an
/// immutable snapshot and writes files only, which is why one field is enough.
pub const Guard = struct {
    ctx: *anyopaque,
    reconcileFn: *const fn (ctx: *anyopaque, root: []const u8) void,
    /// Whether another root of **this daemon** serves `path`, asked by the hook spool reader (`plans/worktrees.md`
    /// § 5c, M5): a hook that fired in an unserved worktree of this repository is an event for every served root of
    /// it, while one that fired in a served sibling belongs to that sibling alone. The same leaf rule as
    /// `reconcileFn`: an immutable snapshot, never the host's roots mutex.
    servedFn: *const fn (ctx: *anyopaque, path: []const u8) bool,

    pub fn reconcile(self: Guard, root: []const u8) void {
        self.reconcileFn(self.ctx, root);
    }

    pub fn isServed(self: Guard, path: []const u8) bool {
        return self.servedFn(self.ctx, path);
    }
};

/// M6's discovery/removal hook. A worktree event is a repository event, but adopting or marking a root missing is
/// host state: the root queues the signal and returns. The callback must not take the host's roots mutex — the pass
/// holds this root's lock — so the host appends to a queue and a daemon task drains it.
pub const WorktreeObserver = struct {
    ctx: *anyopaque,
    onWorktree: *const fn (ctx: *anyopaque, root: []const u8, phase: wire.GitPhase, path: []const u8, metadata_dir: []const u8) void,

    pub fn notify(self: WorktreeObserver, root: []const u8, phase: wire.GitPhase, path: []const u8, metadata_dir: []const u8) void {
        self.onWorktree(self.ctx, root, phase, path, metadata_dir);
    }
};

/// The metadata watcher's thread, into this root.
///
/// Atomics only — no root lock, no allocation, no log: the arm calls this with its own mutex held while a tick may
/// be running a pass. A tree-changing event raises `git_seq`, which `tick` folds into the ordinary burst so a
/// checkout becomes one pass, and stamps the kind so the pass can report it. A repo-wide event raises nothing: it is
/// an event for every root of the repo and a pass for none (§ 5b), so `tick` flushes it on its own. Everything here
/// is a *signal*; the frames are written by `tick`/`runPassLocked`, under the root's lock.
fn gitNotify(ctx: *anyopaque, change: gitwatch.Change, path: []const u8) void {
    const self: *RootRuntime = @ptrCast(@alignCast(ctx));
    const kind = @intFromEnum(change.kind);
    // A monotonically increasing stamp, so the first sighting of each kind keeps its place among the others.
    const stamp = self.git_kind_seq.fetchAdd(1, .acq_rel) + 1;
    switch (change.scope) {
        .tree, .repo_tree => {
            _ = self.git_tree_stamp[kind].cmpxchgStrong(0, stamp, .acq_rel, .acquire);
            _ = self.git_seq.fetchAdd(1, .release);
        },
        .repo => {
            _ = self.git_repo_stamp[kind].cmpxchgStrong(0, stamp, .acq_rel, .acquire);
            // The one thing a metadata event cannot reconstruct after the fact: which worktree. The path is copied
            // now, under a leaf mutex (`tick` takes the same one after the root lock), never allocated here.
            if (change.kind == .worktree) self.rememberWorktreePath(path);
        },
        .ignored => {},
    }
}

pub const RootRuntime = struct {
    io: std.Io,
    /// The daemon's allocator: for long-lived allocations (the record, the socket path, subscribers).
    allocator: std.mem.Allocator,
    /// Everything with the root's lifetime goes here; nothing is freed individually.
    arena: std.mem.Allocator,
    layout: paths.Layout,
    record: registry.Record,
    /// The root path, immutable for the root's lifetime. Separate from `record.root` because it is read without
    /// the lock when a snapshot is unavailable (`identity`) — the record's mutable fields are not.
    root_path: []const u8,
    machine: state.Machine,
    mutex: std.Io.Mutex = .init,
    /// The consumer listener, when the root exists.
    server: ?std.Io.net.Server = null,
    socket_path: []const u8 = "",
    claim: ?reaper.Claim = null,
    subscribers: std.ArrayListUnmanaged(*Subscriber) = .empty,
    /// Every accepted connection, subscribed or not (`connections` below is the task group of the same name). It is a
    /// superset of `subscribers` and it exists so the diagnostic path can answer "is something attached to this
    /// root?" — a client that opened the socket and never subscribed is invisible in `subscribers`, and that is
    /// precisely the case `root status` has to name.
    attached: std.ArrayListUnmanaged(*Subscriber) = .empty,
    group: std.Io.Group = .init,
    /// The connection tasks, in their own group so a shutdown can cancel a blocked read without cancelling the
    /// accept loop (cancelling an in-flight accept aborts on Windows; a read has no such problem).
    connections: std.Io.Group = .init,
    /// The root path is gone: reported, not dropped, and recovered when it comes back.
    missing: bool = false,
    /// The last failure, for `root status --json` and the log. Owned by the arena.
    last_error: []const u8 = "",
    /// When the last pass ran, in wall-clock milliseconds. A timestamp: the duration is `last_pass_duration_ms`.
    last_pass_ms: i64 = 0,
    /// The measured cost of the last pass: how long it took, how many names it saw, and how many bytes its batch
    /// wrote. Exposed in the snapshot so the idle default can be tuned against evidence rather than taste.
    last_pass_duration_ms: i64 = 0,
    last_pass_files: u64 = 0,
    last_pass_hashed: u64 = 0,
    last_pass_batch_bytes: u64 = 0,
    /// How many nested repositories the last pass refused to cross. A boundary that appears *after* the arm is the
    /// one case a per-directory backend cannot prune at registration time — the directory existed before its `.git`
    /// did — so an increase re-arms the tree watcher once (`plans/worktrees.md` § 5b, G35).
    boundaries_seen: u64 = 0,
    /// Set before a root is torn down: the accept loop checks it after its next accept and returns.
    stopping: std.atomic.Value(bool) = .init(false),
    /// What the last byte-budget rotation removed, so `root status` can show the trade-off rather than hide it.
    rotated_by_bytes: u64 = 0,
    /// Passes caused by a watcher burst, and passes caused by the safety net (`safety_pass_interval_ms`). They
    /// share `passes` and both report `STATE.reason = watcher`; these count them apart, which is how a watcher
    /// that is alive but idle is told from one that died — a root whose `safety_passes` keeps finding work has a
    /// watcher problem, not a busy tree.
    event_passes: u64 = 0,
    safety_passes: u64 = 0,
    log_file: ?std.Io.File = null,

    /// The daemon-wide metadata watch (`plans/worktrees.md` § 5b): one arm per common dir, refcounted by the roots
    /// that resolve to it. Every root of the daemon shares this registry.
    git_registry: *gitwatch.Registry,
    /// This root's git directories, resolved **per pass** (§ 5b) or `null` when the root is not inside a working
    /// copy, has no readable `.git`, or has `gitwatch` off.
    git: ?gitdir.Location = null,
    /// The arm this root shares with every other root of the same repository, and its registration in it.
    git_arm: ?*gitwatch.Arm = null,
    git_listener: gitwatch.Listener = undefined,
    /// Raised by the metadata watcher's thread for a tree-changing event (its own `$GIT_DIR`, or the shared ignore).
    /// `tick` folds it into the same burst as a working-tree event, so a checkout is one pass, not one per file.
    git_seq: std.atomic.Value(u64) = .init(0),
    /// The git seq `tick` has already handed to the scheduler, and the two facts about the per-root lock latch: when
    /// it was first seen held, and whether the "deferred" / "still held" lines have been logged (once each, so a
    /// stale lock is diagnosable without a line every tick for the rest of the daemon's life).
    seen_git_seq: u64 = 0,
    git_lock_since_ms: i64 = 0,
    git_defer_logged: bool = false,
    git_lock_stale_logged: bool = false,

    /// The metadata timeline's pending event kinds (`plans/worktrees.md` § 5d). Each slot holds the order in which
    /// that kind was first seen since the last flush — zero means "not pending" — so a pass reports its events in
    /// arrival order rather than table order. Tree kinds wait for a pass; repo-wide kinds are emitted as they are
    /// seen, because nothing this root publishes follows them.
    git_tree_stamp: [8]std.atomic.Value(u64) = zeroStamps(),
    git_repo_stamp: [8]std.atomic.Value(u64) = zeroStamps(),
    git_kind_seq: std.atomic.Value(u64) = .init(0),
    /// The last worktree metadata path a repo-wide event named, copied out of the watcher's thread (a fixed buffer
    /// under a leaf mutex, because the watcher's thread may not allocate).
    git_path_mutex: std.Io.Mutex = .init,
    git_path: [std.fs.max_path_bytes]u8 = undefined,
    git_path_len: usize = 0,
    /// A worktree add is a `start` when its metadata appears and a `finish` when the directory has stopped changing
    /// (§ 5c's metadata heuristic); this is the one pending add, with the mtime seen on the previous tick.
    git_worktree_pending: bool = false,
    git_worktree_mtime: i64 = 0,
    /// The tick at which a `worktree` finish was last written. The parent `worktrees/` removal and its last child's
    /// removal can arrive together; this keeps one operation to one finish (`plans/worktrees.md` § 5d).
    last_worktree_finish_ms: i64 = -1,
    /// The `worktrees/` existence poll that catches the last linked worktree's removal on platforms whose watcher
    /// does not deliver the child when its parent goes too. `-1` means "not sampled yet for this git dir".
    worktrees_check_ms: i64 = -1,
    worktrees_dir_seen: bool = true,
    /// Counters (§ 5d): `GIT_EVENT` frames sent, and passes a finish waited for.
    git_events: u64 = 0,
    git_passes: u64 = 0,
    /// Stage-batch counters, the last scan's cost, and builder timeouts.
    stage_batches: u64 = 0,
    stage_scan_failures: u64 = 0,
    stage_timeouts: u64 = 0,
    last_stage_scan_ms: i64 = 0,
    last_stage_scan_duration_ms: i64 = 0,
    last_stage_error: []const u8 = "",
    /// A timeout of 0 disables the policy. A builder that started and has not acknowledged for this long is
    /// treated as failed: its successor is released and `stage_timeouts` is incremented.
    stage_timeout_ms: i64 = 60_000,
    /// The root's last-seen `build.json` stamp. `.fs-meta` is not a watcher event, so the tick polls this.
    build_config_stamp: ?u64 = null,
    build_config_checked: bool = false,
    /// Open app batches (`FORMAT.socket.md` § APP_BATCHES). Each is owned by the connection that started it and is
    /// removed when it ends, when that connection leaves, or when it has been open for `app_batch_timeout_ms`.
    app_batches: std.ArrayListUnmanaged(AppBatch) = .empty,
    app_batch_timeout_ms: i64 = app_batch_timeout_default_ms,
    app_batches_published: u64 = 0,
    app_batch_failures: u64 = 0,
    app_batch_timeouts: u64 = 0,
    /// The generation at which each undeclared-builder stage was last scanned, so a stage with no builders is
    /// checked once per release rather than on every tick.
    undeclared_stage_scanned: [wire.max_stage + 1]u64 = @splat(0),
    /// The last emitted `GIT_EVENT`, for `root status` (§ 8.12). Set before the subscriber check, so it reports what
    /// the root observed even while nobody is listening.
    last_git_kind: ?wire.GitKind = null,
    last_git_phase: ?wire.GitPhase = null,
    last_git_at_ms: i64 = 0,

    /// The repository's hook spool, as this root reads it (`plans/worktrees.md` § 5c, M5): `<common>/fsmeta-events.log`.
    /// The offset is **per root**, not per repo, because the tick is per root and so is the delivery; the file is a
    /// mailbox of a few hundred lines, and a root that joins later starts at its current end so nothing is replayed.
    hook_spool: []const u8 = "",
    hook_common: []const u8 = "",
    hook_offset: u64 = 0,
    hook_backlog_logged: bool = false,
    /// Hook signals queued for the wire, one stamp per kind (`takeKinds` order). A burst of ref transactions is one
    /// operation per kind, so the queues are coalesced exactly as the metadata timeline's are (§ 5d rule 4):
    ///
    /// * `start` — written at the next flush, before any pass (§ 5d rule 1);
    /// * `repo` — a finish for an **unserved** worktree, which no pass of this root follows;
    /// * `abort` — an aborted transaction, written without waiting for a pass (§ 5d rule 6);
    /// * `finish` — a `committed` finish for **this** root's tree, which waits for the pass that reflects it.
    hook_start_stamp: [8]std.atomic.Value(u64) = zeroStamps(),
    hook_repo_stamp: [8]std.atomic.Value(u64) = zeroStamps(),
    hook_abort_stamp: [8]std.atomic.Value(u64) = zeroStamps(),
    hook_finish_stamp: [8]std.atomic.Value(u64) = zeroStamps(),
    hook_kind_seq: std.atomic.Value(u64) = .init(0),
    /// When the daemon that serves this root started (epoch milliseconds). A spool line stamped in an earlier second
    /// is a leftover from a hook that fired while no daemon was running, and must not replay as a fresh event.
    daemon_started_at_ms: i64 = 0,
    /// `false` only under the test guard `FSMETA_GIT_ARM=off` (`FORMAT.daemon.md` § 8): the metadata watcher is not
    /// armed, so the hook path can be exercised alone. The git dirs are still resolved and the latch still polls.
    git_arm_enabled: bool = true,

    /// The watcher, present exactly while the root is `waking` or `watching`. `null` when asleep, `off`, or
    /// when this platform refused to arm one (the degraded case `last_error` names).
    watcher: ?Watcher = null,
    /// Scratch storage for one pass. It is **reset and retained** between passes rather than allocated and freed
    /// each time: a pass over a large tree is tens of megabytes, and a fresh arena per pass makes the allocator
    /// grow its committed heap without bound even when every chunk is freed. The high-water mark of one pass is
    /// the steady-state cost of the root.
    pass_arena: std.heap.ArenaAllocator = undefined,
    /// Stable storage for the handler: nightwatch keeps this pointer for the watcher's lifetime.
    event_handler: EventHandler = undefined,
    /// Raised by nightwatch's thread on every event; read by `tick` to notice a burst.
    event_seq: std.atomic.Value(u64) = .init(0),
    /// When the last event arrived, from nightwatch's thread. Diagnostics and the scheduler's clock.
    last_event_ms: std.atomic.Value(i64) = .init(0),
    /// The sequence number `tick` has already handed to the scheduler.
    seen_seq: u64 = 0,
    /// The prototype's self-tuning quiet period (`watch.zig`): a burst becomes one pass, sized by how long this
    /// machine's passes actually take.
    scheduler: watch.Scheduler = .{},
    /// The host's nested-root guard: before every pass, repair the managed block for the served roots inside this
    /// one. `null` when the runtime was created outside a daemon (the unit tests).
    guard: ?Guard = null,
    /// The host's worktree discovery/removal hook (`plans/worktrees.md` § 5, M6). `null` outside a daemon.
    worktree_observer: ?WorktreeObserver = null,

    /// Create the runtime for a record. The root is not touched yet: `start` binds the socket.
    pub fn create(
        parent_allocator: std.mem.Allocator,
        io: std.Io,
        layout: paths.Layout,
        record: registry.Record,
        arena: std.mem.Allocator,
        git_registry: *gitwatch.Registry,
    ) !*RootRuntime {
        const self = try parent_allocator.create(RootRuntime);
        self.* = .{
            .io = io,
            .allocator = parent_allocator,
            .arena = arena,
            .layout = layout,
            .record = record,
            .root_path = try arena.dupe(u8, record.root),
            .machine = state.Machine.init(record.mode, record.idle_timeout_ms),
            .socket_path = try layout.rootSocket(arena, record.id),
            .git_registry = git_registry,
        };
        self.event_handler = .{ .handler = .{ .vtable = &EventHandler.vtable }, .root = self };
        self.git_listener = .{ .ctx = self, .notify = gitNotify, .git_dir = "" };
        self.pass_arena = std.heap.ArenaAllocator.init(parent_allocator);
        return self;
    }

    /// Bind the socket, take the claim, and start accepting. A root whose path has vanished is marked
    /// `missing` instead: the daemon reports it and reaps nothing, because the record is the user's.
    pub fn start(self: *RootRuntime) !void {
        const io = self.io;
        self.lock();
        defer self.unlock();

        std.Io.Dir.accessAbsolute(io, self.record.root, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                self.missing = true;
                self.setError("the root directory is missing");
                self.log("missing: {s}", .{self.record.root});
                return;
            },
            else => return err,
        };

        try self.bindLocked();
        self.log("started: serving {s} ({s}, {s})", .{ self.record.root, self.record.mode.name(), self.machine.phase.name() });
    }

    /// Claim the root, bind its socket, read the head from the archive and start accepting. The lock is held.
    fn bindLocked(self: *RootRuntime) !void {
        const io = self.io;
        const pid_text = try std.fmt.allocPrint(self.arena, "{d}", .{reaper.currentPid()});
        self.claim = try reaper.claim(io, self.arena, self.layout, self.record.id, pid_text);

        // A socket file left by a killed process is not a peer: remove it before binding, or `bind` refuses.
        std.Io.Dir.deleteFileAbsolute(io, self.socket_path) catch {};
        const address = try std.Io.net.UnixAddress.init(self.socket_path);
        self.server = try address.listen(io, .{});
        // N3 (`plans/non-root-daemon.md` § 4C): the consumer socket is owner-only. `<base>/roots` is `0700`
        // (the host's `prepareDirectories`), so the window between this bind and the `chmod` is already closed
        // to another user; the mode is still set before the accept loop starts.
        try socket_security.restrictSocketFile(io, self.socket_path);
        self.subscribers.clearRetainingCapacity();

        // The newest batch the archive holds is the head: a returning client gets the diff from it, not a
        // cold start, and a client that is ahead of it is refused rather than silently replayed.
        const window = try server.openBatchWindow(io, self.record.root);
        if (window.dir) |dir| dir.close(io);
        self.machine.head_batch = window.last;

        // `always` means watch regardless of clients, so a root configured that way starts watching at once.
        // `auto` and `off` wait: a client or a control request is what gives them a reason.
        if (self.machine.mode == .always) _ = self.machine.wake(nowMs(io)) catch {};
        // The git dirs are resolved before the arm, so `root status` can answer while the root is still asleep and
        // the first wake already knows which common dir it belongs to.
        self.syncGitLocked();
        self.syncWatcherLocked();

        try self.group.concurrent(io, acceptLoop, .{self});
        // The root's own scheduler: its timer, its idle deadline, its event bursts. See `schedulerTickMs`.
        try self.group.concurrent(io, scheduleLoop, .{self});
    }

    pub fn deinit(self: *RootRuntime) void {
        const io = self.io;
        self.stopping.store(true, .release);

        // The subscribers are told and shut down first: a `STATE` before the connection ends is what lets a client
        // stop waiting instead of timing out, and shutting the socket down is what wakes a connection task blocked
        // in `readLoop`. Closing the descriptor alone is not enough on every backend (Linux: a task blocked in
        // `recv` stays blocked when another task calls `close`); the task still owns the close, so the descriptor
        // is closed exactly once, in `connectionTask`'s defer.
        self.lock();
        self.broadcastState();
        // Every connection, not only the subscribed ones: a client that opened a socket and never spoke is still
        // blocked in a read, and leaving it out would make `connections.await` below wait on a task nothing woke.
        for (self.attached.items) |connection| {
            connection.alive = false;
            connection.stream.shutdown(io, .both) catch {};
        }
        self.subscribers.clearRetainingCapacity();
        self.attached.clearRetainingCapacity();
        self.machine.clients = 0;
        // The watcher goes before the paths it watches are touched, and before `self` is freed: nightwatch
        // joins its thread here. The metadata arm's reference is handed back in the same step.
        self.disarmWatcherLocked();
        self.unlock();

        // Wake the blocked `accept` with a throwaway connection before touching the listener. **Closing the
        // listener underneath a blocked accept is not safe on Windows**: Zig's `netAccept` maps the resulting
        // cancelled status to `unreachable`, so it aborts the process rather than returning an error.
        wakeAcceptor(io, self.socket_path);

        // The connection tasks may still be blocked in a read that `shutdown` did not wake on this backend
        // (Windows has no equivalent of the POSIX wake-on-shutdown for every I/O mode). They have their own
        // group precisely so this cancel is available: a blocked read returns `error.Canceled`, `readLoop`
        // breaks, and the task's defer closes the stream. The accept loop is not in this group.
        self.connections.cancel(io);
        self.connections.await(io) catch {};

        // Then wait for the accept and scheduler tasks. `Group.cancel` is deliberately not used on `group`:
        // it cancels an in-flight accept, which is the same abort by another route.
        self.group.await(io) catch {};

        if (self.server) |*listener| listener.deinit(io);
        self.server = null;
        std.Io.Dir.deleteFileAbsolute(io, self.socket_path) catch {};
        if (self.log_file) |file| file.close(io);
        self.log_file = null;

        if (self.claim) |*claim| reaper.release(claim, io);
        reaper.removeRootFiles(io, self.arena, self.layout, self.record.id);
        self.subscribers.deinit(self.allocator);
        self.attached.deinit(self.allocator);
        for (self.app_batches.items) |*batch| batch.deinit(self.allocator);
        self.app_batches.deinit(self.allocator);
        self.pass_arena.deinit();
        self.allocator.destroy(self);
    }

    // ---------------------------------------------------------------- control, from the host

    /// A root that could not be locked within the caller's budget. `FORMAT.daemon.md` § 4b: an expired budget is
    /// reported as "not yet available", never answered with a torn read.
    pub const Busy = error{Busy};

    /// `sleepNow` without `force` on a root that still has listening clients: the answer names the reason instead of
    /// stopping a stream somebody is waiting on (`FORMAT.daemon.md` § 2, `root.sleep`).
    pub const Listening = error{Listening};

    /// `forcePass` cannot run because the root is gone or its runtime is already stopped. The caller refuses the
    /// operation that needed the pass; it is not a silent success.
    pub const Force = error{ Busy, Unavailable };

    /// Take the root's lock within `budget_ms`, or give up. `0` means "do not wait at all".
    ///
    /// `std.Io.Mutex` has an unbounded `lock` and a `tryLock`, so a bounded wait is a poll; the poll interval is
    /// small because the budgets are (50–250 ms) and a housekeeping call is not a hot path.
    fn lockWithin(self: *RootRuntime, budget_ms: i64) bool {
        if (self.mutex.tryLock()) return true;
        if (budget_ms <= 0) return false;
        const deadline = nowMs(self.io) + budget_ms;
        while (nowMs(self.io) < deadline) {
            self.io.sleep(.fromMilliseconds(2), .real) catch return false;
            if (self.mutex.tryLock()) return true;
        }
        return self.mutex.tryLock();
    }

    /// The root's state as plain data, waiting at most `budget_ms` for the lock.
    ///
    /// The caller chooses the budget, because the right one is a property of the *operation*: a listing over many
    /// roots should give up quickly and say so, a `root status` asked by name can afford to wait, and a mutation
    /// must either happen or be refused. See `control.Budget`.
    pub fn snapshot(self: *RootRuntime, budget_ms: i64) Busy!Snapshot {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        const git_status = self.gitStatus();
        const barrier = self.stageBarrierLocked();
        const reports = self.connectionReportsLocked(nowMs(self.io));
        return .{
            .id = self.record.id,
            .root = self.root_path,
            .mode = self.machine.mode,
            .phase = self.machine.phase,
            .reason = self.machine.reason,
            .clients = self.machine.clients,
            .connections = @intCast(self.attached.items.len),
            .connection_reports = reports.items,
            .connection_reports_len = reports.len,
            .idle_timeout_ms = self.machine.idle_timeout_ms,
            .tick_ms = self.schedulerTickMs(),
            .retention = self.record.retention,
            .on_remove = self.record.on_remove,
            .on_worktree = self.record.on_worktree,
            .socket = self.socket_path,
            .served_by = self.record.served_by,
            .missing = self.missing,
            .head_batch = self.machine.head_batch,
            .passes = self.machine.passes,
            .wakes = self.machine.wakes,
            .rotated_by_bytes = self.rotated_by_bytes,
            .event_passes = self.event_passes,
            .safety_passes = self.safety_passes,
            .last_pass_ms = self.last_pass_ms,
            .last_pass_duration_ms = self.last_pass_duration_ms,
            .last_pass_files = self.last_pass_files,
            .last_pass_hashed = self.last_pass_hashed,
            .last_pass_batch_bytes = self.last_pass_batch_bytes,
            .last_error = self.last_error,
            .created_at = self.record.created_at,
            .head = git_status.head,
            .in_progress = git_status.in_progress,
            .last_git_kind = self.last_git_kind,
            .last_git_phase = self.last_git_phase,
            .last_git_at_ms = self.last_git_at_ms,
            .git_events = self.git_events,
            .git_passes = self.git_passes,
            .stage_batches = self.stage_batches,
            .stage_scan_failures = self.stage_scan_failures,
            .stage_timeouts = self.stage_timeouts,
            .stage_blocked = barrier.blocked,
            .stage_blocked_generation = barrier.generation,
            .stage_builders = barrier.builders,
            .stage_timeout_ms = self.stage_timeout_ms,
            .last_stage_scan_ms = self.last_stage_scan_ms,
            .last_stage_scan_duration_ms = self.last_stage_scan_duration_ms,
            .last_stage_error = self.last_stage_error,
            .app_batches = @intCast(self.app_batches.items.len),
            .app_batches_published = self.app_batches_published,
            .app_batch_failures = self.app_batch_failures,
            .app_batch_timeouts = self.app_batch_timeouts,
            .app_batch_timeout_ms = self.app_batch_timeout_ms,
            .pass_arena_bytes = @intCast(self.pass_arena.queryCapacity()),
            .gitwatch = self.record.gitwatch,
            .worktrees = self.record.worktrees,
            .worktree = if (self.git) |location| location.is_gitfile else false,
            .common_dir = if (self.git) |location| location.common_dir else "",
        };
    }

    /// The live connections, oldest first, capped at `max_connection_reports`. Called with the root's lock held: the
    /// two counters are atomics, but a list that changes while it is being walked would be a torn answer, and this is
    /// the one place that must not produce one.
    const ConnectionReports = struct {
        items: [max_connection_reports]ConnectionReport = zeroConnectionReports(),
        len: u8 = 0,
    };

    fn connectionReportsLocked(self: *RootRuntime, now_ms: i64) ConnectionReports {
        var reports = ConnectionReports{};
        for (self.attached.items) |connection| {
            if (reports.len >= max_connection_reports) break;
            const last_frame = connection.last_frame_ms.load(.acquire);
            var report: ConnectionReport = .{
                .listening = connection.registered,
                .builder = connection.builder,
                .stage = connection.stage,
                .from_batch = connection.from_batch,
                .connected_for_ms = @max(now_ms - connection.connected_ms, 0),
                .last_frame_for_ms = if (last_frame == 0) -1 else @max(now_ms - last_frame, 0),
                .frames = connection.frames.load(.acquire),
                .client = connection.identity,
                .peer = connection.peer,
                .done_through = connection.done_through,
            };
            report.filter_include_count = @intCast(@min(connection.filter.include.len, std.math.maxInt(u16)));
            report.filter_exclude_count = @intCast(@min(connection.filter.exclude.len, std.math.maxInt(u16)));
            report.filter_include_len = clipPattern(&report.filter_include, connection.filter.include);
            report.filter_exclude_len = clipPattern(&report.filter_exclude, connection.filter.exclude);
            for (self.app_batches.items) |batch| {
                if (batch.owner == connection) report.app_batches += 1;
            }
            reports.items[reports.len] = report;
            reports.len += 1;
        }
        return reports;
    }

    /// What git is doing to this root, for `root status`. Read on demand from `$GIT_DIR`, which is small (one
    /// `HEAD` read plus up to four existence checks) and always current — a cached copy would answer for the last
    /// pass rather than for now, and the plan says these fields come from the files the watch keeps warm (§ 5g).
    ///
    /// With `gitwatch` off there is no resolved git dir at all, so the answer is empty by construction rather than
    /// by a second check: the switch means the metadata is never read.
    fn gitStatus(self: *RootRuntime) struct { head: gitwatch.Head, in_progress: gitwatch.InProgress } {
        const location = self.git orelse return .{ .head = .{}, .in_progress = .none };
        return .{
            .head = gitwatch.readHead(self.io, location.git_dir),
            .in_progress = gitwatch.readInProgress(self.io, location.git_dir),
        };
    }

    /// The identity of a root whose snapshot is not available: enough to name it, and nothing that could be a
    /// torn read. The path is immutable for the root's lifetime, which is why it is kept beside the record.
    pub fn identity(self: *const RootRuntime) struct { id: []const u8, root: []const u8 } {
        return .{ .id = self.record.id, .root = self.root_path };
    }

    /// Change the mode. A mutation, so it waits up to `budget_ms` and then reports `error.Busy`: a caller told
    /// "done" when nothing happened would have a worse answer than a caller told "not yet".
    pub fn setMode(self: *RootRuntime, mode: state.Mode, now_ms: i64, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        const previous = self.machine.mode;
        self.record.mode = mode;
        switch (self.machine.setMode(mode, now_ms)) {
            .wake => {
                self.log("mode {s} -> {s}: waking", .{ previous.name(), mode.name() });
                self.syncWatcherLocked();
                self.broadcastState();
            },
            .sleep => {
                self.log("mode {s} -> {s}: watching stops", .{ previous.name(), mode.name() });
                self.syncWatcherLocked();
                self.broadcastState();
            },
            .none => {
                if (previous != mode) {
                    self.log("mode {s} -> {s}", .{ previous.name(), mode.name() });
                    self.syncWatcherLocked();
                    self.broadcastState();
                }
            },
        }
    }

    pub fn setIdleTimeout(self: *RootRuntime, idle_timeout_ms: u64, now_ms: i64, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        self.record.idle_timeout_ms = idle_timeout_ms;
        self.machine.setIdleTimeout(idle_timeout_ms, now_ms);
        self.broadcastState();
    }

    /// Change this root's scheduler tick (`root set <id> tick <ms>`).
    ///
    /// `scheduleLoop` reads `schedulerTickMs` at the top of every iteration, so the new value is in force from the
    /// next wake — no task is restarted and no watcher is touched. The tick is not part of a `STATE` frame (it is a
    /// scheduling choice, not an observable state), so nothing is broadcast; the caller's snapshot reports it.
    /// Validation is `registry.isValidTick`'s; a value outside the range never reaches here (the CLI and the host
    /// both refuse it), and `schedulerTickMs` clamps as a last line of defence.
    pub fn setTick(self: *RootRuntime, tick_ms: u64, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        self.record.tick_ms = tick_ms;
    }

    pub fn setRetention(self: *RootRuntime, retention: registry.Retention, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        self.record.retention = retention;
    }

    /// Flip this root's `gitwatch` live (`root set <id> gitwatch on|off`, `plans/worktrees.md` § 5h, M7).
    ///
    /// The switch is the promise, not a hint: **off** releases the shared metadata arm, forgets the resolved git
    /// dirs (so `root status` loses `head`/`detached`/`in_progress` immediately), drops the signals already queued
    /// and swallows a burst the watcher had handed to the scheduler. **On** resolves and arms again from this root's
    /// own path, exactly as a pass would. Neither direction changes a trio byte: git metadata is not scan input.
    pub fn setGitwatch(self: *RootRuntime, enabled: bool, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        const previous = self.record.gitwatch;
        self.record.gitwatch = enabled;
        if (enabled) {
            self.syncGitLocked();
        } else {
            self.releaseGitArmLocked();
            self.git = null;
            // A queued metadata burst belongs to a watch this root no longer holds. Keeping it would produce one
            // extra pass (and, worse, a finish for a git event the root opted out of); the pass's content would not
            // change, so dropping it is what "off" means.
            self.seen_git_seq = self.git_seq.load(.acquire);
            self.git_lock_since_ms = 0;
            self.git_defer_logged = false;
            self.git_lock_stale_logged = false;
            self.clearGitSignalsLocked();
        }
        if (previous != enabled) self.log("control: gitwatch {s}", .{if (enabled) "on (metadata watch resolved again)" else "off (metadata watch released, git status cleared)"});
    }

    /// Flip this root's `worktrees` handling live (`root set <id> worktrees on|off`, `plans/worktrees.md` § 5h, M7).
    ///
    /// **Off** stops what this root *does* about worktrees — adoption, seeding, `worktree` events and the removal
    /// reaction — and drops a worktree add that was already pending a finish. It never hides a boundary: the scan
    /// rule runs in the engine and does not consult this flag (`plans/worktrees.md` § 5, § 5h). **On** does not
    /// retroactively adopt a worktree that appeared while it was off; the next discovery signal does.
    pub fn setWorktrees(self: *RootRuntime, enabled: bool, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        const previous = self.record.worktrees;
        self.record.worktrees = enabled;
        if (!enabled) {
            // A pending start/finish is worktree handling; with the switch off there is nothing to finish.
            self.git_worktree_pending = false;
            self.git_worktree_mtime = 0;
            self.git_path_mutex.lockUncancelable(self.io);
            self.git_path_len = 0;
            self.git_path_mutex.unlock(self.io);
        }
        if (previous != enabled) self.log("control: worktrees {s}", .{if (enabled) "on" else "off (boundary rule unchanged)"});
    }

    /// Drop every pending git signal: the metadata timeline's tree and repo kinds and the four hook queues. Called
    /// with the root's lock held, from `setGitwatch` (off) — a queued event is a fact only while the watch exists.
    fn clearGitSignalsLocked(self: *RootRuntime) void {
        clearStamps(&self.git_tree_stamp);
        clearStamps(&self.git_repo_stamp);
        clearStamps(&self.hook_start_stamp);
        clearStamps(&self.hook_repo_stamp);
        clearStamps(&self.hook_abort_stamp);
        clearStamps(&self.hook_finish_stamp);
        self.git_worktree_pending = false;
        self.git_worktree_mtime = 0;
    }

    /// Force a sleep. Batches and the socket stay; only the watching stops — and with it the watcher, which is
    /// the handle this frees.
    ///
    /// **A listening client is a refusal, not an override.** A root with subscribers is watching because somebody is
    /// listening for changes (`state.Machine.tick` never sleeps it on its own), so a control sleep that ignored them
    /// would silently stop the stream a client is waiting on. `force` is the deliberate escape hatch, the same shape
    /// `root remove` uses: the caller has to say so.
    pub fn sleepNow(self: *RootRuntime, now_ms: i64, budget_ms: i64, force: bool) (Busy || Listening)!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        if (!force and self.machine.clients > 0) return error.Listening;
        if (self.machine.sleep(now_ms) == .sleep) {
            self.log("control: asleep ({d} listener(s), {d} connection(s))", .{ self.machine.clients, self.attached.items.len });
            self.syncWatcherLocked();
            self.broadcastState();
        }
    }

    /// Force a wake, refused on a root whose mode is `off` — a refusal, not a silent no-op.
    pub fn wakeNow(self: *RootRuntime, now_ms: i64, budget_ms: i64) (state.WakeRefused || Busy)!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        if (try self.machine.wake(now_ms) == .wake) {
            self.log("control: waking", .{});
            self.syncWatcherLocked();
            self.broadcastState();
        }
    }

    /// The worktree metadata that names this root is gone (`plans/worktrees.md` § 5f). Mark it `missing` immediately
    /// and tell subscribers; the archive is untouched — `root remove` is the only path that may delete history, and
    /// only with `on_remove = delete`. The configured mode is remembered in `record.mode`, so a directory that comes
    /// back is recovered by the ordinary missing/recover path.
    pub fn markMissing(self: *RootRuntime, budget_ms: i64) Busy!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        if (self.missing) return;
        self.missing = true;
        _ = self.machine.setMode(.off, self.last_pass_ms);
        self.setError("the worktree metadata is gone");
        self.disarmWatcherLocked();
        self.syncWatcherLocked();
        self.broadcastState();
        self.log("missing: the git worktree metadata disappeared", .{});
    }

    /// Run exactly one pass under this root's lock, without changing its mode or phase. `root add` uses it so the
    /// parent's managed line is in the parent's trio **before** the child is served, even when the parent is asleep
    /// or `off` (`plans/worktrees.md` § 5, G39): the pass arms no watcher, so a sleeping parent goes back to sleep.
    ///
    /// A root that is `waking` runs the pass directly as well; its scheduler's wake pass sees the published state and
    /// does not need a second batch. The pass itself may find nothing to publish, which is a success.
    pub fn forcePass(self: *RootRuntime, now_ms: i64, budget_ms: i64) Force!void {
        if (!self.lockWithin(budget_ms)) return error.Busy;
        defer self.unlock();
        if (self.stopping.load(.acquire) or self.missing or self.server == null) return error.Unavailable;
        _ = self.runPassLocked(now_ms, .scan);
    }

    // ---------------------------------------------------------------- the scheduler

    /// The tick this root's scheduler actually sleeps: its record's `tick_ms`, clamped to the registry's range.
    ///
    /// **Each root has its own scheduler task**, not one loop over every root. A batch belongs to one root, and its
    /// latency must not depend on what the other roots are doing: with a shared loop, a slow scan (or a stuck socket
    /// write) in one root delayed every other root's tick — and so its batches. A task per root costs one sleeping
    /// thread each, which is what `Group` is for, and it makes the plan's `RootHost` seam honest: a root is already
    /// independent enough to become a child process later. The tick is the per-root knob for that task.
    ///
    /// The default (50 ms) and the 5..1000 ms range live in `registry.zig` beside the field they describe; a record
    /// that predates the field reads that default. The burst scheduler's own 25 ms quiet floor (`watch.zig`) still
    /// applies, so a smaller tick checks sooner without publishing sooner than the floor allows.
    ///
    /// Read at the top of **every** `scheduleStep`, so `root set <id> tick` takes effect at the next wake without
    /// rebuilding the task; the clamp is defence for a record built in code (or by a future version), not the
    /// validation path — `registry` refuses an out-of-range `tick_ms` in `roots.json` and the CLI refuses one typed
    /// on the command line.
    pub fn schedulerTickMs(self: *const RootRuntime) u64 {
        return std.math.clamp(self.record.tick_ms, registry.min_tick_ms, registry.max_tick_ms);
    }

    /// One scheduler step for **this** root, driven by this root's own task.
    ///
    /// It holds only this root's lock, so a slow pass (or a client that stopped reading) delays this root's
    /// batches and nobody else's. That independence is the point: a batch belongs to one root.
    pub fn tick(self: *RootRuntime, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        if (self.stopping.load(.acquire)) return;
        if (self.missing) {
            self.recoverLocked(now_ms);
            return;
        }
        if (self.server == null) return; // already stopped

        switch (self.machine.tick(now_ms)) {
            .sleep => {
                // The connection count is in the line on purpose: a root that slept with a client attached must show
                // that the client was not listening (`connections > clients`), which is the one state the old line
                // could not describe.
                self.log("idle: asleep after {d} ms (no listeners, {d} connection(s))", .{ self.machine.idle_timeout_ms, self.attached.items.len });
                self.syncWatcherLocked();
                self.broadcastState();
            },
            .wake => {},
            .none => {},
        }
        self.syncWatcherLocked();

        self.checkAppBatchTimeoutsLocked(now_ms);
        self.checkStageTimeoutsLocked(now_ms);
        if (self.machine.phase == .watching and self.checkBuildConfigLocked(now_ms)) return;

        // The hook spool is the precision source (`plans/worktrees.md` § 5c). It is read before the latch and before
        // any pass, so a `prepared` start goes out while the operation is still in flight, and a `committed` finish is
        // queued before the pass it must wait for — whichever tick the lock clears on.
        self.readHookSpoolLocked(now_ms);
        self.flushHookSignalsLocked(now_ms);

        // Repo-wide git events are flushed before any pass decision: they are an event for every root of the repo and
        // a pass for none, so neither the latch nor the burst may hold them.
        self.flushRepoGitEventsLocked(now_ms);

        // A lock in this root's own git dir means its tree is being rewritten right now: no pass may start, and the
        // deferred burst is not lost — the scheduler is left untouched, so the pass runs on the first tick after the
        // lock is gone. The check is a poll, which is the point (§ 5b): a delete event may never arrive.
        if (self.gitBlockedLocked(now_ms)) return;

        if (self.machine.phase == .waking) {
            // The wake scan. Its cause is whatever put the root in `waking`: a subscribe or a control request.
            _ = self.runPassLocked(now_ms, .wake);
            return;
        }
        if (self.machine.phase != .watching) return;

        // Events, not time: a burst of them becomes one pass, and no event means no pass at all.
        if (self.watcher == null) {
            // Degraded: this platform refused a watcher, so the root is kept current on a timer instead, and
            // `last_error` says why. Better a visible fallback than a root that silently stops seeing changes.
            if (now_ms - self.last_pass_ms >= fallback_pass_interval_ms) _ = self.runPassLocked(now_ms, .safety);
            return;
        }
        if (self.pollEventsLocked(now_ms)) return;

        // Silence for the interval: look for ourselves. This is the only way to notice a watcher that died
        // without telling us — see `safety_pass_interval_ms`. A pass that finds changes proves the watcher missed
        // them, so it is re-armed; a pass that finds none leaves it alone, which is what keeps an idle tree quiet.
        if (!safetyPassDue(now_ms, self.last_event_ms.load(.acquire), self.last_pass_ms, safety_pass_interval_ms)) return;
        const published = self.runPassLocked(now_ms, .safety);
        if (published) {
            self.log("watcher silent for {d} ms and changes were missed; re-arming it", .{safety_pass_interval_ms});
            self.disarmWatcherLocked();
            self.syncWatcherLocked();
        }
    }

    /// Hand the watcher's counter to the scheduler, and run a pass when the burst is over (or has gone on too
    /// long). Called with the lock held, from `tick`. Returns whether a pass ran.
    fn pollEventsLocked(self: *RootRuntime, now_ms: i64) bool {
        const git_seq = self.git_seq.load(.acquire);
        if (git_seq != self.seen_git_seq) {
            self.seen_git_seq = git_seq;
            // A metadata event is a burst like any other: one pass when quiet. `noteEvent` is only given the time,
            // because the scheduler sizes the quiet period from measured pass durations, not from the source.
            self.scheduler.noteEvent(@floatFromInt(now_ms));
        }
        const seq = self.event_seq.load(.acquire);
        if (seq != self.seen_seq) {
            self.seen_seq = seq;
            self.scheduler.noteEvent(@floatFromInt(now_ms));
        }
        switch (self.scheduler.poll(@floatFromInt(now_ms))) {
            .none => return false,
            .quiet, .forced => {},
        }
        const started = nowMs(self.io);
        _ = self.runPassLocked(now_ms, .event);
        // Measure the pass, so the next burst is sized by this machine rather than by a constant.
        self.scheduler.notePass(@floatFromInt(nowMs(self.io) - started));
        self.scheduler.flushed();
        return true;
    }

    /// Keep the watcher in step with the phase: armed while `waking` or `watching`, released otherwise.
    ///
    /// A root that is asleep or `off` holds **no watcher at all** — that is what sleeping is for. Called after
    /// every transition, so the invariant lives in one place instead of at each call site.
    fn syncWatcherLocked(self: *RootRuntime) void {
        switch (self.machine.phase) {
            .waking, .watching => self.armWatcherLocked(),
            .asleep, .off => self.disarmWatcherLocked(),
        }
    }

    /// Arm the recursive watch on the root, once. The handler is `self.event_handler`, which lives in this
    /// struct, so the pointer nightwatch keeps stays valid for as long as the watcher does.
    fn armWatcherLocked(self: *RootRuntime) void {
        if (self.watcher != null) return;
        // The metadata arm follows the same rule as the tree watcher: it is on exactly while the root is waking or
        // watching. Resolving here (not only in the pass) is what makes the first wake see the git dirs it needs.
        self.syncGitLocked();
        self.armGitLocked();
        self.watcher = Watcher.init(self.io, self.allocator, &self.event_handler.handler) catch |err| {
            self.setError(@errorName(err));
            self.log("watcher unavailable ({s}); falling back to a {d} ms pass", .{ @errorName(err), fallback_pass_interval_ms });
            return;
        };
        // `watch` is called through the field, so a failure can be cleaned up by the one function that owns
        // releasing a watcher — and the local never has to be both the receiver and the cleanup target.
        self.watcher.?.watch(self.record.root) catch |err| {
            self.disarmWatcherLocked();
            self.setError(@errorName(err));
            self.log("cannot watch {s} ({s}); falling back to a {d} ms pass", .{ self.record.root, @errorName(err), fallback_pass_interval_ms });
            return;
        };
        // Events from before the watch existed are not events of this watch.
        self.seen_seq = self.event_seq.load(.acquire);
        self.log("watching: {d} registration(s)", .{self.watcher.?.watch_count()});
    }

    fn disarmWatcherLocked(self: *RootRuntime) void {
        // The metadata arm is shared and refcounted; this root's reference goes back first, so the arm survives a
        // sibling that is still watching and is freed (with its watcher) when the last root leaves.
        self.releaseGitArmLocked();
        var armed = self.watcher orelse return;
        self.watcher = null;
        // Drains and joins nightwatch's thread. The handler only touches atomics, so it cannot be waiting on
        // this mutex — which is why this is safe to call with the lock held.
        armed.deinit();
        self.scheduler.flushed();
    }

    // ---------------------------------------------------------------- the git metadata watch

    /// Resolve `$GIT_DIR`/`$GIT_COMMON_DIR` for this root (§ 5b, "Resolve the git dirs per pass, not once").
    ///
    /// The strings the root keeps are arena-owned and only re-duplicated when the answer changes, so a pass on an
    /// ordinary repository allocates nothing. A resolution failure — a broken `gitdir:`, a `commondir` naming a
    /// missing directory, a root that is not a repository — is a state, not an error: the root keeps scanning and has
    /// no git handling until the link is repaired (§ 5b).
    fn syncGitLocked(self: *RootRuntime) void {
        if (!self.record.gitwatch) {
            self.releaseGitArmLocked();
            self.git = null;
            return;
        }
        var pass_arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer pass_arena_state.deinit();
        const arena = pass_arena_state.allocator();
        const resolved = gitdir.resolve(arena, self.io, self.root_path) catch null;
        const location = resolved orelse {
            if (self.git != null) self.log("git: {s} is no longer a working copy", .{self.root_path});
            self.releaseGitArmLocked();
            self.git = null;
            return;
        };
        // A `.git` that does not confirm (`HEAD` + `objects/` for a directory, `HEAD` for a gitfile target) is a stray
        // directory or a broken link, not a repository (§ 4, § 5b): no metadata watch, no git events, ordinary
        // scanning. The same confirmation the boundary rule uses decides it, so "not a repository" means one thing.
        if (!gitwatch.confirms(self.io, location)) {
            if (self.git != null) self.log("git: {s} no longer confirms as a working copy", .{self.root_path});
            self.releaseGitArmLocked();
            self.git = null;
            return;
        }
        if (self.git) |current| {
            if (gitwatch.samePath(current.git_dir, location.git_dir) and
                gitwatch.samePath(current.common_dir, location.common_dir) and
                current.is_gitfile == location.is_gitfile)
            {
                self.armGitLocked(); // unchanged: only make sure the arm is held while the root watches
                return;
            }
            if (!gitwatch.samePath(current.common_dir, location.common_dir)) {
                // A different repository: the arm we held belongs to the old common dir, and is not ours any more.
                self.releaseGitArmLocked();
            } else {
                self.log("git: $GIT_DIR moved to {s}", .{location.git_dir});
            }
        }
        self.git = .{
            .git_dir = self.arena.dupe(u8, location.git_dir) catch return,
            .common_dir = self.arena.dupe(u8, location.common_dir) catch return,
            .is_gitfile = location.is_gitfile,
        };
        self.worktrees_check_ms = -1; // a new git dir: sample `worktrees/` before drawing any conclusion
        self.armGitLocked();
    }

    /// Hold this root's reference to the repo's metadata arm — acquiring it, or re-mapping the prefix when only
    /// `$GIT_DIR` moved (§ 5b: "If a root's resolution changes, only its prefix mapping changes").
    fn armGitLocked(self: *RootRuntime) void {
        if (!self.record.gitwatch) return;
        // The test guard (`FSMETA_GIT_ARM=off`, FORMAT.daemon.md § 8) disarms the metadata watcher so the hook path can
        // be exercised on its own. Nothing else changes: the dirs are resolved, the latch polls, the spool is read.
        if (!self.git_arm_enabled) return;
        switch (self.machine.phase) {
            .waking, .watching => {},
            .asleep, .off => return,
        }
        const location = self.git orelse return;
        if (self.git_arm) |arm| {
            _ = self.git_registry.updateListener(arm, &self.git_listener, location.git_dir);
            return;
        }
        self.git_listener.git_dir = location.git_dir;
        self.git_arm = self.git_registry.acquire(location.common_dir, &self.git_listener) catch |err| {
            // Degraded, not broken: the working-tree watcher still works, so this costs git signals only — and the
            // root's log is where that is visible, rather than `last_error`, which would claim the pass is failing.
            self.log("git: cannot watch {s} ({s}); git events are off for this root", .{ location.common_dir, @errorName(err) });
            return;
        };
        self.log("git: metadata watch for {s} ({d} root(s) of this repository)", .{
            location.common_dir,
            self.git_registry.rootCount(self.git_arm.?),
        });
    }

    fn releaseGitArmLocked(self: *RootRuntime) void {
        const arm = self.git_arm orelse return;
        self.git_arm = null;
        const remaining = self.git_registry.release(arm, &self.git_listener);
        if (remaining == 0) {
            self.log("git: metadata watch released (no root of this repository watches it)", .{});
        } else {
            self.log("git: metadata watch kept for {d} other root(s) of this repository", .{remaining});
        }
    }

    /// Whether a pass must wait: the per-root lock latch (§ 5b, § 5d). Only this root's `$GIT_DIR` locks count, so a
    /// commit in one worktree cannot stall a sibling's pass through a shared `refs/**/*.lock`.
    ///
    /// The latch is cleared by this poll — never by a delete event — because in a linked worktree there is no tree
    /// watcher on git's directory to deliver one, which is the prototype's documented bug (`src/main.zig`).
    fn gitBlockedLocked(self: *RootRuntime, now_ms: i64) bool {
        const location = self.git orelse return false;
        if (!gitwatch.hasTreeLock(self.io, location.git_dir)) {
            if (self.git_lock_since_ms != 0) {
                self.log("git: lock cleared after {d} ms; the deferred pass may run", .{now_ms - self.git_lock_since_ms});
                self.git_lock_since_ms = 0;
                self.git_defer_logged = false;
                self.git_lock_stale_logged = false;
            }
            return false;
        }
        if (self.git_lock_since_ms == 0) self.git_lock_since_ms = now_ms;
        if (!self.git_defer_logged) {
            self.git_defer_logged = true;
            self.log("git: {s} is mid-write; passes deferred until its lock is gone", .{location.git_dir});
        }
        // A stale lock (a git that was killed) would otherwise defer this root for ever, silently. One line after
        // the safety interval says so; the daemon still does not override it, because git would not either.
        if (!self.git_lock_stale_logged and now_ms - self.git_lock_since_ms >= safety_pass_interval_ms) {
            self.git_lock_stale_logged = true;
            self.log("git: the lock under {s} has been held for {d} ms; a killed git leaves one behind", .{ location.git_dir, now_ms - self.git_lock_since_ms });
        }
        return true;
    }

    // ---------------------------------------------------------------- the hook spool (M5)

    /// Where a hook line belongs (`plans/worktrees.md` § 5c, M5).
    const HookTarget = enum {
        /// The worktree git was operating on is this root: the event is this root's tree.
        mine,
        /// No served root of this repository owns that worktree, so the event is repo-wide: every served root of the
        /// repository with `gitwatch` on reports it, because the worktree is a fact about the repository.
        unserved,
        /// A sibling served root owns it: that root reports the event, and this one stays silent. Two roots reporting
        /// one checkout would make a consumer treat a sibling's tree as its own.
        sibling,
    };

    fn hookTargetLocked(self: *RootRuntime, worktree: []const u8) HookTarget {
        if (worktree.len > 0 and gitwatch.samePath(self.root_path, worktree)) return .mine;
        // An empty path is a hook that could not name its worktree (a non-repository context). Attributing it to the
        // repository is the only honest reading: it is not provably this root's tree, and it is not provably nobody's.
        if (worktree.len > 0) {
            if (self.guard) |guard| {
                if (guard.isServed(worktree)) return .sibling;
            }
        }
        return .unserved;
    }

    /// Point this root at the repository's spool (`<common>/fsmeta-events.log`) and start at its current end.
    ///
    /// The offset is per root, not per repository: the tick is per root, and so is the delivery, so a shared offset
    /// would need a lock across roots for a mailbox of a few hundred lines. Starting at the end is what keeps a
    /// restart from replaying history as live events; the per-line age check is the second half of that rule (§ 5c).
    fn syncHookSpoolLocked(self: *RootRuntime, common: []const u8) void {
        self.hook_spool = std.fs.path.join(self.arena, &.{ common, hooks.spool_name }) catch "";
        self.hook_common = self.arena.dupe(u8, common) catch "";
        self.hook_backlog_logged = false;
        const existing: ?u64 = blk: {
            const stat = std.Io.Dir.cwd().statFile(self.io, self.hook_spool, .{}) catch break :blk null;
            break :blk stat.size;
        };
        self.hook_offset = existing orelse 0;
        if (existing) |bytes| {
            if (bytes > 0) {
                self.log("hooks: {s} holds {d} bytes from before this root read it; starting at its end", .{ self.hook_spool, bytes });
            } else {
                self.log("hooks: reading {s}", .{self.hook_spool});
            }
        } else {
            self.log("hooks: no spool yet at {s}; install them with `fsmeta daemon hooks install`", .{self.hook_spool});
        }
    }

    /// Read the lines the hooks appended since the last tick (`plans/worktrees.md` § 5c, M5).
    ///
    /// One `stat` per tick and a read only when the file grew: a repository with no hooks, or hooks that did not
    /// fire, costs one filesystem call per tick. A line is attributed to the root of the worktree it fired in; a line
    /// from a worktree no served root of this repository owns is a repo-wide event for every one of them.
    ///
    /// A **start** is written as the line is read — before any pass, which is what § 5d rule 1 allows and rule 2's
    /// ordering needs — an **aborted** finish at once (§ 5d rule 6: nothing was published), and a **committed** finish
    /// is queued for the pass machinery, so it is written only after the batch that reflects it.
    fn readHookSpoolLocked(self: *RootRuntime, now_ms: i64) void {
        if (!self.record.gitwatch) return;
        switch (self.machine.phase) {
            // A sleeping root has no watcher and emits nothing (§ 5d rule 7). The lines stay in the spool (the hook
            // caps it) and are read on the wake, folded into the wake pass.
            .waking, .watching => {},
            else => return,
        }
        const location = self.git orelse return;
        if (self.hook_common.len == 0 or !gitwatch.samePath(self.hook_common, location.common_dir)) {
            self.syncHookSpoolLocked(location.common_dir);
        }
        if (self.hook_spool.len == 0) return;
        const stat = std.Io.Dir.cwd().statFile(self.io, self.hook_spool, .{}) catch return;
        if (stat.size == self.hook_offset) return; // the common case: nothing was appended
        var scratch_state = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        const read = hooks.readNew(self.io, arena, self.hook_spool, self.hook_offset, hooks.spool_max_lines) catch |err| switch (err) {
            error.SpoolBacklog => {
                // A mailbox nobody read for months. Replaying it would be a storm of stale operations; the batches a
                // consumer missed are still in the archive, so the backlog is dropped and the read resumes at the end.
                if (!self.hook_backlog_logged) {
                    self.hook_backlog_logged = true;
                    self.log("hooks: {s} holds more than {d} lines; the backlog is dropped", .{ self.hook_spool, hooks.spool_max_lines });
                }
                self.hook_offset = stat.size;
                return;
            },
            else => return,
        };
        self.hook_offset = read.offset;
        const start_second: i64 = @divTrunc(self.daemon_started_at_ms, 1000);
        for (read.lines) |text| {
            const line = hooks.parseLine(arena, text) orelse continue;
            // A hook that fired while no daemon was running is not a fresh event (§ 5c): its stamp is older than this
            // daemon's start. A line in the start's own second is kept — second resolution cannot tell, and losing a
            // real event is worse than repeating a sub-second old one.
            if (self.daemon_started_at_ms > 0 and line.at < start_second) continue;
            const signal = hooks.signalOf(line) orelse continue;
            const target = self.hookTargetLocked(line.worktree);
            if (target == .sibling) continue;
            const kind: u8 = @intFromEnum(signal.kind);
            // Three lines of one kind are one event (§ 5d rule 4): a checkout fires several ref transactions, and a
            // frame per line would be the storm the coalescing rule exists for.
            const stamp = self.hook_kind_seq.fetchAdd(1, .acq_rel) + 1;
            switch (signal.phase) {
                .start => _ = self.hook_start_stamp[kind].cmpxchgStrong(0, stamp, .acq_rel, .acquire),
                .aborted => _ = self.hook_abort_stamp[kind].cmpxchgStrong(0, stamp, .acq_rel, .acquire),
                .finish => if (target == .mine) {
                    // A finish waits for the pass that reflects it (§ 5d rule 2), and forces that pass even when no
                    // file moved (§ 5b rule 3): the seq makes `pollEventsLocked` see a burst, and the scheduler note
                    // makes the burst end after the quiet period.
                    _ = self.hook_finish_stamp[kind].cmpxchgStrong(0, stamp, .acq_rel, .acquire);
                    _ = self.git_seq.fetchAdd(1, .release);
                    self.scheduler.noteEvent(@floatFromInt(now_ms));
                } else {
                    // No pass of this root follows an unserved worktree's checkout, so its finish is a repo-wide event
                    // (`head_batch` is the head this root already had, per FORMAT.socket.md § GIT_EVENT).
                    _ = self.hook_repo_stamp[kind].cmpxchgStrong(0, stamp, .acq_rel, .acquire);
                },
            }
        }
    }

    /// Write the queued hook signals that need no pass: the starts (before any pass, § 5d rule 1), the repo-wide
    /// finishes of an unserved worktree, and the aborted transactions (§ 5d rule 6). A `committed` finish for this
    /// root's own tree is deliberately absent from this list: it waits for the pass.
    fn flushHookSignalsLocked(self: *RootRuntime, now_ms: i64) void {
        if (!self.record.gitwatch) return;
        const starts = takeKinds(&self.hook_start_stamp);
        const repo = takeKinds(&self.hook_repo_stamp);
        const aborts = takeKinds(&self.hook_abort_stamp);
        if (starts.len == 0 and repo.len == 0 and aborts.len == 0) return;
        var flush_arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer flush_arena_state.deinit();
        const arena = flush_arena_state.allocator();
        // A start and an aborted finish wait for no pass of this root, and a repo-wide finish has no pass either:
        // writing them here must not move `git_passes`, which counts passes a finish waited for (§ 5d).
        self.sendHookFramesLocked(arena, &starts, .start, now_ms);
        self.sendHookFramesLocked(arena, &repo, .finish, now_ms);
        self.sendHookFramesLocked(arena, &aborts, .aborted, now_ms);
    }

    /// Write one hook-sourced frame per kind, outside the pass machinery and outside every counter: these are the
    /// signals § 5d rules 1 and 6 allow to be written at once.
    fn sendHookFramesLocked(self: *RootRuntime, arena: std.mem.Allocator, pending: *const PendingKinds, phase: wire.GitPhase, now_ms: i64) void {
        if (pending.len == 0) return;
        for (pending.items()) |kind| {
            const event = wire.GitEvent{
                .phase = phase,
                .kind = @enumFromInt(kind),
                .source = .hook,
                .status = .ok,
                // No pass of this root produced a generation for the event, so this is the head it already had —
                // the same meaning `FORMAT.socket.md` § GIT_EVENT gives a repo-wide event's `head_batch`.
                .head_batch = self.machine.head_batch,
                .at_ms = @intCast(@max(now_ms, 0)),
            };
            self.broadcastGitEventLocked(arena, event);
        }
    }

    // ---------------------------------------------------------------- git events on the wire

    /// Copy the worktree metadata path a repo-wide event named. Called from the watcher's thread, so it allocates
    /// nothing: a fixed buffer under a leaf mutex that `tick` takes after the root's.
    fn rememberWorktreePath(self: *RootRuntime, path: []const u8) void {
        self.git_path_mutex.lockUncancelable(self.io);
        defer self.git_path_mutex.unlock(self.io);
        const count = @min(path.len, self.git_path.len);
        @memcpy(self.git_path[0..count], path[0..count]);
        self.git_path_len = count;
    }

    /// The remembered path, copied into the caller's arena (which owns it for the flush).
    fn takeWorktreePath(self: *RootRuntime, arena: std.mem.Allocator) ?[]const u8 {
        self.git_path_mutex.lockUncancelable(self.io);
        defer self.git_path_mutex.unlock(self.io);
        if (self.git_path_len == 0) return null;
        return arena.dupe(u8, self.git_path[0..self.git_path_len]) catch null;
    }

    /// One `stat` per half-second: whether `<common>/worktrees` exists. A disappearance is the last linked worktree's
    /// removal on backends that deliver the parent's deletion instead of the child's (ReadDirectoryChangesW deletes
    /// both at once); the id is gone with it, so the answer is one `finish` with `path_len = 0` (§ 5d). The event path
    /// handles the ordinary case and sets `last_worktree_finish_ms`, so the two routes never double-report one removal.
    fn pollWorktreesDirLocked(self: *RootRuntime, now_ms: i64) void {
        const location = self.git orelse return;
        if (now_ms - self.worktrees_check_ms < 500) return;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}{c}worktrees", .{ location.common_dir, std.fs.path.sep }) catch return;
        const present = if (std.Io.Dir.accessAbsolute(self.io, path, .{})) |_| true else |_| false;
        if (self.worktrees_check_ms == -1) {
            // First sample for this git dir: a repository that simply has no linked worktree is not a removal.
            self.worktrees_check_ms = now_ms;
            self.worktrees_dir_seen = present;
            return;
        }
        const vanished = self.worktrees_dir_seen and !present;
        self.worktrees_check_ms = now_ms;
        self.worktrees_dir_seen = present;
        if (!vanished) return;
        // The event path may already have reported the child in the same burst; one operation, one finish.
        if (now_ms - self.last_worktree_finish_ms <= 1000) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        self.sendWorktreeEventLocked(arena_state.allocator(), .finish, "", now_ms);
    }

    /// Flush the repo-wide kinds: an event for every root of the repo, and a pass for none.
    ///
    /// These are emitted as they are seen rather than around a pass, because no pass follows them for this root: § 5d
    /// rule 3's guarantee is "never before the pass", not "always a batch". A ref update is reported as a single
    /// `finish` — by the time metadata sees it, it has happened, and a fabricated `start` would be a lie; a worktree
    /// is the exception, because its `start` (the metadata appearing) and its `finish` (the checkout that fills it)
    /// are genuinely apart.
    fn flushRepoGitEventsLocked(self: *RootRuntime, now_ms: i64) void {
        if (!self.record.gitwatch) return;
        // The last linked worktree takes the parent directory with it; poll for that shape before the event path.
        self.pollWorktreesDirLocked(now_ms);
        const pending = takeKinds(&self.git_repo_stamp);
        // A pending worktree add needs *ticks*, not another event: its finish is the heuristic "the directory stopped
        // changing", so it is polled here even when nothing new arrived (that is what makes it a finish at all).
        if (pending.len == 0 and !self.git_worktree_pending) return;
        var flush_arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer flush_arena_state.deinit();
        const arena = flush_arena_state.allocator();
        var worktree_flushed = false;
        for (pending.items()) |kind| {
            if (kind == @intFromEnum(gitwatch.Kind.worktree)) {
                self.flushWorktreeLocked(arena, now_ms);
                worktree_flushed = true;
                continue;
            }
            const event = wire.GitEvent{
                .phase = .finish,
                .kind = @enumFromInt(kind),
                .source = .metadata,
                .status = .ok,
                // A repo-wide event produced no generation for this root, so its `head_batch` is the head it already
                // had — documented in FORMAT.socket.md, because a consumer must not read it as "a batch to fetch".
                .head_batch = self.machine.head_batch,
                .at_ms = @intCast(@max(now_ms, 0)),
            };
            self.broadcastGitEventLocked(arena, event);
        }
        // One worktree flush per tick: a start and a finish in the same tick would report a checkout that has not
        // happened yet as finished.
        if (!worktree_flushed and self.git_worktree_pending) self.flushWorktreeLocked(arena, now_ms);
    }

    /// A worktree appearing or leaving (§ 5c, § 5d), for this root. The `start` is the metadata directory appearing
    /// with the worktree's path (read from its `gitdir`); the `finish` is the metadata heuristic — the directory has
    /// stopped changing between two ticks — and a removal is a single `finish` whose path is no longer knowable, so
    /// `path_len` is 0.
    fn flushWorktreeLocked(self: *RootRuntime, arena: std.mem.Allocator, now_ms: i64) void {
        if (!self.record.worktrees) {
            self.git_worktree_pending = false;
            return;
        }
        if (self.git == null) return;
        const event_path = self.takeWorktreePath(arena) orelse return;
        // The parent `worktrees/` directory itself: on the platforms whose watcher delivers the child's removal,
        // the child path arrives and is handled below. When the *last* worktree goes, both it and the empty parent
        // disappear, and only the parent's deletion is delivered — no id can name the worktree, so the contract's
        // answer is one finish with `path_len = 0` (§ 5d). A creation of the parent says nothing.
        if (isWorktreesParent(event_path)) {
            std.Io.Dir.accessAbsolute(self.io, event_path, .{}) catch {
                // A child removal in the same tick already emitted its finish; do not send a second one.
                if (self.last_worktree_finish_ms == now_ms) return;
                self.sendWorktreeEventLocked(arena, .finish, "", now_ms);
            };
            return;
        }
        const metadata_dir = worktreeMetadataDir(arena, event_path) orelse return;
        const stat = std.Io.Dir.openDirAbsolute(self.io, metadata_dir, .{}) catch {
            // The directory is gone: a worktree left this repository, and the path that named it went with it, so
            // `path_len = 0`. A pending add is closed by the same finish rather than left open (§ 5d, rule 6's
            // "a start with no finish").
            self.git_worktree_pending = false;
            self.sendWorktreeEventLocked(arena, .finish, "", now_ms);
            self.observeWorktree(.finish, "", metadata_dir);
            return;
        };
        defer stat.close(self.io);
        const changed = stat.stat(self.io) catch {
            self.sendWorktreeEventLocked(arena, .finish, "", now_ms);
            self.observeWorktree(.finish, "", metadata_dir);
            return;
        };
        const mtime: i64 = @intCast(@divTrunc(changed.mtime.nanoseconds, 1_000_000));
        if (!self.git_worktree_pending) {
            self.git_worktree_pending = true;
            self.git_worktree_mtime = mtime;
            const path = worktreePathOf(arena, self.io, metadata_dir);
            self.sendWorktreeEventLocked(arena, .start, path, now_ms);
            self.observeWorktree(.start, path, metadata_dir);
            return;
        }
        if (mtime == self.git_worktree_mtime) {
            self.git_worktree_pending = false;
            const path = worktreePathOf(arena, self.io, metadata_dir);
            self.sendWorktreeEventLocked(arena, .finish, path, now_ms);
            self.observeWorktree(.finish, path, metadata_dir);
            return;
        }
        self.git_worktree_mtime = mtime;
    }

    fn observeWorktree(self: *RootRuntime, phase: wire.GitPhase, path: []const u8, metadata_dir: []const u8) void {
        if (!self.record.worktrees) return;
        if (self.worktree_observer) |observer| observer.notify(self.root_path, phase, path, metadata_dir);
    }

    fn sendWorktreeEventLocked(self: *RootRuntime, arena: std.mem.Allocator, phase: wire.GitPhase, path: []const u8, now_ms: i64) void {
        if (!self.record.worktrees) return;
        if (phase == .finish) self.last_worktree_finish_ms = now_ms;
        const event = wire.GitEvent{
            .phase = phase,
            .kind = .worktree,
            .source = .metadata,
            .status = .ok,
            // § 5d: a worktree event is about the repository, not about this root's tree, so `head_batch` is this
            // root's current head, not a generation the event produced.
            .head_batch = self.machine.head_batch,
            .at_ms = @intCast(@max(now_ms, 0)),
            .path = path,
        };
        self.broadcastGitEventLocked(arena, event);
    }

    /// Write one `GIT_EVENT` to every subscriber. Never inside a batch: the caller runs outside
    /// `broadcastBatchLocked`, and the root's lock is what keeps that true.
    fn broadcastGitEventLocked(self: *RootRuntime, arena: std.mem.Allocator, event: wire.GitEvent) void {
        // Recorded before the subscriber check: `root status` should say what the root saw, not only what it could
        // deliver (§ 8.12). The counter below stays "frames sent", because that is a different promise.
        self.last_git_kind = event.kind;
        self.last_git_phase = event.phase;
        self.last_git_at_ms = @intCast(event.at_ms);
        if (self.subscribers.items.len == 0) return;
        const payload_size = event.payloadSize();
        const frame = arena.alloc(u8, wire.prefix_size + payload_size) catch return;
        wire.writePrefix(frame[0..wire.prefix_size], .git_event, 0, payload_size);
        event.write(frame[wire.prefix_size..]);
        for (self.subscribers.items) |subscriber| {
            if (!subscriber.alive) continue;
            writeAll(self.io, subscriber.stream, frame) catch {
                subscriber.alive = false;
            };
        }
        self.dropDeadLocked();
        self.git_events += 1;
    }

    /// Write a `start` or `finish` for every pending tree kind, in arrival order. Called with the root's lock held.
    ///
    /// `source` is part of the frame (`FORMAT.socket.md` § GIT_EVENT): the metadata timeline and a hook report the same
    /// event type, and a consumer tells them apart by that byte rather than by timing.
    fn sendGitEventsLocked(
        self: *RootRuntime,
        arena: std.mem.Allocator,
        pending: *const PendingKinds,
        phase: wire.GitPhase,
        source: wire.GitSource,
        status: wire.GitStatus,
        head_batch: u64,
        now_ms: i64,
    ) void {
        if (pending.len == 0) return;
        for (pending.items()) |kind| {
            const event = wire.GitEvent{
                .phase = phase,
                .kind = @enumFromInt(kind),
                .source = source,
                .status = status,
                .head_batch = head_batch,
                .at_ms = @intCast(@max(now_ms, 0)),
            };
            self.broadcastGitEventLocked(arena, event);
        }
        if (phase == .finish) self.git_passes += 1;
    }

    /// What the watcher's thread calls. Atomics only: no lock, no allocation, no log.
    fn noteEvent(self: *RootRuntime, path: []const u8) void {
        if (self.machine.phase == .off) return;
        // A `.git` entry appearing is the one git path the filter must not hide (`plans/worktrees.md` § 4, G33):
        // it is how a directory becomes a nested repository, and waiting for the 60 s safety pass would let a new
        // worktree stay unscanned for a minute. Events *inside* `.git` are still ignored.
        if (!isGitEntry(path) and isIgnoredPath(path)) return;
        _ = self.event_seq.fetchAdd(1, .release);
        self.last_event_ms.store(nowMs(self.io), .monotonic);
    }

    /// A root whose path came back is usable again: the record was never dropped, so recovery is a `stat` and,
    /// for a root that could not bind at start, one bind. Nothing is searched and nothing is re-added.
    fn recoverLocked(self: *RootRuntime, now_ms: i64) void {
        std.Io.Dir.accessAbsolute(self.io, self.record.root, .{}) catch return;
        self.missing = false;
        self.setError("");
        if (self.server == null) {
            // The root was already gone when the daemon started, so it has no socket and no claim yet.
            self.bindLocked() catch |err| {
                self.missing = true;
                self.setError(@errorName(err));
                return;
            };
        }
        // The pass that found the root missing moved the root to `off`; the configured mode is restored.
        _ = self.machine.setMode(self.record.mode, now_ms);
        self.syncWatcherLocked();
        self.log("recovered: {s} ({s})", .{ self.record.root, self.record.mode.name() });
        self.broadcastState();
    }

    /// One pass, with the lock already held: run the engine, publish the difference, tell the subscribers.
    ///
    /// The engine owns discovery, diffing, the commit and the batch; this function owns only the consequences —
    /// the state transition, the stream, the rotation and the log. Its failure is explicit: a root that
    /// vanished becomes `missing` and its clients are told, rather than being left to time out.
    ///
    /// `kind` decides both what `STATE.reason` says (a client's subscribe, a watcher event and a safety pass are
    /// different answers) and which counter moves, so a root that looks stale can be told apart from one whose
    /// watcher is alive. Returns whether a batch was published.
    fn runPassLocked(self: *RootRuntime, now_ms: i64, kind: PassKind) bool {
        const io = self.io;
        self.last_pass_ms = now_ms;
        // Resolve per pass, before the scan, so the metadata mapping describes the tree this pass is about to read
        // (§ 5b). `.git` is invisible to the working-tree watcher, so this is the only place a root that became a
        // worktree, or whose `gitdir:` moved, is ever noticed.
        self.syncGitLocked();
        // The nested-root guard runs before the engine reads `.fs-meta/ignore`, so a block that was deleted or
        // edited by hand is repaired by *this* pass rather than a later one (`plans/worktrees.md` § 5, G37).
        if (self.guard) |guard| guard.reconcile(self.root_path);
        switch (kind) {
            .event => self.event_passes += 1,
            .safety => self.safety_passes += 1,
            .wake, .scan => {},
        }
        const cause = kind.reason(self.machine.reason);

        // Armed **before** the scan: a change that lands during it must be seen, not fall in the gap between
        // the scan and the watch. `off` never reaches here with a watcher — `syncWatcherLocked` releases it.
        const was_waking = self.machine.phase == .waking;
        if (was_waking) self.armWatcherLocked();

        _ = self.pass_arena.reset(.retain_capacity);
        const arena = self.pass_arena.allocator();

        var stamp_buffer: [32]u8 = undefined;
        const options: engine.Options = .{
            .updated = rfc3339Utc(now_ms, &stamp_buffer),
            .keep_batches = @intCast(@min(self.record.retention.max_batches, std.math.maxInt(usize))),
        };

        // The cost the pass is about to incur, from the same clock the scheduler uses. `last_pass_ms` above is
        // *when* the pass ran; this is how long it took, and the two are never the same field.
        const pass_started = nowMs(io);

        // What the metadata timeline saw, in first-sighting order. `start` goes out **before** the pass: § 5d rule 1
        // puts no ordering constraint on it, and a consumer that reacts to start must expect a half-written tree.
        const tree_kinds = if (self.record.gitwatch) takeKinds(&self.git_tree_stamp) else PendingKinds{};
        if (tree_kinds.len > 0) self.sendGitEventsLocked(arena, &tree_kinds, .start, .metadata, .ok, self.machine.head_batch, now_ms);
        // A hook's `committed` finish takes the same route the metadata one does: it is queued until a pass runs, and
        // written after that pass's batch (§ 5d rule 2). Taken here so a line read during this pass belongs to the
        // next one, not to a finish this pass cannot have reflected.
        const hook_finishes = if (self.record.gitwatch) takeKinds(&self.hook_finish_stamp) else PendingKinds{};

        const outcome = engine.refresh(arena, io, self.record.root, options) catch |err| {
            // A failed pass still cost time. Its file count and batch are unknown, so they are zeroed rather than
            // left describing the previous pass as if it were this one.
            self.last_pass_duration_ms = nowMs(io) - pass_started;
            self.last_pass_files = 0;
            self.last_pass_hashed = 0;
            self.last_pass_batch_bytes = 0;
            // The finish is still written, with `status = failed`: silence would leave a consumer believing a state
            // it never received (§ 5d rule 5). A hook finish that waited for this pass says the same thing, from its
            // own, more precise source.
            self.sendGitEventsLocked(arena, &tree_kinds, .finish, .metadata, .failed, self.machine.head_batch, now_ms);
            self.sendGitEventsLocked(arena, &hook_finishes, .finish, .hook, .failed, self.machine.head_batch, now_ms);
            self.failLocked(err);
            return false;
        };

        // The pass's cost, recorded while the numbers are fresh: the wall clock around the engine, the name count
        // it reported, and the batch it actually wrote. The batch is measured before the broadcast, because the
        // bytes are the archive's, not the wire's.
        self.last_pass_duration_ms = nowMs(io) - pass_started;
        self.last_pass_files = outcome.count;
        self.last_pass_hashed = outcome.hashed;
        self.last_pass_batch_bytes = if (outcome.published) batchBytes(io, self.record.root, outcome.generation) else 0;

        // With `gitwatch` off there is no metadata event, so the pass that saw a new worktree is the only discovery
        // route (§ 5, G43). The boundary rule already keeps it out of this tree; adoption is the opt-in second step.
        if (self.record.worktrees and !self.record.gitwatch) {
            for (outcome.boundary_paths) |boundary| {
                if (boundary.kind != .worktree) continue;
                const full = std.fs.path.join(arena, &.{ self.record.root, boundary.path }) catch continue;
                self.observeWorktree(.finish, full, "");
            }
        }

        if (outcome.published) {
            self.machine.attribute(cause);
            self.machine.published(outcome.generation, now_ms);
            self.setError("");
            self.log("pass: generation {d}, {d} names ({s})", .{ outcome.generation, outcome.count, cause.name() });
            const plan = self.loadBatchLocked(arena, outcome.generation) catch |err| {
                self.setError(@errorName(err));
                self.log("pass: batch {d} cannot be read back ({s})", .{ outcome.generation, @errorName(err) });
                self.sendGitEventsLocked(arena, &tree_kinds, .finish, .metadata, .failed, self.machine.head_batch, now_ms);
                self.sendGitEventsLocked(arena, &hook_finishes, .finish, .hook, .failed, self.machine.head_batch, now_ms);
                self.broadcastState();
                return false;
            };
            self.broadcastBatchLocked(arena, outcome.generation, plan);
            self.rotateLocked(arena);
        } else if (was_waking) {
            // A wake that found nothing to publish still ends: the scan is what the client waited for, and the
            // state says so even though no batch follows.
            self.machine.woke(now_ms);
            self.log("wake: nothing changed at generation {d}", .{outcome.generation});
        }
        self.syncWatcherLocked();

        // A boundary that appeared after the arm is the one shape a per-directory backend cannot prune at
        // registration time: the directory existed before its `.git` did. One disarm/arm applies the predicate to
        // the new tree; a boundary that merely disappeared needs nothing (`plans/worktrees.md` § 5b, G35).
        if (outcome.boundary_paths.len > self.boundaries_seen) {
            self.boundaries_seen = outcome.boundary_paths.len;
            if (self.watcher != null and self.machine.phase == .watching) {
                self.disarmWatcherLocked();
                self.armWatcherLocked();
                self.log("a nested repository appeared; re-armed the tree watcher so it is not registered", .{});
            }
        } else {
            self.boundaries_seen = outcome.boundary_paths.len;
        }

        // `STATE` is for transitions, not for a heartbeat: a pass that changed nothing has nothing to announce,
        // and a client that received one every event would be listening to a telemetry channel.
        if (outcome.published or was_waking) self.broadcastState();

        // The finish comes **last**, after the batch and its STATE have gone to every subscriber (§ 5d rule 2): a
        // client that reacts to "finished" with a query must find the work done. A pass that published nothing still
        // precedes its finish (rule 3), and `head_batch` is then the head it already had. The hook's finishes follow the
        // metadata ones: when both sources saw the same operation, the precise one has the last word.
        self.sendGitEventsLocked(arena, &tree_kinds, .finish, .metadata, .ok, self.machine.head_batch, now_ms);
        self.sendGitEventsLocked(arena, &hook_finishes, .finish, .hook, .ok, self.machine.head_batch, now_ms);
        return outcome.published;
    }

    /// The pass failed. A vanished root moves to `off` and the clients are told why; every other failure is
    /// recorded and retried on the next tick, because a transient read error is not a reason to stop serving.
    fn failLocked(self: *RootRuntime, err: anyerror) void {
        const io = self.io;
        self.setError(@errorName(err));
        self.log("pass failed: {s}", .{@errorName(err)});
        switch (err) {
            error.RootMissing, error.FileNotFound, error.NotDir => {
                self.missing = true;
                _ = self.machine.setMode(.off, self.last_pass_ms);
                self.setError("the root directory is missing");
                self.syncWatcherLocked();
                self.broadcastState();
                for (self.subscribers.items) |subscriber| {
                    server.refuse(io, subscriber.stream, .protocol, "root {s} is missing: {s}", .{ self.record.root, @errorName(err) });
                    subscriber.alive = false;
                }
                self.dropDeadLocked();
            },
            else => self.broadcastState(),
        }
    }

    /// Retention's second ceiling: after every publish, remove the oldest generations until the archive fits
    /// both limits. Oldest-first and one at a time, the order the format already requires.
    fn rotateLocked(self: *RootRuntime, arena: std.mem.Allocator) void {
        const meta_dir = openMetaDir(self.io, self.record.root, arena) catch return;
        defer meta_dir.close(self.io);
        const by_bytes = batch_mod.rotateToBytes(arena, self.io, meta_dir, self.record.retention.max_bytes) catch |err| {
            self.log("rotation failed: {s}", .{@errorName(err)});
            return;
        };
        self.rotated_by_bytes = by_bytes.dropped;
        if (by_bytes.dropped > 0) self.log("rotation: dropped {d} generation(s) over {d} bytes", .{ by_bytes.dropped, self.record.retention.max_bytes });
    }

    fn loadBatchLocked(self: *RootRuntime, arena: std.mem.Allocator, generation: u64) !batch_mod.Plan {
        const window = try server.openBatchWindow(self.io, self.record.root);
        defer if (window.dir) |dir| dir.close(self.io);
        const dir = window.dir orelse return error.BatchGap;
        return server.loadBatch(arena, self.io, dir, generation);
    }

    // ---------------------------------------------------------------- the stream

    /// Send `STATE` to every subscriber: always between batches, never inside one.
    fn broadcastState(self: *RootRuntime) void {
        const io = self.io;
        var bytes: [wire.prefix_size + wire.state_size]u8 = undefined;
        const frame = self.machine.frame();
        frame.write(&bytes);
        for (self.subscribers.items) |subscriber| {
            if (!subscriber.alive) continue;
            writeAll(io, subscriber.stream, &bytes) catch {
                subscriber.alive = false;
            };
        }
        self.dropDeadLocked();
    }

    /// Send one batch as `START_BATCH` … `END_BATCH` to stage 0, then release every stage the barrier allows.
    /// A batch is a transaction: no `STATE` or `STAGE_READY` may appear inside it.
    fn broadcastBatchLocked(self: *RootRuntime, arena: std.mem.Allocator, generation: u64, plan: batch_mod.Plan) void {
        for (self.subscribers.items) |subscriber| {
            if (!subscriber.alive or subscriber.stage != 0) continue;
            self.sendBatch(arena, subscriber, generation, plan) catch {
                subscriber.alive = false;
            };
        }
        self.dropDeadLocked();
        self.pumpStagesLocked(arena);
        self.scanStagesWithoutBuildersLocked(arena);
    }

    /// The newest generation every builder of `stage` has acknowledged. A stage with no builder is never a
    /// barrier: its answer is the root's head, which is what makes a pipeline with no declared builders behave
    /// exactly like the old single stream.
    fn ackedThroughLocked(self: *RootRuntime, stage: u16) u64 {
        var acked: ?u64 = null;
        for (self.subscribers.items) |subscriber| {
            if (!subscriber.alive or !subscriber.builder or subscriber.stage != stage) continue;
            acked = if (acked) |value| @min(value, subscriber.done_through) else subscriber.done_through;
        }
        return acked orelse self.machine.head_batch;
    }

    const StageBarrier = struct {
        blocked: ?u16 = null,
        generation: u64 = 0,
        builders: u32 = 0,
    };

    /// The lowest stage whose builders have not acknowledged the generation their stage was released to.
    fn stageBarrierLocked(self: *RootRuntime) StageBarrier {
        var result = StageBarrier{};
        for (self.subscribers.items) |subscriber| {
            if (!subscriber.alive or !subscriber.builder) continue;
            result.builders += 1;
            const released = self.releasedThroughLocked(subscriber.stage);
            if (subscriber.done_through >= released) continue;
            if (result.blocked == null or subscriber.stage < result.blocked.?) {
                result.blocked = subscriber.stage;
                result.generation = released;
            }
        }
        return result;
    }

    /// Whether a builder is subscribed at this stage.
    fn hasBuilderLocked(self: *RootRuntime, stage: u16) bool {
        for (self.subscribers.items) |subscriber| {
            if (subscriber.alive and subscriber.builder and subscriber.stage == stage) return true;
        }
        return false;
    }

    /// The newest generation a subscriber at `stage` may receive. Stage 0 is the source stream; every later
    /// stage waits for the builders of the stage before it.
    fn releasedThroughLocked(self: *RootRuntime, stage: u16) u64 {
        if (stage == 0) return self.machine.head_batch;
        return @min(self.machine.head_batch, self.ackedThroughLocked(stage - 1));
    }

    /// Scan a stage only when every builder of that stage has acknowledged its release. One of two builders
    /// finishing early must not scan a folder the other is still writing.
    fn maybeScanStageAfterAckLocked(self: *RootRuntime, arena: std.mem.Allocator, stage: u16) void {
        if (self.ackedThroughLocked(stage) >= self.releasedThroughLocked(stage)) {
            self.scanStageAfterBuildLocked(arena, stage);
        }
    }

    /// A stage with no builders is not a barrier, but its folder is still an output. Scan it once per release so
    /// a script that wrote the folder is noticed without a subscribed builder.
    fn scanStagesWithoutBuildersLocked(self: *RootRuntime, arena: std.mem.Allocator) void {
        const declaration = build_config.load(arena, self.io, self.record.root) catch return;
        for (declaration.stages) |stage| {
            if (self.hasBuilderLocked(stage.number)) continue;
            // Stage N's output is scannable once its predecessor is released to it. Stage 0 is released at the head.
            const trigger = self.releasedThroughLocked(stage.number);
            if (trigger == 0 or trigger <= self.undeclared_stage_scanned[stage.number]) continue;
            self.undeclared_stage_scanned[stage.number] = trigger;
            self.scanStageAfterBuildLocked(arena, stage.number);
        }
    }

    /// A content hash of `<root>/.fs-meta/build.json`. A missing file is `null`, which is also a distinct state
    /// from "never checked" thanks to `build_config_checked`. Hashing the small document (rather than mtime+size)
    /// catches a same-size edit on a filesystem with coarse timestamps.
    fn buildConfigStampLocked(self: *RootRuntime) ?u64 {
        var meta = openMetaDir(self.io, self.record.root, self.allocator) catch return null;
        defer meta.close(self.io);
        const bytes = meta.readFileAlloc(self.io, build_config.file_name, self.allocator, std.Io.Limit.limited(1 << 20)) catch return null;
        defer self.allocator.free(bytes);
        return format.wyhash(bytes);
    }

    /// `.fs-meta` is not a watcher event, so a changed `build.json` is polled on the tick. A change runs one pass
    /// (so the root walk's stage exclusions follow it) and clears the undeclared-stage scan marks.
    fn checkBuildConfigLocked(self: *RootRuntime, now_ms: i64) bool {
        const stamp = self.buildConfigStampLocked();
        if (!self.build_config_checked) {
            self.build_config_checked = true;
            self.build_config_stamp = stamp;
            return false;
        }
        if (stamp == self.build_config_stamp) return false;
        self.build_config_stamp = stamp;
        @memset(self.undeclared_stage_scanned[0..], 0);
        if (self.machine.phase != .watching) return false;
        self.log("build.json changed; running a pass", .{});
        _ = self.runPassLocked(now_ms, .event);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        self.scanStagesWithoutBuildersLocked(arena_state.allocator());
        return true;
    }

    /// A builder that said "I started" and never acknowledged is treated as failed at the configured timeout.
    /// This releases its successor; the state records the failure in `stage_timeouts` and the log.
    fn checkStageTimeoutsLocked(self: *RootRuntime, now_ms: i64) void {
        if (self.stage_timeout_ms <= 0) return;
        var timed_stages: [wire.max_stage + 1]bool = @splat(false);
        var changed = false;
        for (self.subscribers.items) |subscriber| {
            if (!subscriber.alive or !subscriber.builder) continue;
            const released = self.releasedThroughLocked(subscriber.stage);
            if (released == 0 or subscriber.done_through >= released) {
                subscriber.started_ms = 0;
                subscriber.work_since_ms = 0;
                continue;
            }
            // A builder that never sent `BUILD_STARTED` still has work once a batch was delivered. The delivery
            // time is the deadline's origin; a started build uses its start, which may be earlier.
            const since = if (subscriber.started_ms != 0) subscriber.started_ms else subscriber.work_since_ms;
            if (since == 0 or now_ms < since or now_ms - since < self.stage_timeout_ms) continue;
            subscriber.done_through = released;
            subscriber.started_ms = 0;
            subscriber.work_since_ms = 0;
            self.stage_timeouts += 1;
            timed_stages[subscriber.stage] = true;
            changed = true;
            self.log("build: stage {d} timed out waiting for generation {d}", .{ subscriber.stage, released });
        }
        if (!changed) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.pumpStagesLocked(arena);
        for (timed_stages, 0..) |timed, stage| {
            if (timed) self.maybeScanStageAfterAckLocked(arena, @intCast(stage));
        }
        self.scanStagesWithoutBuildersLocked(arena);
    }

    /// Deliver every batch a stage is now allowed to see, then announce `STAGE_READY`. Called after a batch is
    /// published and after a builder acknowledges one; the loop is what lets a stage with no builder pass the
    /// release straight through to the next stage in the same turn.
    fn pumpStagesLocked(self: *RootRuntime, arena: std.mem.Allocator) void {
        while (true) {
            var progressed = false;
            var max_stage: u16 = 0;
            for (self.subscribers.items) |subscriber| {
                if (subscriber.alive and subscriber.stage > max_stage) max_stage = subscriber.stage;
            }
            var stage: u16 = 1;
            while (stage <= max_stage) : (stage += 1) {
                const target = self.releasedThroughLocked(stage);
                for (self.subscribers.items) |subscriber| {
                    if (!subscriber.alive or subscriber.stage != stage) continue;
                    if (subscriber.from_batch < target) {
                        self.sendPendingLocked(arena, subscriber, target) catch {
                            subscriber.alive = false;
                            continue;
                        };
                        progressed = true;
                    }
                    // The ready frame follows the batches it announces. It is per generation, not per batch:
                    // a stage that only needs "your input may have changed" sees one signal.
                    if (target > subscriber.last_ready) {
                        self.sendStageReadyLocked(subscriber, stage, target) catch {
                            subscriber.alive = false;
                            continue;
                        };
                        subscriber.last_ready = target;
                        progressed = true;
                    }
                }
            }
            self.dropDeadLocked();
            if (!progressed) return;
        }
    }

    /// Send the archive batches `from_batch + 1 ..= target` to one subscriber. The archive is re-opened per pump
    /// so a batch that was rotated away is a `BatchGap` on the ordinary path, never a half-sent stream.
    fn sendPendingLocked(self: *RootRuntime, arena: std.mem.Allocator, subscriber: *Subscriber, target: u64) !void {
        const io = self.io;
        const window = try server.openBatchWindow(io, self.record.root);
        defer if (window.dir) |dir| dir.close(io);
        const dir = window.dir orelse return error.BatchGap;
        var generation = subscriber.from_batch + 1;
        while (generation <= target) : (generation += 1) {
            const plan = server.loadBatch(arena, io, dir, generation) catch |err| switch (err) {
                error.BatchGap => return error.BatchGap,
                else => return err,
            };
            try self.sendBatch(arena, subscriber, generation, plan);
        }
    }

    fn sendStageReadyLocked(self: *RootRuntime, subscriber: *Subscriber, stage: u16, released_through: u64) !void {
        var bytes: [wire.prefix_size + wire.stage_ready_size]u8 = undefined;
        (wire.StageReady{
            .stage = stage,
            .head_batch = self.machine.head_batch,
            .released_through = released_through,
        }).write(&bytes);
        try writeAll(self.io, subscriber.stream, &bytes);
    }

    /// A stage's builders finished: scan that stage's declared folders and send its artifact batch to the next
    /// stage. The state is published even when no subscriber wants the stream, so `fsmeta stage diff` sees it.
    fn scanStageAfterBuildLocked(self: *RootRuntime, arena: std.mem.Allocator, producer_stage: u16) void {
        if (producer_stage >= wire.max_stage) return;
        const scan_started = nowMs(self.io);
        const declaration = build_config.load(arena, self.io, self.record.root) catch |err| {
            self.stage_scan_failures += 1;
            self.last_stage_error = @errorName(err);
            self.last_stage_scan_ms = scan_started;
            self.last_stage_scan_duration_ms = nowMs(self.io) - scan_started;
            self.log("stage {d}: build.json is not usable ({s})", .{ producer_stage, @errorName(err) });
            return;
        };
        _ = declaration.find(producer_stage) orelse return;
        const consumer_stage = producer_stage + 1;

        var targets: std.ArrayListUnmanaged(StageTarget) = .empty;
        defer targets.deinit(arena);
        for (self.subscribers.items) |subscriber| {
            if (subscriber.alive and subscriber.stage == consumer_stage) {
                targets.append(arena, .{ .subscriber = subscriber }) catch return;
            }
        }

        var stream_ctx = StageBatchStream{
            .root = self,
            .producer_stage = producer_stage,
            .targets = targets.items,
        };
        const stream: ?stage_mod.Stream = if (targets.items.len > 0) .{
            .ctx = &stream_ctx,
            .on_start = StageBatchStream.start,
            .on_change = StageBatchStream.change,
            .on_finish = StageBatchStream.finish,
        } else null;

        var stamp_buffer: [32]u8 = undefined;
        const outcome = stage_mod.refresh(arena, self.io, self.record.root, declaration, producer_stage, .{
            .write = true,
            .updated = rfc3339Utc(nowMs(self.io), &stamp_buffer),
            .stream = stream,
        }) catch |err| {
            stream_ctx.finishWith(producer_stage, stream_ctx.generation, false);
            self.stage_scan_failures += 1;
            self.last_stage_error = @errorName(err);
            self.last_stage_scan_ms = scan_started;
            self.last_stage_scan_duration_ms = nowMs(self.io) - scan_started;
            self.log("stage {d}: scan failed ({s})", .{ producer_stage, @errorName(err) });
            return;
        };
        self.last_stage_scan_ms = scan_started;
        self.last_stage_scan_duration_ms = nowMs(self.io) - scan_started;
        self.last_stage_error = "";
        if (outcome.published) self.stage_batches += 1;
        if (outcome.plan) |plan| {
            if (plan.entries.len > 0) {
                self.log("stage {d}: generation {d}, {d} artifact change(s)", .{ producer_stage, outcome.generation, plan.entries.len });
            }
        }
        // The stage batch is now visible; a later stage with no builders may be due a scan against it.
        self.scanStagesWithoutBuildersLocked(arena);
    }

    /// Register an app batch (`APP_BATCH_START`). The stage must already be declared in `build.json`: a root with
    /// no staged build has no stage state for the batch to land in, so this addon stays inert for it.
    fn startAppBatchLocked(self: *RootRuntime, subscriber: *Subscriber, started: wire.AppBatchStart, now_ms: i64) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const declaration = build_config.load(arena_state.allocator(), self.io, self.record.root) catch |err| {
            server.refuse(self.io, subscriber.stream, .protocol, "build.json is not usable ({s})", .{@errorName(err)});
            return error.Refused;
        };
        _ = declaration.find(started.stage) orelse {
            server.refuse(self.io, subscriber.stream, .protocol, "APP_BATCH_START stage {d} is not declared in build.json", .{started.stage});
            return error.Refused;
        };
        for (self.app_batches.items) |batch| {
            if (batch.owner == subscriber and batch.id == started.batch_id) {
                server.refuse(self.io, subscriber.stream, .protocol, "APP_BATCH_START names an open batch {d}", .{started.batch_id});
                return error.Refused;
            }
        }
        if (self.app_batches.items.len >= max_app_batches) {
            server.refuse(self.io, subscriber.stream, .protocol, "too many open app batches (limit {d})", .{max_app_batches});
            return error.Refused;
        }
        try self.app_batches.append(self.allocator, .{
            .owner = subscriber,
            .id = started.batch_id,
            .stage = started.stage,
            .started_ms = now_ms,
            .last_ms = now_ms,
        });
        self.log("app batch {d}: stage {d} started", .{ started.batch_id, started.stage });
    }

    /// Buffer one file an app says it generated (`APP_BATCH_FILE`). Nothing is read yet: the batch is a unit, and
    /// `APP_BATCH_END` is when the daemon hashes the set and publishes it.
    fn appendAppFileLocked(self: *RootRuntime, subscriber: *Subscriber, file: wire.AppBatchFile, now_ms: i64) !void {
        const batch = self.findAppBatchLocked(subscriber, file.batch_id) orelse {
            server.refuse(self.io, subscriber.stream, .protocol, "APP_BATCH_FILE names unknown batch {d}", .{file.batch_id});
            return error.Refused;
        };
        if (!format.nameValid(file.name) or std.fs.path.isAbsolute(file.name) or appPathReserved(file.name)) {
            server.refuse(self.io, subscriber.stream, .protocol, "APP_BATCH_FILE path is not a workspace name", .{});
            return error.Refused;
        }
        if (batch.files.items.len >= max_app_batch_files) {
            server.refuse(self.io, subscriber.stream, .protocol, "app batch {d} names more than {d} files", .{ file.batch_id, max_app_batch_files });
            return error.Refused;
        }
        if (batch.name_bytes + file.name.len > max_app_batch_name_bytes) {
            server.refuse(self.io, subscriber.stream, .protocol, "app batch {d} buffers more than {d} name bytes", .{ file.batch_id, max_app_batch_name_bytes });
            return error.Refused;
        }
        // A repeated name is the last word: a compiler may rewrite a class within one batch.
        for (batch.files.items) |*existing| {
            if (std.mem.eql(u8, existing.name, file.name)) {
                existing.delete = file.change == .delete;
                batch.last_ms = now_ms;
                return;
            }
        }
        const name = try self.allocator.dupe(u8, file.name);
        errdefer self.allocator.free(name);
        try batch.files.append(self.allocator, .{ .name = name, .delete = file.change == .delete });
        batch.name_bytes += name.len;
        batch.last_ms = now_ms;
    }

    fn findAppBatchLocked(self: *RootRuntime, owner: *Subscriber, id: u64) ?*AppBatch {
        for (self.app_batches.items) |*batch| {
            if (batch.owner == owner and batch.id == id) return batch;
        }
        return null;
    }

    /// Close an app batch (`APP_BATCH_END`). A failed or cancelled batch is discarded; an empty ok batch is a
    /// boundary-only round and falls back to the ordinary folder scan, so an app that cannot name its outputs (a
    /// script writing a folder) still gets the existing behavior.
    fn finishAppBatchLocked(self: *RootRuntime, arena: std.mem.Allocator, subscriber: *Subscriber, end: wire.AppBatchEnd, now_ms: i64) !void {
        _ = now_ms;
        var index: usize = 0;
        var found = false;
        while (index < self.app_batches.items.len) : (index += 1) {
            const batch = &self.app_batches.items[index];
            if (batch.owner == subscriber and batch.id == end.batch_id) {
                found = true;
                break;
            }
        }
        if (!found) {
            server.refuse(self.io, subscriber.stream, .protocol, "APP_BATCH_END names unknown batch {d}", .{end.batch_id});
            return error.Refused;
        }
        var batch = self.app_batches.orderedRemove(index);
        defer batch.deinit(self.allocator);

        if (end.status != .ok) {
            self.log("app batch {d}: stage {d} {s}; {d} file(s) discarded", .{ batch.id, batch.stage, @tagName(end.status), batch.files.items.len });
            return;
        }
        if (batch.files.items.len == 0) {
            // No file list: the batch is a boundary. The stage scan is the existing producer, so a script that
            // wrote the whole folder behaves exactly as it did before this feature.
            self.scanStageAfterBuildLocked(arena, batch.stage);
            return;
        }
        try self.ingestAppBatchLocked(arena, &batch);
    }

    /// Apply one app batch to its stage: validate the names against `build.json`, hash the files, and publish the
    /// stage batch to the next stage. This is the one path that lets a compiler report its own output instead of
    /// waiting for a folder scan.
    fn ingestAppBatchLocked(self: *RootRuntime, arena: std.mem.Allocator, batch: *const AppBatch) !void {
        const scan_started = nowMs(self.io);
        const declaration = build_config.load(arena, self.io, self.record.root) catch |err| {
            self.app_batch_failures += 1;
            self.last_stage_error = @errorName(err);
            self.log("app batch {d}: build.json is not usable ({s})", .{ batch.id, @errorName(err) });
            return;
        };
        _ = declaration.find(batch.stage) orelse {
            self.app_batch_failures += 1;
            self.log("app batch {d}: stage {d} is no longer declared", .{ batch.id, batch.stage });
            return;
        };
        const consumer_stage = batch.stage + 1;

        var changes: std.ArrayListUnmanaged(stage_mod.IngestChange) = .empty;
        defer changes.deinit(arena);
        for (batch.files.items) |file| {
            changes.append(arena, .{
                .name = file.name,
                .kind = if (file.delete) .delete else .upsert,
            }) catch {
                self.app_batch_failures += 1;
                return;
            };
        }

        var targets: std.ArrayListUnmanaged(StageTarget) = .empty;
        defer targets.deinit(arena);
        for (self.subscribers.items) |subscriber| {
            if (subscriber.alive and subscriber.stage == consumer_stage) {
                targets.append(arena, .{ .subscriber = subscriber }) catch return;
            }
        }
        var stream_ctx = StageBatchStream{
            .root = self,
            .producer_stage = batch.stage,
            .targets = targets.items,
        };
        const stream: ?stage_mod.Stream = if (targets.items.len > 0) .{
            .ctx = &stream_ctx,
            .on_start = StageBatchStream.start,
            .on_change = StageBatchStream.change,
            .on_finish = StageBatchStream.finish,
        } else null;

        var stamp_buffer: [32]u8 = undefined;
        const options = stage_mod.Options{
            .write = true,
            .updated = rfc3339Utc(nowMs(self.io), &stamp_buffer),
            .stream = stream,
        };
        const outcome = stage_mod.ingest(arena, self.io, self.record.root, declaration, batch.stage, changes.items, options) catch |err| switch (err) {
            // The stage state is the baseline the batch is applied to. Missing (first build, deleted cache, or a
            // changed `configHash`) is not an app error: cold-scan once, which learns the folder, then retry.
            error.NoStageState => blk: {
                self.scanStageAfterBuildLocked(arena, batch.stage);
                const reloaded = build_config.load(arena, self.io, self.record.root) catch |load_err| {
                    self.app_batch_failures += 1;
                    self.last_stage_error = @errorName(load_err);
                    stream_ctx.finishWith(batch.stage, stream_ctx.generation, false);
                    return;
                };
                break :blk stage_mod.ingest(arena, self.io, self.record.root, reloaded, batch.stage, changes.items, options) catch |retry_err| {
                    stream_ctx.finishWith(batch.stage, stream_ctx.generation, false);
                    self.app_batch_failures += 1;
                    self.last_stage_error = @errorName(retry_err);
                    self.log("app batch {d}: stage {d} ingest failed after cold scan ({s})", .{ batch.id, batch.stage, @errorName(retry_err) });
                    return;
                };
            },
            error.StageFileOutside, error.InvalidName => {
                stream_ctx.finishWith(batch.stage, stream_ctx.generation, false);
                self.app_batch_failures += 1;
                self.last_stage_error = @errorName(err);
                server.refuse(self.io, batch.owner.stream, .protocol, "app batch {d} names a path outside stage {d}'s declared folders", .{ batch.id, batch.stage });
                return error.Refused;
            },
            else => {
                stream_ctx.finishWith(batch.stage, stream_ctx.generation, false);
                self.app_batch_failures += 1;
                self.last_stage_error = @errorName(err);
                self.last_stage_scan_ms = scan_started;
                self.last_stage_scan_duration_ms = nowMs(self.io) - scan_started;
                self.log("app batch {d}: stage {d} ingest failed ({s})", .{ batch.id, batch.stage, @errorName(err) });
                return;
            },
        };

        self.last_stage_scan_ms = scan_started;
        self.last_stage_scan_duration_ms = nowMs(self.io) - scan_started;
        self.last_stage_error = "";
        if (outcome.published) {
            self.stage_batches += 1;
            self.app_batches_published += 1;
        }
        self.log("app batch {d}: stage {d} generation {d}, {d} change(s), {d} tracked", .{
            batch.id, batch.stage, outcome.generation, outcome.added + outcome.changed + outcome.deleted, outcome.tracked,
        });
        // The app named its outputs, so the no-builder folder scan is not needed for this round: mark the stage as
        // scanned through the current release so the next tick does not walk the folder again for the same round.
        self.undeclared_stage_scanned[batch.stage] = self.releasedThroughLocked(batch.stage);
    }

    /// Drop every open batch owned by a connection that is leaving. A crashed compiler's buffer must not linger.
    fn dropAppBatchesLocked(self: *RootRuntime, owner: *Subscriber) void {
        var index: usize = 0;
        while (index < self.app_batches.items.len) {
            if (self.app_batches.items[index].owner != owner) {
                index += 1;
                continue;
            }
            var batch = self.app_batches.orderedRemove(index);
            self.log("app batch {d}: discarded because its connection left", .{batch.id});
            batch.deinit(self.allocator);
        }
    }

    /// A batch that stays open past `app_batch_timeout_ms` is dropped. The app is gone or hung; holding memory for
    /// it is not a feature.
    fn checkAppBatchTimeoutsLocked(self: *RootRuntime, now_ms: i64) void {
        if (self.app_batch_timeout_ms <= 0) return;
        var index: usize = 0;
        while (index < self.app_batches.items.len) {
            const batch = &self.app_batches.items[index];
            const since = if (batch.last_ms > 0) batch.last_ms else batch.started_ms;
            if (since == 0 or now_ms < since or now_ms - since < self.app_batch_timeout_ms) {
                index += 1;
                continue;
            }
            var timed = self.app_batches.orderedRemove(index);
            self.app_batch_timeouts += 1;
            self.app_batch_failures += 1;
            self.log("app batch {d}: timed out after {d} ms; {d} file(s) discarded", .{ timed.id, self.app_batch_timeout_ms, timed.files.items.len });
            timed.deinit(self.allocator);
        }
    }

    /// Send one batch as `START_BATCH` … `END_BATCH`, applying the subscriber's filter. The replay
    /// (`replayLocked`) and the live broadcast (`broadcastBatchLocked`) are both this function, so a
    /// name the client excluded is never sent and `END_BATCH` counts only the entries that were
    /// (`FORMAT.socket.md` § SUBSCRIBE filter patterns: "the counts reflect what was actually sent").
    fn sendBatch(self: *RootRuntime, arena: std.mem.Allocator, subscriber: *Subscriber, generation: u64, plan: batch_mod.Plan) !void {
        const io = self.io;
        try server.sendStartBatch(io, subscriber.stream, generation, generation - 1);
        var counted = server.Counts{};
        for (plan.entries, plan.names) |entry, name| {
            if (!subscriber.filter.matches(name)) continue;
            try server.sendChangeEntry(io, arena, subscriber.stream, entry, name);
            if (batch_mod.kindOf(entry)) |kind| switch (kind) {
                .added => counted.added += 1,
                .changed => counted.changed += 1,
                .deleted => counted.deleted += 1,
            };
        }
        try server.sendEndBatch(io, subscriber.stream, generation, counted);
        subscriber.from_batch = generation;
        if (subscriber.builder) subscriber.work_since_ms = nowMs(io);
    }

    /// Replay the archive from `from_batch` up to what this subscriber's stage may see, to one subscriber.
    ///
    /// For a stage above 0 the ceiling is `released(stage)`, not the root head: a subscriber that reconnects
    /// must not jump over a build stage that has not finished, even though the archive already has its batches.
    /// The ready frame follows the replay so a stage that only needs the barrier's signal is not left waiting.
    fn replayLocked(self: *RootRuntime, arena: std.mem.Allocator, subscriber: *Subscriber, from_batch: u64) !void {
        const io = self.io;
        const window = try server.openBatchWindow(io, self.record.root);
        defer if (window.dir) |dir| dir.close(io);
        const target = @min(window.last, self.releasedThroughLocked(subscriber.stage));
        if (window.dir) |dir| {
            var generation = from_batch + 1;
            while (generation <= target) : (generation += 1) {
                const plan = server.loadBatch(arena, io, dir, generation) catch |err| switch (err) {
                    error.BatchGap => {
                        server.refuse(io, subscriber.stream, .batch_gap, "no batch {d}; the archive ends at {d}", .{ generation, window.last });
                        return error.BatchGap;
                    },
                    else => return err,
                };
                try self.sendBatch(arena, subscriber, generation, plan);
            }
        }
        if (subscriber.stage > 0 and target > subscriber.last_ready) {
            try self.sendStageReadyLocked(subscriber, subscriber.stage, target);
            subscriber.last_ready = target;
        }
    }

    /// Replay the producer stage's artifact batches to a consumer-stage subscriber. `SUBSCRIBE_V2` has no cursor,
    /// so it starts at the stage head; `SUBSCRIBE_V3` supplies `from_stage_batch` and gets the archive from there.
    fn replayStageBatchesLocked(self: *RootRuntime, arena: std.mem.Allocator, subscriber: *Subscriber) !void {
        if (subscriber.stage == 0) return;
        const producer_stage = subscriber.stage - 1;
        const window = try stage_mod.openBatchWindow(self.io, self.record.root, producer_stage);
        defer if (window.dir) |dir| dir.close(self.io);
        const dir = window.dir orelse {
            subscriber.from_stage_batch = 0;
            return;
        };
        const from = subscriber.from_stage_batch orelse {
            subscriber.from_stage_batch = window.last;
            return;
        };
        if (from > window.last) {
            server.refuse(self.io, subscriber.stream, .protocol, "from_stage_batch {d} is newer than the newest stage batch {d}", .{ from, window.last });
            return error.BatchGap;
        }
        if (window.first) |first| {
            if (from + 1 < first) {
                server.refuse(self.io, subscriber.stream, .batch_too_old, "stage batches start at {d}, so from_stage_batch {d} cannot be replayed", .{ first, from });
                return error.BatchGap;
            }
        }
        var generation = from + 1;
        while (generation <= window.last) : (generation += 1) {
            const plan = server.loadBatch(arena, self.io, dir, generation) catch |err| switch (err) {
                error.BatchGap => {
                    server.refuse(self.io, subscriber.stream, .batch_gap, "no stage batch {d}; the archive ends at {d}", .{ generation, window.last });
                    return error.BatchGap;
                },
                else => return err,
            };
            try self.sendStageBatchToSubscriber(arena, subscriber, producer_stage, generation, plan);
            subscriber.from_stage_batch = generation;
        }
    }

    /// Send one archived stage batch as `STAGE_BATCH_START … STAGE_BATCH_END`. The archive is hash-ordered; a
    /// live stage batch is observation-ordered. Both carry the same 64-byte entry, and neither promises a write
    /// order to the consumer.
    fn sendStageBatchToSubscriber(self: *RootRuntime, arena: std.mem.Allocator, subscriber: *Subscriber, producer_stage: u16, generation: u64, plan: batch_mod.Plan) !void {
        var start_bytes: [wire.prefix_size + wire.stage_batch_start_size]u8 = undefined;
        (wire.StageBatchStart{
            .stage = producer_stage,
            .generation = generation,
            .parent = if (generation > 0) generation - 1 else 0,
            .started_ns = 0,
        }).write(&start_bytes);
        try writeAll(self.io, subscriber.stream, &start_bytes);

        var added: u64 = 0;
        var changed: u64 = 0;
        var deleted: u64 = 0;
        for (plan.entries, plan.names) |entry, name| {
            if (!subscriber.filter.matches(name)) continue;
            const frame = try arena.alloc(u8, wire.prefix_size + format.entry_size + name.len);
            wire.writeChangeEntryAs(frame, .stage_change_entry, entry, name);
            try writeAll(self.io, subscriber.stream, frame);
            switch (batch_mod.kindOf(entry) orelse continue) {
                .added => added += 1,
                .changed => changed += 1,
                .deleted => deleted += 1,
            }
        }

        var end_bytes: [wire.prefix_size + wire.stage_batch_end_size]u8 = undefined;
        (wire.StageBatchEnd{
            .stage = producer_stage,
            .generation = generation,
            .added = added,
            .changed = changed,
            .deleted = deleted,
        }).write(&end_bytes);
        try writeAll(self.io, subscriber.stream, &end_bytes);
    }

    /// Forget subscribers whose socket failed. **The connection's own task owns the memory and closes the
    /// stream**; this only takes the subscriber out of the list and stops counting it, so a failed write can
    /// never free a pointer the connection task is still using.
    fn dropDeadLocked(self: *RootRuntime) void {
        var index: usize = 0;
        while (index < self.subscribers.items.len) {
            const subscriber = self.subscribers.items[index];
            if (subscriber.alive) {
                index += 1;
                continue;
            }
            _ = self.subscribers.orderedRemove(index);
            // The connection task may free this subscriber as soon as it returns; an app batch that still names
            // it as its owner must not keep a pointer to that memory.
            self.dropAppBatchesLocked(subscriber);
            if (subscriber.registered) {
                subscriber.registered = false;
                self.machine.unsubscribe(nowMs(self.io));
            }
        }
    }

    // ---------------------------------------------------------------- connections

    /// The root's scheduler task: sleep, check, repeat. It ends when `stopping` is set, which is what lets
    /// `deinit` wait for it without cancelling a blocked `accept` (see `deinit`).
    fn scheduleLoop(self: *RootRuntime) void {
        while (self.scheduleStep()) {}
    }

    /// One turn of the scheduler: sleep this root's tick, notice a stop, run one `tick`. `false` ends the loop —
    /// a cancelled sleep and a stopping root both mean "there is no next turn".
    ///
    /// The sleep duration is read **inside** the loop, not captured before it: a `root set <id> tick` therefore
    /// applies to the next wake with no task restart, and a root can be tuned without losing its watcher or its
    /// subscribers.
    fn scheduleStep(self: *RootRuntime) bool {
        self.io.sleep(.fromMilliseconds(@intCast(self.schedulerTickMs())), .real) catch return false; // only `Canceled`
        if (self.stopping.load(.acquire)) return false;
        self.tick(nowMs(self.io));
        return true;
    }

    /// Accept forever. The listener belongs to the root; a connection gets its own task so that one slow
    /// client cannot stop the next one from being greeted.
    fn acceptLoop(self: *RootRuntime) void {
        const io = self.io;
        const listener = if (self.server) |*value| value else return;
        while (true) {
            const stream = listener.accept(io) catch return;
            if (self.stopping.load(.acquire)) {
                stream.close(io);
                return;
            }
            self.connections.concurrent(io, connectionTask, .{ self, stream }) catch {
                server.refuse(io, stream, .protocol, "the daemon cannot start a connection task", .{});
                stream.close(io);
            };
        }
    }

    fn connectionTask(self: *RootRuntime, stream: std.Io.net.Stream) void {
        const io = self.io;
        const subscriber = self.allocator.create(Subscriber) catch {
            stream.close(io);
            return;
        };
        // `registered = false` is explicit: the default is the listener shape the tests construct, while this
        // connection becomes a subscriber only when its `SUBSCRIBE` is accepted.
        subscriber.* = .{ .stream = stream, .from_batch = 0, .registered = false };
        defer {
            self.unregister(subscriber);
            subscriber.deinitFilter(self.allocator);
            stream.close(io); // the connection's task owns the stream
            self.allocator.destroy(subscriber);
        }
        self.serveConnection(stream, subscriber) catch {};
    }

    /// Read the client's `SUBSCRIBE` frame after the greeting and decode it, including the extended
    /// filter payload (`FORMAT.socket.md` § SUBSCRIBE filter patterns).
    ///
    /// `CLIENT_INFO` is accepted here, **before** the subscription, because that is where a client sends it: the
    /// identity is then known before the replay, which is the part that can take a while. The read loop accepts it
    /// afterwards as well, so a client that sends it late is recorded rather than punished.
    ///
    /// A payload the protocol cannot read is answered with the protocol's normal `ERROR` (`protocol`,
    /// code 1) and `null` is returned. The decoder is `filter.zig`'s, the same one `server.zig` calls,
    /// so the two socket paths cannot disagree about the layout or about what is malformed. The
    /// `from_batch`/window checks stay with the caller, which knows this root's archive.
    fn readSubscribe(
        self: *RootRuntime,
        io: std.Io,
        stream: std.Io.net.Stream,
        reader: *std.Io.Reader,
        subscriber: *Subscriber,
        arena: std.mem.Allocator,
    ) !?filter_mod.Subscribe {
        while (true) {
            const prefix = (try readPrefix(io, stream, reader)) orelse return null;
            // A `QUERY` replaces `SUBSCRIBE` on its own connection (`FORMAT.socket.md` § QUERIES): it answers from the
            // trio on disk and the connection ends. It deliberately does **not** wake a sleeping root — the answer is
            // the last published generation, exactly what the CLI would print; a client that needs the tree as it is
            // now subscribes (which wakes it) or asks for a control `wake` first.
            if (prefix.kind == .query) {
                const payload = try reader.take(prefix.length);
                const request = wire.Query.read(payload) catch {
                    server.refuse(io, stream, .protocol, "malformed QUERY", .{});
                    return null;
                };
                server.serveQuery(io, arena, stream, self.root_path, request, @intCast(@max(nowMs(io), 0))) catch {};
                return null;
            }
            if (prefix.kind == .client_info) {
                const payload = try reader.take(prefix.length);
                const info = wire.ClientInfo.read(payload) catch {
                    server.refuse(io, stream, .protocol, "malformed CLIENT_INFO", .{});
                    return null;
                };
                // The connection is already visible to `root status`, so the write goes under the root's lock.
                self.lock();
                self.adoptClientInfoLocked(subscriber, info);
                self.unlock();
                continue;
            }
            if (prefix.kind != .subscribe and prefix.kind != .subscribe_v2 and prefix.kind != .subscribe_v3) {
                server.refuse(io, stream, .protocol, "expected SUBSCRIBE, SUBSCRIBE_V2 or SUBSCRIBE_V3", .{});
                return null;
            }
            const payload = try reader.take(prefix.length);
            return (if (prefix.kind == .subscribe_v3)
                filter_mod.decodeSubscribeV3(self.allocator, payload)
            else if (prefix.kind == .subscribe_v2)
                filter_mod.decodeSubscribeV2(self.allocator, payload)
            else
                filter_mod.decodeSubscribe(self.allocator, payload)) catch |err| switch (err) {
                error.TooShort => {
                    server.refuse(io, stream, .protocol, "SUBSCRIBE payload too short", .{});
                    return null;
                },
                error.Malformed => {
                    server.refuse(io, stream, .protocol, "malformed SUBSCRIBE filter section", .{});
                    return null;
                },
                error.ReservedFlags => {
                    server.refuse(io, stream, .protocol, "unknown SUBSCRIBE_V2 flag", .{});
                    return null;
                },
                else => return err,
            };
        }
    }

    /// Greet, subscribe, replay, and stay: the consumer-facing half of the daemon.
    fn serveConnection(self: *RootRuntime, stream: std.Io.net.Stream, subscriber: *Subscriber) !void {
        const io = self.io;
        // N3 (§ 4C): the consumer socket is not "anyone who can reach it". A peer whose uid/gid is not this
        // daemon's is answered with the protocol's normal `ERROR` and the connection ends; a platform that cannot
        // report peer credentials answers `unavailable`, and the `0600` socket mode is the control there.
        //
        // One kernel query answers both questions — may this peer be served, and who is it — so `root status` can
        // name the peer without a second syscall (and without a second answer).
        const peer = socket_security.kernelPeer(stream);
        switch (socket_security.classify(peer)) {
            .same_user, .unavailable => {},
            .other_user => {
                server.refuse(io, stream, .protocol, "{s}", .{socket_security.refusal_detail});
                return;
            },
        }

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var read_buffer: [8192]u8 = undefined;
        var reader = std.Io.net.Stream.Reader.init(stream, io, &read_buffer);

        // **The greeting is the one exchange that must not hold the root's lock.** The peer may take arbitrarily long
        // to answer, and a client that connects and then never speaks would otherwise hold the lock forever: the
        // root's scheduler, its passes and every housekeeping call would wait behind one silent socket (observed as
        // `roots list` reporting the root as busy for as long as the client stayed quiet). So the connection is
        // registered under a short lock, the greeting is written without it, and the blocking reads run without it;
        // the subscribe phase below takes the lock again for everything that touches shared state.
        var hello_bytes: [wire.prefix_size + wire.hello_size]u8 = undefined;
        const ours = blk: {
            self.lock();
            defer self.unlock();
            // Adopted before the greeting: a client that connects and never speaks is exactly the case `root status`
            // has to name, so the connection is on the list first and becomes a *listener* when its `SUBSCRIBE` lands.
            self.registerConnectionLocked(subscriber, nowMs(io), peer);
            const greeting = wire.Hello{
                .protocol = wire.protocol,
                .entry_size = @intCast(format.entry_size),
                .hash_algorithm = 0,
                .role = .server,
                .capabilities = 0,
                .generation = self.machine.head_batch,
                .max_frame_bytes = wire.max_frame,
            };
            greeting.write(&hello_bytes);
            break :blk greeting;
        };
        // Simultaneous greeting: both sides send HELLO without waiting for the other (FORMAT.socket.md).
        try writeAll(io, stream, &hello_bytes);

        const hello_prefix = (try readPrefix(io, stream, &reader.interface)) orelse return;
        if (hello_prefix.kind != .hello or hello_prefix.length != wire.hello_size) {
            server.refuse(io, stream, .protocol, "expected a 24-byte HELLO greeting", .{});
            return;
        }
        const theirs = wire.Hello.read(try reader.interface.take(hello_prefix.length)) catch {
            server.refuse(io, stream, .protocol, "malformed HELLO payload", .{});
            return;
        };
        const verdict = wire.checkHello(ours, theirs);
        if (verdict != .ok) {
            server.refuse(io, stream, .protocol, "{s}", .{server.helloVerdictWord(verdict)});
            return;
        }

        const decoded = (try self.readSubscribe(io, stream, &reader.interface, subscriber, arena)) orelse return;

        // Shared state from here on, under the lock: adopting the subscription, the archive checks, the `off` scan,
        // the registration every broadcast walks and the replay.
        self.lock();
        var locked = true;
        defer if (locked) self.unlock();
        // Adopt the filter before the archive checks: every early return below still runs the
        // connection task's defer, which is what frees it (`Subscriber.deinitFilter`). The storage is
        // allocated from the daemon allocator rather than this connection's arena on purpose — the
        // arena dies before `unregister` takes the subscriber out of the broadcast list.
        subscriber.filter = decoded.filter;
        subscriber.filter_storage = decoded.storage;
        subscriber.stage = decoded.stage;
        subscriber.builder = decoded.builder;
        subscriber.from_stage_batch = decoded.from_stage_batch;
        const from_batch = decoded.from_batch;

        const window = try server.openBatchWindow(io, self.record.root);
        defer if (window.dir) |dir| dir.close(io);
        if (from_batch > window.last) {
            server.refuse(io, stream, .protocol, "from_batch {d} is newer than the newest batch {d}", .{ from_batch, window.last });
            return;
        }
        // A staged subscriber cannot claim a generation its stage has not been released: reconnecting at LATEST
        // must not jump over a build stage that has not run (`FORMAT.socket.md` § BUILD_STAGES).
        const released = self.releasedThroughLocked(decoded.stage);
        if (from_batch > released) {
            server.refuse(io, stream, .protocol, "from_batch {d} is newer than the release {d} for stage {d}", .{ from_batch, released, decoded.stage });
            return;
        }
        if (window.first) |first| {
            if (from_batch + 1 < first) {
                server.refuse(io, stream, .batch_too_old, "batches start at {d}, so from_batch {d} cannot be replayed", .{ first, from_batch });
                return;
            }
        }

        // `off` means never *watch*, not never *serve*: one scan here, so the replay describes the tree as it
        // is now, and then nothing else runs until a mode change or a subscriber on a watching mode.
        if (self.machine.mode == .off) _ = self.runPassLocked(nowMs(io), .scan);

        subscriber.from_batch = from_batch;
        // A builder joining at `from_batch` does not claim work it has never seen; the replay below gives it the
        // batches its stage is already allowed to see, and `done_through` starts exactly at that join point.
        subscriber.done_through = from_batch;
        subscriber.last_frame_ms.store(nowMs(io), .monotonic);
        _ = subscriber.frames.fetchAdd(1, .monotonic);
        try self.subscribers.append(self.allocator, subscriber);
        subscriber.registered = true;

        // A client is a reason to watch: this is the transition the `STATE` frame exists to announce.
        _ = self.machine.subscribe(nowMs(io));
        // Armed here as well as in the wake pass, so a change that lands in the few milliseconds between this
        // subscribe and the scan is an event rather than a gap.
        self.syncWatcherLocked();
        self.broadcastState(); // "immediately after HELLO, so a fresh client knows what it joined"
        try self.replayLocked(arena, subscriber, from_batch);
        try self.replayStageBatchesLocked(arena, subscriber);
        if (self.machine.phase == .waking) {
            // The wake scan runs on the scheduler, not here: the client has already been told it is coming.
            self.log("subscribed: waking", .{});
        }

        locked = false;
        self.unlock();

        self.readLoop(stream, &reader, subscriber);
    }

    /// Read command frames from a subscriber until it leaves. `PING` is answered; anything else ends the
    /// connection, because a second `SUBSCRIBE` on a live connection is a client bug rather than a command.
    fn readLoop(self: *RootRuntime, stream: std.Io.net.Stream, reader: *std.Io.net.Stream.Reader, subscriber: *Subscriber) void {
        const io = self.io;
        while (true) {
            const prefix = reader.interface.takeArray(wire.prefix_size) catch break;
            const frame = wire.readPrefix(prefix) catch break;
            const payload = reader.interface.take(frame.length) catch break;
            // Any frame proves the client is still there. The age of the last one is what `root status` reports, and
            // it is how a quiet listener is told from a connection whose peer is gone but not yet noticed.
            subscriber.last_frame_ms.store(nowMs(io), .monotonic);
            _ = subscriber.frames.fetchAdd(1, .monotonic);
            switch (frame.kind) {
                .ping => {
                    if (payload.len != 0) break;
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    server.writeFrame(io, stream, .pong, &.{}) catch {
                        subscriber.alive = false;
                        self.dropDeadLocked();
                        self.unlock();
                        break;
                    };
                    self.unlock();
                },
                .pong => {},
                .client_info => {
                    // Sent late (the usual place is before `SUBSCRIBE`, in the handshake): record it, but only the
                    // first one, so the label keeps describing the connection that was attached.
                    const info = wire.ClientInfo.read(payload) catch {
                        server.refuse(io, stream, .protocol, "malformed CLIENT_INFO", .{});
                        break;
                    };
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    self.adoptClientInfoLocked(subscriber, info);
                    self.unlock();
                },
                .build_started => {
                    const started = wire.BuildStarted.read(payload) catch {
                        server.refuse(io, stream, .protocol, "malformed BUILD_STARTED", .{});
                        break;
                    };
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    const released = self.releasedThroughLocked(subscriber.stage);
                    if (started.generation > released) {
                        server.refuse(io, stream, .protocol, "BUILD_STARTED generation {d} is newer than the release {d} for stage {d}", .{ started.generation, released, subscriber.stage });
                        self.unlock();
                        break;
                    }
                    subscriber.started_generation = started.generation;
                    subscriber.started_ms = nowMs(self.io);
                    self.log("build: stage {d} started at generation {d}", .{ subscriber.stage, started.generation });
                    self.unlock();
                },
                .build_done => {
                    const done = wire.BuildDone.read(payload) catch {
                        server.refuse(io, stream, .protocol, "malformed BUILD_DONE", .{});
                        break;
                    };
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    const released = self.releasedThroughLocked(subscriber.stage);
                    if (done.generation > released) {
                        server.refuse(io, stream, .protocol, "BUILD_DONE generation {d} is newer than the release {d} for stage {d}", .{ done.generation, released, subscriber.stage });
                        self.unlock();
                        break;
                    }
                    if (done.generation > subscriber.done_through) subscriber.done_through = done.generation;
                    subscriber.started_ms = 0;
                    subscriber.work_since_ms = if (subscriber.done_through < self.releasedThroughLocked(subscriber.stage)) nowMs(self.io) else 0;
                    self.log("build: stage {d} done through generation {d} ({s})", .{ subscriber.stage, subscriber.done_through, @tagName(done.status) });
                    // A builder that is not this root's client may still be the last one holding a stage; pumping
                    // here is what turns one acknowledgement into the next stage's batches. The pump's frames are
                    // temporary, so they get their own arena rather than the daemon's long-lived one.
                    var pump_arena_state = std.heap.ArenaAllocator.init(self.allocator);
                    defer pump_arena_state.deinit();
                    self.pumpStagesLocked(pump_arena_state.allocator());
                    self.maybeScanStageAfterAckLocked(pump_arena_state.allocator(), subscriber.stage);
                    self.unlock();
                },
                .app_batch_start => {
                    const started = wire.AppBatchStart.read(payload) catch {
                        server.refuse(io, stream, .protocol, "malformed APP_BATCH_START", .{});
                        break;
                    };
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    self.startAppBatchLocked(subscriber, started, nowMs(self.io)) catch {
                        self.unlock();
                        break;
                    };
                    self.unlock();
                },
                .app_batch_file => {
                    const file = wire.AppBatchFile.read(payload) catch {
                        server.refuse(io, stream, .protocol, "malformed APP_BATCH_FILE", .{});
                        break;
                    };
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    self.appendAppFileLocked(subscriber, file, nowMs(self.io)) catch {
                        self.unlock();
                        break;
                    };
                    self.unlock();
                },
                .app_batch_end => {
                    const end = wire.AppBatchEnd.read(payload) catch {
                        server.refuse(io, stream, .protocol, "malformed APP_BATCH_END", .{});
                        break;
                    };
                    self.lock();
                    if (!subscriber.alive) {
                        self.unlock();
                        break;
                    }
                    // The ingest reads and hashes files and may stream a stage batch, so its frames and names get
                    // their own arena rather than the daemon's long-lived one.
                    var app_arena_state = std.heap.ArenaAllocator.init(self.allocator);
                    defer app_arena_state.deinit();
                    const finished = self.finishAppBatchLocked(app_arena_state.allocator(), subscriber, end, nowMs(self.io));
                    self.unlock();
                    finished catch break;
                },
                else => break,
            }
        }
    }

    /// Record one accepted connection, before the greeting and the `SUBSCRIBE`. The lock is held; `peer` is the one
    /// kernel query `serveConnection` already made to decide whether to serve this socket at all.
    ///
    /// A failure to grow the diagnostic list is reported in `last_error` and **does not refuse the connection**: a
    /// client's subscription must never fail because a status field could not be recorded.
    fn registerConnectionLocked(self: *RootRuntime, subscriber: *Subscriber, now_ms: i64, peer: ?socket_security.Peer) void {
        subscriber.connected_ms = now_ms;
        if (peer) |values| {
            subscriber.peer = .{
                .uid = values.uid,
                .gid = values.gid,
                .pid = if (values.pid == 0) -1 else @intCast(values.pid),
            };
        }
        self.attached.append(self.allocator, subscriber) catch {
            self.setError("cannot record a connection for `root status`");
        };
    }

    /// Record what a client calls itself (`CLIENT_INFO`). The lock is held.
    ///
    /// The **first** frame wins: the identity is a label shown in `root status`, and a later one would only make the
    /// label describe something other than what was attached when it mattered. The bytes are copied into the
    /// subscriber's fixed buffers, so the frame's payload (and the connection's arena) can die immediately.
    fn adoptClientInfoLocked(self: *RootRuntime, subscriber: *Subscriber, info: wire.ClientInfo) void {
        if (subscriber.identity.name_len != 0) return;
        const name_len: u8 = @intCast(@min(info.name.len, wire.client_info_max_name));
        const version_len: u8 = @intCast(@min(info.version.len, wire.client_info_max_version));
        @memcpy(subscriber.identity.name[0..name_len], info.name[0..name_len]);
        @memcpy(subscriber.identity.version[0..version_len], info.version[0..version_len]);
        subscriber.identity.name_len = name_len;
        subscriber.identity.version_len = version_len;
        subscriber.identity.pid = info.pid;
        self.log("client: {s} {s} (pid {d})", .{ info.name, info.version, info.pid });
    }

    fn unregister(self: *RootRuntime, subscriber: *Subscriber) void {
        self.lock();
        defer self.unlock();
        // The connection is gone whether or not it ever subscribed, so the record `root status` reads goes first.
        for (self.attached.items, 0..) |candidate, index| {
            if (candidate == subscriber) {
                _ = self.attached.orderedRemove(index);
                break;
            }
        }
        if (!subscriber.registered) return; // never subscribed, or already taken out by a failed write
        subscriber.registered = false;
        subscriber.alive = false;
        for (self.subscribers.items, 0..) |candidate, index| {
            if (candidate == subscriber) {
                _ = self.subscribers.orderedRemove(index);
                break;
            }
        }
        // A compiler that left must not leave buffered file names behind.
        self.dropAppBatchesLocked(subscriber);
        self.machine.unsubscribe(nowMs(self.io));
        // A builder that leaves is no longer a barrier: the stage after it may run. Pump before the early return
        // for an `off` root, because the socket and its subscribers still exist there.
        var pump_arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer pump_arena_state.deinit();
        self.pumpStagesLocked(pump_arena_state.allocator());
        self.scanStagesWithoutBuildersLocked(pump_arena_state.allocator());
        if (self.machine.mode == .off) return;
        self.broadcastState();
        self.log("unsubscribed: {d} client(s) left", .{self.machine.clients});
    }

    // ---------------------------------------------------------------- small helpers

    fn lock(self: *RootRuntime) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *RootRuntime) void {
        self.mutex.unlock(self.io);
    }

    fn setError(self: *RootRuntime, message: []const u8) void {
        self.last_error = self.arena.dupe(u8, message) catch self.last_error;
    }

    /// Append one line to `<base>/logs/<id>.log`. Best effort: a log that cannot be written must never be the
    /// reason a root stops being served.
    fn log(self: *RootRuntime, comptime format_text: []const u8, args: anytype) void {
        const file = self.log_file orelse return;
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("[{d}] ", .{nowMs(self.io)}) catch return;
        writer.print(format_text, args) catch return;
        writer.writeAll("\n") catch return;
        file.writeStreamingAll(self.io, writer.buffered()) catch {};
    }
};

/// The bytes one published generation's batch wrote: its `files.meta`, `files.txt` and `files.json`.
///
/// `0` when the pass wrote no batch (an empty diff does not advance the sequence) and on any stat failure: a
/// measurement must never turn a successful pass into a failed one, so a batch that cannot be measured is
/// reported as unmeasured rather than guessed.
fn batchBytes(io: std.Io, root: []const u8, generation: u64) u64 {
    var meta_dir = openMetaDir(io, root, std.heap.page_allocator) catch return 0;
    defer meta_dir.close(io);
    var batches = meta_dir.openDir(io, "batches", .{}) catch return 0;
    defer batches.close(io);
    var name_buffer: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buffer, "{x:0>8}", .{generation}) catch return 0;
    var dir = batches.openDir(io, name, .{}) catch return 0;
    defer dir.close(io);
    var total: u64 = 0;
    for ([_][]const u8{ format.meta_file, format.txt_file, format.json_file }) |file_name| {
        const stat = dir.statFile(io, file_name, .{}) catch continue;
        total += stat.size;
    }
    return total;
}

/// Open `<root>/.fs-meta` for rotation. A root with no trio yet is not an error here: there is nothing to
/// rotate, and the next pass creates it.
fn openMetaDir(io: std.Io, root: []const u8, allocator: std.mem.Allocator) !std.Io.Dir {
    _ = allocator;
    var root_dir = if (std.fs.path.isAbsolute(root))
        try std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true })
    else
        try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer root_dir.close(io);
    return (try safe_dir.openExistingDirectory(io, root_dir, format.directory_name, .{ .iterate = true })) orelse error.FileNotFound;
}

/// Whether an event's path is one the daemon must not react to.
///
/// `.fs-meta` is our own output: feeding a pass's writes back into the watcher would make the daemon publish
/// itself forever. `.git` is not part of what a trio describes (`FORMAT.md` § 16), so a ref update is not a
/// reason to scan. The check is per path *segment*, because nightwatch delivers absolute paths and a directory
/// named `a.git` is a directory like any other.
/// A path segment an app batch may not name: the daemon's own metadata and git's store are host state, never
/// build output. The name-shape check is `format.nameValid`; this is the extra reserved-name rule.
fn appPathReserved(path: []const u8) bool {
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".git") or std.mem.eql(u8, segment, ".fs-meta")) return true;
    }
    return false;
}

fn isIgnoredPath(path: []const u8) bool {
    var segments = std.mem.tokenizeAny(u8, path, "/\\");
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, format.directory_name)) return true;
        if (std.mem.eql(u8, segment, ".git")) return true;
    }
    return false;
}

/// Whether the event's last path segment is `.git` itself. Such an event is a directory (or gitfile) appearing,
/// which can make the directory a boundary; an event one level deeper is git's own state and stays ignored.
fn isGitEntry(path: []const u8) bool {
    var segments = std.mem.tokenizeAny(u8, std.mem.trimEnd(u8, path, "/\\"), "/\\");
    var last: []const u8 = "";
    while (segments.next()) |segment| last = segment;
    return std.mem.eql(u8, last, ".git");
}

/// Wake a task blocked in `accept` by connecting to the root's own socket once.
///
/// This exists because closing a listening socket under a blocked `accept` is not a portable way to stop an
/// accept loop: on Windows Zig's `netAccept` treats the resulting cancelled status as `unreachable`, and the
/// process aborts. A throwaway connection completes the accept normally, the loop sees `stopping` and returns,
/// and only then is the listener closed. A connect that fails is harmless: the loop is then already gone.
fn wakeAcceptor(io: std.Io, socket_path: []const u8) void {
    const address = std.Io.net.UnixAddress.init(socket_path) catch return;
    const stream = address.connect(io) catch return;
    stream.close(io);
}

/// Write bytes to a stream and flush. Each call owns its writer buffer, the same shape `server.zig` uses, so a
/// frame is flushed before the next task can touch the socket.
pub fn writeAll(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.net.Stream.Writer.init(stream, io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

/// Read a frame prefix, or `null` when the peer closed cleanly before starting one.
fn readPrefix(io: std.Io, stream: std.Io.net.Stream, reader: *std.Io.Reader) !?wire.Frame {
    const prefix = reader.takeArray(wire.prefix_size) catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    };
    return wire.readPrefix(prefix) catch |err| {
        server.refuse(io, stream, .protocol, "{s}", .{@errorName(err)});
        return null;
    };
}

pub fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, 1_000_000));
}

/// The pass timestamp as RFC3339 UTC, from the scheduler's clock rather than a fresh read, so the batch and
/// the log agree about when the pass ran.
pub fn rfc3339Utc(now_ms: i64, buffer: *[32]u8) []const u8 {
    const seconds: u64 = if (now_ms < 0) 0 else @intCast(@divTrunc(now_ms, 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch "1970-01-01T00:00:00Z";
}

// --------------------------------------------------------------------------------------------- tests

const testing = std.testing;

test "the safety net waits for silence, measured from the later of the last event and the last pass" {
    // Nothing has ever happened: the net is due only after a full interval.
    try testing.expect(!safetyPassDue(1_000, 0, 0, 60_000));
    try testing.expect(safetyPassDue(60_000, 0, 0, 60_000));

    // An event resets the clock: a root receiving events never gets a safety pass, however long it has been up.
    try testing.expect(!safetyPassDue(120_000, 119_000, 5_000, 60_000));
    // A pass resets it too, so the net cannot double up on a root that is already being scanned.
    try testing.expect(!safetyPassDue(120_000, 1_000, 119_000, 60_000));
    // Exactly at the interval counts as due: the rule is `>=`, so a root is never left indefinitely.
    try testing.expect(safetyPassDue(180_000, 120_000, 120_000, 60_000));
    // A zero interval would make it due every tick; nothing configures that, and the test says what the formula
    // would do rather than hiding it.
    try testing.expect(safetyPassDue(10, 0, 0, 0));
}

test "a pass kind maps to the wire's reason table without inventing a value" {
    // `FORMAT.socket.md` defines reasons 0..4. A safety pass is not an event, but it is the watcher's own failure
    // path, so it reports `watcher` and is told apart by the counter instead of by a new number a consumer would
    // have to learn.
    try testing.expectEqual(state.Reason.watcher, PassKind.event.reason(.none));
    try testing.expectEqual(state.Reason.watcher, PassKind.safety.reason(.client));
    try testing.expectEqual(state.Reason.client, PassKind.wake.reason(.client));
    try testing.expectEqual(state.Reason.none, PassKind.scan.reason(.control));
}

test "a root's scheduler wakes on its own tick, not one global constant" {
    const io = testing.io;
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);

    // A record that never heard of `tick_ms` reads the documented default, not 0 and not the retired 100.
    try testing.expectEqual(registry.default_tick_ms, runtime.record.tick_ms);
    try testing.expectEqual(@as(u64, 50), runtime.schedulerTickMs());

    // A smaller tick really is what one turn of the loop sleeps. The bound is wide (a 5 ms sleep must finish well
    // under the retired 100 ms constant), because this asserts the *source* of the duration, not a stopwatch.
    runtime.record.tick_ms = 5;
    try testing.expectEqual(@as(u64, 5), runtime.schedulerTickMs());
    const started_ns = std.Io.Clock.real.now(io).nanoseconds;
    try testing.expect(runtime.scheduleStep());
    const elapsed_ms = @divTrunc(std.Io.Clock.real.now(io).nanoseconds - started_ns, std.time.ns_per_ms);
    try testing.expect(elapsed_ms >= 4);
    try testing.expect(elapsed_ms < 90);

    // Out of range is clamped here, so a record built in code can never spin at 0 ms or sleep for an hour.
    runtime.record.tick_ms = 0;
    try testing.expectEqual(registry.min_tick_ms, runtime.schedulerTickMs());
    runtime.record.tick_ms = 3_600_000;
    try testing.expectEqual(registry.max_tick_ms, runtime.schedulerTickMs());
}

// ---------------------------------------------------------------- SUBSCRIBE filter on the daemon socket
//
// `FORMAT.socket.md` § SUBSCRIBE filter patterns: the daemon now accepts the extended payload and applies
// the filter server-side. These tests drive the daemon's own reader and the two send paths (`replayLocked`
// for the archive, `broadcastBatchLocked` for live delivery) over a real socket pair, so a name that is
// filtered here is a frame that is genuinely absent from the wire, not a filtered list.

/// One socket pair as a consumer would see it: `client` is the consumer's end, `server_side` what the
/// daemon reads from and writes to. The path is arena-owned and removed on `closeTestPair`.
const TestSocketPair = struct {
    listener: std.Io.net.Server,
    client: std.Io.net.Stream,
    server_side: std.Io.net.Stream,
    path: []const u8,
};

fn connectTestPair(io: std.Io, arena: std.mem.Allocator, tmp_sub_path: []const u8) !TestSocketPair {
    // An AF_UNIX address must be absolute, and the test's temporary directory is relative to the build
    // root. Resolve it through the file system rather than joining by hand (`std.fs.path.resolve` does not
    // prepend the current directory in Zig 0.17).
    const relative = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", tmp_sub_path });
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, arena);
    const path = try std.fs.path.join(arena, &.{ absolute, "socket" });

    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    errdefer listener.deinit(io);
    // Connect before accepting: the exchange fits in the kernel buffers, so one thread needs no peer yet.
    const client = try address.connect(io);
    errdefer client.close(io);
    const server_side = try listener.accept(io);
    return .{ .listener = listener, .client = client, .server_side = server_side, .path = path };
}

fn closeTestPair(pair: *TestSocketPair, io: std.Io) void {
    pair.client.close(io);
    pair.server_side.close(io);
    pair.listener.deinit(io);
    std.Io.Dir.deleteFileAbsolute(io, pair.path) catch {};
}

/// Build a `SUBSCRIBE_V2` payload into `buffer` (`FORMAT.socket.md` § BUILD_STAGES).
fn subscribeV2Payload(buffer: []u8, from_batch: u64, stage: u16, flags: u16, include: []const []const u8, exclude: []const []const u8) []u8 {
    var pos: usize = 12;
    std.mem.writeInt(u64, buffer[0..8], from_batch, .little);
    std.mem.writeInt(u16, buffer[8..10], stage, .little);
    std.mem.writeInt(u16, buffer[10..12], flags, .little);
    for ([_][]const []const u8{ include, exclude }) |patterns| {
        std.debug.assert(pos + 2 <= buffer.len);
        std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(patterns.len), .little);
        pos += 2;
        for (patterns) |pattern| {
            std.debug.assert(pos + 2 + pattern.len <= buffer.len);
            std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(pattern.len), .little);
            pos += 2;
            @memcpy(buffer[pos..][0..pattern.len], pattern);
            pos += pattern.len;
        }
    }
    return buffer[0..pos];
}

/// Build an extended `SUBSCRIBE` payload into `buffer` (`FORMAT.socket.md` § SUBSCRIBE filter patterns).
fn subscribePayload(buffer: []u8, from_batch: u64, include: []const []const u8, exclude: []const []const u8) []u8 {
    var pos: usize = 8;
    std.mem.writeInt(u64, buffer[0..8], from_batch, .little);
    for ([_][]const []const u8{ include, exclude }) |patterns| {
        std.debug.assert(pos + 2 <= buffer.len);
        std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(patterns.len), .little);
        pos += 2;
        for (patterns) |pattern| {
            std.debug.assert(pos + 2 + pattern.len <= buffer.len);
            std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(pattern.len), .little);
            pos += 2;
            @memcpy(buffer[pos..][0..pattern.len], pattern);
            pos += pattern.len;
        }
    }
    return buffer[0..pos];
}

/// A plan whose three entries vary by both extension and directory, so include/exclude decisions are
/// distinguishable from the order the archive happens to store them in.
fn testChangePlan(names: *[3][]const u8, entries: *[3]format.Entry) batch_mod.Plan {
    names.* = .{ "docs/readme.md", "src/main.zig", "docs/draft.md" };
    entries.* = .{
        testChangeEntry(names[0], batch_mod.CHANGE_ADDED),
        testChangeEntry(names[1], batch_mod.CHANGE_CHANGED),
        testChangeEntry(names[2], batch_mod.CHANGE_ADDED),
    };
    return .{ .entries = entries, .names = names };
}

fn testChangeEntry(name: []const u8, change: u32) format.Entry {
    var entry = std.mem.zeroes(format.Entry);
    entry.flags_word = format.flags.regular_file | format.flags.content_known | change;
    entry.size_bytes = name.len;
    entry.name_hash = format.wyhash(name);
    return entry;
}

/// A `RootRuntime` for the stream paths only: no scheduler, no watcher, no socket. `sendBatch` and
/// `replayLocked` touch the io, the archive path in `record.root`, and nothing else.
fn testStreamRuntime(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    root: []const u8,
    git_registry: *gitwatch.Registry,
) RootRuntime {
    return .{
        .io = io,
        .allocator = allocator,
        .arena = arena,
        .layout = .{ .base = ".", .config = "." },
        .record = .{
            .id = "test",
            .root = root,
            .mode = .off,
            .idle_timeout_ms = 0,
            .retention = .{},
            .on_remove = .keep,
            .socket = "",
            .served_by = "inproc",
            .created_at = "2026-01-01T00:00:00Z",
        },
        .root_path = root,
        .machine = state.Machine.init(.off, 0),
        .git_registry = git_registry,
        .pass_arena = std.heap.ArenaAllocator.init(allocator),
    };
}

/// One frame read from the consumer's end. The payload is borrowed from the reader's buffer, so a test
/// compares a name before reading the next frame.
const FrameData = struct { kind: wire.Kind, payload: []u8 };

fn readTestFrame(reader: *std.Io.Reader) !FrameData {
    const prefix = try reader.takeArray(wire.prefix_size);
    const frame = try wire.readPrefix(prefix);
    return .{ .kind = frame.kind, .payload = try reader.take(frame.length) };
}

/// A received batch, with the names copied out of the reader's recycled buffer.
const ReceivedBatch = struct {
    number: u64 = 0,
    names: [8][96]u8 = undefined,
    name_lens: [8]usize = undefined,
    count: usize = 0,
    added: u64 = 0,
    changed: u64 = 0,
    deleted: u64 = 0,

    fn name(self: *const ReceivedBatch, index: usize) []const u8 {
        return self.names[index][0..self.name_lens[index]];
    }

    fn has(self: *const ReceivedBatch, wanted: []const u8) bool {
        for (0..self.count) |index| {
            if (std.mem.eql(u8, self.name(index), wanted)) return true;
        }
        return false;
    }
};

/// Read `START_BATCH` … `END_BATCH`, copying every `CHANGE_ENTRY` name and the `END_BATCH` counts.
fn readTestBatch(reader: *std.Io.Reader) !ReceivedBatch {
    var batch = ReceivedBatch{};
    const start = try readTestFrame(reader);
    try testing.expectEqual(wire.Kind.start_batch, start.kind);
    batch.number = std.mem.readInt(u64, start.payload[0..8], .little);
    while (true) {
        const frame = try readTestFrame(reader);
        if (frame.kind == .end_batch) {
            batch.added = std.mem.readInt(u64, frame.payload[8..16], .little);
            batch.changed = std.mem.readInt(u64, frame.payload[16..24], .little);
            batch.deleted = std.mem.readInt(u64, frame.payload[24..32], .little);
            return batch;
        }
        try testing.expectEqual(wire.Kind.change_entry, frame.kind);
        const name_length: usize = std.mem.readInt(u32, frame.payload[40..44], .little);
        const name = frame.payload[format.entry_size..][0..name_length];
        try testing.expect(batch.count < batch.names.len);
        @memcpy(batch.names[batch.count][0..name.len], name);
        batch.name_lens[batch.count] = name.len;
        batch.count += 1;
    }
}

/// A throwaway subscriber for the decode-only tests: `readSubscribe` needs a connection to adopt a `CLIENT_INFO` into,
/// and these tests send a bare `SUBSCRIBE`, so nothing is copied into it.
fn bareSubscriber(stream: std.Io.net.Stream) Subscriber {
    return .{ .stream = stream, .from_batch = 0 };
}

/// Adopt a decoded `SUBSCRIBE` into a subscriber whose lifetime the test owns.
fn testSubscriber(stream: std.Io.net.Stream, decoded: filter_mod.Subscribe) Subscriber {
    return .{ .stream = stream, .from_batch = 0, .filter = decoded.filter, .filter_storage = decoded.storage };
}

test "the extended SUBSCRIBE filters the replay path and counts only sent entries" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fs-meta");
    var meta_dir = try tmp.dir.openDir(io, ".fs-meta", .{});
    defer meta_dir.close(io);

    var names: [3][]const u8 = undefined;
    var entries: [3]format.Entry = undefined;
    const plan = testChangePlan(&names, &entries);
    try batch_mod.write(allocator, io, meta_dir, plan, .{ .generation = 1, .parent = 0 });

    const relative = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, arena);
    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    // The replay ceiling is the root's head; the test writes generation 1 directly, so the machine must agree.
    runtime.machine.head_batch = 1;

    var pair = try connectTestPair(io, arena, &tmp.sub_path);
    defer closeTestPair(&pair, io);

    // The consumer asks for markdown only: `docs/readme.md` and `docs/draft.md`, not `src/main.zig`.
    var payload_buffer: [128]u8 = undefined;
    const payload = subscribePayload(&payload_buffer, 0, &.{"*.md"}, &.{});
    try server.writeFrame(io, pair.client, .subscribe, payload);

    var daemon_buffer: [512]u8 = undefined;
    var daemon_reader = std.Io.net.Stream.Reader.init(pair.server_side, io, &daemon_buffer);
    var decode_target = bareSubscriber(pair.server_side);
    const decoded = (try runtime.readSubscribe(io, pair.server_side, &daemon_reader.interface, &decode_target, arena)) orelse return error.TestUnexpectedResult;
    var subscriber = testSubscriber(pair.server_side, decoded);
    defer subscriber.deinitFilter(allocator);

    try runtime.replayLocked(arena, &subscriber, 0);
    try testing.expectEqual(@as(u64, 1), subscriber.from_batch);

    var consumer_buffer: [1024]u8 = undefined;
    var consumer = std.Io.net.Stream.Reader.init(pair.client, io, &consumer_buffer);
    const received = try readTestBatch(&consumer.interface);
    try testing.expectEqual(@as(u64, 1), received.number);
    try testing.expectEqual(@as(usize, 2), received.count);
    try testing.expect(received.has("docs/readme.md"));
    try testing.expect(received.has("docs/draft.md"));
    try testing.expect(!received.has("src/main.zig"));
    // The counts are the filtered set's, not the plan's: 2 added (the `changed` entry was filtered out).
    try testing.expectEqual(@as(u64, 2), received.added);
    try testing.expectEqual(@as(u64, 0), received.changed);
    try testing.expectEqual(@as(u64, 0), received.deleted);
}

test "exclude wins over include on the live broadcast path" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var names: [3][]const u8 = undefined;
    var entries: [3]format.Entry = undefined;
    const plan = testChangePlan(&names, &entries);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    // No archive is needed on this path; `broadcastBatchLocked` takes the plan the pass just published.
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pair = try connectTestPair(io, arena, &tmp.sub_path);
    defer closeTestPair(&pair, io);

    // `docs/draft.md` matches the include but not the exclude; exclude wins, so it must not be sent.
    var payload_buffer: [128]u8 = undefined;
    const payload = subscribePayload(&payload_buffer, 0, &.{"*.md"}, &.{"draft*"});
    try server.writeFrame(io, pair.client, .subscribe, payload);

    var daemon_buffer: [512]u8 = undefined;
    var daemon_reader = std.Io.net.Stream.Reader.init(pair.server_side, io, &daemon_buffer);
    var decode_target = bareSubscriber(pair.server_side);
    const decoded = (try runtime.readSubscribe(io, pair.server_side, &daemon_reader.interface, &decode_target, arena)) orelse return error.TestUnexpectedResult;
    var subscriber = testSubscriber(pair.server_side, decoded);
    defer subscriber.deinitFilter(allocator);

    try runtime.subscribers.append(allocator, &subscriber);
    defer runtime.subscribers.deinit(allocator);
    runtime.broadcastBatchLocked(arena, 5, plan);
    try testing.expectEqual(@as(u64, 5), subscriber.from_batch);
    try testing.expect(subscriber.alive);

    var consumer_buffer: [1024]u8 = undefined;
    var consumer = std.Io.net.Stream.Reader.init(pair.client, io, &consumer_buffer);
    const received = try readTestBatch(&consumer.interface);
    try testing.expectEqual(@as(u64, 5), received.number);
    try testing.expectEqual(@as(usize, 1), received.count);
    try testing.expect(received.has("docs/readme.md"));
    try testing.expect(!received.has("docs/draft.md"));
    try testing.expect(!received.has("src/main.zig"));
    try testing.expectEqual(@as(u64, 1), received.added);
    try testing.expectEqual(@as(u64, 0), received.changed);
    try testing.expectEqual(@as(u64, 0), received.deleted);
}

test "the 8-byte SUBSCRIBE still means pass-all, unchanged" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var names: [3][]const u8 = undefined;
    var entries: [3]format.Entry = undefined;
    const plan = testChangePlan(&names, &entries);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pair = try connectTestPair(io, arena, &tmp.sub_path);
    defer closeTestPair(&pair, io);

    // The original form: exactly eight bytes, the last batch applied.
    var payload: [8]u8 = undefined;
    std.mem.writeInt(u64, &payload, 0, .little);
    try server.writeFrame(io, pair.client, .subscribe, &payload);

    var daemon_buffer: [512]u8 = undefined;
    var daemon_reader = std.Io.net.Stream.Reader.init(pair.server_side, io, &daemon_buffer);
    var decode_target = bareSubscriber(pair.server_side);
    const decoded = (try runtime.readSubscribe(io, pair.server_side, &daemon_reader.interface, &decode_target, arena)) orelse return error.TestUnexpectedResult;
    try testing.expect(decoded.filter.isPassAll());
    try testing.expectEqual(@as(u64, 0), decoded.from_batch);
    var subscriber = testSubscriber(pair.server_side, decoded);
    defer subscriber.deinitFilter(allocator);

    try runtime.sendBatch(arena, &subscriber, 3, plan);

    var consumer_buffer: [1024]u8 = undefined;
    var consumer = std.Io.net.Stream.Reader.init(pair.client, io, &consumer_buffer);
    const received = try readTestBatch(&consumer.interface);
    try testing.expectEqual(@as(usize, 3), received.count);
    try testing.expect(received.has("docs/readme.md"));
    try testing.expect(received.has("src/main.zig"));
    try testing.expect(received.has("docs/draft.md"));
    try testing.expectEqual(@as(u64, 2), received.added);
    try testing.expectEqual(@as(u64, 1), received.changed);
    try testing.expectEqual(@as(u64, 0), received.deleted);
}

test "the barrier is the minimum of the stage's builders, and a stage with none does not block" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);
    runtime.machine.head_batch = 3;

    // No builder at stage 0: stage 1 is released to the head at once.
    try testing.expectEqual(@as(u64, 3), runtime.ackedThroughLocked(0));
    try testing.expectEqual(@as(u64, 3), runtime.releasedThroughLocked(1));

    // Two stage-0 builders: the slower one is the barrier.
    var first = Subscriber{ .stream = undefined, .from_batch = 3, .stage = 0, .builder = true, .done_through = 1 };
    var second = Subscriber{ .stream = undefined, .from_batch = 3, .stage = 0, .builder = true, .done_through = 2 };
    try runtime.subscribers.append(allocator, &first);
    try runtime.subscribers.append(allocator, &second);
    defer runtime.subscribers.deinit(allocator);
    try testing.expectEqual(@as(u64, 1), runtime.ackedThroughLocked(0));
    try testing.expectEqual(@as(u64, 1), runtime.releasedThroughLocked(1));

    second.done_through = 3;
    try testing.expectEqual(@as(u64, 1), runtime.releasedThroughLocked(1));
    first.done_through = 3;
    try testing.expectEqual(@as(u64, 3), runtime.releasedThroughLocked(1));

    // A builder that leaves is no longer a barrier; the stage after it must not be stranded.
    _ = runtime.subscribers.orderedRemove(0);
    try testing.expectEqual(@as(u64, 3), runtime.releasedThroughLocked(1));

    // A listener at the same stage never narrows the barrier, even with `done_through = 0`.
    var listener = Subscriber{ .stream = undefined, .from_batch = 3, .stage = 0, .builder = false, .done_through = 0 };
    try runtime.subscribers.append(allocator, &listener);
    try testing.expectEqual(@as(u64, 3), runtime.releasedThroughLocked(1));
}

test "a stage-1 listener waits for the stage-0 builder, then receives the held batch and STAGE_READY" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The archive the stage-1 pump reads from.
    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, ".fs-meta");
    var meta_dir = try tmp_root.dir.openDir(io, ".fs-meta", .{});
    defer meta_dir.close(io);
    var names: [3][]const u8 = undefined;
    var entries: [3]format.Entry = undefined;
    const plan = testChangePlan(&names, &entries);
    try batch_mod.write(allocator, io, meta_dir, plan, .{ .generation = 1, .parent = 0 });
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    runtime.machine.head_batch = 1;

    var tmp_builder = testing.tmpDir(.{});
    defer tmp_builder.cleanup();
    var tmp_listener = testing.tmpDir(.{});
    defer tmp_listener.cleanup();
    var builder_pair = try connectTestPair(io, arena, &tmp_builder.sub_path);
    var listener_pair = try connectTestPair(io, arena, &tmp_listener.sub_path);
    defer closeTestPair(&listener_pair, io);

    var payload_buffer: [128]u8 = undefined;
    const builder_payload = subscribeV2Payload(&payload_buffer, 0, 0, wire.SUBSCRIBE_FLAG_BUILDER, &.{}, &.{});
    try server.writeFrame(io, builder_pair.client, .subscribe_v2, builder_payload);

    var server_buffer: [512]u8 = undefined;
    var server_reader = std.Io.net.Stream.Reader.init(builder_pair.server_side, io, &server_buffer);
    var builder_decode_target = bareSubscriber(builder_pair.server_side);
    const builder_decoded = (try runtime.readSubscribe(io, builder_pair.server_side, &server_reader.interface, &builder_decode_target, arena)) orelse return error.TestUnexpectedResult;
    var builder = testSubscriber(builder_pair.server_side, builder_decoded);
    defer builder.deinitFilter(allocator);
    builder.stage = builder_decoded.stage;
    builder.builder = builder_decoded.builder;
    builder.done_through = builder_decoded.from_batch;

    var listener_payload_buffer: [128]u8 = undefined;
    const listener_payload = subscribeV2Payload(&listener_payload_buffer, 0, 1, 0, &.{}, &.{});
    try server.writeFrame(io, listener_pair.client, .subscribe_v2, listener_payload);
    var listener_server_buffer: [512]u8 = undefined;
    var listener_server_reader = std.Io.net.Stream.Reader.init(listener_pair.server_side, io, &listener_server_buffer);
    var listener_decode_target = bareSubscriber(listener_pair.server_side);
    const listener_decoded = (try runtime.readSubscribe(io, listener_pair.server_side, &listener_server_reader.interface, &listener_decode_target, arena)) orelse return error.TestUnexpectedResult;
    var listener = testSubscriber(listener_pair.server_side, listener_decoded);
    defer listener.deinitFilter(allocator);
    listener.stage = listener_decoded.stage;
    listener.builder = listener_decoded.builder;

    try runtime.subscribers.append(allocator, &builder);
    try runtime.subscribers.append(allocator, &listener);
    defer runtime.subscribers.deinit(allocator);

    // Stage 0 sees the batch; stage 1 is held at the barrier.
    runtime.broadcastBatchLocked(arena, 1, plan);
    try testing.expectEqual(@as(u64, 1), builder.from_batch);
    try testing.expectEqual(@as(u64, 0), listener.from_batch);

    // The builder acknowledges through the real command path on its own thread; the client stays open until
    // the stage-1 frames have been read, so the acknowledgement is not racing a close.
    const BuilderLoop = struct {
        runtime: *RootRuntime,
        stream: std.Io.net.Stream,
        reader: *std.Io.net.Stream.Reader,
        subscriber: *Subscriber,

        fn run(self: *@This()) void {
            self.runtime.readLoop(self.stream, self.reader, self.subscriber);
        }
    };
    var loop = BuilderLoop{
        .runtime = &runtime,
        .stream = builder_pair.server_side,
        .reader = &server_reader,
        .subscriber = &builder,
    };
    const loop_thread = try std.Thread.spawn(.{}, BuilderLoop.run, .{&loop});

    var done_frame: [wire.prefix_size + wire.build_done_size]u8 = undefined;
    (wire.BuildDone{ .generation = 1 }).write(&done_frame);
    try server.writeFrame(io, builder_pair.client, .build_done, done_frame[wire.prefix_size..]);

    // Stage 1 now has the held batch, followed by the ready frame that announces the barrier.
    var consumer_buffer: [1024]u8 = undefined;
    var consumer = std.Io.net.Stream.Reader.init(listener_pair.client, io, &consumer_buffer);
    const received = try readTestBatch(&consumer.interface);
    try testing.expectEqual(@as(u64, 1), received.number);
    try testing.expectEqual(@as(usize, 3), received.count);
    const ready = try readTestFrame(&consumer.interface);
    try testing.expectEqual(wire.Kind.stage_ready, ready.kind);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, ready.payload[0..2], .little));
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, ready.payload[10..18], .little));
    try testing.expectEqual(@as(u64, 1), builder.done_through);
    try testing.expectEqual(@as(u64, 1), listener.from_batch);

    builder_pair.client.close(io);
    loop_thread.join();

    // The client end of the builder pair was closed above; clean up the rest without closing it twice.
    builder_pair.server_side.close(io);
    builder_pair.listener.deinit(io);
    std.Io.Dir.deleteFileAbsolute(io, builder_pair.path) catch {};
}

test "the daemon scans a stage after BUILD_DONE and streams its artifact batch to the next stage" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, ".fs-meta");
    try tmp_root.dir.createDirPath(io, "build/classes");
    try tmp_root.dir.writeFile(io, .{ .sub_path = "build/classes/A.class", .data = "AAA" });
    try tmp_root.dir.writeFile(io, .{
        .sub_path = ".fs-meta/build.json",
        .data = "{\"version\":1,\"stages\":[{\"stage\":0,\"folders\":[\"build/classes\"]}]}",
    });
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);

    var tmp_consumer = testing.tmpDir(.{});
    defer tmp_consumer.cleanup();
    var consumer_pair = try connectTestPair(io, arena, &tmp_consumer.sub_path);
    defer closeTestPair(&consumer_pair, io);
    var consumer = Subscriber{ .stream = consumer_pair.server_side, .from_batch = 0, .stage = 1 };
    try runtime.subscribers.append(allocator, &consumer);
    defer runtime.subscribers.deinit(allocator);

    runtime.scanStageAfterBuildLocked(arena, 0);

    var consumer_buffer: [1024]u8 = undefined;
    var reader = std.Io.net.Stream.Reader.init(consumer_pair.client, io, &consumer_buffer);
    const start = try readTestFrame(&reader.interface);
    try testing.expectEqual(wire.Kind.stage_batch_start, start.kind);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, start.payload[0..2], .little));

    var count: usize = 0;
    var found = false;
    var end: FrameData = undefined;
    while (true) {
        const frame = try readTestFrame(&reader.interface);
        if (frame.kind == .stage_batch_end) {
            end = frame;
            break;
        }
        try testing.expectEqual(wire.Kind.stage_change_entry, frame.kind);
        const name_length: usize = std.mem.readInt(u32, frame.payload[40..44], .little);
        const name = frame.payload[format.entry_size..][0..name_length];
        if (std.mem.eql(u8, name, "build/classes/A.class")) found = true;
        count += 1;
    }
    try testing.expect(count >= 1);
    try testing.expect(found);
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, end.payload[0..2], .little));
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, end.payload[2..10], .little));

    // A late stage-1 subscriber with a cursor replays the archive through the stage-batch frames.
    var replay_tmp = testing.tmpDir(.{});
    defer replay_tmp.cleanup();
    var replay_pair = try connectTestPair(io, arena, &replay_tmp.sub_path);
    defer closeTestPair(&replay_pair, io);
    var replay_sub = Subscriber{ .stream = replay_pair.server_side, .from_batch = 0, .stage = 1, .from_stage_batch = 0 };
    try runtime.subscribers.append(allocator, &replay_sub);
    try runtime.replayStageBatchesLocked(arena, &replay_sub);
    try testing.expectEqual(@as(?u64, 1), replay_sub.from_stage_batch);

    var replay_buffer: [1024]u8 = undefined;
    var replay_reader = std.Io.net.Stream.Reader.init(replay_pair.client, io, &replay_buffer);
    const replay_start = try readTestFrame(&replay_reader.interface);
    try testing.expectEqual(wire.Kind.stage_batch_start, replay_start.kind);
    var replay_count: usize = 0;
    var replay_end: FrameData = undefined;
    while (true) {
        const frame = try readTestFrame(&replay_reader.interface);
        if (frame.kind == .stage_batch_end) {
            replay_end = frame;
            break;
        }
        try testing.expectEqual(wire.Kind.stage_change_entry, frame.kind);
        replay_count += 1;
    }
    try testing.expect(replay_count >= 1);
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, replay_end.payload[2..10], .little));
}

test "a stage is scanned only after every builder acknowledges, and a no-builder stage is scanned once" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, ".fs-meta");
    try tmp_root.dir.createDirPath(io, "build/classes");
    try tmp_root.dir.writeFile(io, .{ .sub_path = "build/classes/A.class", .data = "AAA" });
    try tmp_root.dir.writeFile(io, .{
        .sub_path = ".fs-meta/build.json",
        .data = "{\"version\":1,\"stages\":[{\"stage\":0,\"folders\":[\"build/classes\"]}]}",
    });
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);
    const state_file = try std.fs.path.join(arena, &.{ root, ".fs-meta", "stages", "00", "files.json" });

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    runtime.machine.head_batch = 1;

    var first = Subscriber{ .stream = undefined, .from_batch = 1, .stage = 0, .builder = true, .done_through = 0 };
    var second = Subscriber{ .stream = undefined, .from_batch = 1, .stage = 0, .builder = true, .done_through = 0 };
    try runtime.subscribers.append(allocator, &first);
    try runtime.subscribers.append(allocator, &second);
    defer runtime.subscribers.deinit(allocator);

    first.done_through = 1;
    runtime.maybeScanStageAfterAckLocked(arena, 0);
    if (std.Io.Dir.accessAbsolute(io, state_file, .{})) |_| {
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.FileNotFound, err);

    second.done_through = 1;
    runtime.maybeScanStageAfterAckLocked(arena, 0);
    try std.Io.Dir.accessAbsolute(io, state_file, .{});

    // With no builder at stage 0, one release advances the undeclared-stage scan exactly once.
    runtime.subscribers.clearRetainingCapacity();
    runtime.machine.head_batch = 2;
    runtime.scanStagesWithoutBuildersLocked(arena);
    try testing.expectEqual(@as(u64, 2), runtime.undeclared_stage_scanned[0]);
    runtime.scanStagesWithoutBuildersLocked(arena);
    try testing.expectEqual(@as(u64, 2), runtime.undeclared_stage_scanned[0]);
}

test "app batches publish independently and a tracked output stays out of the stage state" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, ".fs-meta");
    try tmp_root.dir.createDirPath(io, "build/classes");
    try tmp_root.dir.writeFile(io, .{ .sub_path = "build/classes/A.class", .data = "AAA" });
    try tmp_root.dir.writeFile(io, .{
        .sub_path = ".fs-meta/build.json",
        .data = "{\"version\":1,\"stages\":[{\"stage\":0,\"folders\":[\"build/classes\"]}]}",
    });
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    defer runtime.app_batches.deinit(allocator);

    // Establish the stage state before any app batch: `ingest` refuses without the baseline.
    runtime.scanStageAfterBuildLocked(arena, 0);

    var tmp_consumer = testing.tmpDir(.{});
    defer tmp_consumer.cleanup();
    var consumer_pair = try connectTestPair(io, arena, &tmp_consumer.sub_path);
    defer closeTestPair(&consumer_pair, io);
    var consumer = Subscriber{ .stream = consumer_pair.server_side, .from_batch = 0, .stage = 1, .from_stage_batch = 0 };
    try runtime.subscribers.append(allocator, &consumer);
    defer runtime.subscribers.deinit(allocator);

    var tmp_app = testing.tmpDir(.{});
    defer tmp_app.cleanup();
    var app_pair = try connectTestPair(io, arena, &tmp_app.sub_path);
    defer closeTestPair(&app_pair, io);
    var app = Subscriber{ .stream = app_pair.server_side, .from_batch = 0, .stage = 0 };

    // Two batches are open at once; ending the first must publish only its own file.
    try runtime.startAppBatchLocked(&app, .{ .batch_id = 1, .stage = 0 }, 1_000);
    try runtime.startAppBatchLocked(&app, .{ .batch_id = 2, .stage = 0 }, 1_001);
    try tmp_root.dir.writeFile(io, .{ .sub_path = "build/classes/B.class", .data = "BBB" });
    try tmp_root.dir.writeFile(io, .{ .sub_path = "build/classes/C.class", .data = "CCC" });
    try runtime.appendAppFileLocked(&app, .{ .batch_id = 1, .change = .upsert, .name = "build/classes/B.class" }, 1_002);
    try runtime.appendAppFileLocked(&app, .{ .batch_id = 2, .change = .upsert, .name = "build/classes/C.class" }, 1_003);
    try runtime.finishAppBatchLocked(arena, &app, .{ .batch_id = 1 }, 1_004);

    var consumer_buffer: [2048]u8 = undefined;
    var reader = std.Io.net.Stream.Reader.init(consumer_pair.client, io, &consumer_buffer);
    try testing.expectEqual(wire.Kind.stage_batch_start, (try readTestFrame(&reader.interface)).kind);
    const first_change = try readTestFrame(&reader.interface);
    try testing.expectEqual(wire.Kind.stage_change_entry, first_change.kind);
    const first_name = first_change.payload[format.entry_size..][0..std.mem.readInt(u32, first_change.payload[40..44], .little)];
    try testing.expectEqualStrings("build/classes/B.class", first_name);
    const first_end = try readTestFrame(&reader.interface);
    try testing.expectEqual(wire.Kind.stage_batch_end, first_end.kind);

    // The second batch is still open and was not swept into the first commit; ending it now publishes C.
    try runtime.finishAppBatchLocked(arena, &app, .{ .batch_id = 2 }, 1_005);
    var second_buffer: [2048]u8 = undefined;
    var second_reader = std.Io.net.Stream.Reader.init(consumer_pair.client, io, &second_buffer);
    try testing.expectEqual(wire.Kind.stage_batch_start, (try readTestFrame(&second_reader.interface)).kind);
    const second_change = try readTestFrame(&second_reader.interface);
    const second_name = second_change.payload[format.entry_size..][0..std.mem.readInt(u32, second_change.payload[40..44], .little)];
    try testing.expectEqualStrings("build/classes/C.class", second_name);
    try testing.expectEqual(wire.Kind.stage_batch_end, (try readTestFrame(&second_reader.interface)).kind);

    // A tracked docs file is reported in its own batch but never enters the stage state.
    try tmp_root.dir.createDirPath(io, "docs");
    try tmp_root.dir.writeFile(io, .{ .sub_path = "docs/Guide.md", .data = "# generated snippet\n" });
    try runtime.startAppBatchLocked(&app, .{ .batch_id = 3, .stage = 0 }, 1_006);
    try runtime.appendAppFileLocked(&app, .{ .batch_id = 3, .change = .upsert, .name = "docs/Guide.md" }, 1_007);
    try runtime.finishAppBatchLocked(arena, &app, .{ .batch_id = 3 }, 1_008);
    var third_buffer: [2048]u8 = undefined;
    var third_reader = std.Io.net.Stream.Reader.init(consumer_pair.client, io, &third_buffer);
    try testing.expectEqual(wire.Kind.stage_batch_start, (try readTestFrame(&third_reader.interface)).kind);
    const third_change = try readTestFrame(&third_reader.interface);
    const third_name = third_change.payload[format.entry_size..][0..std.mem.readInt(u32, third_change.payload[40..44], .little)];
    try testing.expectEqualStrings("docs/Guide.md", third_name);
    try testing.expectEqual(wire.Kind.stage_batch_end, (try readTestFrame(&third_reader.interface)).kind);

    const state_files = try tmp_root.dir.readFileAlloc(io, ".fs-meta/stages/00/files.txt", arena, std.Io.Limit.limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, state_files, "build/classes/B.class") != null);
    try testing.expect(std.mem.indexOf(u8, state_files, "build/classes/C.class") != null);
    try testing.expect(std.mem.indexOf(u8, state_files, "docs/Guide.md") == null);

    // A failed batch publishes nothing and leaves the stage state alone.
    const generation_before = runtime.stage_batches;
    try tmp_root.dir.writeFile(io, .{ .sub_path = "build/classes/D.class", .data = "DDD" });
    try runtime.startAppBatchLocked(&app, .{ .batch_id = 4, .stage = 0 }, 1_009);
    try runtime.appendAppFileLocked(&app, .{ .batch_id = 4, .change = .upsert, .name = "build/classes/D.class" }, 1_010);
    try runtime.finishAppBatchLocked(arena, &app, .{ .batch_id = 4, .status = .failed }, 1_011);
    try testing.expectEqual(generation_before, runtime.stage_batches);
    const state_after = try tmp_root.dir.readFileAlloc(io, ".fs-meta/stages/00/files.txt", arena, std.Io.Limit.limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, state_after, "build/classes/D.class") == null);
}

test "a repeated pass reuses the retained pass arena instead of allocating a new one" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, "src");
    for (0..50) |index| {
        var name_buffer: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "src/f{d}.txt", .{index}) catch unreachable;
        try tmp_root.dir.writeFile(io, .{ .sub_path = name, .data = "content\n" });
    }
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    // The runtime is stack-allocated in these tests, so the retained arena is released by hand.
    defer runtime.pass_arena.deinit();
    defer runtime.app_batches.deinit(allocator);

    _ = runtime.runPassLocked(1_000, .event);
    const first_capacity = runtime.pass_arena.queryCapacity();
    try testing.expect(first_capacity > 0);

    _ = runtime.runPassLocked(2_000, .event);
    const second_capacity = runtime.pass_arena.queryCapacity();
    // The second pass resets the arena and keeps its chunks; it must not add a second tree-sized allocation.
    try testing.expect(second_capacity <= first_capacity);
}

test "a builder that starts and never acknowledges times out and releases its successor" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);
    runtime.machine.head_batch = 4;
    runtime.stage_timeout_ms = 100;
    var builder = Subscriber{ .stream = undefined, .from_batch = 4, .stage = 0, .builder = true, .done_through = 0, .started_ms = 1_000 };
    try runtime.subscribers.append(allocator, &builder);
    defer runtime.subscribers.deinit(allocator);

    runtime.checkStageTimeoutsLocked(1_050);
    try testing.expectEqual(@as(u64, 0), builder.done_through);
    try testing.expectEqual(@as(u64, 0), runtime.stage_timeouts);

    runtime.checkStageTimeoutsLocked(1_100);
    try testing.expectEqual(@as(u64, 4), builder.done_through);
    try testing.expectEqual(@as(u64, 1), runtime.stage_timeouts);
    try testing.expectEqual(@as(i64, 0), builder.started_ms);
}

test "a builder that never sends BUILD_STARTED still times out from delivery" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);
    runtime.machine.head_batch = 3;
    runtime.stage_timeout_ms = 100;
    var builder = Subscriber{ .stream = undefined, .from_batch = 3, .stage = 0, .builder = true, .done_through = 0, .work_since_ms = 1_000 };
    try runtime.subscribers.append(allocator, &builder);
    defer runtime.subscribers.deinit(allocator);

    runtime.checkStageTimeoutsLocked(1_050);
    try testing.expectEqual(@as(u64, 0), builder.done_through);
    runtime.checkStageTimeoutsLocked(1_100);
    try testing.expectEqual(@as(u64, 3), builder.done_through);
    try testing.expectEqual(@as(u64, 1), runtime.stage_timeouts);
}

test "a changed build.json is detected even though .fs-meta is not watched" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, ".fs-meta");
    try tmp_root.dir.writeFile(io, .{ .sub_path = ".fs-meta/build.json", .data = "{\"version\":1,\"stages\":[]}" });
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    runtime.machine.phase = .off;
    try testing.expect(!runtime.checkBuildConfigLocked(1_000));
    const stamp = runtime.build_config_stamp;
    // Same size, different content: mtime+size alone would miss this; the content hash does not.
    try tmp_root.dir.writeFile(io, .{ .sub_path = ".fs-meta/build.json", .data = "{\"version\":2,\"stages\":[]}" });
    try testing.expect(!runtime.checkBuildConfigLocked(1_001));
    try testing.expect(runtime.build_config_stamp != stamp);
}

test "a stage with no builder passes the release through to the next stage" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp_root = testing.tmpDir(.{});
    defer tmp_root.cleanup();
    try tmp_root.dir.createDirPath(io, ".fs-meta");
    var meta_dir = try tmp_root.dir.openDir(io, ".fs-meta", .{});
    defer meta_dir.close(io);
    var names: [3][]const u8 = undefined;
    var entries: [3]format.Entry = undefined;
    const plan = testChangePlan(&names, &entries);
    try batch_mod.write(allocator, io, meta_dir, plan, .{ .generation = 1, .parent = 0 });
    const relative_root = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp_root.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, arena);

    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, root, &git_registry);
    runtime.machine.head_batch = 1;

    var tmp_stage0 = testing.tmpDir(.{});
    defer tmp_stage0.cleanup();
    var tmp_stage2 = testing.tmpDir(.{});
    defer tmp_stage2.cleanup();
    var stage0_pair = try connectTestPair(io, arena, &tmp_stage0.sub_path);
    defer closeTestPair(&stage0_pair, io);
    var stage2_pair = try connectTestPair(io, arena, &tmp_stage2.sub_path);
    defer closeTestPair(&stage2_pair, io);

    var stage0 = Subscriber{ .stream = stage0_pair.server_side, .from_batch = 0 };
    var stage2 = Subscriber{ .stream = stage2_pair.server_side, .from_batch = 0, .stage = 2 };
    try runtime.subscribers.append(allocator, &stage0);
    try runtime.subscribers.append(allocator, &stage2);
    defer runtime.subscribers.deinit(allocator);

    runtime.broadcastBatchLocked(arena, 1, plan);
    try testing.expectEqual(@as(u64, 1), stage0.from_batch);
    try testing.expectEqual(@as(u64, 1), stage2.from_batch);

    var consumer_buffer: [1024]u8 = undefined;
    var consumer = std.Io.net.Stream.Reader.init(stage2_pair.client, io, &consumer_buffer);
    const received = try readTestBatch(&consumer.interface);
    try testing.expectEqual(@as(u64, 1), received.number);
    const ready = try readTestFrame(&consumer.interface);
    try testing.expectEqual(wire.Kind.stage_ready, ready.kind);
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, ready.payload[0..2], .little));
}

test "a malformed SUBSCRIBE payload is refused with the protocol error, code 1" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pair = try connectTestPair(io, arena, &tmp.sub_path);
    defer closeTestPair(&pair, io);

    // The decoder is the root's (it stores the filter and may adopt a `CLIENT_INFO`), and this test only exercises
    // the malformed paths, so a runtime over an unused root is enough.
    var git_registry = gitwatch.Registry.initCounting(io, allocator);
    defer git_registry.deinit();
    var runtime = testStreamRuntime(io, allocator, arena, "unused", &git_registry);

    var consumer_buffer: [1024]u8 = undefined;
    var consumer = std.Io.net.Stream.Reader.init(pair.client, io, &consumer_buffer);

    // Every case is a payload the protocol cannot read: shorter than the u64, a missing exclude count,
    // a pattern length past the payload's end, and trailing bytes after a complete extended section.
    const too_short = [_]u8{ 1, 2, 3, 4, 5, 6, 7 };
    const truncated_count = std.mem.zeroes([9]u8);
    var overrun = std.mem.zeroes([12]u8);
    std.mem.writeInt(u16, overrun[8..10], 1, .little);
    std.mem.writeInt(u16, overrun[10..12], 5, .little);
    var trailing_buffer: [32]u8 = undefined;
    const exact = subscribePayload(&trailing_buffer, 0, &.{}, &.{});
    trailing_buffer[exact.len] = 0; // a byte after the complete exclude list is not part of the layout
    const payloads = [_][]const u8{ &too_short, &truncated_count, &overrun, trailing_buffer[0 .. exact.len + 1] };

    for (payloads) |payload| {
        try server.writeFrame(io, pair.client, .subscribe, payload);
        var daemon_buffer: [512]u8 = undefined;
        var daemon_reader = std.Io.net.Stream.Reader.init(pair.server_side, io, &daemon_buffer);
        var decode_target = bareSubscriber(pair.server_side);
        const decoded = try runtime.readSubscribe(io, pair.server_side, &daemon_reader.interface, &decode_target, arena);
        try testing.expect(decoded == null);

        const refused = try readTestFrame(&consumer.interface);
        try testing.expectEqual(wire.Kind.err, refused.kind);
        try testing.expectEqual(
            @as(u16, @intFromEnum(server.ErrorCode.protocol)),
            std.mem.readInt(u16, refused.payload[0..2], .little),
        );
    }
}
