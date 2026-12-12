// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg

//! The socket wire format (FORMAT.socket.md): frame prefixes, the messages, and the checks a reader makes before it
//! trusts a payload.
//!
//! Two properties drive the design. **A frame is self-delimiting from its payload**, so `CHANGE_ENTRY` needs no second
//! length field: `length == entry_size + nameLength`, and a mismatch is refused rather than parsed. And **nothing is
//! guessed**: an unknown kind, any set bit in `flags` (the reserved `MULTIPART` included), or a capability the peer
//! marked required is an error that closes the connection — a skipped change is a silently wrong index.
//!
//! This module is pure bytes: no socket, no file system, which is what makes every rule testable without a peer.
//!
//! `STATE` (kind `0x09`) is the daemon's one addition, and it is why the protocol moves to `0x0101`: a consumer
//! that subscribes to a sleeping root could not otherwise tell "this root is waking, and here is how far behind
//! you will be" from "the server is slow" or "the tree is big". It carries state, reason, the idle timeout and
//! the newest published batch — and nothing the server would have to measure under a deadline.

const std = @import("std");
const format = @import("format.zig");

/// The protocol version this implementation speaks, as `HELLO.protocol` (`major << 8 | minor`).
///
/// `0x0101` adds the `STATE` frame (§ STATE), `0x0102` adds `GIT_EVENT` (§ GIT_EVENT), `0x0103` adds the staged-build
/// barrier (`SUBSCRIBE_V2`, `BUILD_STARTED`, `BUILD_DONE`, `STAGE_READY`), `0x0104` adds the streamed stage batch
/// (`STAGE_BATCH_START`, `STAGE_CHANGE_ENTRY`, `STAGE_BATCH_END`), `0x0105` adds `SUBSCRIBE_V3` with its
/// `from_stage_batch` replay cursor, `0x0106` adds the app-published batch frames (§ APP_BATCHES) so a builder
/// can report its own output without the daemon scanning the whole stage folder, `0x0107` lets such a batch
/// supply each file's content hash, size and mtime (`app_batch_flag_hash`) instead of making the daemon read every
/// generated file again, and `0x0108` adds `CLIENT_INFO` (§ CLIENT_INFO), the optional frame in which a client says
/// what it is, and `0x0109` adds the one-shot query frames (§ QUERIES): `QUERY`, `QUERY_ENTRY`, `QUERY_END` and
/// `QUERY_JSON`, so a client can ask `match`/`find`/`changed`/`reconcile` of the server instead of reading the trio
/// itself. There are no deployed
/// clients, so the minor bump is the whole compatibility story: every implementation is updated together, and no
/// capability bit gate is carried for a population of zero. A `0x0100` peer is still accepted — `checkHello` compares
/// majors — but it will not understand `0x09`, `0x0A`, `0x0B`–`0x15`, `0x16` or `0x17`–`0x1A`, which is why the
/// implementations speak `0x0109` and the document says so. `fsmeta serve` announces the same version and simply
/// never emits the
/// daemon-only frames.
pub const protocol: u16 = 0x0109;

/// The prefix is 8 bytes: `u16 kind`, `u16 flags`, `u32 length`.
pub const prefix_size = 8;

/// The largest payload either side will accept (FORMAT.socket.md).
pub const max_frame: u32 = 1 << 20;

/// The payload of `STATE`: `u8 state`, `u8 reason`, `u32 idle_timeout_ms`, `u64 head_batch`.
pub const state_size = 14;

/// A fixed greeting: the size is known before any variable frame is parsed, so a wrong length assumption cannot
/// corrupt the stream.
pub const hello_size = 24;

/// Message kinds. Every value is below `0x7B`, so the first byte of a binary message can never be `{` and a JSON-RPC
/// request is identified by `0x7B 0x22` instead of by a guess.
pub const Kind = enum(u16) {
    hello = 0x01,
    start_batch = 0x02,
    change_entry = 0x03,
    end_batch = 0x04,
    err = 0x05,
    subscribe = 0x06,
    ping = 0x07,
    pong = 0x08,
    /// What the root is doing (protocol `0x0101`). Server to client, always between batches.
    state = 0x09,
    /// A git operation's start or finish (protocol `0x0102`). Server to client, never inside a batch.
    git_event = 0x0A,
    /// The staged-build subscription (protocol `0x0103`): `SUBSCRIBE` plus a stage and a builder flag.
    subscribe_v2 = 0x0B,
    /// A builder has begun work for a generation (protocol `0x0103`). Client to server.
    build_started = 0x0C,
    /// A builder has finished (or abandoned) a generation (protocol `0x0103`). Client to server.
    build_done = 0x0D,
    /// A stage's predecessor is done and its batches are released (protocol `0x0103`). Server to client.
    stage_ready = 0x0E,
    /// A stage scan started (protocol `0x0104`). Server to stage subscribers.
    stage_batch_start = 0x0F,
    /// One settled artifact in a streamed stage batch (protocol `0x0104`). Payload is `CHANGE_ENTRY`'s.
    stage_change_entry = 0x10,
    /// A streamed stage batch's commit (protocol `0x0104`). Server to stage subscribers.
    stage_batch_end = 0x11,
    /// `SUBSCRIBE_V2` plus the stage-batch replay cursor (protocol `0x0105`).
    subscribe_v3 = 0x12,
    /// An app opens a build batch for an output stage (protocol `0x0106`). Client to server.
    app_batch_start = 0x13,
    /// One file an app generated (or deleted) in an open batch (protocol `0x0106`). Client to server.
    app_batch_file = 0x14,
    /// An app closes its batch; the daemon publishes the buffered files as a stage batch (protocol `0x0106`).
    app_batch_end = 0x15,
    /// What the client calls itself (protocol `0x0108`). Client to server, optional, before `SUBSCRIBE`.
    client_info = 0x16,
    /// A one-shot query against the root's trio (protocol `0x0109`). Client to server, in place of `SUBSCRIBE`.
    query = 0x17,
    /// One row of a typed `QUERY` answer: the 64-byte entry plus the name (protocol `0x0109`). Server to client.
    query_entry = 0x18,
    /// The commit of a typed `QUERY` answer: counts and the generation it describes (protocol `0x0109`).
    query_end = 0x19,
    /// The CLI's JSON document for a `QUERY` that asked for `json` (protocol `0x0109`). Terminal.
    query_json = 0x1A,

    pub fn fromInt(value: u16) ?Kind {
        return switch (value) {
            0x01 => .hello,
            0x02 => .start_batch,
            0x03 => .change_entry,
            0x04 => .end_batch,
            0x05 => .err,
            0x06 => .subscribe,
            0x07 => .ping,
            0x08 => .pong,
            0x09 => .state,
            0x0A => .git_event,
            0x0B => .subscribe_v2,
            0x0C => .build_started,
            0x0D => .build_done,
            0x0E => .stage_ready,
            0x0F => .stage_batch_start,
            0x10 => .stage_change_entry,
            0x11 => .stage_batch_end,
            0x12 => .subscribe_v3,
            0x13 => .app_batch_start,
            0x14 => .app_batch_file,
            0x15 => .app_batch_end,
            0x16 => .client_info,
            0x17 => .query,
            0x18 => .query_entry,
            0x19 => .query_end,
            0x1A => .query_json,
            else => null,
        };
    }
};

/// `flags` bit 0: reserved for a frame carrying several `CHANGE_ENTRY` payloads (FORMAT.socket.md § Multipart).
/// Defined, unused, and rejected while set — "reserved" is not "supported".
pub const FLAG_MULTIPART: u16 = 0x01;

/// What a prefix says. The payload is read separately, so a caller can validate before it allocates.
pub const Frame = struct {
    kind: Kind,
    flags: u16,
    length: u32,
};

pub const ReadError = error{
    PrefixTruncated,
    UnknownKind,
    UnsupportedFlags,
    FrameTooLarge,
    LengthMismatch,
    InvalidEntry,
    InvalidState,
    InvalidGitEvent,
    InvalidBuild,
    InvalidAppBatch,
    InvalidClientInfo,
    InvalidQuery,
};

/// Write the 8-byte prefix for a payload of `length` bytes.
pub fn writePrefix(out: *[prefix_size]u8, kind: Kind, flags: u16, length: u32) void {
    std.mem.writeInt(u16, out[0..2], @intFromEnum(kind), .little);
    std.mem.writeInt(u16, out[2..4], flags, .little);
    std.mem.writeInt(u32, out[4..8], length, .little);
}

/// Read a prefix, refusing anything this implementation does not implement.
pub fn readPrefix(bytes: *const [prefix_size]u8) ReadError!Frame {
    const kind = Kind.fromInt(std.mem.readInt(u16, bytes[0..2], .little)) orelse return error.UnknownKind;
    const flags = std.mem.readInt(u16, bytes[2..4], .little);
    if (flags != 0) return error.UnsupportedFlags;
    const length = std.mem.readInt(u32, bytes[4..8], .little);
    if (length > max_frame) return error.FrameTooLarge;
    return .{ .kind = kind, .flags = flags, .length = length };
}

/// A `CHANGE_ENTRY` frame: the trio's entry followed by the name, with no LF and no NUL.
///
/// The name is stored whole, exactly as `files.txt` stores it, so a consumer's path is the one the trio has — and
/// `nameLength` in the entry makes the frame self-delimiting even if a prefix lied.
pub fn writeChangeEntry(out: []u8, entry: format.Entry, name: []const u8) void {
    writeChangeEntryAs(out, .change_entry, entry, name);
}

/// The same self-delimiting entry under a chosen kind: a stage batch uses `STAGE_CHANGE_ENTRY` but keeps the
/// exact `CHANGE_ENTRY` payload, so a client has one parser.
pub fn writeChangeEntryAs(out: []u8, kind: Kind, entry: format.Entry, name: []const u8) void {
    std.debug.assert(out.len == prefix_size + format.entry_size + name.len);
    writePrefix(out[0..prefix_size], kind, 0, @intCast(format.entry_size + name.len));
    var encoded: [format.entry_size]u8 = undefined;
    var with_name = entry;
    with_name.name_length = @intCast(name.len);
    with_name.encode(&encoded);
    @memcpy(out[prefix_size..][0..format.entry_size], &encoded);
    @memcpy(out[prefix_size + format.entry_size ..][0..name.len], name);
}

/// The payload of a `CHANGE_ENTRY`: the entry and its name, checked against each other.
pub const ChangeEntry = struct {
    entry: format.Entry,
    name: []const u8,
};

pub fn readChangeEntry(payload: []const u8) ReadError!ChangeEntry {
    if (payload.len < format.entry_size) return error.LengthMismatch;
    const entry = format.Entry.decode(payload[0..format.entry_size]);
    if (payload.len != format.entry_size + entry.name_length) return error.LengthMismatch;
    // The entry's own flags must describe a change (§ 17.2): exactly one change bit.
    if ((entry.flags_word & 0xE0) == 0 or @popCount(entry.flags_word & 0xE0) != 1) return error.InvalidEntry;
    return .{ .entry = entry, .name = payload[format.entry_size..] };
}

// ---------------------------------------------------------------- the state frame

/// `STATE` (kind `0x09`, protocol `0x0101`): the root's phase, why it is in it, how long it may stay there,
/// and the newest batch it considers published.
///
/// The four fields answer exactly the questions a consumer has when a `SUBSCRIBE` does not return at once:
/// *is it waking* (`state`, `reason`), *will it stop sending without warning* (`idle_timeout_ms`, `0` never),
/// and *how far behind will I be* (`head_batch`, compared with the consumer's own last applied batch). No
/// progress counters: on the measured workloads a scan of thousands of files is milliseconds, so progress
/// would flicker and be gone — and a state notification must not become a telemetry channel that has to be
/// kept honest under a deadline.
pub const State = struct {
    /// `0` = off, `1` = asleep, `2` = waking, `3` = watching.
    state: u8,
    /// `0` = none, `1` = a client subscribed, `2` = idle timeout, `3` = control request, `4` = watcher event.
    reason: u8,
    /// The root's current setting; `0` means it never sleeps.
    idle_timeout_ms: u32,
    /// The newest batch the server considers published.
    head_batch: u64,

    pub fn write(self: State, out: *[prefix_size + state_size]u8) void {
        writePrefix(out[0..prefix_size], .state, 0, state_size);
        // Packed, no padding: `u8 state` at 0, `u8 reason` at 1, `u32 idle_timeout_ms` at 2, `u64 head_batch`
        // at 6 — fourteen bytes in all.
        const body = out[prefix_size..];
        body[0] = self.state;
        body[1] = self.reason;
        std.mem.writeInt(u32, body[2..6], self.idle_timeout_ms, .little);
        std.mem.writeInt(u64, body[6..14], self.head_batch, .little);
    }

    /// Read a `STATE` payload, refusing a state or reason outside the documented tables: a value the peer
    /// cannot name is a value this reader must not guess at.
    pub fn read(payload: []const u8) ReadError!State {
        if (payload.len != state_size) return error.LengthMismatch;
        if (payload[0] > 3 or payload[1] > 4) return error.InvalidState;
        return .{
            .state = payload[0],
            .reason = payload[1],
            .idle_timeout_ms = std.mem.readInt(u32, payload[2..6], .little),
            .head_batch = std.mem.readInt(u64, payload[6..14], .little),
        };
    }
};

// ---------------------------------------------------------------- the git event frame

/// The fixed payload of `GIT_EVENT` (kind `0x0A`, protocol `0x0102`): four one-byte fields, the batch the event
/// belongs to, and when it was seen. `kind = worktree` appends a `u32 path_len` and the path, so its payload is
/// `24 + path_len`; every other kind is exactly these twenty bytes.
pub const git_event_size = 20;

/// The frame a git operation produces. `start` is sent when the operation is seen to begin (a metadata guess, or a
/// hook's `prepared`), `finish` only **after** the pass that reflects it has been published to that client (§ 5d), and
/// `aborted` when git abandoned it — there is no result to show, so no pass is waited for.
pub const GitPhase = enum(u8) {
    start = 0,
    finish = 1,
    aborted = 2,
};

pub const GitKind = enum(u8) {
    branch = 0,
    checkout = 1,
    commit = 2,
    merge = 3,
    rebase = 4,
    index = 5,
    /// The only variable-length kind: it carries the worktree's path, and `path_len = 0` means the path is unknown
    /// (a removal, where the metadata that named it is already gone).
    worktree = 6,
    other = 7,
};

/// Where the signal came from. `metadata` is the file timeline, which always works and is a heuristic; `hook` is the
/// precise start/finish pair, which needs M5's install.
pub const GitSource = enum(u8) {
    metadata = 0,
    hook = 1,
};

/// Whether the pass an event waited for succeeded. A consumer that reads `failed` must treat its view as stale.
pub const GitStatus = enum(u8) {
    ok = 0,
    failed = 1,
    timed_out = 2,
};

pub const GitEvent = struct {
    phase: GitPhase,
    kind: GitKind,
    source: GitSource = .metadata,
    status: GitStatus = .ok,
    /// The receiving root's head batch. For `start` it is 0 when nothing has been published yet; for a **repo-wide**
    /// event it is that root's current head, not a generation the event produced — so it is not a batch to fetch.
    head_batch: u64,
    /// Epoch milliseconds, the same clock the daemon uses for `last_pass_ms`.
    at_ms: u64 = 0,
    /// Only meaningful for `kind = worktree`; `""` is legal and is what a removal sends.
    path: []const u8 = "",

    /// The payload length: `20`, or `24 + path.len` for a worktree event.
    pub fn payloadSize(self: GitEvent) u32 {
        if (self.kind != .worktree) return git_event_size;
        return @intCast(git_event_size + 4 + self.path.len);
    }

    /// Write the payload into `out`, which must be exactly `payloadSize()` bytes.
    pub fn write(self: GitEvent, out: []u8) void {
        const size = self.payloadSize();
        std.debug.assert(out.len == size);
        out[0] = @intFromEnum(self.phase);
        out[1] = @intFromEnum(self.kind);
        out[2] = @intFromEnum(self.source);
        out[3] = @intFromEnum(self.status);
        std.mem.writeInt(u64, out[4..12], self.head_batch, .little);
        std.mem.writeInt(u64, out[12..20], self.at_ms, .little);
        if (self.kind != .worktree) return;
        std.mem.writeInt(u32, out[20..24], @intCast(self.path.len), .little);
        @memcpy(out[24..][0..self.path.len], self.path);
    }

    /// Read a payload, checking every table and the length rule before trusting the path: `worktree` is the only
    /// kind whose length is not fixed, and `path_len` may never exceed what the frame actually carries.
    pub fn read(payload: []const u8) ReadError!GitEvent {
        if (payload.len < git_event_size) return error.LengthMismatch;
        if (payload[0] > 2 or payload[1] > 7 or payload[2] > 1 or payload[3] > 2) return error.InvalidGitEvent;
        const event = GitEvent{
            .phase = @enumFromInt(payload[0]),
            .kind = @enumFromInt(payload[1]),
            .source = @enumFromInt(payload[2]),
            .status = @enumFromInt(payload[3]),
            .head_batch = std.mem.readInt(u64, payload[4..12], .little),
            .at_ms = std.mem.readInt(u64, payload[12..20], .little),
        };
        if (event.kind != .worktree) {
            if (payload.len != git_event_size) return error.LengthMismatch;
            return event;
        }
        // A worktree event without its length field is truncated, not "no path".
        if (payload.len < git_event_size + 4) return error.LengthMismatch;
        const path_len = std.mem.readInt(u32, payload[20..24], .little);
        if (path_len > payload.len - (git_event_size + 4)) return error.LengthMismatch;
        if (payload.len != git_event_size + 4 + path_len) return error.LengthMismatch;
        var with_path = event;
        with_path.path = payload[24..][0..path_len];
        return with_path;
    }
};

// ---------------------------------------------------------------- the staged-build frames

/// `SUBSCRIBE_V2`'s fixed header: `u64 from_batch`, `u16 stage`, `u16 flags`, then the filter section.
pub const subscribe_v2_header_size = 12;

/// `SUBSCRIBE_V3` adds the stage-batch replay cursor: `u64 from_batch`, `u64 from_stage_batch`,
/// `u16 stage`, `u16 flags`, then the filter section.
pub const subscribe_v3_header_size = 20;

/// `SUBSCRIBE_V2.flags` bit 0: this subscriber builds and acknowledges batches. A listener leaves it clear.
pub const SUBSCRIBE_FLAG_BUILDER: u16 = 0x01;

/// The largest stage this implementation accepts. A stage is a small chain, not a namespace: the per-root pump
/// walks stages in order, so an unbounded value from a client would turn one batch into tens of thousands of
/// empty iterations. The document states the same limit.
pub const max_stage: u16 = 64;

/// The payload of `BUILD_STARTED`: the generation the builder is working from.
pub const build_started_size = 8;

/// The payload of `BUILD_DONE`: the generation acknowledged and the builder's status.
pub const build_done_size = 9;

/// The payload of `STAGE_READY`: `u16 stage`, `u64 head_batch`, `u64 released_through`.
pub const stage_ready_size = 18;

/// What a builder says about the work it was asked to do. A failed or cancelled build still releases the next
/// stage: a permanently broken stage must not strand every later one.
pub const BuildStatus = enum(u8) {
    ok = 0,
    failed = 1,
    cancelled = 2,
};

/// `BUILD_STARTED` (kind `0x0C`, protocol `0x0103`), client to server.
pub const BuildStarted = struct {
    generation: u64,

    pub fn write(self: BuildStarted, out: *[prefix_size + build_started_size]u8) void {
        writePrefix(out[0..prefix_size], .build_started, 0, build_started_size);
        std.mem.writeInt(u64, out[prefix_size..][0..8], self.generation, .little);
    }

    pub fn read(payload: []const u8) ReadError!BuildStarted {
        if (payload.len != build_started_size) return error.LengthMismatch;
        return .{ .generation = std.mem.readInt(u64, payload[0..8], .little) };
    }
};

/// `BUILD_DONE` (kind `0x0D`, protocol `0x0103`), client to server.
pub const BuildDone = struct {
    generation: u64,
    status: BuildStatus = .ok,

    pub fn write(self: BuildDone, out: *[prefix_size + build_done_size]u8) void {
        writePrefix(out[0..prefix_size], .build_done, 0, build_done_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u64, body[0..8], self.generation, .little);
        body[8] = @intFromEnum(self.status);
    }

    pub fn read(payload: []const u8) ReadError!BuildDone {
        if (payload.len != build_done_size) return error.LengthMismatch;
        if (payload[8] > 2) return error.InvalidBuild;
        return .{
            .generation = std.mem.readInt(u64, payload[0..8], .little),
            .status = @enumFromInt(payload[8]),
        };
    }
};

/// `STAGE_READY` (kind `0x0E`, protocol `0x0103`), server to client. It comes after the batches that became
/// available, never inside `START_BATCH … END_BATCH`, and it is sent even when the previous stage published no
/// tracked change — an artifact-only build is still a build round.
pub const StageReady = struct {
    /// The stage that may now work.
    stage: u16,
    /// The newest batch the root has published.
    head_batch: u64,
    /// The newest batch now released to this stage.
    released_through: u64,

    pub fn write(self: StageReady, out: *[prefix_size + stage_ready_size]u8) void {
        writePrefix(out[0..prefix_size], .stage_ready, 0, stage_ready_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u16, body[0..2], self.stage, .little);
        std.mem.writeInt(u64, body[2..10], self.head_batch, .little);
        std.mem.writeInt(u64, body[10..18], self.released_through, .little);
    }

    pub fn read(payload: []const u8) ReadError!StageReady {
        if (payload.len != stage_ready_size) return error.LengthMismatch;
        return .{
            .stage = std.mem.readInt(u16, payload[0..2], .little),
            .head_batch = std.mem.readInt(u64, payload[2..10], .little),
            .released_through = std.mem.readInt(u64, payload[10..18], .little),
        };
    }
};

// ---------------------------------------------------------------- stage batch frames

/// `STAGE_BATCH_START`: `u16 stage`, `u64 generation`, `u64 parent`, `u64 started_ns`.
pub const stage_batch_start_size = 26;

/// `STAGE_BATCH_END`: `u16 stage`, `u64 generation`, `u64 added`, `u64 changed`, `u64 deleted`,
/// `u64 changes_hash`, `u8 status`.
pub const stage_batch_end_size = 43;

/// A stage batch opens before its scan finishes and closes at `STAGE_BATCH_END`. Its entries are in observation
/// order — the order the scan settles files — unlike a root batch's `(nameHash, name)` order. The stage state is
/// the sorted form; a consumer that needs sorted state reads it after the commit.
pub const StageBatchStart = struct {
    stage: u16,
    generation: u64,
    parent: u64,
    started_ns: u64,

    pub fn write(self: StageBatchStart, out: *[prefix_size + stage_batch_start_size]u8) void {
        writePrefix(out[0..prefix_size], .stage_batch_start, 0, stage_batch_start_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u16, body[0..2], self.stage, .little);
        std.mem.writeInt(u64, body[2..10], self.generation, .little);
        std.mem.writeInt(u64, body[10..18], self.parent, .little);
        std.mem.writeInt(u64, body[18..26], self.started_ns, .little);
    }

    pub fn read(payload: []const u8) ReadError!StageBatchStart {
        if (payload.len != stage_batch_start_size) return error.LengthMismatch;
        return .{
            .stage = std.mem.readInt(u16, payload[0..2], .little),
            .generation = std.mem.readInt(u64, payload[2..10], .little),
            .parent = std.mem.readInt(u64, payload[10..18], .little),
            .started_ns = std.mem.readInt(u64, payload[18..26], .little),
        };
    }
};

pub const StageBatchEnd = struct {
    stage: u16,
    generation: u64,
    added: u64,
    changed: u64,
    deleted: u64,
    changes_hash: u64 = 0,
    status: BuildStatus = .ok,

    pub fn write(self: StageBatchEnd, out: *[prefix_size + stage_batch_end_size]u8) void {
        writePrefix(out[0..prefix_size], .stage_batch_end, 0, stage_batch_end_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u16, body[0..2], self.stage, .little);
        std.mem.writeInt(u64, body[2..10], self.generation, .little);
        std.mem.writeInt(u64, body[10..18], self.added, .little);
        std.mem.writeInt(u64, body[18..26], self.changed, .little);
        std.mem.writeInt(u64, body[26..34], self.deleted, .little);
        std.mem.writeInt(u64, body[34..42], self.changes_hash, .little);
        body[42] = @intFromEnum(self.status);
    }

    pub fn read(payload: []const u8) ReadError!StageBatchEnd {
        if (payload.len != stage_batch_end_size) return error.LengthMismatch;
        if (payload[42] > 2) return error.InvalidBuild;
        return .{
            .stage = std.mem.readInt(u16, payload[0..2], .little),
            .generation = std.mem.readInt(u64, payload[2..10], .little),
            .added = std.mem.readInt(u64, payload[10..18], .little),
            .changed = std.mem.readInt(u64, payload[18..26], .little),
            .deleted = std.mem.readInt(u64, payload[26..34], .little),
            .changes_hash = std.mem.readInt(u64, payload[34..42], .little),
            .status = @enumFromInt(payload[42]),
        };
    }
};

// ---------------------------------------------------------------- app-published batches

/// `APP_BATCH_START`: `u64 batch_id`, `u16 stage`, `u16 flags`, `u64 started_ns`.
pub const app_batch_start_size = 20;

/// `APP_BATCH_START.flags` bit 0: the batch supplies each file's content hash, size and mtime in
/// `APP_BATCH_FILE`. The daemon verifies the stat before trusting the hash and hashes the file itself when the stat
/// disagrees, so a supplied identity can never describe bytes the daemon did not see.
pub const app_batch_flag_hash: u16 = 1;

/// `APP_BATCH_FILE`'s fixed header: `u64 batch_id`, `u8 change`, `u16 name_len`, then the name bytes.
pub const app_batch_file_header_size = 11;

/// The extended header a batch with `app_batch_flag_hash` sends: the 11-byte header followed by
/// `u64 content_hash, u64 size_bytes, u64 mtime_ns`, then the name bytes. The three values are what the app saw when
/// it hashed the file; the daemon compares them with its own stat and falls back to hashing on any difference.
pub const app_batch_file_header_size_hash = 11 + 8 + 8 + 8;

/// `APP_BATCH_END`: `u64 batch_id`, `u8 status`.
pub const app_batch_end_size = 9;

/// What an app did to one path in its batch. `upsert` is a file it wrote (the daemon hashes it); `delete` is a
/// file it removed. The daemon never scans for the files in between: the app names what it produced.
pub const AppChange = enum(u8) {
    upsert = 0,
    delete = 1,
};

/// `APP_BATCH_START` (kind `0x13`, protocol `0x0106`), client to server.
///
/// `stage` is the stage this batch **produces**, not the stage the connection consumes: a compiler may subscribe
/// at stage 0 (the source stream) and publish its output as stage 1. Several batches may be open at once on one
/// connection, which is why every frame carries `batch_id`.
pub const AppBatchStart = struct {
    batch_id: u64,
    stage: u16,
    /// Reserved; refused when set.
    flags: u16 = 0,
    /// The app's clock, diagnostics only (ordering is `batch_id`, never a timestamp).
    started_ns: u64 = 0,

    pub fn write(self: AppBatchStart, out: *[prefix_size + app_batch_start_size]u8) void {
        writePrefix(out[0..prefix_size], .app_batch_start, 0, app_batch_start_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u64, body[0..8], self.batch_id, .little);
        std.mem.writeInt(u16, body[8..10], self.stage, .little);
        std.mem.writeInt(u16, body[10..12], self.flags, .little);
        std.mem.writeInt(u64, body[12..20], self.started_ns, .little);
    }

    pub fn read(payload: []const u8) ReadError!AppBatchStart {
        if (payload.len != app_batch_start_size) return error.LengthMismatch;
        const flags = std.mem.readInt(u16, payload[10..12], .little);
        if (flags & ~app_batch_flag_hash != 0) return error.UnsupportedFlags;
        const stage = std.mem.readInt(u16, payload[8..10], .little);
        if (stage > max_stage) return error.InvalidAppBatch;
        return .{
            .batch_id = std.mem.readInt(u64, payload[0..8], .little),
            .stage = stage,
            .flags = flags,
            .started_ns = std.mem.readInt(u64, payload[12..20], .little),
        };
    }
};

/// `APP_BATCH_FILE` (kind `0x14`, protocol `0x0106`), client to server. Self-delimiting:
/// `length == app_batch_file_header_size + name_len`, and `name` is borrowed from the payload.
pub const AppBatchFile = struct {
    batch_id: u64,
    change: AppChange,
    name: []const u8,
    /// Present only when the batch declared `app_batch_flag_hash`: the identity the app computed for the file.
    identity: ?AppFileIdentity = null,

    pub fn write(self: AppBatchFile, out: []u8) void {
        const header: usize = if (self.identity == null) app_batch_file_header_size else app_batch_file_header_size_hash;
        std.debug.assert(out.len == prefix_size + header + self.name.len);
        writePrefix(out[0..prefix_size], .app_batch_file, 0, @intCast(header + self.name.len));
        const body = out[prefix_size..];
        std.mem.writeInt(u64, body[0..8], self.batch_id, .little);
        body[8] = @intFromEnum(self.change);
        std.mem.writeInt(u16, body[9..11], @intCast(self.name.len), .little);
        if (self.identity) |identity| {
            std.mem.writeInt(u64, body[11..19], identity.content_hash, .little);
            std.mem.writeInt(u64, body[19..27], identity.size_bytes, .little);
            std.mem.writeInt(u64, body[27..35], identity.mtime_ns, .little);
        }
        @memcpy(body[header..][0..self.name.len], self.name);
    }

    pub fn read(payload: []const u8) ReadError!AppBatchFile {
        if (payload.len < app_batch_file_header_size) return error.LengthMismatch;
        const name_length = std.mem.readInt(u16, payload[9..11], .little);
        if (name_length == 0) return error.InvalidAppBatch;
        if (payload[8] > 1) return error.InvalidAppBatch;
        const with_identity = payload.len == app_batch_file_header_size_hash + name_length;
        const without_identity = payload.len == app_batch_file_header_size + name_length;
        if (!with_identity and !without_identity) return error.LengthMismatch;
        const header: usize = if (with_identity) app_batch_file_header_size_hash else app_batch_file_header_size;
        return .{
            .batch_id = std.mem.readInt(u64, payload[0..8], .little),
            .change = @enumFromInt(payload[8]),
            .name = payload[header..],
            .identity = if (with_identity) .{
                .content_hash = std.mem.readInt(u64, payload[11..19], .little),
                .size_bytes = std.mem.readInt(u64, payload[19..27], .little),
                .mtime_ns = std.mem.readInt(u64, payload[27..35], .little),
            } else null,
        };
    }
};

/// The identity an app reports for one file it wrote: content hash, size and modification time as it saw them.
pub const AppFileIdentity = struct {
    content_hash: u64,
    size_bytes: u64,
    mtime_ns: u64,
};

/// `APP_BATCH_END` (kind `0x15`, protocol `0x0106`), client to server. `status` is the builder's vocabulary:
/// a failed or cancelled batch is discarded and never reaches the stage state.
pub const AppBatchEnd = struct {
    batch_id: u64,
    status: BuildStatus = .ok,

    pub fn write(self: AppBatchEnd, out: *[prefix_size + app_batch_end_size]u8) void {
        writePrefix(out[0..prefix_size], .app_batch_end, 0, app_batch_end_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u64, body[0..8], self.batch_id, .little);
        body[8] = @intFromEnum(self.status);
    }

    pub fn read(payload: []const u8) ReadError!AppBatchEnd {
        if (payload.len != app_batch_end_size) return error.LengthMismatch;
        if (payload[8] > 2) return error.InvalidAppBatch;
        return .{
            .batch_id = std.mem.readInt(u64, payload[0..8], .little),
            .status = @enumFromInt(payload[8]),
        };
    }
};

// ---------------------------------------------------------------- the client's identity

/// `CLIENT_INFO`'s fixed header: `u32 pid`, `u16 name_len`, then the name bytes, then `u16 version_len` and the
/// version bytes.
pub const client_info_header_size = 6;

/// The longest name and version a `CLIENT_INFO` may carry. A name is a program's short name
/// (`jcodebuddy-watch`, `fsmeta-cli`) and a version is its own version string; both are shown in `root status`, so
/// they are bounded rather than trusted.
pub const client_info_max_name = 64;
pub const client_info_max_version = 32;

/// `CLIENT_INFO` (kind `0x16`, protocol `0x0108`), client to server, **optional**: what the client calls itself.
///
/// The kernel cannot answer "which program is this" on every platform — Windows `AF_UNIX` answers nothing at all —
/// so the identity is the client's own claim. It is **diagnostic**: the daemon displays it and never makes a policy
/// decision from it (the peer credentials and the socket mode remain the trust boundary).
///
/// A client sends it only when the server's `HELLO` announces at least `0x0108` (its own minor is not the test — an
/// old daemon would end the connection on an unknown kind), immediately after its own `HELLO` and before
/// `SUBSCRIBE`, so the identity is known before a slow replay starts. The daemon records the **first** frame it reads
/// and ignores later ones; a client that does not send it is simply anonymous.
pub const ClientInfo = struct {
    /// The client's own process id, `0` when it has none to report.
    pid: u32 = 0,
    name: []const u8,
    version: []const u8 = "",

    pub fn payloadSize(self: ClientInfo) usize {
        return client_info_header_size + self.name.len + 2 + self.version.len;
    }

    pub fn write(self: ClientInfo, out: []u8) void {
        std.debug.assert(out.len == prefix_size + self.payloadSize());
        writePrefix(out[0..prefix_size], .client_info, 0, @intCast(self.payloadSize()));
        const body = out[prefix_size..];
        std.mem.writeInt(u32, body[0..4], self.pid, .little);
        std.mem.writeInt(u16, body[4..6], @intCast(self.name.len), .little);
        @memcpy(body[client_info_header_size..][0..self.name.len], self.name);
        const after_name = client_info_header_size + self.name.len;
        std.mem.writeInt(u16, body[after_name..][0..2], @intCast(self.version.len), .little);
        @memcpy(body[after_name + 2 ..][0..self.version.len], self.version);
    }

    /// Decode one payload. `name` and `version` borrow from `payload`; a caller that keeps them copies them.
    pub fn read(payload: []const u8) ReadError!ClientInfo {
        if (payload.len < client_info_header_size + 2) return error.LengthMismatch;
        const name_length = std.mem.readInt(u16, payload[4..6], .little);
        // A nameless `CLIENT_INFO` says nothing, so it is malformed rather than a silent no-op.
        if (name_length == 0 or name_length > client_info_max_name) return error.InvalidClientInfo;
        const after_name = client_info_header_size + name_length;
        if (payload.len < after_name + 2) return error.LengthMismatch;
        const version_length = std.mem.readInt(u16, payload[after_name..][0..2], .little);
        if (version_length > client_info_max_version) return error.InvalidClientInfo;
        if (payload.len != after_name + 2 + version_length) return error.LengthMismatch;
        return .{
            .pid = std.mem.readInt(u32, payload[0..4], .little),
            .name = payload[client_info_header_size..][0..name_length],
            .version = payload[after_name + 2 ..][0..version_length],
        };
    }
};

// ---------------------------------------------------------------- one-shot queries

/// What a `QUERY` asks for. The commands are the CLI's: `match` (with `paths_only` for `find`), `changed` and
/// `reconcile` (`FORMAT.socket.md` § QUERIES).
pub const QueryCommand = enum(u8) {
    match = 0,
    changed = 1,
    reconcile = 2,
};

/// `QUERY.flags` bit 0: answer with the CLI's JSON document (`QUERY_JSON`) instead of the typed rows.
pub const query_flag_json: u8 = 0x01;
/// `QUERY.flags` bit 1: `find` — the JSON document is the names array instead of the entry objects. The typed rows
/// are identical either way, because an entry carries the name it belongs to.
pub const query_flag_paths_only: u8 = 0x02;
/// Every bit this implementation defines. Anything else is refused rather than ignored.
pub const query_flags_known: u8 = query_flag_json | query_flag_paths_only;

/// `QUERY`'s fixed header: `u8 command`, `u8 flags`, `u16 pattern_len`, `u16 since_len`, `u16 reserved`,
/// `u64 from`, `u64 to`, then the pattern bytes, the since bytes and (for `reconcile`) the include/exclude section.
pub const query_header_size = 24;

/// The longest pattern and `--since` string a `QUERY` may carry. Both are human-given and short; a frame that
/// claims more is a broken frame, and the frame limit is not the only bound worth having.
pub const query_max_pattern = 4096;
pub const query_max_since = 64;

/// `QUERY_END`: `u64 count`, `u64 added`, `u64 changed`, `u64 deleted`, `u64 generation`. The three split counts are
/// zero outside `reconcile`, and `generation` is the state the answer describes.
pub const query_end_size = 40;

/// A `QUERY` (kind `0x17`, protocol `0x0109`), client to server, in place of `SUBSCRIBE` on its own connection.
///
/// The commands are the CLI's, executed against the root's on-disk trio (and batch archive for `reconcile`), so a
/// client gets the same answer the CLI would print without reading `files.meta`/`files.txt` itself. The server
/// answers with `QUERY_ENTRY` frames and a `QUERY_END`, or with one `QUERY_JSON` document when `json` is set.
///
/// A query is **one-shot**: it does not subscribe, never wakes a sleeping root, and the connection ends after the
/// answer. A client that needs live changes subscribes (possibly on a second connection) as before.
pub const Query = struct {
    command: QueryCommand,
    flags: u8 = 0,
    pattern: []const u8 = "",
    since: []const u8 = "",
    /// `reconcile`: the consumer's generation, and the inclusive upper bound (`0` = the newest batch).
    from: u64 = 0,
    to: u64 = 0,
    /// `reconcile`: the include/exclude section after the strings, in `SUBSCRIBE`'s layout. Empty is pass-all.
    filter_section: []const u8 = "",

    pub fn wantsJson(self: Query) bool {
        return self.flags & query_flag_json != 0;
    }

    pub fn pathsOnly(self: Query) bool {
        return self.flags & query_flag_paths_only != 0;
    }

    pub fn payloadSize(self: Query) usize {
        return query_header_size + self.pattern.len + self.since.len + self.filter_section.len;
    }

    pub fn write(self: Query, out: []u8) void {
        std.debug.assert(out.len == prefix_size + self.payloadSize());
        writePrefix(out[0..prefix_size], .query, 0, @intCast(self.payloadSize()));
        const body = out[prefix_size..];
        body[0] = @intFromEnum(self.command);
        body[1] = self.flags;
        std.mem.writeInt(u16, body[2..4], @intCast(self.pattern.len), .little);
        std.mem.writeInt(u16, body[4..6], @intCast(self.since.len), .little);
        std.mem.writeInt(u16, body[6..8], 0, .little);
        std.mem.writeInt(u64, body[8..16], self.from, .little);
        std.mem.writeInt(u64, body[16..24], self.to, .little);
        var at: usize = query_header_size;
        @memcpy(body[at..][0..self.pattern.len], self.pattern);
        at += self.pattern.len;
        @memcpy(body[at..][0..self.since.len], self.since);
        at += self.since.len;
        @memcpy(body[at..][0..self.filter_section.len], self.filter_section);
    }

    /// Decode one payload. `pattern`, `since` and `filter_section` borrow from `payload`; a caller that keeps them
    /// copies them.
    pub fn read(payload: []const u8) ReadError!Query {
        if (payload.len < query_header_size) return error.LengthMismatch;
        const command = switch (payload[0]) {
            0 => QueryCommand.match,
            1 => QueryCommand.changed,
            2 => QueryCommand.reconcile,
            else => return error.InvalidQuery,
        };
        const flags = payload[1];
        if (flags & ~query_flags_known != 0) return error.InvalidQuery;
        if (std.mem.readInt(u16, payload[6..8], .little) != 0) return error.InvalidQuery;
        const pattern_len = std.mem.readInt(u16, payload[2..4], .little);
        const since_len = std.mem.readInt(u16, payload[4..6], .little);
        if (pattern_len > query_max_pattern or since_len > query_max_since) return error.InvalidQuery;
        const at = query_header_size;
        if (payload.len < at + pattern_len + since_len) return error.LengthMismatch;
        return .{
            .command = command,
            .flags = flags,
            .pattern = payload[at..][0..pattern_len],
            .since = payload[at + pattern_len ..][0..since_len],
            .from = std.mem.readInt(u64, payload[8..16], .little),
            .to = std.mem.readInt(u64, payload[16..24], .little),
            .filter_section = payload[at + pattern_len + since_len ..],
        };
    }
};

/// The commit of a typed answer (kind `0x19`, protocol `0x0109`). A client that received its rows applies them when
/// this frame arrives, for the same reason a batch is not applied before `END_BATCH`: a half-read answer must not be
/// mistaken for the whole one.
pub const QueryEnd = struct {
    count: u64,
    added: u64 = 0,
    changed: u64 = 0,
    deleted: u64 = 0,
    generation: u64 = 0,

    pub fn write(self: QueryEnd, out: *[prefix_size + query_end_size]u8) void {
        writePrefix(out[0..prefix_size], .query_end, 0, query_end_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u64, body[0..8], self.count, .little);
        std.mem.writeInt(u64, body[8..16], self.added, .little);
        std.mem.writeInt(u64, body[16..24], self.changed, .little);
        std.mem.writeInt(u64, body[24..32], self.deleted, .little);
        std.mem.writeInt(u64, body[32..40], self.generation, .little);
    }

    pub fn read(payload: []const u8) ReadError!QueryEnd {
        if (payload.len != query_end_size) return error.LengthMismatch;
        return .{
            .count = std.mem.readInt(u64, payload[0..8], .little),
            .added = std.mem.readInt(u64, payload[8..16], .little),
            .changed = std.mem.readInt(u64, payload[16..24], .little),
            .deleted = std.mem.readInt(u64, payload[24..32], .little),
            .generation = std.mem.readInt(u64, payload[32..40], .little),
        };
    }
};

// ---------------------------------------------------------------- the handshake

pub const Role = enum(u8) { server = 0, client = 1 };

pub const Capabilities = struct {
    pub const snapshot: u8 = 0x01;
    pub const changes_hash: u8 = 0x02;
    /// Bits a peer may ignore. Anything outside this mask and outside `known` is refused when required.
    pub const known: u8 = snapshot | changes_hash;
};

/// `HELLO`: protocol version, layout, hash, role, capabilities, the newest batch known, and the frame limit.
pub const Hello = struct {
    protocol: u16,
    entry_size: u16,
    hash_algorithm: u8,
    role: Role,
    capabilities: u8,
    generation: u64,
    max_frame_bytes: u64,

    pub fn write(self: Hello, out: *[prefix_size + hello_size]u8) void {
        writePrefix(out[0..prefix_size], .hello, 0, hello_size);
        const body = out[prefix_size..];
        std.mem.writeInt(u16, body[0..2], self.protocol, .little);
        std.mem.writeInt(u16, body[2..4], self.entry_size, .little);
        body[4] = self.hash_algorithm;
        body[5] = @intFromEnum(self.role);
        body[6] = self.capabilities;
        body[7] = 0;
        std.mem.writeInt(u64, body[8..16], self.generation, .little);
        std.mem.writeInt(u64, body[16..24], self.max_frame_bytes, .little);
    }

    pub fn read(payload: []const u8) ReadError!Hello {
        if (payload.len != hello_size) return error.LengthMismatch;
        return .{
            .protocol = std.mem.readInt(u16, payload[0..2], .little),
            .entry_size = std.mem.readInt(u16, payload[2..4], .little),
            .hash_algorithm = payload[4],
            .role = switch (payload[5]) {
                0 => .server,
                1 => .client,
                else => return error.InvalidEntry,
            },
            .capabilities = payload[6],
            .generation = std.mem.readInt(u64, payload[8..16], .little),
            .max_frame_bytes = std.mem.readInt(u64, payload[16..24], .little),
        };
    }
};

/// Which side refuses a greeting, and with which verdict word. The names are the file format's, so a client reports
/// one vocabulary for a bad trio and a bad peer.
pub const HelloVerdict = enum {
    ok,
    unsupported_version,
    unsupported_entry_size,
    unsupported_hash,
    unsupported_capability,
};

pub fn checkHello(ours: Hello, theirs: Hello) HelloVerdict {
    if (theirs.entry_size != format.entry_size) return .unsupported_entry_size;
    if (theirs.hash_algorithm != 0) return .unsupported_hash;
    if ((theirs.protocol >> 8) != (ours.protocol >> 8)) return .unsupported_version;
    if ((theirs.capabilities & ~Capabilities.known) != 0) return .unsupported_capability;
    return .ok;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a prefix round-trips, and the kinds cannot look like JSON" {
    var bytes: [prefix_size]u8 = undefined;
    writePrefix(&bytes, .change_entry, 0, 100);
    const frame = try readPrefix(&bytes);
    try testing.expectEqual(Kind.change_entry, frame.kind);
    try testing.expectEqual(@as(u32, 100), frame.length);

    var kind: u16 = 0x01;
    while (kind <= 0x15) : (kind += 1) {
        var prefix: [prefix_size]u8 = undefined;
        writePrefix(&prefix, Kind.fromInt(kind).?, 0, 0);
        try testing.expect(prefix[0] < 0x7B);
        try testing.expectEqual(@as(u8, 0), prefix[1]);
    }
}

test "the reserved multipart bit is refused, not ignored" {
    var bytes: [prefix_size]u8 = undefined;
    writePrefix(&bytes, .change_entry, FLAG_MULTIPART, 64);
    try testing.expectError(error.UnsupportedFlags, readPrefix(&bytes));
}

test "an unknown kind and an oversized frame are refused" {
    var bytes: [prefix_size]u8 = undefined;
    std.mem.writeInt(u16, bytes[0..2], 0x7A, .little);
    std.mem.writeInt(u16, bytes[2..4], 0, .little);
    std.mem.writeInt(u32, bytes[4..8], 0, .little);
    try testing.expectError(error.UnknownKind, readPrefix(&bytes));

    writePrefix(&bytes, .ping, 0, max_frame + 1);
    try testing.expectError(error.FrameTooLarge, readPrefix(&bytes));
}

test "a change entry is self-delimiting: its name length must match the payload" {
    var entry = std.mem.zeroes(format.Entry);
    entry.name_hash = format.wyhash("a.txt");
    entry.content_hash = 0xabc;
    entry.size_bytes = 5;
    entry.flags_word = format.flags.regular_file | format.flags.content_known | 0x20;

    var bytes: [prefix_size + format.entry_size + 5]u8 = undefined;
    writeChangeEntry(&bytes, entry, "a.txt");

    const frame = try readPrefix(bytes[0..prefix_size]);
    try testing.expectEqual(@as(u32, format.entry_size + 5), frame.length);
    const change = try readChangeEntry(bytes[prefix_size..][0..frame.length]);
    try testing.expectEqualStrings("a.txt", change.name);
    try testing.expectEqual(@as(u64, 0xabc), change.entry.content_hash);
    try testing.expectEqual(@as(u32, 5), change.entry.name_length);
}

test "a change entry with no change bit, or two, is refused" {
    var plain = std.mem.zeroes(format.Entry);
    plain.flags_word = format.flags.regular_file;
    plain.name_length = 1;
    var payload: [format.entry_size + 1]u8 = undefined;
    plain.encode(payload[0..format.entry_size]);
    payload[format.entry_size] = 'x';
    try testing.expectError(error.InvalidEntry, readChangeEntry(&payload));

    plain.flags_word = format.flags.regular_file | 0x60; // added and changed
    plain.encode(payload[0..format.entry_size]);
    try testing.expectError(error.InvalidEntry, readChangeEntry(&payload));
}

test "a greeting round-trips and is checked in the file format's vocabulary" {
    const ours = Hello{
        .protocol = protocol,
        .entry_size = format.entry_size,
        .hash_algorithm = 0,
        .role = .client,
        .capabilities = 0,
        .generation = 14,
        .max_frame_bytes = max_frame,
    };
    var bytes: [prefix_size + hello_size]u8 = undefined;
    ours.write(&bytes);
    const frame = try readPrefix(bytes[0..prefix_size]);
    try testing.expectEqual(Kind.hello, frame.kind);
    try testing.expectEqual(@as(u32, hello_size), frame.length);

    const theirs = try Hello.read(bytes[prefix_size..]);
    try testing.expectEqual(@as(u64, 14), theirs.generation);
    try testing.expectEqual(HelloVerdict.ok, checkHello(ours, theirs));

    var wrong_entry = ours;
    wrong_entry.entry_size = 48;
    try testing.expectEqual(HelloVerdict.unsupported_entry_size, checkHello(ours, wrong_entry));

    var wrong_hash = ours;
    wrong_hash.hash_algorithm = 1;
    try testing.expectEqual(HelloVerdict.unsupported_hash, checkHello(ours, wrong_hash));

    var wrong_major = ours;
    wrong_major.protocol = 0x0200;
    try testing.expectEqual(HelloVerdict.unsupported_version, checkHello(ours, wrong_major));

    var newer_minor = ours;
    newer_minor.protocol = 0x0101;
    try testing.expectEqual(HelloVerdict.ok, checkHello(ours, newer_minor));

    var unknown_capability = ours;
    unknown_capability.capabilities = 0x80;
    try testing.expectEqual(HelloVerdict.unsupported_capability, checkHello(ours, unknown_capability));
}

test "the state frame is fourteen bytes and round-trips its four fields" {
    var bytes: [prefix_size + state_size]u8 = undefined;
    const frame = State{ .state = 2, .reason = 1, .idle_timeout_ms = 300_000, .head_batch = 42 };
    frame.write(&bytes);

    try testing.expectEqual(@as(u8, 0x09), bytes[0]);
    try testing.expectEqual(@as(u32, state_size), std.mem.readInt(u32, bytes[4..8], .little));

    const prefix = try readPrefix(bytes[0..prefix_size]);
    try testing.expectEqual(Kind.state, prefix.kind);
    try testing.expectEqual(@as(u32, 14), prefix.length);

    const read_back = try State.read(bytes[prefix_size..]);
    try testing.expectEqual(@as(u8, 2), read_back.state);
    try testing.expectEqual(@as(u8, 1), read_back.reason);
    try testing.expectEqual(@as(u32, 300_000), read_back.idle_timeout_ms);
    try testing.expectEqual(@as(u64, 42), read_back.head_batch);
}

test "a state or reason outside the documented tables is refused, not guessed" {
    var payload: [state_size]u8 = undefined;
    @memset(&payload, 0);
    payload[0] = 4; // there is no fifth state
    try testing.expectError(error.InvalidState, State.read(&payload));

    payload[0] = 3;
    payload[1] = 5; // there is no sixth reason
    try testing.expectError(error.InvalidState, State.read(&payload));

    payload[1] = 4; // the whole table, and nothing beyond it
    _ = try State.read(&payload);

    // A short payload is a length mismatch, not a partially-read state.
    try testing.expectError(error.LengthMismatch, State.read(payload[0 .. state_size - 1]));
}

test "the staged-build frames round-trip their documented payloads" {
    var started_bytes: [prefix_size + build_started_size]u8 = undefined;
    (BuildStarted{ .generation = 42 }).write(&started_bytes);
    try testing.expectEqual(Kind.build_started, (try readPrefix(started_bytes[0..prefix_size])).kind);
    try testing.expectEqual(@as(u64, 42), (try BuildStarted.read(started_bytes[prefix_size..])).generation);

    var done_bytes: [prefix_size + build_done_size]u8 = undefined;
    (BuildDone{ .generation = 42, .status = .failed }).write(&done_bytes);
    try testing.expectEqual(Kind.build_done, (try readPrefix(done_bytes[0..prefix_size])).kind);
    const done = try BuildDone.read(done_bytes[prefix_size..]);
    try testing.expectEqual(@as(u64, 42), done.generation);
    try testing.expectEqual(BuildStatus.failed, done.status);

    var ready_bytes: [prefix_size + stage_ready_size]u8 = undefined;
    (StageReady{ .stage = 2, .head_batch = 17, .released_through = 16 }).write(&ready_bytes);
    try testing.expectEqual(Kind.stage_ready, (try readPrefix(ready_bytes[0..prefix_size])).kind);
    const ready = try StageReady.read(ready_bytes[prefix_size..]);
    try testing.expectEqual(@as(u16, 2), ready.stage);
    try testing.expectEqual(@as(u64, 17), ready.head_batch);
    try testing.expectEqual(@as(u64, 16), ready.released_through);

    // A wrong length and a status outside the table are refused, not guessed.
    try testing.expectError(error.LengthMismatch, BuildStarted.read(ready_bytes[prefix_size..][0..7]));
    try testing.expectError(error.LengthMismatch, StageReady.read(done_bytes[prefix_size..]));
    var bad_status = done_bytes[prefix_size..];
    bad_status[8] = 3;
    try testing.expectError(error.InvalidBuild, BuildDone.read(bad_status));
}

test "the stage batch frames round-trip, and the entry keeps CHANGE_ENTRY's payload" {
    var start_bytes: [prefix_size + stage_batch_start_size]u8 = undefined;
    (StageBatchStart{ .stage = 1, .generation = 7, .parent = 6, .started_ns = 99 }).write(&start_bytes);
    try testing.expectEqual(Kind.stage_batch_start, (try readPrefix(start_bytes[0..prefix_size])).kind);
    const start = try StageBatchStart.read(start_bytes[prefix_size..]);
    try testing.expectEqual(@as(u16, 1), start.stage);
    try testing.expectEqual(@as(u64, 7), start.generation);

    var entry = std.mem.zeroes(format.Entry);
    entry.flags_word = format.flags.regular_file | format.flags.content_known | 0x20;
    var entry_bytes: [prefix_size + format.entry_size + 5]u8 = undefined;
    writeChangeEntryAs(&entry_bytes, .stage_change_entry, entry, "A.jar");
    const entry_frame = try readPrefix(entry_bytes[0..prefix_size]);
    try testing.expectEqual(Kind.stage_change_entry, entry_frame.kind);
    const change = try readChangeEntry(entry_bytes[prefix_size..][0..entry_frame.length]);
    try testing.expectEqualStrings("A.jar", change.name);

    var end_bytes: [prefix_size + stage_batch_end_size]u8 = undefined;
    (StageBatchEnd{ .stage = 1, .generation = 7, .added = 2, .changed = 1, .deleted = 0 }).write(&end_bytes);
    try testing.expectEqual(Kind.stage_batch_end, (try readPrefix(end_bytes[0..prefix_size])).kind);
    const end = try StageBatchEnd.read(end_bytes[prefix_size..]);
    try testing.expectEqual(@as(u64, 2), end.added);
    try testing.expectEqual(BuildStatus.ok, end.status);

    var bad_status = end_bytes[prefix_size..];
    bad_status[42] = 3;
    try testing.expectError(error.InvalidBuild, StageBatchEnd.read(bad_status));
}

test "the app batch frames round-trip, and malformed batches are refused" {
    var start_bytes: [prefix_size + app_batch_start_size]u8 = undefined;
    (AppBatchStart{ .batch_id = 9, .stage = 1, .started_ns = 77 }).write(&start_bytes);
    try testing.expectEqual(Kind.app_batch_start, (try readPrefix(start_bytes[0..prefix_size])).kind);
    const start = try AppBatchStart.read(start_bytes[prefix_size..]);
    try testing.expectEqual(@as(u64, 9), start.batch_id);
    try testing.expectEqual(@as(u16, 1), start.stage);
    try testing.expectEqual(@as(u64, 77), start.started_ns);

    var bad_flags: [app_batch_start_size]u8 = undefined;
    @memcpy(&bad_flags, start_bytes[prefix_size..]);
    bad_flags[10] = 2; // bit 1 is still reserved; bit 0 now means "hashes are supplied".
    try testing.expectError(error.UnsupportedFlags, AppBatchStart.read(&bad_flags));
    var hashed_flags: [app_batch_start_size]u8 = undefined;
    @memcpy(&hashed_flags, start_bytes[prefix_size..]);
    hashed_flags[10] = @intCast(app_batch_flag_hash);
    try testing.expectEqual(app_batch_flag_hash, (try AppBatchStart.read(&hashed_flags)).flags);

    var identified: [prefix_size + app_batch_file_header_size_hash + 7]u8 = undefined;
    (AppBatchFile{ .batch_id = 9, .change = .upsert, .name = "A.class", .identity = .{
        .content_hash = 0x1234, .size_bytes = 512, .mtime_ns = 7,
    } }).write(&identified);
    const identified_prefix = try readPrefix(identified[0..prefix_size]);
    try testing.expectEqual(@as(u32, app_batch_file_header_size_hash + 7), identified_prefix.length);
    const with_identity = try AppBatchFile.read(identified[prefix_size..]);
    try testing.expectEqualStrings("A.class", with_identity.name);
    try testing.expectEqual(@as(u64, 0x1234), with_identity.identity.?.content_hash);
    try testing.expectEqual(@as(u64, 512), with_identity.identity.?.size_bytes);
    try testing.expectEqual(@as(u64, 7), with_identity.identity.?.mtime_ns);
    var bad_stage: [app_batch_start_size]u8 = undefined;
    @memcpy(&bad_stage, start_bytes[prefix_size..]);
    std.mem.writeInt(u16, bad_stage[8..10], max_stage + 1, .little);
    try testing.expectError(error.InvalidAppBatch, AppBatchStart.read(&bad_stage));

    var file_bytes: [prefix_size + app_batch_file_header_size + 7]u8 = undefined;
    (AppBatchFile{ .batch_id = 9, .change = .upsert, .name = "A.class" }).write(&file_bytes);
    const file_prefix = try readPrefix(file_bytes[0..prefix_size]);
    try testing.expectEqual(Kind.app_batch_file, file_prefix.kind);
    try testing.expectEqual(@as(u32, app_batch_file_header_size + 7), file_prefix.length);
    const file = try AppBatchFile.read(file_bytes[prefix_size..]);
    try testing.expectEqual(@as(u64, 9), file.batch_id);
    try testing.expectEqual(AppChange.upsert, file.change);
    try testing.expectEqualStrings("A.class", file.name);

    // A name length that disagrees with the payload, or a change outside the two states, is refused.
    var lying: [app_batch_file_header_size + 7]u8 = undefined;
    @memcpy(&lying, file_bytes[prefix_size..]);
    std.mem.writeInt(u16, lying[9..11], 8, .little);
    try testing.expectError(error.LengthMismatch, AppBatchFile.read(&lying));
    var bad_change: [app_batch_file_header_size + 7]u8 = undefined;
    @memcpy(&bad_change, file_bytes[prefix_size..]);
    bad_change[8] = 2;
    try testing.expectError(error.InvalidAppBatch, AppBatchFile.read(&bad_change));

    var end_bytes: [prefix_size + app_batch_end_size]u8 = undefined;
    (AppBatchEnd{ .batch_id = 9, .status = .cancelled }).write(&end_bytes);
    try testing.expectEqual(Kind.app_batch_end, (try readPrefix(end_bytes[0..prefix_size])).kind);
    try testing.expectEqual(BuildStatus.cancelled, (try AppBatchEnd.read(end_bytes[prefix_size..])).status);
    var bad_status = end_bytes[prefix_size..];
    bad_status[8] = 3;
    try testing.expectError(error.InvalidAppBatch, AppBatchEnd.read(bad_status));
}

test "a client info frame round-trips, and its two strings are bounded" {
    const name = "fsmeta-cli";
    const version = "1.2.3";
    const payload_size = client_info_header_size + name.len + 2 + version.len;
    var bytes: [prefix_size + payload_size]u8 = undefined;
    const info = ClientInfo{ .pid = 4321, .name = name, .version = version };
    try testing.expectEqual(payload_size, info.payloadSize());
    info.write(&bytes);
    const prefix = try readPrefix(bytes[0..prefix_size]);
    try testing.expectEqual(Kind.client_info, prefix.kind);
    try testing.expectEqual(@as(u32, payload_size), prefix.length);
    const read_back = try ClientInfo.read(bytes[prefix_size..]);
    try testing.expectEqual(@as(u32, 4321), read_back.pid);
    try testing.expectEqualStrings(name, read_back.name);
    try testing.expectEqualStrings(version, read_back.version);

    // The version is optional: a client without one sends an empty string, not a shorter frame.
    const bare_size = client_info_header_size + 3 + 2;
    var without_version: [prefix_size + bare_size]u8 = undefined;
    (ClientInfo{ .name = "app" }).write(&without_version);
    const bare = try ClientInfo.read(without_version[prefix_size..]);
    try testing.expectEqualStrings("app", bare.name);
    try testing.expectEqualStrings("", bare.version);
    try testing.expectEqual(@as(u32, 0), bare.pid);

    // A nameless frame says nothing, so it is malformed; a length past its cap is refused rather than truncated.
    var nameless: [bare_size]u8 = undefined;
    @memcpy(&nameless, without_version[prefix_size..]);
    std.mem.writeInt(u16, nameless[4..6], 0, .little);
    try testing.expectError(error.InvalidClientInfo, ClientInfo.read(&nameless));

    var long_name: [client_info_header_size + 2]u8 = undefined;
    std.mem.writeInt(u32, long_name[0..4], 0, .little);
    std.mem.writeInt(u16, long_name[4..6], client_info_max_name + 1, .little);
    try testing.expectError(error.InvalidClientInfo, ClientInfo.read(&long_name));

    // A payload one byte short of what its own lengths claim is a refusal, never a truncated read — and the same
    // holds for a length that disagrees with the frame at all.
    var truncated: [prefix_size + payload_size - 1]u8 = undefined;
    @memcpy(&truncated, bytes[0 .. prefix_size + payload_size - 1]);
    try testing.expectError(error.LengthMismatch, ClientInfo.read(truncated[prefix_size..]));
    try testing.expectError(error.LengthMismatch, ClientInfo.read(bytes[prefix_size..][0..4]));
}

test "a query round-trips all three commands, its two strings and its filter section" {
    const pattern = "**/*.md";
    const since = "1h";

    // `match` with a pattern, a `--since` and the json flag: every field present, nothing optionalized away.
    const match_size = prefix_size + query_header_size + pattern.len + since.len;
    var match_bytes: [match_size]u8 = undefined;
    const match_query = Query{
        .command = .match,
        .flags = query_flag_json | query_flag_paths_only,
        .pattern = pattern,
        .since = since,
    };
    try testing.expectEqual(@as(usize, query_header_size + pattern.len + since.len), match_query.payloadSize());
    match_query.write(&match_bytes);
    const match_prefix = try readPrefix(match_bytes[0..prefix_size]);
    try testing.expectEqual(Kind.query, match_prefix.kind);
    try testing.expectEqual(@as(u32, query_header_size + pattern.len + since.len), match_prefix.length);
    const match_back = try Query.read(match_bytes[prefix_size..]);
    try testing.expectEqual(QueryCommand.match, match_back.command);
    try testing.expect(match_back.wantsJson());
    try testing.expect(match_back.pathsOnly());
    try testing.expectEqualStrings(pattern, match_back.pattern);
    try testing.expectEqualStrings(since, match_back.since);
    try testing.expectEqual(@as(usize, 0), match_back.filter_section.len);

    // `reconcile` carries the range and the include/exclude section, which is the SUBSCRIBE filter layout verbatim.
    const filter = [_]u8{ 1, 0, 4, 0, 'd', 'o', 'c', 's', 0, 0 };
    const reconcile_size = prefix_size + query_header_size + filter.len;
    var reconcile_bytes: [reconcile_size]u8 = undefined;
    const reconcile_query = Query{
        .command = .reconcile,
        .from = 41,
        .to = 43,
        .filter_section = &filter,
    };
    reconcile_query.write(&reconcile_bytes);
    const reconcile_back = try Query.read(reconcile_bytes[prefix_size..]);
    try testing.expectEqual(QueryCommand.reconcile, reconcile_back.command);
    try testing.expectEqual(@as(u64, 41), reconcile_back.from);
    try testing.expectEqual(@as(u64, 43), reconcile_back.to);
    try testing.expectEqualSlices(u8, &filter, reconcile_back.filter_section);
    try testing.expectEqual(false, reconcile_back.wantsJson());

    // `changed`: no pattern, a since string, from/to zero.
    var changed_bytes: [prefix_size + query_header_size + since.len]u8 = undefined;
    (Query{ .command = .changed, .since = since }).write(&changed_bytes);
    const changed_back = try Query.read(changed_bytes[prefix_size..]);
    try testing.expectEqual(QueryCommand.changed, changed_back.command);
    try testing.expectEqualStrings(since, changed_back.since);
    try testing.expectEqual(@as(usize, 0), changed_back.pattern.len);

    // A command byte outside the three, a reserved flag, a non-zero reserved word, a name longer than the stage
    // header claims and a truncated payload are all refused: the layout is exact, never "best effort".
    var bad_command: [query_header_size]u8 = undefined;
    @memcpy(&bad_command, reconcile_bytes[prefix_size..][0..query_header_size]);
    bad_command[0] = 3;
    try testing.expectError(error.InvalidQuery, Query.read(&bad_command));
    var bad_flags: [query_header_size]u8 = undefined;
    @memcpy(&bad_flags, &bad_command);
    bad_flags[0] = 0;
    bad_flags[1] = 0x80;
    try testing.expectError(error.InvalidQuery, Query.read(&bad_flags));
    var bad_reserved: [query_header_size]u8 = undefined;
    @memcpy(&bad_reserved, &bad_flags);
    bad_reserved[1] = 0;
    bad_reserved[7] = 1;
    try testing.expectError(error.InvalidQuery, Query.read(&bad_reserved));
    var lying: [query_header_size + 4]u8 = undefined;
    @memcpy(lying[0..query_header_size], &bad_reserved);
    lying[query_header_size] = 0;
    lying[7] = 0;
    std.mem.writeInt(u16, lying[2..4], query_max_pattern + 1, .little);
    try testing.expectError(error.InvalidQuery, Query.read(&lying));
    try testing.expectError(error.LengthMismatch, Query.read(match_bytes[prefix_size..][0 .. match_bytes.len - prefix_size - 1]));
    try testing.expectError(error.LengthMismatch, Query.read(match_bytes[prefix_size..][0..8]));

    // The end frame is fixed and its five counters round-trip.
    var end_bytes: [prefix_size + query_end_size]u8 = undefined;
    const end = QueryEnd{ .count = 7, .added = 3, .changed = 2, .deleted = 2, .generation = 43 };
    end.write(&end_bytes);
    try testing.expectEqual(Kind.query_end, (try readPrefix(end_bytes[0..prefix_size])).kind);
    const end_back = try QueryEnd.read(end_bytes[prefix_size..]);
    try testing.expectEqual(@as(u64, 7), end_back.count);
    try testing.expectEqual(@as(u64, 3), end_back.added);
    try testing.expectEqual(@as(u64, 2), end_back.changed);
    try testing.expectEqual(@as(u64, 2), end_back.deleted);
    try testing.expectEqual(@as(u64, 43), end_back.generation);
    try testing.expectError(error.LengthMismatch, QueryEnd.read(end_bytes[prefix_size..][0 .. query_end_size - 1]));

    // And the four new kinds decode to themselves.
    try testing.expectEqual(Kind.query, Kind.fromInt(0x17).?);
    try testing.expectEqual(Kind.query_entry, Kind.fromInt(0x18).?);
    try testing.expectEqual(Kind.query_end, Kind.fromInt(0x19).?);
    try testing.expectEqual(Kind.query_json, Kind.fromInt(0x1A).?);
}

test "a git event is exactly twenty bytes, and a worktree event is the only variable one" {
    var payload: [git_event_size]u8 = undefined;
    const finish = GitEvent{
        .phase = .finish,
        .kind = .branch,
        .source = .metadata,
        .status = .ok,
        .head_batch = 42,
        .at_ms = 1_700_000_000_000,
    };
    try testing.expectEqual(@as(u32, 20), finish.payloadSize());
    finish.write(&payload);
    try testing.expectEqual(@as(u8, 1), payload[0]);
    try testing.expectEqual(@as(u8, 0), payload[1]);
    const read_back = try GitEvent.read(&payload);
    try testing.expectEqual(GitPhase.finish, read_back.phase);
    try testing.expectEqual(GitKind.branch, read_back.kind);
    try testing.expectEqual(@as(u64, 42), read_back.head_batch);
    try testing.expectEqual(@as(u64, 1_700_000_000_000), read_back.at_ms);
    try testing.expectEqualStrings("", read_back.path);

    // Every other fixed kind is 20 bytes too, and a stray byte is a length mismatch.
    var started = finish;
    started.phase = .start;
    started.status = .failed;
    started.write(&payload);
    try testing.expectEqual(GitStatus.failed, (try GitEvent.read(&payload)).status);
    var too_long: [git_event_size + 1]u8 = undefined;
    var copy = finish;
    copy.kind = .checkout;
    copy.write(too_long[0..git_event_size]);
    too_long[git_event_size] = 0;
    try testing.expectError(error.LengthMismatch, GitEvent.read(&too_long));

    // A worktree event carries its path, and `path_len = 0` is legal ("the path is no longer knowable").
    var buffer: [git_event_size + 4 + 9]u8 = undefined;
    var worktree = finish;
    worktree.kind = .worktree;
    worktree.path = "/w/tree";
    const with_path_size: usize = 24 + "/w/tree".len;
    try testing.expectEqual(@as(u32, with_path_size), worktree.payloadSize());
    worktree.write(buffer[0..with_path_size]);
    const with_path = try GitEvent.read(buffer[0..with_path_size]);
    try testing.expectEqualStrings("/w/tree", with_path.path);

    worktree.path = "";
    worktree.write(buffer[0..24]);
    try testing.expectEqual(@as(u32, 24), worktree.payloadSize());
    try testing.expectEqualStrings("", (try GitEvent.read(buffer[0..24])).path);

    // A worktree event that is only the fixed part, or whose path_len runs past the frame, is refused.
    try testing.expectError(error.LengthMismatch, GitEvent.read(buffer[0..git_event_size]));
    var lying: [git_event_size + 4 + 2]u8 = undefined;
    worktree.path = "ab";
    worktree.write(&lying);
    std.mem.writeInt(u32, lying[20..24], 99, .little);
    try testing.expectError(error.LengthMismatch, GitEvent.read(&lying));
    std.mem.writeInt(u32, lying[20..24], 1, .little); // a short path_len is also a mismatch, not a truncation
    try testing.expectError(error.LengthMismatch, GitEvent.read(&lying));

    // A value outside a documented table is refused, not guessed at.
    finish.write(&payload);
    payload[1] = 8; // there is no ninth kind
    try testing.expectError(error.InvalidGitEvent, GitEvent.read(&payload));
    payload[1] = 2;
    payload[3] = 3; // there is no fourth status
    try testing.expectError(error.InvalidGitEvent, GitEvent.read(&payload));
}
