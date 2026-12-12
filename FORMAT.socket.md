# format for unix socket communication

**Status: the Zig `fsmeta daemon` is the server and the intended watcher; this is its live transport.** One daemon
per watched root serves one Unix socket; multiple tools connect as clients and subscribe to the same change stream.
The Java and Bun/Node ports are clients/readers; they do not host the watcher, implement a server, or publish a
trio. **Only the Zig implementation is a server or daemon**; every other port is a client of this protocol. The
format below is implemented by the Zig side (`src/wire.zig`, `src/server.zig`) and is the contract a client
implements.

**The socket is owner-only and peers are checked, not assumed.** The daemon creates its runtime directories `0700`
and its sockets `0600`; on Linux (`SO_PEERCRED`) and macOS/BSD (`getpeereid`) a connection whose uid/gid is not the
serving process's is refused on the normal `ERROR` path. Windows and WASI have no mode bits and no AF_UNIX peer
credentials in this implementation, so the inherited per-user ACL is the only control there; a deployment that
needs a cross-user boundary must not rely on the socket. The `{{` executable dialect is **off by default** and is
enabled only with `fsmeta serve --allow-exec`; the daemon never offers it. See
[`plans/non-root-daemon.md`](plans/non-root-daemon.md) for the full policy and the platform gaps.

notes

- define binary handshake but in such way it can not happen first two bytes are start of JSON object `{"`
  - this way we easily recognize when it is JSONRPC 
- binary wire protocol is 8 bytes for message prefix and 
  - when sending changes adds 64 bytes from meta followed by file name without newline
  - those 64 bytes have file name length that makes it easy to know that entry being read is 64+filenameLength and next starts after it 
  - commands are encoded in the 8 bytes somehow
  - START_BATCH
  - END_BATCH
  - CHANGE_ENTRY
  - etc...

## The wire format

The notes above are the origin of this design; what follows makes them precise enough to implement, and deliberately
reuses the format the engine already writes so that **nothing on the wire needs a second parser**.

### Framing

Every message is an 8-byte prefix followed by `length` payload bytes, all integers little-endian:

| Offset | Size | Field    | Meaning                                                                                   |
| ------ | ---- | -------- | ----------------------------------------------------------------------------------------- |
| 0      | 2    | `kind`   | the message kind, a `u16` from the table below                                            |
| 2      | 2    | `flags`  | bit 0 = `MULTIPART` (reserved, unused); bits 1..15 reserved; a reader rejects any set bit |
| 4      | 4    | `length` | payload bytes after the prefix, at most 1 MiB                                             |

`kind` values are all **below `0x7B`**, so the first byte of a binary message can never be `0x7B` (`{`) — which is
what makes the JSON-RPC side of the socket recognisable from its first byte, as the notes ask: a JSON object starts
`{"` = `0x7B 0x22`, and a binary message starts with a small kind byte followed by `0x00`.

**The 1 MiB limit is per frame, not per batch.** A batch is a *chain* of frames — `START_BATCH`, one `CHANGE_ENTRY`
per entry (64 bytes plus a name), `END_BATCH` — so a generation of any size is delivered as many small frames. A server
must therefore not bound a batch by the frame limit when it reads that batch back from disk: `server.zig` keeps a
separate `max_batch_file_bytes` for it, with a test that loads a batch larger than one frame. This was a real defect,
not a hypothetical: a first batch of more than ~16 384 names (64 B per entry) could not be read back, so the consumer
of a large tree received no batch at all and only the daemon's `last_error` said why.

### Dialects on one socket

A socket that serves more than one kind of client decides from the first bytes, before anything
else is read. Four classes are allowed, and the rules are chosen so the decision never needs more
than two bytes:

| first bytes                       | dialect        | what follows                                        |
| --------------------------------- | -------------- | --------------------------------------------------- |
| `{"`                              | JSON-RPC       | a JSON object                                       |
| `{{`                              | shell exec     | a `{{ exec …` header, then raw streams (§ below)    |
| an ASCII uppercase letter `A`–`Z` | HTTP           | a request line: `GET`, `POST`, `HEAD`, …            |
| anything else                     | binary         | the `kind`/`flags`/`length` frames of § Framing     |

The fourth class is where this file's binary protocol lives, and it is collision-free by the rule
§ Framing already states: every `kind` is **below `0x7B`**, so a binary message can never begin with
`{` (0x7B) or with an uppercase letter. That single property is what leaves room for the other
three classes without a length, a magic number, or a negotiation round trip.

`{"` and `{{` share their first byte and differ in the second, so a server reads two bytes and
knows. A first byte that is neither `{` nor uppercase is binary, so one byte is enough there.

### The `{{` dialect: a socket that is an executable

**The reference server offers this dialect only with `fsmeta serve --allow-exec`; the default is off.** A refused
opener is answered with `ERROR` code `protocol` and the detail starts `exec-dialect-disabled:`; no child is spawned.
The daemon does not implement the dialect at all, and `serve --live` also does not classify it. Even when enabled,
the peer must still be the serving uid/gid, and the child runs as that unprivileged user. This is a process-level
operator decision: no frame, environment variable or control request can turn it on.

The contract this dialect makes is deliberately the one a shell already understands: **parameters
and environment go in a header, and after that the connection is the program's stdin and stdout.**

Request header — ASCII, LF-terminated; the client's stdin bytes follow it raw:

```
{{ exec <argc> <envc>\n
<length> <bytes>\n      × argc     argv[0] is the program word
<length> <bytes>\n      × envc     each entry is NAME=VALUE
```

- `<argc>`, `<envc>` and each `<length>` are decimal ASCII.
- A field is its decimal byte length, one space, exactly that many bytes, then LF. The length is
  what makes an argument containing a space or a newline safe: the line carries a count, and the
  reader takes exactly that many bytes rather than scanning for a delimiter.
- The header ends after the last environment line. Every byte after it is stdin, unescaped and
  unframed.

Response: the program's stdout, raw, until the connection closes. No envelope, no base64, nothing
added — which is what makes binary output exact and what lets a shell pipe the socket into `grep`
without decoding anything.

**What v1 does not carry, stated so implementations can match:**

- **The exit status.** Connection close is the end of the stream; a client cannot distinguish "exit
  0" from "exit 1" and must treat a close with no output as a failure. A later minor may append a
  status trailer, which is why the first word of the header is the dialect's verb (`exec`) and not a
  version number buried elsewhere.
- **The environment, in this implementation.** Entries are carried and parsed, and `fsmeta serve`
  currently lets the child inherit the server's environment instead of applying them. A client must
  not assume its `NAME=VALUE` entries reach the program until a server says so; the wire format is
  ready for that decision, the reference implementation has not taken it.
- **A working directory or a tty.** The server decides where the program runs; a client that needs a
  different directory passes it as an argument, exactly as it would on a command line.
- **Multiplexing.** One `{{` header per connection. A second request is a second connection.

**Server side, in order:** read the first **eight** bytes and compare them with `{{ exec `; that is
both the smallest binary frame prefix and the whole opener of this dialect, so one read decides and
nothing is consumed twice. If they match, read the header exactly as specified, then hand the socket
to the program as stdin and stdout and wait for it. Otherwise the eight bytes are the client's frame
prefix, and the binary handshake continues from there.

That means the server no longer greets first: it reads before it writes. It is safe because a client
that sends its HELLO immediately — which is what § Handshake already asks for — has those bytes
waiting, and any client that waited for the server's greeting would have had to break the
simultaneous-greeting rule anyway.

### Messages

| `kind` | Name                 | Payload                                                                                |
| ------ | -------------------- | -------------------------------------------------------------------------------------- |
| `0x01` | `HELLO`              | the fixed 24-byte greeting of § Handshake — its one definition, not a second size here |
| `0x02` | `START_BATCH`        | `u64 number`, `u64 parent`, `u64 started_ns`                                           |
| `0x03` | `CHANGE_ENTRY`       | 64-byte entry (§ 5) + name bytes, no LF                                                |
| `0x04` | `END_BATCH`          | `u64 number`, `u64 added`, `u64 changed`, `u64 deleted`, `u64 changes_hash`            |
| `0x05` | `ERROR`              | `u16 code`, then a UTF-8 message                                                       |
| `0x06` | `SUBSCRIBE`          | `u64 from_batch` — the last batch the client has applied (`0` = nothing); optionally followed by filter patterns (see below) |
| `0x07` | `PING`               | empty                                                                                  |
| `0x08` | `PONG`               | empty                                                                                  |
| `0x09` | `STATE`              | `u8 state`, `u8 reason`, `u32 idle_timeout_ms`, `u64 head_batch` — see § STATE         |
| `0x0a` | `GIT_EVENT`          | `u8 phase`, `u8 kind`, `u8 source`, `u8 status`, `u64 head_batch`, `u64 at_ms`, then for `kind = worktree` only `u32 path_len` + path — see § GIT_EVENT |
| `0x0b` | `SUBSCRIBE_V2`       | `u64 from_batch`, `u16 stage`, `u16 flags`, then the `SUBSCRIBE` filter section — see § BUILD_STAGES |
| `0x0c` | `BUILD_STARTED`      | `u64 generation` — see § BUILD_STAGES                                                  |
| `0x0d` | `BUILD_DONE`         | `u64 generation`, `u8 status` — see § BUILD_STAGES                                     |
| `0x0e` | `STAGE_READY`        | `u16 stage`, `u64 head_batch`, `u64 released_through` — see § BUILD_STAGES             |
| `0x0f` | `STAGE_BATCH_START`  | `u16 stage`, `u64 generation`, `u64 parent`, `u64 started_ns` — see § BUILD_STAGES     |
| `0x10` | `STAGE_CHANGE_ENTRY` | the same 64-byte entry + name as `CHANGE_ENTRY` — see § BUILD_STAGES                   |
| `0x11` | `STAGE_BATCH_END`    | `u16 stage`, `u64 generation`, `u64 added`, `u64 changed`, `u64 deleted`, `u64 changes_hash`, `u8 status` — see § BUILD_STAGES |
| `0x12` | `SUBSCRIBE_V3`       | `u64 from_batch`, `u64 from_stage_batch`, `u16 stage`, `u16 flags`, then the `SUBSCRIBE` filter section — see § BUILD_STAGES |
| `0x13` | `APP_BATCH_START`    | `u64 batch_id`, `u16 stage`, `u16 flags`, `u64 started_ns` — see § APP_BATCHES         |
| `0x14` | `APP_BATCH_FILE`     | `u64 batch_id`, `u8 change`, `u16 name_len`, name bytes — see § APP_BATCHES            |
| `0x15` | `APP_BATCH_END`      | `u64 batch_id`, `u8 status` — see § APP_BATCHES                                        |
| `0x16` | `CLIENT_INFO`        | `u32 pid`, `u16 name_len`, name, `u16 version_len`, version — see § CLIENT_INFO        |
| `0x17` | `QUERY`              | `u8 command`, `u8 flags`, `u16 pattern_len`, `u16 since_len`, `u16 reserved`, `u64 from`, `u64 to`, then pattern, since and (reconcile) the filter section — see § QUERIES |
| `0x18` | `QUERY_ENTRY`        | the same 64-byte entry + name as `CHANGE_ENTRY` — see § QUERIES                        |
| `0x19` | `QUERY_END`          | `u64 count`, `u64 added`, `u64 changed`, `u64 deleted`, `u64 generation` — see § QUERIES |
| `0x1a` | `QUERY_JSON`         | the CLI's JSON document (UTF-8), terminal — see § QUERIES                              |

**`HELLO` is defined once**, in § Handshake; the row above is a pointer that keeps the kind numbering in one place,
not a second payload layout.

**`CHANGE_ENTRY` is the trio's entry, unchanged.** Its `nameLength` (offset 40) makes the frame self-delimiting:
`length == 64 + nameLength`, and a client checks that equality rather than trusting `length` alone. The change kind
comes from the entry's change bits (§ 17.2), so there is no third representation of "added / changed / deleted" — the
wire, the batch folder and the in-memory plan all speak the same 64 bytes.

**`START_BATCH` / `END_BATCH` are the boundaries, and `END_BATCH` is the commit.** A client applies nothing until the
batch's `END_BATCH` arrives, exactly as a reader trusts `files.json` last (§ 9): the counts in `END_BATCH` must equal
the entries counted by change bit, or the batch is discarded with `batch-count-mismatch`. That is what makes a dropped
connection mid-batch harmless — the client keeps its `from_batch` and asks again.

### Ordering on the wire

`CHANGE_ENTRY` messages within a batch are sent in **`(nameHash, name)`** order (§ 4 and § 17.2a). A client therefore
does not buffer a batch to sort it: it can insert into its own hash-ordered state as messages arrive, and a batch that
arrives already sorted merges with the previous one in a single walk — the same operation the reconcile API performs
off-line.

### Replay, resume and the two refusals

1. The client sends `SUBSCRIBE {from_batch}`.
2. The server answers with `HELLO`, then for each generation `g` in `from_batch + 1 ..= current`: `START_BATCH{g, g-1}`,
   its `CHANGE_ENTRY` messages, `END_BATCH{g, …}`.
3. If `from_batch` is older than the oldest retained batch, the server answers `ERROR{batch-too-old}` and the client
   falls back to a full pass (read the trio, or ask for a snapshot).
4. A missing batch in the range is `ERROR{batch-gap}` — never silently skipped, because a skipped batch is a quietly
   wrong index.

Live updates are the same messages: when a pass publishes generation `g`, the server sends its `START_BATCH`,
`CHANGE_ENTRY` messages and `END_BATCH` to every subscribed client whose `from_batch` is `g - 1`. A client that was
asleep gets the replay path instead, which is why replay and live streaming are one protocol rather than two.

### SUBSCRIBE filter patterns

A `SUBSCRIBE` payload longer than 8 bytes carries **consumer-side filter patterns**: the server still tracks every
file, but sends only the `CHANGE_ENTRY` frames whose names match the client's patterns. This lets a markdown checker
ask for `*.md` changes without filtering client-side.

The extended layout (all little-endian):

```
u64  from_batch
u16  include_count
     include_count × (u16 pattern_len + pattern_bytes)
u16  exclude_count
     exclude_count × (u16 pattern_len + pattern_bytes)
```

Semantics:

- **Include patterns** — a name must match at least one to be sent.
- **Exclude patterns** — a name matching any is suppressed, even if it also matches an include.
- **Exclude wins over include.**
- **Both empty** (or the original 8-byte form) — pass-all; every entry is sent.

Pattern syntax is git's `wildmatch` (the same matcher as `gitignore` and the `glob` query): `*` matches any
sequence, `?` matches one character, `[abc]` matches one of the listed characters. A pattern without `/` matches
the basename at any depth; a pattern with `/` matches the whole workspace-relative path.

The `END_BATCH` counts reflect what was **actually sent** (the filtered set), not the full batch. A client that
applies `END_BATCH` counts to its state therefore sees the same numbers it counted from the `CHANGE_ENTRY` frames
it received.

### STATE

`STATE` (kind `0x09`) exists because a daemon can put a root to sleep, and that creates a question the wire could
not ask before: **is this subscribe slow because the root is waking?** A consumer cannot tell "waking, 400 k files"
from "big tree, first batch is slow" from "server stuck", and the answer costs fourteen bytes.

```
u8   state            0 = off, 1 = asleep, 2 = waking, 3 = watching
u8   reason           0 = none, 1 = a client subscribed, 2 = idle timeout, 3 = control request, 4 = watcher event
u32  idle_timeout_ms  the root's current setting; 0 = it never sleeps
u64  head_batch       the newest batch the server considers published
```

`head_batch` is the whole progress story. A client compares it with its own last applied batch and knows whether a
wake means "one small diff" or "a long catch-up" — and the server estimates nothing. There are deliberately no
progress counters, no percentages and no files-scanned: on the measured workloads thousands of files are
milliseconds, so progress would flicker and then be gone, and it would turn a state notification into a telemetry
channel that has to be kept honest under a deadline. A richer view (passes, bytes, elapsed) belongs to the CLI's
`root status --json`, which no consumer waits on.

**When a server sends it** — always between batches, never inside one (`START_BATCH` … `END_BATCH` is a
transaction, and a `STATE` there would be a protocol violation; the suite asserts it):

1. immediately after `HELLO`, so a fresh client knows what it joined;
2. `state = waking` **before** the wake scan's first `START_BATCH` — the case the frame exists for;
3. on every transition (`waking → watching`, `watching → asleep`, a mode change made through the control socket);
4. a final `STATE` before the connection is closed on shutdown, so a client stops waiting rather than timing out.

A server that does not implement `STATE` never sends kind `0x09`, and a client that does not understand it must
refuse the frame rather than skip it (the framing rule above: an unknown kind closes the connection).

**A pass that changed nothing sends no `STATE`.** The frame announces transitions, not a heartbeat; one every pass
interval would be a telemetry stream, not a state notification.

`FORMAT.daemon.md` documents the state machine these four fields describe.

### GIT_EVENT

`GIT_EVENT` (kind `0x0a`, protocol `0x0102`) is the daemon's second addition: a git operation's **start** or **finish**,
interleaved between batches and never inside one. It exists because a checkout changes two things a consumer cannot
correlate otherwise — the files, which arrive as an ordinary batch, and the fact that a git operation produced them.

```
u8   phase       0 = start, 1 = finish, 2 = aborted
u8   kind        0 = branch, 1 = checkout, 2 = commit, 3 = merge, 4 = rebase, 5 = index, 6 = worktree, 7 = other
u8   source      0 = metadata (the file timeline), 1 = hook (a `post-checkout`/`reference-transaction`, M5)
u8   status      0 = ok, 1 = our pass failed, 2 = timed out
u64  head_batch  the receiving root's head; for a `finish`, the batch the finish waited for
u64  at_ms       epoch milliseconds, the daemon's own clock
```

A payload is **exactly 20 bytes**, except for `kind = worktree`, which appends `u32 path_len` and the UTF-8 path, so its
length is `24 + path_len`. `path_len = 0` is valid and means "the path is no longer knowable" — a `git worktree remove`
deletes the metadata that named it, so a consumer must read an empty path as *a worktree left this repository*, not as a
malformed frame. A reader checks `path_len <= length - 24` before slicing the path, and a non-`worktree` kind with any
length but 20 is a `LengthMismatch`; a value outside a table is refused rather than guessed at. The two tables that
matter for compatibility:

- **`kind = worktree` is the only variable-length event and the only one that names a path.** A branch event is about
  *this root's* working tree, and the connection is the attribution; a worktree appearing or leaving is a fact about the
  repository, which the root's stream cannot name otherwise.
- **`head_batch` is the root's head, not a promise of a fetchable batch.** For a tree-changing operation it is the
  generation the finish waited for. For a **repo-wide** event (`refs/`, `packed-refs`, a worktree) no batch was
  published for that root — its tree did not change — so its `head_batch` is the head the root already had, and a
  consumer must not read it as "a batch you can fetch".

**`source = hook` is the same contract from a precise signal.** When the repository's hooks are installed
(`FORMAT.daemon.md` § 6a), `reference-transaction` reports a ref update's start (`prepared`) and its finish
(`committed` or `aborted`) per transaction, and the specific hooks supply the kind: `post-checkout`'s flag is `branch`
(1) or `checkout` (0), `post-merge` is `merge`, `post-rewrite` is `rebase` (or `other` for an amend), `post-index-change`
is `index` and `post-commit` is `commit`. A `reference-transaction` event without such a companion is `other`: the spool
line records the phase, not the ref names, and a kind is never guessed. A start is written as soon as the hook fires
(so it may precede the batch or follow it — rule 1 is unchanged), a `committed` finish waits for the pass exactly as a
metadata finish does, and an `aborted` finish is written at once (rule 6). With hooks installed **both sources may
report one operation** — a checkout produces hook frames and the timeline's — and `source` is how a consumer tells them
apart; coalescing is per `(kind, phase)` per pass, not per operation.

**The ordering contract**, which is the point of the frame:

1. **Start has no constraint.** It may come before or after the `START_BATCH` of the pass that is running; a consumer
   that queries on start may see a half-written tree, and that is what "start" means. The metadata timeline's starts are
   notices ("the tree is about to be rewritten"), a hook's are precise (`source = hook`).
2. **Finish is written only after the pass that reflects it has been published** — per connection. The pass commits the
   trio, the daemon writes `START_BATCH` … `END_BATCH` (and a `STATE` if the pass emits one), and only then
   `GIT_EVENT(finish)`. A consumer that reacts to "finished" with a query therefore finds the work done and has its
   batch first.
3. **A pass that publishes nothing still precedes its finish.** If a checkout lands on identical content there is no
   batch to precede it; the guarantee is "never before the pass", not "always a batch".
4. **Batched operations finish in order, coalesced by kind.** One pass may cover several metadata changes; at most one
   event per `(kind, phase)` is emitted for it, in the order the kinds were first seen. A `git fetch` that moves many
   refs is one `commit` event for that root's flush, not one per ref.
5. **A failed pass is reported, not hidden:** the finish carries `status = failed` (its `head_batch` is the head the
   root had). Silence would be the one outcome that makes a consumer believe a state it never received.
6. **`aborted` is sent without waiting for a pass**, because nothing was published, and a start whose finish never
   arrives is closed after a bounded time with `status = timed_out`.
7. **Only a root with `gitwatch` on emits.** A root whose flag is off receives no `GIT_EVENT` at all — its flag says it
   asked for no git handling — and a sleeping root sends none because it has no watcher (§ 5h).
8. **A late subscriber is not replayed a finish.** Git events are a live signal, not a log: a client that subscribes
   after one was flushed learns the state from the batch. The history of git operations is `root status`'s job.

**Git events are a daemon feature.** `fsmeta serve` announces `0x0108` and never emits `0x0a` (or `0x09`, or the
staged-build frames): it has no scheduler and no git handling, so a consumer of `serve` gets batches only — the same
asymmetry `STATE` already has.

### BUILD_STAGES

A development project often has staged builds: stage 0 compiles sources into generated sources or classes; stage 1
packages those; stage 2 bundles them; and so on. Build **artifacts** are usually in `.gitignore`, so the walk does
not list them and their writes never publish a batch — which is exactly what keeps the main thread from waking on
its own output. The missing signal is the **barrier**: stage 1 must not start until every stage-0 build is done,
and stage 0's output produces no tracked change to tell it so.

`fs-meta` adds that barrier to the stream the daemon already owns. It does **not** add artifact paths to the root
trio (§ What the wire deliberately does not carry, below): the root batch carries what the root tracks, while the
declared stage folders get their own state and their own `STAGE_CHANGE_ENTRY` batch. A consumer that only needs
"your predecessor finished" uses `STAGE_READY`; one that needs the changed artifact names uses the stage batch or
`.fs-meta/stages/<NN>/`.

**Who is what.**

- **Stage** — a non-negative integer. `0` is the ordinary source stream. A subscriber that does not declare a
  stage is stage 0 and behaves exactly as before.
- **Listener** — a subscriber that only receives changes. It never blocks another stage.
- **Builder** — a subscriber that declared `flags` bit 0. A builder is expected to acknowledge every batch released
  to its stage with `BUILD_DONE` (and may send `BUILD_STARTED` while it works). A failed or cancelled build still
  acknowledges: a permanently broken stage must not strand every later one.
- **Round** — one traversal of the chain. Stage 0 receives a batch; its builders work; when all of them are done,
  stage 1 receives the batches it had not seen and a `STAGE_READY`; and so on.

**`SUBSCRIBE_V2` (kind `0x0B`)** is the original `SUBSCRIBE` plus a 12-byte header. **`SUBSCRIBE_V3` (kind
`0x12`)** adds the stage-batch replay cursor after `from_batch`; the filter section and every other field are the
same:

```text
u64  from_batch
u16  stage             0 = the ordinary source stream
u16  flags             bit 0 = builder; bits 1..15 reserved and refused when set
u16  include_count     then include_count × (u16 length + pattern bytes)
u16  exclude_count     then exclude_count × (u16 length + pattern bytes)
```

`SUBSCRIBE_V3` inserts `u64 from_stage_batch` between `from_batch` and `stage`:

```text
u64  from_batch
u64  from_stage_batch  the last producer-stage batch the client applied
u16  stage
u16  flags
u16  include_count     then include_count × (u16 length + pattern bytes)
u16  exclude_count     then exclude_count × (u16 length + pattern bytes)
```

The filter section is the one § SUBSCRIBE filter patterns defines, including exclude-wins and the filtered
`END_BATCH` counts. A payload shorter than the header, a reserved flag, a stage above **64**, or a filter section
that does not end exactly at the payload's end is `ERROR{protocol}`. The stage limit is explicit because the
per-root pump walks stages in order; an unbounded client value would turn one batch into an unbounded loop.

**`BUILD_STARTED` (kind `0x0C`, client → server)** carries `u64 generation`, the newest batch the builder is
working from. It is diagnostic: it does not advance the barrier. A builder that starts and never finishes still
blocks its successor, which is why a disconnect and a `BUILD_DONE` with `status = failed` both release it.

**`BUILD_DONE` (kind `0x0D`, client → server)** carries `u64 generation` and `u8 status` (`0 = ok`, `1 = failed`,
`2 = cancelled`). This is the acknowledgement that advances the barrier. A builder may batch several generations
into one done; the highest generation wins, and `done_through` never moves backwards. A generation above the
root's head **or above the builder's stage release** is `ERROR{protocol}`: a builder cannot acknowledge work its
stage has not been given.

**`STAGE_READY` (kind `0x0E`, server → client)** carries `u16 stage`, `u64 head_batch` and `u64 released_through`.
It follows the batches that became available (never inside `START_BATCH … END_BATCH`) and is sent even when the
previous stage published no tracked change: an artifact-only build is still a build round. A subscriber at stage
`S > 0` receives one ready frame each time its release advances, carrying the new ceiling.

**The barrier rule.** For one root:

```text
acked(stage)    = head_batch                    if no builder subscriber declares that stage
                = min(done_through of every builder subscriber at that stage)
released(stage) = head_batch                    if stage == 0
                = min(head_batch, acked(stage - 1))
```

A subscriber at stage `S` may receive batches up to `released(S)`. A stage with no builder is not a barrier, so a
pipeline that declares no builders behaves like the old single stream plus an explicit ready signal. A listener
never narrows `acked`, even if it is at the same stage as a builder.

**Replay is bounded by the barrier.** A stage-1 subscriber that reconnects with `from_batch` replays only up to
`released(1)`, not the root head: reconnecting is not a way to jump over a build stage that has not run. The daemon
then sends `STAGE_READY` for the release it replayed.

**Stage batches replay separately.** A subscriber at stage `S > 0` also has the producer stage's artifact archive
(`stage S-1`). `SUBSCRIBE_V3` carries `from_stage_batch`: the daemon replays each archived stage batch after that
cursor as `STAGE_BATCH_START … STAGE_BATCH_END`, then continues live. A payload too old for the stage archive is
`ERROR{batch-too-old}`; a missing generation is `ERROR{batch-gap}`. `SUBSCRIBE_V2` has no cursor and starts at the
current stage head, which is why V3 exists for a late subscriber that wants the history. Archived stage entries are
in the state's hash order; live stage entries are in observation order — a consumer treats both as a set, not a
write-order stream.

**Failure and disconnect.** A builder that leaves is no longer a barrier; the daemon releases the next stage and
logs that it advanced without an acknowledgement. A `BUILD_DONE{status = failed}` does the same and records the
status. A builder that has unacknowledged work for `stage_timeout_ms` (default 60 s, `FSMETA_STAGE_TIMEOUT_MS`
overrides, 0 disables) is treated as failed: the daemon advances the release, logs it and increments
`stage_timeouts`. The client is not sent a synthetic event; the log and `root status` are the record.

**`fsmeta serve` does not implement this section.** It is a replay-only server with no scheduler and no rounds:
it accepts the original `SUBSCRIBE`, and a `SUBSCRIBE_V2` to it is refused with `ERROR{protocol}`. The daemon is
the staged server; `serve` announces the same protocol number and never emits `0x09`, `0x0A` or `0x0E`–`0x11`.

**Stage batches (`0x0F`–`0x11`).** Each stage declares its output folders in `.fs-meta/build.json`; after the
stage's builders finish, the daemon scans those folders against `.fs-meta/stages/<NN>/` and streams the artifact
changes to the next stage:

| frame                | meaning                                                                                  |
| -------------------- | ---------------------------------------------------------------------------------------- |
| `STAGE_BATCH_START`  | the stage scan's generation/parent; opens the stream                                     |
| `STAGE_CHANGE_ENTRY` | one added/changed/deleted artifact; the payload is `CHANGE_ENTRY`'s 64-byte entry + name |
| `STAGE_BATCH_END`    | the commit: exact counts, `changes_hash = 0` (not specified yet), status                 |

Stage entries are in **observation order, not `(nameHash, name)` order**, because the scan emits a settled file
before it has walked the whole folder; the root batch ordering above is unchanged. The sorted, durable form is the
stage state's `files.meta`/`files.txt`; a consumer that needs sorted state reads that after the commit.
`STAGE_BATCH_START` is sent before the first change, not for an empty scan; `STAGE_BATCH_END` follows the stage
state commit, and deletes are emitted after the walk because the surviving set is only knowable then. The one-shot
`fsmeta stage scan` and `diff` use the same state without a daemon. The first implementation scanned before it
streamed; [`plans/build-artifacts.md`](plans/build-artifacts.md) § 7.6 records that gap and the callback fix.

### APP_BATCHES

A folder scan can only say what a stage's folder contains **after** the build. A compiler knows more: which files it
wrote, when each was closed, and which outputs belong to which source change. `APP_BATCH_START`, `APP_BATCH_FILE`
and `APP_BATCH_END` let that knowledge enter the daemon on the connection the builder already holds, so the stage
batch is built from the app's own output instead of a folder walk. The frames are additive: a builder that never
sends them gets exactly the `BUILD_*` behavior above.

**`APP_BATCH_START` (kind `0x13`)**

```text
u64  batch_id           the app's handle; several batches may be open on one connection
u16  stage              the stage this batch PRODUCES (not the stage the connection consumes)
u16  flags              bit 0 = the batch supplies each file's hash, size and mtime; other bits refused
u64  started_ns         the app's clock, diagnostics only
```

`stage` must be declared in `.fs-meta/build.json`; a root without staged builds has no state for the batch, so the
frame is `ERROR{protocol}`. A compiler may subscribe at stage 0 (the source stream) and publish to stage 1, and a
bundler may subscribe at stage 1 and publish to stage 2: the subscription stage is what it **consumes**, the batch
stage is what it **produces**. The builder flag is not required — app batches are independent of the barrier.

**`APP_BATCH_FILE` (kind `0x14`)**

```text
u64  batch_id
u8   change             0 = upsert (the app wrote it), 1 = delete (the app removed it)
u16  name_len
u64  content_hash      only when the batch set app_batch_flag_hash; wyhash64 of the raw bytes
u64  size_bytes        only with the hash: the size the app saw when it hashed
u64  mtime_ns          only with the hash: the modification time the app saw (epoch ns)
     name               workspace-relative, `/`-separated, no LF
```

The frame is self-delimiting: `length == 11 + name_len` without the identity, `length == 35 + name_len` with it. With `app_batch_flag_hash` the daemon **verifies the stat** against `size_bytes` and `mtime_ns` and uses the supplied hash only when both match; otherwise it hashes the file itself, so a stale identity can never enter the stage state. Without the flag the daemon does not read the file here; the batch is a unit,
and `APP_BATCH_END` is when it hashes the set. A repeated name is the last word within its batch.

**`APP_BATCH_END` (kind `0x15`)**

```text
u64  batch_id
u8   status             0 = ok, 1 = failed, 2 = cancelled
```

`ok` applies the batch. `failed`/`cancelled` discards every buffered name and publishes nothing; a broken build must
not move a stage.

**What an applied batch does.** The names are validated against the declaration and the format. A name below one
of the batch stage's declared folders is a **stage-owned artifact**: the daemon stats and hashes it with the stage's
hash mode, merges it into `.fs-meta/stages/<NN>/`, and the next stage receives one
`STAGE_BATCH_START … STAGE_BATCH_END` with the exact changes, in one new stage generation. A name elsewhere in the
workspace is a **tracked output** — the docs snippet case, where a generator rewrites a regular Markdown file that is
also in the root trio. It is hashed and reported in the same stage batch, but it does **not** enter the stage state:
the root trio owns that name, and a stage state must not describe a tree twice. A name below a *different* stage's
folders is `ERROR{protocol}`. Both kinds of entry are hashed with the producing stage's hash mode; the stage batch,
not a later root batch, is the fingerprint's authority when the two modes differ.

Unchanged files (same hash, size and flags) produce no change and no new stage generation. A batch that names no
files is a boundary-only round and falls back to the ordinary stage scan, which is what a script writing a whole
folder needs.

**Several batches are the point.** Each open batch keeps its own buffer; ending one applies only its names, so two
compilers in the same stage never mix their outputs. The stage generation serializes them in end order, and a
`STAGE_BATCH_END` still carries that batch's exact counts. Batches do not advance the `BUILD_DONE` barrier; a
builder that also holds a stage still acknowledges it separately.

**Failure and limits.** An unknown batch id, a duplicate open id, a malformed name, or a name in another stage's
folders is `ERROR{protocol}`. A file that vanished or changed while it was hashed fails the ingest: the daemon logs
it, counts `app_batch_failures`, publishes no batch, and the connection stays open. A batch that stays open for
`app_batch_timeout_ms` (default 120 s, `FSMETA_APP_BATCH_TIMEOUT_MS`, `0` disables) is dropped and counted in
`app_batch_timeouts`; a connection that leaves drops its open batches. One root tracks at most 64 batches, one
batch at most 65 536 names and 16 MiB of path bytes.

**A tracked output also reaches the root stream.** The daemon does not suppress the root's own batch for a file it
reports as tracked: the file is a real change to the source tree, and every other subscriber must see it. A tool that
watches a file it rewrites must therefore be idempotent (or compare the content hash it wrote); the stage batch is
the "this was generated" signal, not a replacement for the root batch.

**`fsmeta serve` does not implement this section.** The frames are client → server and daemon-only; `serve` is a
replay-only server and answers anything after `SUBSCRIBE` the same way it always has. `root status --json` reports
the open count and the published/failed/timed-out counters; they are host state, never trio content.

### CLIENT_INFO

A daemon can tell *that* a client is attached, but not which one: the kernel answers uid/gid on POSIX (plus a pid on
Linux) and nothing at all on Windows, where `AF_UNIX` has no peer query. `CLIENT_INFO` closes that gap by letting the
client say what it is. It is **diagnostic and optional**: the daemon displays it (`fsmeta root status`), never makes a
policy decision from it, and a client that never sends it is simply anonymous.

**`CLIENT_INFO` (kind `0x16`, client → server, protocol `0x0108`)**

```text
u32  pid                 the client's own process id, 0 = none to report
u16  name_len            1..64
     name                UTF-8, e.g. `jcodebuddy-watch`
u16  version_len         0..32
     version             UTF-8, may be empty
```

**Where it goes.** After the client has read the server's `HELLO` — so it knows the greeting it just answered — and
**before** its `SUBSCRIBE`, once, on its own connection:

```text
client → HELLO, CLIENT_INFO, SUBSCRIBE
server → HELLO, STATE, START_BATCH … END_BATCH …
```

The daemon reads it in the handshake, before it starts the replay, so a slow wake scan or a large replay never hides
who is attached. It also accepts the frame later in the stream (a client that sends it late is recorded, not
punished) and records only the **first** one: the identity is a label for a connection, and a later frame would only
make the label describe something else.

**Send it only to a daemon that can read it.** The frame is gated on the *server's* announced minor, not on the
client's own: a `0x0107` daemon ends the connection on an unknown kind, so a client sends `CLIENT_INFO` only when
`HELLO.protocol` has the same major and a minor `>= 8`. That is what keeps one library usable against an older
daemon — it simply stays anonymous there.

**Refusals.** A payload whose `name_len` is 0 or above 64, whose `version_len` is above 32, or whose lengths disagree
with the frame's `length` is `ERROR{protocol}` (detail `malformed CLIENT_INFO`) and the connection ends: a truncated
or padded identity is a broken frame, not a shorter one. The daemon never clamps a frame that claims to be valid —
cutting a name is the client's job, before it writes the frame.

**Bounds and trust.** Both caps exist because the identity is shown to a person and stored per connection; nothing but
the status page reads it. It is **not authentication**: a client can claim any name, and the peer credentials plus the
`0600` socket mode remain the boundary (§ Owner-only sockets). It is host state, never trio content.

### QUERIES

The CLI answers four questions about a root by reading its trio — `match`, `find`, `changed` and `reconcile` — and a
client that already holds the socket should not have to parse `files.meta`/`files.txt` itself to ask the same ones.
`QUERY` (**`0x17`**, protocol `0x0109`) asks the server to run exactly those commands against the root's **on-disk
trio** (and its batch archive for `reconcile`) and answer with the same data.

**A query is its own connection, and one-shot.** It takes the place of `SUBSCRIBE` in the handshake:

```text
client → HELLO, QUERY
server → HELLO, QUERY_ENTRY … QUERY_END            (typed)
server → HELLO, QUERY_JSON                        (the `json` flag)
```

It never subscribes, so it never wakes a sleeping root: the answer is the last **published** generation, which is
exactly what the CLI would print for that root at that moment. A client that needs the tree as it is *now* subscribes
(which wakes the root) or asks the control plane for a `wake` first.

**`QUERY` payload** (little-endian; header 24 bytes, then the variable part):

```text
u8   command       0 = match, 1 = changed, 2 = reconcile
u8   flags         bit 0 = json (answer with QUERY_JSON), bit 1 = paths_only (`find`); other bits refused
u16  pattern_len
u16  since_len
u16  reserved      0, refused when set
u64  from          reconcile: the consumer's generation
u64  to            reconcile: inclusive upper bound; 0 = the newest batch
     pattern       wildmatch pattern (match/find), 0..4096 bytes
     since         the CLI's `--since` (ISO-8601 or relative `1h`, `30m`, `2d`), 0..64 bytes
     filter        reconcile only, `SUBSCRIBE`'s include/exclude section verbatim; empty = pass-all
```

The command/flag combinations are the CLI's, and a combination the CLI has no form for is `ERROR{protocol}`:
`match` takes a pattern and an optional `since`; `find` is `match` with `paths_only` (the rows are identical, only the
JSON document differs); `changed` takes a `since` and nothing else; `reconcile` takes `from`/`to` and the filter and
refuses a pattern or a `since`.

**Typed answer.** One `QUERY_ENTRY` per row (the same 64-byte entry + name `CHANGE_ENTRY` carries, so the entry
decoder is the same one), then `QUERY_END` (**`0x19`**, 40 bytes):

```text
u64 count, added, changed, deleted, generation
```

For `match`/`find`/`changed` the entry is the trio entry and the three split counts are `0`; for `reconcile` the entry
carries the change kind in its change bits (`0x20` added, `0x40` changed, `0x80` deleted, § 17.2), its `mtime_ns` is
`0` (a change record carries identity, not a post-state mtime) and the split counts are the change counts.
`generation` is the state the answer describes: the trio's generation for `match`/`changed`, the reconciled `to` for
`reconcile`. A client applies the rows at `QUERY_END`, for the same reason a batch is applied at `END_BATCH`.

**JSON answer.** With `flags` bit 0 the server answers with one `QUERY_JSON` (**`0x1A`**) frame whose payload is the
CLI's document **byte for byte** — `match --json` and `changed --json` are the entry objects, `find --json` the names,
`reconcile --json` the `{"name", "kind"}` records. The typed row frames are not sent in that mode; the document is the
whole answer, and the connection ends.

**Refusals are the protocol's own codes.** `reconcile` keeps the two batch refusals: `ERROR{2}` (`batch-too-old`) when
`from` predates the retained window, `ERROR{3}` (`batch-gap`) when `to` is past it — the detail names the window
(`batches start at 41`, `the archive holds 41..60`) exactly as the CLI's sentence does. A root with no usable trio is
`ERROR{protocol}` ("no trio under the root yet" / "the trio does not validate"), and an unparseable `since` is
`ERROR{protocol}` too, never "no filter".

**The control plane answers the same questions in JSON.** `query.match`, `query.find`, `query.changed` and
`query.reconcile` (§ `FORMAT.daemon.md` § 4d) take `root` plus the same fields and reply with the document — the same
executor, so the two channels cannot disagree.

**`fsmeta serve` answers too**, because the code path is shared: a query on its socket reads the same on-disk trio.

### What the wire deliberately does not carry

- **File contents.** A client that needs a file's bytes asks the host OS, not the engine; the engine hashes on request
  (§ 12) and reports the hash, not the data.
- **The trio's own bytes.** `SUBSCRIBE` is the incremental path; a client that wants the whole state for the first time
  reads `files.meta` / `files.txt` / `files.json` directly, or asks for a snapshot message that is not specified yet.
- **Ordering by clock.** `START_BATCH.started_ns` exists for diagnostics; ordering is the batch number, never a
  timestamp, because a clock can go backwards and a sequence cannot.
- **Build artifact paths in a root batch.** Artifacts are usually ignored by the root walk, so they have no root
  `CHANGE_ENTRY`; the stage batch (`STAGE_CHANGE_ENTRY`) is where a declared stage's changed artifacts are named.
  Putting artifact paths into the root trio would make it describe files the project excluded and change every root
  batch and vector for one tool's workflow. The stage state under `.fs-meta/stages/<NN>/` is the separate, sorted
  form.

### Why two boundaries: the consumer can work during the batch

`START_BATCH` and `END_BATCH` are not only a framing device — they tell a consumer **which work it may begin now and
which must wait for the whole change set**, and that distinction is where the latency advantage comes from.

Work that is **independent per entry** can start the moment its `CHANGE_ENTRY` arrives, while the rest of the batch is
still being decoded and transferred:

- reading the file's bytes (or opening it for the host tool that will use it) and hashing/parsing them;
- building the consumer's own per-file rows, index entries or parse trees;
- scheduling per-file work on a thread pool, one task per change.

Work that **depends on the complete set** is postponed to `END_BATCH`, and the reason is that it cannot be decided
from a prefix:

- a removed directory removes its subtree, and the set of surviving names is only known at the end;
- renames and "same content, new name" detection need both sides of the window;
- aggregate structures — inverted indexes, dependency graphs, "is any file dirty" flags — need every change before
  they are consistent;
- the durable commit itself: one transaction, one `generation` watermark advance, one "generation g applied" event.

So a consumer that waits for the last byte pays `transfer + independent_work` serially; one that pipelines pays
`max(transfer, independent_work)` and hides the parsing under the network. On a batch of a few thousand entries over a
socket that is a real difference, and on a local socket it is the difference between "the watcher's latency" and "the
watcher's latency plus the indexer's".

The correctness rule is unchanged: **pipelined work is speculative until `END_BATCH`.** A consumer may do it, must not
acknowledge it, and must be able to discard it — if the connection drops or a count mismatches, it keeps its old
`from_batch` and replays from there. Because the independent work is a pure function of (entry, file bytes), replaying
it is safe, which is what makes the pipelining free rather than merely fast.

`START_BATCH` also fails fast: `number` and `parent` are in the first message, so a consumer whose `from_batch` does not
match `parent - 1` learns it immediately instead of after receiving a change set it cannot apply.

### Handshake

A handshake should answer four questions before any change flows — *which protocol, which layout, which hash, which
role* — and it should be impossible to confuse with either JSON-RPC or a stray write to the socket.

**Simultaneous greeting.** Both sides send one `HELLO` immediately on connect, without waiting:

```
kind   = 0x01            (2 bytes, little-endian, always < 0x7B)
flags  = 0               (2 bytes)
length = 24              (4 bytes: a FIXED greeting size)
payload:
  u16  protocol        major << 8 | minor
  u16  entry_size      64
  u8   hash_algorithm  0 = wyhash64
  u8   role            0 = server, 1 = client
  u8   capabilities    bit 0 = snapshot, bit 1 = changes_hash, bits 2..7 reserved
  u8   reserved        0
  u64  generation      the newest batch this side knows (0 = none)
  u64  max_frame       largest payload this side will accept
```

Then each side reads the peer's greeting and checks it, in this order and with these names — the same ones the file
format uses, so a client reports one vocabulary:

| check                                   | failure                  |
| --------------------------------------- | ------------------------ |
| `entry_size == 64`                      | `unsupported-entry-size` |
| `hash_algorithm == 0`                   | `unsupported-hash`       |
| `major` differs from ours               | `unsupported-version`    |
| `length` is not the greeting's fixed 24 | protocol error           |
| unknown **required** capability bits    | `unsupported-capability` |

Minor versions are negotiated by allowance: a newer minor may append fields after byte 23 and advertise them in
`capabilities`; an older peer reads the fixed 24 bytes and ignores the rest because `length` tells it how much to skip.
**This implementation does not use that allowance yet** — it accepts `length = 24` exactly and refuses a longer
greeting (see § Values this implementation pins). Major versions change the layout and are refused rather than guessed.

After the greeting the client sends `SUBSCRIBE {from_batch}` — optionally preceded by one `CLIENT_INFO` (§ CLIENT_INFO),
which is where the daemon learns which program is attached; the server replies with `HELLO`-derived replay
(`START_BATCH` … `END_BATCH` per generation) or the live stream. There is no "who speaks first" question because both
greet at once, and no state machine whose order can deadlock.

### Values this implementation pins

The layout above is the format. Three of its values are this implementation's choice, and they are pinned here so a
client author reads them instead of inferring them from the server's bytes.

**`protocol` is `0x0109`** — major 1, minor 9. A client must use major 1; a different major is
`unsupported-version`. The minor is negotiated by allowance, as above. Minor 1 is the `STATE` frame (§ STATE), minor
2 is `GIT_EVENT` (§ GIT_EVENT), minor 3 is the staged-build barrier, minor 4 adds the streamed stage batch, minor 5
adds `SUBSCRIBE_V3` with the stage-batch replay cursor (§ BUILD_STAGES), minor 6 adds the app-published
`APP_BATCH_*` frames (§ APP_BATCHES), minor 7 lets an app batch supply each file's identity instead of making
the daemon hash it again, and minor 8 adds the optional `CLIENT_INFO` frame (§ CLIENT_INFO), in which a client says
what it is; there are no deployed clients, so each bump was made once and every
implementation was updated together — no capability bit gates either, and a `0x0100`–`0x0107` caller is still
accepted because the major matches. A minor-2 client that does not know `0x0a` must refuse it rather than skip it (an
unknown kind closes the connection), which is why the bump is a bump: a reader must be able to say "I do not know
this frame". `CLIENT_INFO` is the one frame a client sends conditionally, on the server's minor: the alternative —
sending it to a daemon that cannot read it — would end the connection.

**`ERROR` codes** are the `u16 code` at offset 0 of the payload (kind `0x05`). The number is the contract: the UTF-8
message that follows begins with the code's word and `: `, then detail for a human, so a client branches on the number
and never on the text.

| code | word            | sent when                                                                                          |
| ---- | --------------- | -------------------------------------------------------------------------------------------------- |
| 1    | `protocol`      | the peer's greeting is not a `HELLO` frame with `length = 24`, its payload does not decode (`role` outside 0/1), or it fails a greeting check (`unsupported-entry-size`, `unsupported-hash`, `unsupported-version`, `unsupported-capability`); `SUBSCRIBE` is shorter than 8 bytes, its `from_batch` is newer than the newest batch, or its extended filter section is malformed; `SUBSCRIBE_V2` has a reserved flag or a malformed section, `BUILD_STARTED`/`BUILD_DONE` names a generation above the head, or a stage-batch frame has a wrong length or status; or a frame prefix is refused (`unknown-kind`, `unsupported-flags`, `frame-too-large`) |
| 2    | `batch-too-old` | `from_batch + 1` is below the oldest retained batch, so replay cannot start where the client asked |
| 3    | `batch-gap`     | a generation in `from_batch + 1 ..= newest` has no batch directory                                 |

**`changes_hash` is `0`, and its capability bit is clear.** The server advertises `capabilities = 0`, so bit 1
(`changes_hash`) is off and every `END_BATCH` carries `changes_hash = 0`. What the field would hash is not specified
yet, so **a hash-verifying client must not rely on it**: treat it as absent and use the exact `added` / `changed` /
`deleted` counts, which the document does define, as the batch's integrity check. Bit 0 (`snapshot`) is clear for the
same reason — the snapshot message is not specified yet.

Two consequences of the same "pin it, do not guess" rule. Capability bits outside `0x03` are treated as required by
this server and refused with `unsupported-capability`, so a reserved bit is never silently ignored. And a greeting
longer than 24 bytes is a protocol error, so a newer minor must still greet in the fixed 24 bytes.

### Lessons taken from ZMTP (ZeroMQ's wire protocol)

ZMTP solved several of these problems a decade earlier, and four of its decisions transfer directly:

- **A fixed greeting before any length-prefixed frame.** ZMTP's greeting is 64 fixed bytes; only after it do frames with
  length fields begin. The lesson: bootstrap framing with a size both sides already know, so a wrong length assumption
  cannot corrupt the stream before the first frame is parsed. That is why our `HELLO` payload is fixed at 24 and the
  variable frames come after it.
- **A signature that cannot be another protocol.** ZMTP starts with `0xFF` followed by zeros specifically so an HTTP or
  other text request cannot be mistaken for it, and a peer that sees a non-matching first byte can report "not ZMTP"
  instead of guessing. Ours is the same idea in the other direction: every `kind` is `< 0x7B`, so a binary greeting can
  never begin with `{` and JSON-RPC is identified by `0x7B 0x22`.
- **Version and mechanism advertised in the greeting, not discovered later.** ZMTP puts `major`, `minor`, a 20-byte
  mechanism name and an `as-server` bit in the greeting, and negotiates security *after* the transport is framed. We
  copy the shape — `protocol`, `capabilities`, `role` — and deliberately leave the mechanism slot empty: a loopback
  unix socket has no authentication story today, but reserving the byte means adding one later does not need a major
  version. ZMTP's own rule applies: an unknown mechanism is an error, never a silent downgrade — the same reason an
  unknown capability bit is `unsupported-capability` rather than ignored when the sender called it required.
- **Command frames, separate from data frames, so the protocol can grow.** ZMTP 3.1 added `PING`, `PONG` and `ERROR` as
  command frames without a version bump, precisely because a command is a frame with a different flag rather than a new
  envelope. Our kind table is that idea taken to its end: everything, including `CHANGE_ENTRY`, is a kind, so a new
  message is a new number and an old peer refuses it cleanly instead of misparsing it.

Two ZMTP choices we deliberately do **not** copy:

- **Short and long length encodings.** ZMTP uses a one-byte length below 256 and eight bytes above; at 64 bytes per
  entry our frames are always over the threshold, so the shorter form would only add a branch. A 4-byte `length` in
  the prefix is simpler and measurable: it costs 8 bytes per entry on the wire, and a replay of 3,900 entries is
  ~31 KB, which is not a reason to complicate the decoder.
- **Skipping an unknown frame by its length.** A ZMTP peer may skip a frame it does not understand. Here that is the
  one unrecoverable mistake: a skipped `CHANGE_ENTRY` is a silently wrong index, so an unknown `kind` is an error and
  the connection is closed, and the client resumes from its own `from_batch`.

One ZMTP idea worth adopting later is **multipart (`MORE`)**: one frame carrying several entries would amortise the
8-byte prefix over a whole batch. It trades away the per-entry self-delimiting property — a client could no longer
validate `length == 64 + nameLength` per message and would have to walk a frame's interior — so it belongs after a
measurement shows the prefix is the cost, not before.

### Multipart: reserved, not specified

`flags` bit 0 is **`MULTIPART`**. It is *defined* and *unused*: every message today carries it clear, and a receiver that
sees it set answers `unsupported-flags` and closes the connection rather than guessing what follows. "Reserved" must
never be read as "supported", or a future sender would be silently ignored by today's reader.

What it will mean when it is specified:

- one frame carrying **several `CHANGE_ENTRY` payloads back to back**, each still self-delimiting by `64 + nameLength`;
- the 8-byte prefix is paid once per frame instead of once per entry — on a full replay of 3,900 entries that is
  ~31 KB of prefix, the largest single overhead the protocol has today;
- the cost is the property this document relies on elsewhere: a receiver could no longer check one message against one
  `length` field, and a truncated interior would be harder to diagnose than a truncated frame.

Why it is reserved rather than specified: **nothing needs it yet**, and reserving costs one bit. That bit is also what
keeps the door open — without it, a later batched framing would have to overload `kind` or bump the major version,
both of which break peers for a change that is purely an optimisation.

The rules for today, so the reservation is enforceable rather than decorative:

| today      | rule                                                                |
| ---------- | ------------------------------------------------------------------- |
| senders    | write `flags` as `0`                                                |
| receivers  | `flags != 0` → `unsupported-flags`, close, resume from `from_batch` |
| bits 1..15 | reserved on the same terms as bit 0                                 |

### Optional HTTP endpoint

`fsmeta serve <root> --http` also exposes the socket through an HTTP endpoint via the
[socutil](../socutil/) library. The port is the only thing the flag chooses: bare `--http` binds 8765, as before,
`--http=<port>` the port you name, and `--http=0` any free port the operating system hands out, which is then
announced on stdout as `socutil listening on http://127.0.0.1:<port>/`. The flag is valid only for `serve`; any
other command given it fails with `fsmeta: --http is only valid for the serve command`. The HTTP endpoint is a
front for the same Unix socket: the socutil UI lists the socket by name (`fs-meta.socket`) and relays it over a
WebSocket byte tunnel or an SSE tail. The binary protocol on the Unix socket is unchanged; the endpoint is an
optional convenience for browsers and tools that cannot open a Unix socket directly.
