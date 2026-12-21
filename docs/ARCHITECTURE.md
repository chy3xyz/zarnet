[English](ARCHITECTURE.md) | [简体中文](ARCHITECTURE.zh-CN.md)

# Zarnet Architecture

This document describes Zarnet 0.1.0: module boundaries, data ownership, concurrency model, protocol handling, persistence, and testing strategy. It mirrors the sections of [ARCHITECTURE.zh-CN.md](ARCHITECTURE.zh-CN.md), with a more compact prose style in English. For the full Garnet-alignment plan, gap matrix, and phased roadmap, see [ALIGNED_ARCHITECTURE.md](ALIGNED_ARCHITECTURE.md).

## M1 status at a glance

Zarnet 0.1.0 implements the M1 foundation across 14 batches:

| Area | Landed |
| --- | --- |
| Memory & parsing | `MemoryBudget`, size-class `BufferPool`, pooled per-connection receive buffer, zero-copy incremental RESP parser, compile-time command-table index |
| Concurrency | 64-shard key locks shared across DBs (`Wyhash(key) & 63`), global `Server.mutex` gone, `KeySpec` metadata and ordered `ShardGuard` acquisition, `EXEC` pre-locking |
| Replies & backpressure | Per-connection bounded asynchronous `Sender` with writer thread, hard/soft slow-client limits, lazy watchdog, non-blocking Pub/Sub enqueue |
| Command architecture | Compile-time packed `CommandFlags`, `CommandId`, `StaticStringMap` lookup, exhaustive `moduleOf(id)` routing, static `switch(CommandId)` dispatch in all 10 handler modules |
| API boundary | `GarnetApi`/`StorageSession`/`StoreBackend`; every handler accesses storage through the API (no direct shard-store access), with incremental read/write APIs for lists, sets, hashes, sorted sets, and GEO |
| Observability | `SLOWLOG`, `LATENCY LATEST/HISTORY/RESET`, Redis 7-style `LATENCY HISTOGRAM`, `COMMAND GETKEYS`, runtime thresholds, persistent `slowlog.state`/`latency.state` sidecars |
| Commands | 181 top-level commands across 11 modules; 84 unit tests; 22 integration groups; redis-py RESP2/RESP3; three cross-compilation targets |
| Performance | Pooled receive buffers, zero-copy parsing, shard locks, async senders, multi-client benchmark scripts and recorded results |

## 1. Design goals

1. **Protocol compatibility:** any standard Redis client can connect and work (RESP2/RESP3, inline commands, pipelining, binary-safe keys/values).
2. **Single-node correctness first:** data operations execute atomically under shard key locks with a fixed lock order and reverse release order; expiry, multi-type values, transactions, and AOF are predictable.
3. **Explicit memory ownership:** no GC; every key, value, and container element has a single owner released through `Value.deinit` / `Database.deinit` / `Client` cleanup; per-request parsing uses a reusable Arena.
4. **Zig 0.17.1 idioms:** `main(init: std.process.Init)`; networking via `std.Io.net.IpAddress.listen / Server.accept / Stream`; `std.Io.Mutex`; `std.Io.random`; `std.Io.Clock.real`; positional file IO through `std.Io.Dir / File`.

## 2. Module map

| File | Responsibility |
| --- | --- |
| `src/main.zig` | Parse CLI, create `Server`, open and replay AOF, load `SLOWLOG`/`LATENCY` sidecars (`loadObservabilityState`), listen on TCP, create a `Client` per accepted connection and spawn its thread |
| `src/server.zig` | `Server`, `Client`, `Config`, `Aof`; memory budget, buffer pool, independent lock domains (`shard_locks`, `aof_mu`, `pubsub_mu`, `clients_mu`, `cfg_mu`, `client.meta_mu`); connection loop using receive buffer + incremental parser + async sender; client registry/cleanup; Pub/Sub registry and enqueue-only delivery; AOF append/parse/replay; SLOWLOG ring and LATENCY samples (atomic threshold/length/tracking fast path); 21-bucket latency histogram as `[CommandId][16 stripes][21 buckets]` atomic counters; `slowlog.state`/`latency.state` sidecar persistence with truncated/corrupt-tail tolerance; atomic statistics and config helpers |
| `src/commands.zig` | Command dispatch pipeline: uppercase command name, `specs.lookup` → `CommandId/Spec/CommandFlags`, arity check, enum-based auth/subscription checks/MULTI queueing, EXEC/WATCH, `KeySpec` shard locking, exhaustive `moduleOf(id)` static routing; top-level `observeCommand` records EXEC once and skips replay |
| `src/specs.zig` | Metadata for 181 commands (name, arity, flags, `manual_aof`, `KeySpec` key layout, `addKeyLocks`, `extractKeys` for `COMMAND GETKEYS`); compile-time parsing of flags into packed `CommandFlags`, generated `CommandId` enum with order/uniqueness validation, `StaticStringMap(CommandId)` O(1) lookup |
| `src/cmd_common.zig` | Shared error messages, TTL parsing, sorted-set collection/sorting helpers, random/shuffle helpers |
| `src/cmd_string.zig` | String and bitmap commands: `switch(CommandId)` dispatch; all commands through `GarnetApi` (`readString/upsertString`), including APPEND/SETRANGE/SETBIT/INCRBYFLOAT/BITCOUNT and BITOP/BITPOS/BITFIELD(_RO); empty SETRANGE does not create a key; BITFIELD parses all subcommands before mutating |
| `src/cmd_key.zig` | Key, expiry, KEYS/SCAN/RANDOMKEY, RENAME/RENAMENX/COPY/MOVE, SELECT/FLUSHDB/FLUSHALL; all through `GarnetApi` (`flushDb/flushAll`, `dbCount`, `keyInfo`, etc.) |
| `src/cmd_list.zig` | Lists: incremental writes via `listPush/listPop/listSet/listRem/listTrim/listInsert/listMove`; O(1) `listLen/listIndex`; `LRANGE` via borrowed `listRange`; `LPOS` via in-place `listPos`; no whole-list snapshots |
| `src/cmd_hash.zig` | Hashes: in-place `hashSetFields/hashDeleteFields` and single-field `hashField/hashLen`; paginated `hashLen + hashEntriesPage` for HGETALL/HKEYS/HVALS/HSCAN; random sampling via `hashRandomEntry/hashRandomDistinct`; no whole-hash snapshots on command paths |
| `src/cmd_set.zig` | Sets: incremental `setAdd/setRemove/setMove/setPopRandom`, O(1) `setLen/setIsMember`, paginated `setMembersPage`, random sampling; set operations via `setOpMembers/setInterCard` on live sets; `*STORE` via incremental `setReplaceMembers`; no `readSet/upsertSet` calls on command paths |
| `src/cmd_zset.zig` | Sorted sets: all 32 commands incremental (`zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries`, `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct`, `zsetOpEntries/zsetInterCard`); ranges/ranks collect borrowed entries and sort in memory; `ZSCAN` uses hash-table slot cursors; no `readZSet/upsertZSet` on command paths |
| `src/cmd_hll.zig` | HyperLogLog PFADD/PFCOUNT/PFMERGE using Redis-style dense strings (`HYLL` header 16 B + 16384×6-bit registers = 12,304 B; MurmurHash64A seed `0xadc83b19`, alpha_m + small-range linear counting); all via `GarnetApi` |
| `src/cmd_geo.zig` | GEO commands on 52-bit interleaved geohash scores (26 bits × 2, matching Redis); GEOADD in-place via `zsetAddEntries` with pending-triple tracking and NX/XX/CH; point/range queries via `zsetScore/zsetLen/zsetEntriesPage`; STORE via `zsetReplaceEntries`; haversine radius 6,372,797.560856 m; m/km/ft/mi; FROMMEMBER/FROMLONLAT, BYRADIUS/BYBOX, ASC/DESC, COUNT [ANY], WITH*, STORE/STOREDIST |
| `src/cmd_pubsub.zig` | SUBSCRIBE/UNSUBSCRIBE/PSUBSCRIBE/PUNSUBSCRIBE/PUBLISH/PUBSUB; `switch(CommandId)` |
| `src/cmd_server.zig` | PING/ECHO/QUIT, AUTH/HELLO/RESET, CLIENT, CONFIG (GET/SET/RESETSTAT/REWRITE), INFO (keyspace via `dbCount/dbStats`), COMMAND (including GETKEYS via `extractKeys`), TIME, SAVE/BGSAVE/LASTSAVE, MEMORY/OBJECT (via `keyInfo/memory_bytes`), SLOWLOG, LATENCY HISTOGRAM |
| `src/observability.zig` | Redis 7-style 21-bucket microsecond histogram helpers (`bucketIndexFor`, `cumulativeCounts`, `nonEmptyBucketCount`, 16 stripes, `latency_samples_max=160`) and `ZNSLOW01`/`ZNLAT001` sidecar binary codecs with truncation/corruption recovery |
| `src/resp.zig` | RESP2/RESP3 reply encoder `Out` and `encodeCommand` |
| `src/common/memory_budget.zig` | Lock-free atomic memory budget accounting (used/peak/optional limit) |
| `src/common/buffer_pool.zig` | Power-of-two size-class buffer pool (256 B–1 MiB), per-class `std.Io.Mutex` free lists, cache limits, budget accounting, large blocks direct |
| `src/protocol/request.zig` | Incremental zero-copy RESP parser: multibulk slices point into input buffer, inline tokens allocated from Arena; returns `need_more`/`command`/`protocol_error` |
| `src/net/recv_buffer.zig` | Pooled per-connection receive buffer: growth on demand (≤8× step, capped by `max_frame_len`), compaction, idle shrink |
| `src/net/sender.zig` | Bounded async `Sender`: mutex/condition-guarded chunk queue, writer thread, hard/soft limits, lazy watchdog, `MemoryBudget` accounting, abort via `stream.shutdown(.both)`, drain/abort on close |
| `src/sync/striped_lock.zig` | Shared 64-shard `ShardLocks` and bitmap `ShardGuard` (ascending lock, descending release, single/multi/all-shard); `shardForKey` uses Wyhash consistently with storage |
| `src/api/api_types.zig` | API result/status types: `Status` (including `overflow`/`already_exists`), `ApiError`, `ValueType`, string/TTL/key-info types, snapshot types retained for tests, and incremental list/set/hash/zset result/page/view types |
| `src/api/garnet_api.zig` | Compile-time generic `GarnetApi(Backend)` facade with `Default = GarnetApi(StoreBackend)`; forwards storage methods and contains extensive API lifecycle, OOM-atomicity, borrow-lifetime, TTL, and WATCH-version unit tests |
| `src/storage/session/storage_session.zig` | `StorageSession{store, db_index, now_ms}`: DB selection, timestamp, index validation |
| `src/storage/session/store_backend.zig` | Implements the API on sharded in-memory storage (caller holds shard locks): string/expiry/version/key enumeration/rename/copy/move; incremental list/set/hash/zset operations; snapshot methods `readZSet/upsertZSet/readList/upsertList/readSet/upsertSet/readHash/upsertHash` are retained for tests/future use and are not called by command paths; `keyInfo` includes approximate `memory_bytes` |
| `src/store.zig` | `Store`, `Database` (64 `Shard`s), `Shard`, `Entry`, `Value` (string/list/set/hash/zset), `ZSet`, `takeEntry/entryPtr/liveStats`, versions and collection helpers |
| `src/util.zig` | Glob matching, integer/float parsing, float formatting, range normalization, inline tokenization |
| `src/tests.zig` | Unit test aggregation entry point |

## 3. Request lifecycle

```text
Client thread:
  recv = RecvBuffer.init(&server.buffer_pool, 64 KiB, max_frame_len)
  loop:
    while recv.len() > 0:
      arena.reset(.retain_capacity)
      parsed = request.parse(arena, recv.data())       // zero-copy: slices point into recv.buf
      switch parsed:
        need_more(nm)   -> consume nm.consumed if > 0; break
        protocol_error  -> reply -ERR Protocol error and close
        command         -> recv.consume(consumed)
          out.clear(); out.proto = client.proto
          commands.dispatch(server, client, args, &out)
            // collect shards by spec.addKeyLocks and lock via guard
            // EXEC pre-locks WATCH keys + queued command keys; nested calls do not relock
          client.sender.enqueue(out.bytes())           // copy into queue, wake writer; no socket write
          if client.shutdown -> client.sender.stop(.drain); std.process.exit(0)
    if recv.len() == 0: recv.shrinkIfIdle() else recv.compact()
    if writable().len == 0: recv.growTo(recv.len() + 1)
    n = stream.read(io, &iov); if n == 0 -> EOF
    recv.didRead(n)
    network_input_bytes.fetchAdd(n)

Sender writer thread:
  wait for queue chunk or draining/aborted
  detach head chunk (kept in inflight_bytes)
  writeAll(chunk) -> flush when queue is empty
  on write/flush error: shutdown(.both) + aborted + wake
```

Key points:

- **No locks during reads:** blocking socket reads happen outside every lock. Receive buffers come from `BufferPool` (start 64 KiB), grow only when full (≤8× step, capped at `max_frame_len` = 1 GiB), and are not preallocated from a declared header length; drained buffers shrink back when idle.
- **Argument lifetime:** multibulk slices point into the receive buffer and are valid only during this `dispatch` call. State kept across commands (MULTI queue, WATCH keys, subscription names, CLIENT name, etc.) is copied by its owner; inline tokens are allocated from the request Arena.
- **Key-driven locking:** `specs.Spec.key` describes each command's key positions (`range / numkeys / all_shards / none`). `ShardGuard` collects shard IDs in a bitmap, locks in ascending order, and releases in descending order, preventing deadlocks regardless of argument order. Only true key arguments are locked (e.g. MSET alternating args, ZUNIONSTORE truncated by numkeys, SINTERCARD has no destination key).
- **Replies outside shard locks and never directly on sockets:** handlers append RESP bytes to an in-memory buffer, release shard locks, then call `client.sender.enqueue` to copy into the queue and wake the writer. No blocking write occurs under a lock, so slow clients cannot stall commands holding shard locks.
- **Pub/Sub encodes and enqueues only:** `PUBLISH` iterates targets under `pubsub_mu`, encodes with each target's protocol (briefly taking `meta_mu`), and calls `target.sender.enqueue`. Overflow/timeout follows the Sender slow-client path (drop queue, `shutdown(.both)`, count) without writing sockets under the lock. `pubsub_mu` stays held through enqueue so subscriber pointers cannot be freed during cleanup. Lock order: `shard_locks → {aof_mu, pubsub_mu, clients_mu, cfg_mu, client.meta_mu}`, `clients_mu → pubsub_mu → client.meta_mu`, `pubsub_mu → client.meta_mu`; `Sender.mu` is a leaf lock.
- **Error isolation:** `dispatch` catches internal handler errors (e.g. OOM), rolls back partial reply bytes, returns `-ERR internal error: ...`, and keeps the connection usable.

## 4. Command pipeline (commands.zig)

1. **Command name:** copy into a stack buffer uppercased when ≤64 bytes and look up via `specs.find`; unknown commands set `multi_error` inside MULTI.
2. **Arity:** positive arity means exact argument count (including command name); negative means minimum count.
3. **Auth:** when `requirepass` is configured and the client is unauthenticated, return `NOAUTH` except for AUTH/HELLO/QUIT/RESET.
4. **Subscription mode:** RESP2 clients in subscribe mode may only run subscription commands plus PING/QUIT/RESET; RESP3 clients are unrestricted.
5. **Transaction queueing:** when `in_multi && !from_exec` and the command is not MULTI/EXEC/DISCARD/WATCH/RESET/QUIT, deep-copy arguments into the queue under `client.meta_mu`, update `last_cmd`, and reply `+QUEUED`.
6. **Transaction control commands:**
   - `MULTI`: nested call errors; state changes under `client.meta_mu`.
   - `DISCARD`: clear queue and WATCH under `client.meta_mu`.
   - `EXEC`: queued errors → `EXECABORT`; otherwise build a `ShardGuard` covering all WATCH keys and keys of queued commands extracted by `KeySpec` (any `.all_shards` locks every shard), lock once; verify WATCH versions via `GarnetApi.watchVersion` (mismatch → empty array and counter); otherwise take the queue under `client.meta_mu`, write the array header, then execute each command recursively with `from_exec=true` and the same guard (no relocking), appending to the same reply buffer.
   - `WATCH`: lock keys via `KeySpec`, record current DB and key version via `GarnetApi.watchVersion`, append under `client.meta_mu`; `UNWATCH` clears under metadata lock.
7. **Normal command:** collect shards via `spec.addKeyLocks` and lock (reuse outer guard inside EXEC); `dispatchHandlers` uses exhaustive `moduleOf(id)` (compile-time guarantee each `CommandId` maps to exactly one module; transaction control excluded) and calls the module's `dispatch(srv, cl, id, args, out)`, which switches statically on `CommandId`. Update `last_cmd` under `client.meta_mu` and atomically increment `commands_processed`.
8. **Statistics and AOF:** if the reply does not start with `-` (no error), `flags.write` is true, and `manual_aof` is false, call `server.aofLog(client.db, args)` while shard locks are still held (`aof_mu` serializes offset and writes).

### Manual AOF commands

Relative-time and random commands must emit canonical records:

- `SET` with EX/PX/EXAT/PXAT: write `SET key value`, then `PEXPIREAT key abs_ms`; without expiry write the original command.
- `SETEX/PSETEX`: same normalization.
- `GETEX`: emit `PEXPIREAT/PERSIST` only when expiry/PERSIST options are present.
- `EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT`: write `PEXPIREAT key abs_ms` (even with NX/XX/etc., the final state after success matches).
- `SPOP`: log the actually popped members as `SREM key member...`.

`aofLog` tracks `Aof.last_db` and inserts `SELECT db` when switching DB. On write failure it closes the file and disables AOF to avoid appending to a damaged log. Records for the same key (e.g. SET + PEXPIREAT) preserve order under the shard lock; records for different keys may interleave but remain independent and semantically equivalent.

## 5. Storage model and ownership

```text
Server
 └── Store
      └── dbs: []Database                  // default 16
           └── shards: []Shard             // fixed 64; index = Wyhash(key) & 63
                ├── entries: StringHashMap(Entry)   // keys owned by map (duped)
                │    └── Entry { value: Value, expire_at: ?i64 }
                │         └── Value = string | list | set | hash | zset
                ├── versions: StringHashMap(u64)    // WATCH versions
                └── version_seq: u64
```

- `Value.string: []u8` — owned byte slice.
- `Value.list: ArrayList([]u8)` — unmanaged list with owned elements; left/right push, pop, and removal all free correctly.
- `Value.set: StringHashMap(void)` — owned keys; free key after `fetchRemove`.
- `Value.hash: StringHashMap([]u8)` — owned field names and values.
- `Value.zset: ZSet { scores: StringHashMap(f64) }` — owned member names; range queries collect `{member, score}` and sort by `(score, member)`.
- **Shard routing:** all `Database` operations route through `striped.shardForKey(key)` to the matching `Shard`; `getEntry/remove/takeEntry/putEntry/entryPtr/bumpVersion/watchVersion` touch only that shard. `liveCount/liveStats/clear` and KEYS/SCAN/RANDOMKEY traverse all shards under `.all_shards` locking. A key maps to the same shard across all logical DBs, so cross-DB commands (MOVE/COPY) use the same shard lock.
- **Ownership transfer:** `takeEntry(key)` removes and returns an owned `Entry` (freeing the old key copy) for `StoreBackend.renameKey/moveKey`; `putEntry` takes ownership or copies the key. `errdefer moved.deinit` prevents leaks if `putEntry` fails.
- **Expiry:** `Database.getEntry(key, now)` deletes the key and bumps its version when `expire_at <= now`; `liveCount / KEYS / SCAN / RANDOMKEY / INFO Keyspace` skip expired entries while traversing.
- **Empty collections delete keys:** `maybeDeleteEmpty*` removes a list/set/hash/zset key when it becomes empty and bumps the version, matching Redis.
- **Versions:** `bumpVersion` increments `version_seq` and writes `versions[key]`; version entries remain after key deletion so "observed absent → created then deleted" still mismatches a WATCH snapshot.

## 6. Concurrency model

- **One reader + one writer per connection, lazy watchdog:** after accept, `addClient` creates `Client` and `Sender`, starts the writer thread, and `main` spawns `Server.clientThread` then detaches. The Sender lazily starts its watchdog only when the soft limit is first exceeded; cleanup joins it. On disconnect, `cleanupClient` removes subscriptions under `pubsub_mu`, removes the client from the registry under `clients_mu` (so no other thread can reach it), calls `sender.stop(.drain)` (drain up to ~1000 ms, then abort + `shutdown(.both)`), and frees private state before closing the socket.
- **Shard key locks (primary storage lock domain):** `Server.shard_locks: ShardLocks` (64 `std.Io.Mutex`, shared across DBs) protects all `Shard`s. Single-key commands take one lock; multi-key commands collect by `KeySpec` and lock ascending/release descending; `EXEC` pre-locks WATCH + queued keys and nested calls do not relock. Read-modify-write commands such as INCR complete atomically under the shard lock with no global lock.
- **Other independent lock domains (fixed order):**
  - `aof_mu`: serializes AOF offset/last_db and positional append; acquired inside shard locks.
  - `pubsub_mu`: protects channel/pattern maps and per-client subscription lists; PUBLISH holds it through delivery to prevent UAF; briefly takes target `client.meta_mu` for protocol; `Sender.enqueue` only enqueues/wakes (overflow shutdown is non-blocking).
  - `clients_mu`: protects the client registry and `next_client_id`; CLIENT LIST holds it while traversing, briefly taking `pubsub_mu → client.meta_mu` per client.
  - `cfg_mu`: protects `requirepass` reads/compares and `CONFIG SET` swaps.
  - `client.meta_mu`: protects client metadata readable by other threads (`proto/db/name/authed/in_multi/multi_queue/last_cmd`); short critical sections only, never across storage calls.
  - Lock order: `shard_locks → {aof_mu, pubsub_mu, clients_mu, cfg_mu, client.meta_mu}`; `clients_mu → pubsub_mu → client.meta_mu`; `pubsub_mu → client.meta_mu`.
- **Atomic statistics and timestamps:** `connections_received/commands_processed/keyspace_hits/keyspace_misses/expired_keys/network_input_bytes/network_output_bytes/slow_client_disconnects` (`std.atomic.Value(u64)`) and `lastsave_ms` (`std.atomic.Value(i64)`) use monotonic fetchAdd/store/load; `CONFIG RESETSTAT` resets atomically.
- **Bounded async sender (`Sender`):** each connection has its own queue and writer thread. `enqueue` checks hard/soft limits (`queued_bytes + inflight_bytes`) under `Sender.mu`, allocates an independent chunk, charges `Server.memory_budget`, and broadcasts the condition. The writer detaches the head chunk (kept in `inflight_bytes`), releases the lock, writes all bytes, flushes when empty, accounts `network_output_bytes`, and frees the chunk. Hard limit overflow, sustained soft-limit timeout (checked on enqueue and by the lazy watchdog), or allocation/budget failure set `aborted`, drop the queue, and `stream.shutdown(.both)` outside the lock; only hard/soft overflow increments `slow_client_disconnects`. `stop(.drain)` sets draining and waits with a timeout, then aborts; `stop(.abort)` drops immediately and joins.
- **Allocators and memory budget:** the process uses `std.process.Init.gpa` (thread-safe, leak-checked in Debug); `Server` owns `memory_budget` (limit 0 = unlimited) and `buffer_pool` (power-of-two cached buffers with budget accounting; large blocks direct); each connection thread uses a reusable per-request `ArenaAllocator` with `.retain_capacity`.
- **GarnetApi / StorageSession boundary:** `StorageSession` binds storage pointer, logical DB, and command timestamp; `StoreBackend` implements reads/writes/deletes/types/key-info/integer increments/expiry/version on sharded storage (caller holds shard locks); `GarnetApi(Backend)` is the compile-time generic facade, defaulting to `GarnetApi(StoreBackend)`. All command handlers access storage through this API and never touch shard stores directly. Incremental APIs cover list/set/hash/zset writes and reads, set/zset operations, and GEO; snapshot interfaces (`readZSet/upsertZSet/readList/upsertList/readSet/upsertSet/readHash/upsertHash`) remain for tests/future use and are not called on command paths.
- **Current limits:** fixed 64 shard locks (different keys may share a lock); one writer thread per connection with per-reply chunk copies (output block pooling/zero-copy not yet done); default 64 MiB hard output limit is below the 512 MiB protocol single-value limit, so raise `--client-output-buffer-limit-hard` for larger replies; remaining gaps are output-block reuse, skiplist sorted sets, persistent latency histogram, AOF rewrite/snapshots.

## 7. RESP protocol (resp.zig)

- **Request parsing (`protocol/request.zig`):** incremental parser accepts multibulk (`*N` + N `$len` blocks) and inline commands. Two-pass scanning validates and computes frame boundaries before allocating argument pointers; multibulk slices point directly into the receive buffer (zero-copy); inline uses `util.splitInline` from request Arena. Strict limits: arrays 1,048,576, single bulk 512 MB, frame 1 GiB (matching Redis defaults), CRLF terminators and header format; blank lines/empty arrays skipped; incomplete input returns `need_more` with `consumed/hint`; malformed input returns `protocol_error` and closes after `-ERR Protocol error`.
- **Reply encoder `Out`:** `proto=2` or `3`. RESP3 emits `_{BT} for null, `%n` for maps (RESP2 degrades to `*2n`), and `,` for doubles. HELLO 3 and RESET switch `Out.proto`.
- **Inline tokenization:** `util.splitInline` supports single/double quotes and escapes `\n \r \t \b \a \xHH`.

## 8. Transactions and WATCH

- WATCH state lives in `Client.watched: ArrayList(Watch{db, key, version})` under `client.meta_mu`.
- WATCH locks the target key's shard and records the version via `GarnetApi.watchVersion(sess, key)` (reads that trigger expiry eviction count as modifications).
- EXEC merges WATCH keys and queued command keys into one lock acquisition, verifies versions (`StorageSession` pointing to `w.db`); mismatch returns an empty array and discards the transaction. Success executes queued commands in order under the locks without relocking.
- WATCH is an optimistic key-version check: any command that modifies or deletes the key aborts; unrelated writes do not.
- Queued arguments are deep-copied and owned by the client, freed after EXEC, DISCARD, RESET, or disconnect.

## 9. Pub/Sub

- `Server.pubsub_channels`/`pubsub_patterns` are `StringHashMap(ArrayList(*Client))`; map keys are owned (duped for the first subscriber) and lists hold raw client pointers.
- Clients own copies of subscribed names for counts, deduplication, and no-arg UNSUBSCRIBE.
- Pattern matching uses `util.globMatch` (`*`, `?`, character classes, negation, ranges, escapes).
- Count rules: `subCount = channels + patterns`; duplicate subscribe does not increase count but still acknowledges; unsubscribing a missing channel returns the current count; no-arg unsubscribe with no subscriptions returns `[unsubscribe, nil, 0]`.
- Message formats: channel push `["message", channel, payload]`; pattern push `["pmessage", pattern, channel, payload]`, encoded for the target client's RESP version.
- PUBSUB CHANNELS/NUMSUB/NUMPAT access registries through locked Server helpers (CHANNELS returns owned copies).
- Subscription table changes and publish encoding/enqueue happen under `pubsub_mu`; cleanup/RESET remove subscriptions under the same lock so publisher-held pointers stay valid. Messages are only appended to the target Sender queue; writer threads perform socket writes. Slow subscribers that overflow or exceed soft timeout are disconnected and counted; PUBLISH never blocks on them.

## 10. Persistence (AOF)

Write path (holding relevant shard key locks; `aof_mu` serializes writes):

1. After a successful command, the dispatcher automatically or the command manually calls `Server.aofLog(db, args)`.
2. Prefix `SELECT` when needed; encode as a RESP array (`*N\r\n$len\r\n...`).
3. Append via `File.writePositionalAll(io, bytes, aof.offset)` and advance offset.

Startup (`openAndLoadAof`):

1. Open/create the file with `createFile(io, path, .{ .read = true, .truncate = false })`; read length.
2. Read all bytes → `parseAofCommand` → replay via a temporary `replay_client` through `commands.dispatch` (single-threaded, still takes shard locks); during `replaying`, `aofLog` is a no-op.
3. If the tail is an incomplete record, truncate via `file.setLength(io, valid_len)` to the last complete command boundary.
4. Set `aof.offset = valid_len` and continue appending.

### Observability sidecars

- SLOWLOG entries (including `next_id`) go to `<dir>/slowlog.state`; LATENCY events and samples go to `<dir>/latency.state`. They are independent of AOF, not replayed as commands, and never written to AOF.
- After `openAndLoadAof()`, `main.zig` calls `Server.loadObservabilityState()`; missing files mean empty state; bad magic or truncated/corrupt tails preserve the last complete record.
- Every SLOWLOG record, RESET, max-len trim, LATENCY record, and LATENCY RESET rewrites the corresponding sidecar (empty state clears it), so cleared data does not resurrect after restart. Threshold config is not persisted.
- The latency histogram is in-memory only and cleared by `CONFIG RESETSTAT`; replay skips observability recording.

## 11. Testing strategy

- **Unit tests (`zig build test`, 84 tests):** `util` (glob/parse/float format), `resp` (reply encoding), `store` (expiry/version/deep-copy/64-shard isolation/`takeEntry`/clear), `specs` (unique names, static lookup/flag consistency, KeySpec coverage and keyless whitelist, key extraction, `extractKeys`), `sync/striped_lock` (mapping/guard order/4-thread same-key counter), `storage/session`, `api/garnet_api` (string lifecycle, types, expiry, version, key enumeration, rename/copy/move, snapshot retained APIs, incremental list/set/hash/zset reads/writes, OOM atomicity via FailingAllocator, borrow validity, two-phase expiry safety across 84 tests), `observability` (21 buckets/cumulative counts/stripe atomics/sidecar codec round-trip and byte-by-byte truncation), `server` (event classification/histogram/reset/tracking toggle/sidecar reload), `commands` (exhaustive `moduleOf` routing over all 181 CommandIds, 5 transaction commands), `cmd_string` (BITFIELD types/offsets/overflow), `cmd_hll` (register packing, MurmurHash64A, estimation, merge, header), `cmd_geo` (geohash, distance, units, formatting), `cmd_zset` (range/lex bounds, ordering), `common/memory_budget`, `common/buffer_pool`, `protocol/request`, `net/recv_buffer`, `net/sender` (ordering, overflow disconnect, abort, soft-limit watchdog).
- **Integration tests (`tests/integration.py`):** launch the real binary and use a self-contained RESP2/RESP3 client over TCP across 22 groups: protocol fragmentation/pipelining/large 1.6 MiB values/protocol errors; inline, binary values; all data types and boundaries; expiry; Pub/Sub; transactions/WATCH; auth/HELLO AUTH/CONFIG SET requirepass; AOF restart and torn-tail recovery; 8-thread INCR / 6-thread HSET / 12-thread mixed stress, reverse-order MSET deadlock test, 6-thread WATCH CAS retries; slow-client hard/soft limits and watchdog; static dispatch and COMMAND INFO flags; and per-batch regression suites from batches 6–14 covering TTL/WRONGTYPE/STORE aliasing/WATCH version semantics, observability/histogram sidecar persistence, incremental list/set/hash/zset/GEO reads and writes, multi-page scans, random member/field edges, and GEO store semantics.
- **Real client tests (`tests/redis_py_test.py`, optional `redis` package):** redis-py over RESP2 and RESP3 verifies pipelines, transactions/WATCH, Pub/Sub, SCAN, data types, and errors.

Current verified results: **84/84 unit tests**, **22/22 integration groups** (Debug and ReleaseFast), redis-py RESP2/RESP3 OK, cross-compilation to `x86_64-linux-gnu`, `aarch64-linux-gnu`, and `x86_64-windows-gnu`.

## 12. Future roadmap

1. **Performance & concurrency:** zero-copy reply output/block pooling, skiplist sorted sets, latency percentile metrics; pooled recv buffers, zero-copy parse, static dispatch, 64-shard locks, incremental APIs, async senders, and benchmarks are already landed.
2. **Persistence:** `BGREWRITEAOF`, RDB/snapshots, configurable fsync policy, replication.
3. **Garnet advanced features:** cluster slots and key migration, checkpoints, Tsavorite-style hybrid log, multi-threaded storage engine.
4. **Ecosystem completeness:** Lua EVAL, Streams, ACL users, TLS, memory eviction policies.

See [ALIGNED_ARCHITECTURE.md](ALIGNED_ARCHITECTURE.md) for the full M2–M6 milestones, gap matrix, and ADRs.
