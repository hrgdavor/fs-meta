// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
//! The four CLI queries — `match`, `find`, `changed`, `reconcile` — as **one executor**.
//!
//! The CLI and the socket protocol must answer the same question the same way, so neither owns the logic:
//! `fsmeta match` and a `QUERY{command=match}` both come through here. That is the whole reason this module is
//! separate from `query.zig` (the matcher) and from `reconcile.zig` (the fold): it is the only place that decides
//! *what a command means*, including the two range refusals and the shape of the JSON document.
//!
//! Four things are worth stating because they are easy to get wrong:
//!
//! - **A query answers from the trio on disk**, not from a live pass. On a sleeping root that is the last published
//!   generation, which is exactly what the CLI would answer; a client that needs the tree as it is *now* subscribes
//!   (which wakes the root) instead of querying it.
//! - **A concurrent publish is retried, not reported.** The engine writes `files.meta`, `files.txt` and then
//!   `files.json`, so a reader that lands in the middle sees a mixed generation and validation refuses it. That is a
//!   transient state, so `loadTrio` retries it a few times before giving up; a trio that stays invalid is real
//!   corruption and is reported.
//! - **An unparseable `--since` is an error, never "no filter".** Silently matching everything would answer a
//!   narrower question than the one asked (the CLI already refuses it, `runChanged` included).
//! - **A range refusal is data, not an exception.** `batch-too-old` and `batch-gap` carry the window they refused
//!   from, so the CLI can print the same sentence it always has and the protocol can map them to its own error codes
//!   (`2` and `3`).

const std = @import("std");
const batch_mod = @import("batch.zig");
const cache_mod = @import("cache.zig");
const filter_mod = @import("filter.zig");
const format = @import("format.zig");
const json_doc = @import("json_doc.zig");
const query = @import("query.zig");
const reconcile = @import("reconcile.zig");
const safe_dir = @import("safe_dir.zig");
const validate = @import("validate.zig");

/// The CLI command a request stands for. `find` is `match` with `Flags.paths_only`, because it is the same query with
/// a paths-only rendering (its own words: "the same query, paths only").
pub const Command = enum { match, changed, reconcile };

/// How the caller wants the answer rendered. The rows are the same either way; the flags only decide whether a JSON
/// document is built (`json`) and whether it lists names instead of entry objects (`paths_only`, `find --json`).
pub const Flags = struct {
    json: bool = false,
    paths_only: bool = false,
};

/// One query. `pattern` is a wildmatch pattern (`match`), `since` is the CLI's `--since` form, and `from`/`to` are
/// reconcile's generation range (`to = 0` means "the newest batch").
pub const Request = struct {
    command: Command,
    pattern: []const u8 = "",
    since: []const u8 = "",
    from: u64 = 0,
    to: u64 = 0,
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    /// `reconcile --baseline <root>`: the consumer's own state at `from`. CLI-only — the socket protocol has no way
    /// to name a second root, because that would let a client read a directory the server was not asked to serve.
    baseline_root: ?[]const u8 = null,
};

/// One row of a typed answer. For `match`/`changed` the entry is the trio's entry; for `reconcile` it is the change
/// record's identity with the change bits set, so one frame shape serves all three commands.
pub const Row = struct {
    name: []const u8,
    entry: format.Entry,
};

/// The answer to a query: the rows, the split counts (`reconcile` only), the generation it describes, and — when
/// `Flags.json` was set — the CLI's document, byte for byte.
pub const Answer = struct {
    rows: []const Row = &.{},
    added: u64 = 0,
    changed: u64 = 0,
    deleted: u64 = 0,
    generation: u64 = 0,
    json: ?[]const u8 = null,
};

/// The two range refusals, with the window that produced them so the caller can name it.
pub const RefusalInfo = struct {
    code: Refusal,
    first: u64,
    last: u64,
    from: u64,
    to: u64,
};

pub const Refusal = enum { batch_too_old, batch_gap };

pub const Outcome = union(enum) {
    answer: Answer,
    refused: RefusalInfo,
};

pub const Error = error{
    /// There is no trio under the root yet (the daemon created the root but no pass has published).
    NoTrio,
    /// The trio does not validate: a mixed read after the retries is corruption, not a race.
    InvalidTrio,
    /// `--since` was given and cannot be parsed.
    InvalidSince,
    /// `from`, `to` or `since` is present for a command that does not take it, or a reconcile range is nonsense.
    InvalidRequest,
};

pub const RangeError = error{ BatchTooOld, BatchGap };

/// The trio as the executor needs it: the loaded cache and the generation it describes (`files.json`).
pub const Loaded = struct {
    cache: cache_mod.Cache,
    generation: u64,
};

/// Run one query against `<root>/.fs-meta` on disk.
pub fn execute(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    request: Request,
    flags: Flags,
    now_ns: u64,
) !Outcome {
    return switch (request.command) {
        .match, .changed => matchAnswer(arena, io, root, request, flags, now_ns),
        .reconcile => reconcileAnswer(arena, io, root, request, flags),
    };
}

/// `match`/`find`/`changed`: load the trio, run the matcher, render.
fn matchAnswer(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    request: Request,
    flags: Flags,
    now_ns: u64,
) !Outcome {
    var loaded = try loadTrio(arena, io, root);
    defer loaded.cache.deinit();

    var glob: ?query.Glob = null;
    if (request.pattern.len > 0) glob = try query.Glob.compile(arena, request.pattern);

    var since_ns: ?u64 = null;
    if (request.since.len > 0) {
        since_ns = query.parseSince(request.since, now_ns) orelse return error.InvalidSince;
    } else if (request.command == .changed) {
        // `changed` is defined by its timestamp; without one it would silently mean "everything", which is the one
        // answer the command exists to avoid.
        return error.InvalidRequest;
    }

    const matches = try query.run(arena, .{
        .cache = &loaded.cache,
        .glob = if (glob) |*g| g else null,
        .since_ns = since_ns,
    });

    const rows = try arena.alloc(Row, matches.len);
    for (matches, rows) |match, *row| {
        // The name is copied: it borrows from the cache, and the cache is released when this function returns. A
        // caller that renders or streams the answer always outlives that.
        row.* = .{ .name = try arena.dupe(u8, match.name), .entry = match.entry };
    }

    const document = if (!flags.json) null else if (flags.paths_only)
        try query.toNamesJson(arena, matches)
    else
        try query.toJson(arena, matches);

    return .{ .answer = .{
        .rows = rows,
        .generation = loaded.generation,
        .json = document,
    } };
}

/// `reconcile`: fold the batches after `from` (default `to`: the newest retained one) into one change record.
fn reconcileAnswer(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    request: Request,
    flags: Flags,
) !Outcome {
    var batches_dir = (try openBatchesDir(io, root)) orelse return error.NoTrio;
    defer batches_dir.close(io);

    var first: u64 = 0;
    var last: u64 = 0;
    var count: usize = 0;
    var iter = batches_dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const number = std.fmt.parseInt(u64, entry.name, 16) catch continue;
        if (count == 0 or number < first) first = number;
        if (count == 0 or number > last) last = number;
        count += 1;
    }

    // An empty archive is not a refusal: there is simply nothing to fold, and the CLI prints "0 names" for it.
    if (count == 0) {
        var answer: Answer = .{ .generation = request.from };
        if (flags.json) answer.json = "[]\n";
        return .{ .answer = answer };
    }

    const to: u64 = if (request.to != 0) request.to else last;
    checkRange(first, last, request.from, to) catch |err| switch (err) {
        error.BatchTooOld => return .{ .refused = .{
            .code = .batch_too_old,
            .first = first,
            .last = last,
            .from = request.from,
            .to = to,
        } },
        error.BatchGap => return .{ .refused = .{
            .code = .batch_gap,
            .first = first,
            .last = last,
            .from = request.from,
            .to = to,
        } },
    };

    var events: std.ArrayListUnmanaged(reconcile.Event) = .empty;
    defer events.deinit(arena);
    var number = request.from + 1;
    while (number <= to) : (number += 1) {
        const dir_name = try std.fmt.allocPrint(arena, "{x:0>8}", .{number});
        var batch_dir = batches_dir.openDir(io, dir_name, .{ .iterate = true }) catch {
            // A retained range whose directory vanished between the listing and the read: the same refusal as a gap.
            return .{ .refused = .{
                .code = .batch_gap,
                .first = first,
                .last = last,
                .from = request.from,
                .to = to,
            } };
        };
        defer batch_dir.close(io);

        const meta = try readOptional(io, batch_dir, format.meta_file, arena) orelse continue;
        const txt = try readOptional(io, batch_dir, format.txt_file, arena) orelse continue;
        const plan = try batch_mod.decode(arena, meta, txt);
        const batch_events = try batch_mod.toEvents(arena, plan);
        try events.appendSlice(arena, batch_events);
    }

    var store = BaselineStore{ .arena = arena };
    var baseline: ?reconcile.Baseline = null;
    if (request.baseline_root) |baseline_path| {
        try store.load(arena, io, baseline_path);
        baseline = .{ .context = &store, .lookup = BaselineStore.lookup };
    }

    const changes = try reconcile.collapse(arena, events.items, baseline);

    var filtered: []const reconcile.Change = changes;
    if (request.include.len > 0 or request.exclude.len > 0) {
        const compiled = try filter_mod.Filter.compile(arena, request.include, request.exclude);
        var kept: std.ArrayListUnmanaged(reconcile.Change) = .empty;
        defer kept.deinit(arena);
        for (changes) |change| {
            if (compiled.matches(change.name)) try kept.append(arena, change);
        }
        filtered = try kept.toOwnedSlice(arena);
    }

    var added: u64 = 0;
    var changed: u64 = 0;
    var deleted: u64 = 0;
    const rows = try arena.alloc(Row, filtered.len);
    for (filtered, rows) |change, *row| {
        const kind_bits: u32 = switch (change.kind) {
            .added => 0x20,
            .changed => 0x40,
            .deleted => 0x80,
        };
        switch (change.kind) {
            .added => added += 1,
            .changed => changed += 1,
            .deleted => deleted += 1,
        }
        const identity = change.entry;
        row.* = .{
            .name = try arena.dupe(u8, change.name),
            .entry = .{
                .mtime_ns = 0, // a change record carries identity, not the post-state's mtime
                .size_bytes = if (identity) |value| value.sizeBytes else 0,
                .content_hash = if (identity) |value| value.contentHash else 0,
                .name_hash = change.nameHash,
                .name_offset = 0,
                .name_length = @intCast(change.name.len),
                .flags_word = (if (identity) |value| value.flags else 0) | kind_bits,
                .file_id_lo = 0,
                .file_id_hi = 0,
            },
        };
    }

    const document = if (!flags.json) null else try reconcileJson(arena, filtered);

    return .{ .answer = .{
        .rows = rows,
        .added = added,
        .changed = changed,
        .deleted = deleted,
        .generation = to,
        .json = document,
    } };
}

/// The reconcile document, byte for byte what `fsmeta reconcile --json` prints:
/// `[{"name": ..., "kind": "added"|"changed"|"deleted"}, ...]`.
fn reconcileJson(arena: std.mem.Allocator, changes: []const reconcile.Change) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.writeAll("[\n");
    for (changes, 0..) |change, index| {
        if (index > 0) try writer.writeAll(",\n");
        try writer.writeAll("  {\"name\": ");
        try jsonWriteString(writer, change.name);
        const kind = switch (change.kind) {
            .added => "added",
            .changed => "changed",
            .deleted => "deleted",
        };
        try writer.print(", \"kind\": \"{s}\"}}", .{kind});
    }
    try writer.writeAll("\n]\n");
    return out.toOwnedSlice();
}

fn jsonWriteString(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    for (text) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (byte < 0x20) {
                    try writer.print("\\u{x:0>4}", .{byte});
                } else {
                    try writer.writeByte(byte);
                }
            },
        }
    }
    try writer.writeByte('"');
}

/// Whether a `from`/`to` pair is answerable from the retained window. `from` may be `first - 1` (only the retained
/// batches are needed); below that is `batch-too-old`, and a `to` past the newest retained batch is `batch-gap`.
pub fn checkRange(first: u64, last: u64, from: u64, to: u64) RangeError!void {
    if (to <= from) return;
    if (first > 0 and from + 1 < first) return error.BatchTooOld;
    if (to > last) return error.BatchGap;
}

/// Load `<root>/.fs-meta` into a cache, retrying a mixed read. `attempts` includes the first try; the socket paths
/// pass the default, a caller that already decided the root is idle may pass 1.
pub fn loadTrio(arena: std.mem.Allocator, io: std.Io, root: []const u8) (Error || std.mem.Allocator.Error)!Loaded {
    const attempts: u8 = 4;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        const loaded = loadOnce(arena, io, root) catch |err| switch (err) {
            // A mixed read is the only retryable failure: the engine writes meta, txt and json in that order, so a
            // reader that lands inside the write sees one generation's meta and another's json. Everything else —
            // a missing trio, an unusable verdict — is the tree's state and is reported on the first answer.
            error.InvalidTrio => {
                if (attempt + 1 >= attempts) return err;
                io.sleep(.fromMilliseconds(5), .real) catch {};
                continue;
            },
            else => return err,
        };
        return loaded;
    }
}

fn loadOnce(arena: std.mem.Allocator, io: std.Io, root: []const u8) (Error || std.mem.Allocator.Error)!Loaded {
    var root_dir = openRoot(io, root) catch return error.NoTrio;
    defer root_dir.close(io);
    var meta_dir = (safe_dir.openExistingDirectory(io, root_dir, format.directory_name, .{ .iterate = true }) catch return error.NoTrio) orelse return error.NoTrio;
    defer meta_dir.close(io);

    const meta = (readOptional(io, meta_dir, format.meta_file, arena) catch return error.NoTrio) orelse return error.NoTrio;
    const txt = (readOptional(io, meta_dir, format.txt_file, arena) catch return error.NoTrio) orelse return error.NoTrio;
    const json_bytes = (readOptional(io, meta_dir, format.json_file, arena) catch return error.NoTrio) orelse return error.NoTrio;

    const result = try validate.validate(arena, .{
        .json_bytes = json_bytes,
        .meta_bytes = meta,
        .txt_bytes = txt,
    });
    if (!result.verdict.usable()) return error.InvalidTrio;

    // The generation is `files.json`'s; it is what a `QUERY_END` reports so a client can tell which state it got.
    var generation: u64 = 0;
    if (json_doc.parse(arena, json_bytes)) |parsed| {
        generation = json_doc.intField(&parsed.value.object, "generation") catch 0;
    } else |_| {}

    return .{
        .cache = try cache_mod.Cache.load(arena, result.entries, result.names, generation),
        .generation = generation,
    };
}

fn openRoot(io: std.Io, root: []const u8) !std.Io.Dir {
    return if (std.fs.path.isAbsolute(root))
        std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true })
    else
        std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
}

fn openBatchesDir(io: std.Io, root: []const u8) !?std.Io.Dir {
    var root_dir = openRoot(io, root) catch return null;
    defer root_dir.close(io);
    var meta_dir = (safe_dir.openExistingDirectory(io, root_dir, format.directory_name, .{ .iterate = true }) catch return null) orelse return null;
    defer meta_dir.close(io);
    const batches = (safe_dir.openExistingDirectory(io, meta_dir, "batches", .{ .iterate = true }) catch return null) orelse return null;
    return batches;
}

fn readOptional(io: std.Io, dir: std.Io.Dir, name: []const u8, arena: std.mem.Allocator) !?[]u8 {
    return dir.readFileAlloc(io, name, arena, std.Io.Limit.limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// The state a consumer recorded at `from`, keyed by the same root-relative name a batch uses. This is the
/// `--baseline` half of `reconcile`, which only the CLI can ask for (a socket client cannot name a second root).
const BaselineStore = struct {
    arena: std.mem.Allocator = undefined,
    by_name: std.StringHashMapUnmanaged(reconcile.Identity) = .{},

    fn load(self: *BaselineStore, arena: std.mem.Allocator, io: std.Io, root: []const u8) !void {
        self.arena = arena;
        var loaded = try loadTrio(arena, io, root);
        defer loaded.cache.deinit();
        // The keys are copied: the cache dies at the end of this function and its keys are the cache's own, so a
        // borrowed key would leave a map of dangling names and a baseline that silently matches nothing.
        var files = loaded.cache.files.iterator();
        while (files.next()) |entry| {
            const state = entry.value_ptr.*;
            var flags: u32 = switch (state.kind) {
                .regular_file => format.flags.regular_file,
                .symlink => format.flags.symlink,
                .dir => format.flags.is_dir,
            };
            if (state.content_hash != null) flags |= format.flags.content_known;
            if (state.hash_lf) flags |= format.flags.hash_lf;
            const owned = try arena.dupe(u8, entry.key_ptr.*);
            try self.by_name.put(arena, owned, .{
                .contentHash = state.content_hash orelse 0,
                .sizeBytes = state.size_bytes,
                .flags = flags,
            });
        }
        // A batch names a directory with its trailing `/` (`FORMAT.md` § 3), so the baseline must key it the same way.
        var dirs = loaded.cache.dirs.iterator();
        while (dirs.next()) |entry| {
            const name = entry.key_ptr.*;
            if (name.len == 0) continue; // the root itself is not a name a batch carries
            const stored = try std.fmt.allocPrint(arena, "{s}/", .{name});
            try self.by_name.put(arena, stored, .{
                .contentHash = 0,
                .sizeBytes = 0,
                .flags = format.flags.is_dir,
            });
        }
    }

    fn lookup(context: *anyopaque, nameHash: u64, name: []const u8) ?reconcile.Identity {
        _ = nameHash;
        const self: *BaselineStore = @ptrCast(@alignCast(context));
        return self.by_name.get(name);
    }
};

// --------------------------------------------------------------------------------------------- tests

const testing = std.testing;

test "a range the archive cannot answer is refused with the window that refused it" {
    // `from = first - 1` needs only the retained batches, so it is answerable.
    try checkRange(10, 20, 9, 20);
    try checkRange(10, 20, 10, 20);
    try std.testing.expectError(error.BatchTooOld, checkRange(10, 20, 0, 20));
    try std.testing.expectError(error.BatchGap, checkRange(10, 20, 10, 21));
    // Nothing to do is always fine, even past the window.
    try checkRange(10, 20, 25, 25);
}
