[English overview](ALIGNED_ARCHITECTURE.md) | [简体中文完整版](ALIGNED_ARCHITECTURE.zh-CN.md)

# Zarnet × Garnet Alignment Architecture

> **Alignment target:** [Microsoft Garnet](https://github.com/microsoft/garnet) (main-branch architecture baseline)  
> **Implementation language:** Zig 0.17.1  
> **Document scope:** Target architecture, gap analysis, and evolution plan (design baseline; for current 0.1.0 implementation see [ARCHITECTURE.md](ARCHITECTURE.md))  
> **Edition note:** This is the English overview edition covering architecture principles, target modules, the gap matrix, roadmap, risks, and ADRs. The full line-by-line Chinese alignment record — including every M1 batch log, detailed verification output, and reference notes — lives in [ALIGNED_ARCHITECTURE.zh-CN.md](ALIGNED_ARCHITECTURE.zh-CN.md).

## 0. How to read this document

This document answers three questions:

1. **What is Garnet's real architecture?** Layered view of networking, session/processing, API, storage engine, AOF/checkpoint, transactions, Pub/Sub, multi-DB, cluster, replication, migration, security, and extensibility.
2. **What should Zarnet look like in Zig 0.17.1?** Target layering, module tree, interfaces, data structures, concurrency model, persistence, and cluster design, mapped to Zig idioms.
3. **How do we get from 0.1.0 to that target?** Gap matrix, migration mapping from current `src/*.zig`, M1–M6 milestones with acceptance criteria, risks, and architecture decision records (ADRs).

"Full alignment" means alignment at the **architecture, semantics, and engineering** levels. It does not require line-by-line porting of Garnet's C# source, nor binary-compatible on-disk formats with Garnet.

## 1. Alignment principles and scope

### 1.1 Three alignment axes

| Axis | Meaning | Verification |
| --- | --- | --- |
| Architecture | Layers, responsibilities, and module naming map one-to-one to Garnet: network, processing/session, API, storage engine, AOF/checkpoint, cluster, extensions | Every Garnet subsystem has an owning target module; no empty cells in the gap matrix |
| Semantics | RESP2/RESP3, command behavior, expiry, transactions/WATCH, Pub/Sub, AOF/recovery, multi-DB, cluster redirection, migration, and replication match Garnet | Integration tests + redis-py + command-set comparison against Garnet's `api-compatibility.md` + cluster/fault-injection tests |
| Engineering | Zig 0.17.1 best practices: explicit allocators, `errdefer` chains, narrow error sets, `std.Io` throughout, comptime metadata, explicit serialization, no hidden allocations | Rule table applied per module; DebugAllocator zero leaks; ReleaseSafe testing; cross-compilation matrix |

### 1.2 Non-goals and boundaries

1. **No line-by-line C# copying:** Zarnet is an independent Zig implementation that references Garnet's architecture, semantics, data layout, and algorithm choices.
2. **Semantic/layout alignment, not binary interchange:** AOF, migration, and replication records align fields, sizes, flags, and chunking semantics with Garnet and keep version fields; Zarnet does not promise to load Garnet's AOF/checkpoint files directly (ADR-001).
3. **Passive cluster control plane:** Like Garnet, Zarnet provides server-side primitives (`CLUSTER FAILOVER`, etc.) but does not implement leader election or quorum failover; external control planes own coordination and fencing (ADR-005).
4. **Command coverage follows Garnet's supported set:** Categories Garnet marks unsupported (Streams, Functions, Modules, Client Tracking, etc.) are not required targets; Garnet-supported categories (including GEO, HyperLogLog, ACL, Lua) are the parity goal.
5. **Minimal dependencies:** No third-party Zig packages at runtime; Lua and server-side TLS are the only controlled C-dependency decision points (ADR-006).
6. **Correctness before performance:** lock correctness first, then refine toward epochs/atomics; every optimization needs benchmarks and regression tests.

### 1.3 Alignment dimension overview

| Dimension | Garnet baseline | Zarnet target | Milestone |
| --- | --- | --- | --- |
| Network | Pluggable NetworkHandler + LimitedFixedBufferPool + TCP network sender with throttling | `net/` + `common/buffer_pool.zig` + `common/memory_budget.zig` | M1 / M4 |
| Protocol & processing | RespServerSession, fast parsing, command lookup table | `protocol/` + `session/resp_session.zig` + `cmd/` | M1 |
| Command metadata | RespCommand enum + RespCommandsInfo.json + KeySpecs | `protocol/command_table.zig` (comptime validation + key_spec) | M1 |
| Storage | Tsavorite unified KV: hybrid log, hash-index bucket locks, LightEpoch, object log, ReadCache, checkpoint state machine | `storage/tsavorite/*` (phased) | M2 |
| Expiry | Record metadata + lazy/active cleanup | Record header `expire_at` + lazy + sampled active cleanup | M2 |
| Transactions | TransactionManager + key-spec 2PL + WatchVersionMap + AOF markers | `session/transaction.zig` + `common/watch_version_map.zig` + AOF markers | M4 |
| Pub/Sub & blocking | SubscribeBroker + CollectionItemBroker | `server/pubsub.zig` + `server/collection_broker.zig` | M4 |
| AOF | TsavoriteLog: 16 B headers, EntryType, fast commit, chunked records, backpressure | `aof/*` | M3 |
| Checkpoint/recovery | State-machine phases + manager + multi-DB directories | `storage/tsavorite/{state_machine,checkpoint,recovery}.zig` | M2 |
| Cluster | 16384 slots, CRC16 slot hash, gossip, MOVED/ASK, passive control plane | `cluster/*` | M5 |
| Migration | MIGRATE (single key/KEYS/SLOTS/SLOTSRANGE) + chunked records + background tasks | `cluster/migrate*.zig` | M5 |
| Replication | AOF log shipping, full/partial sync, FAT/ODC, disk-based full sync | `cluster/replication.zig` | M5 |
| Security | AUTH policies + ACL users/parser + TLS | `security/*` + `net/tls.zig` | M6 |
| Extensions | LuaRunner, custom commands/server-side transactions | `scripting/*`, `extensions/*` (compile-time static registration) | M6 |
| Observability | Metrics, INFO, SLOWLOG, LATENCY, CONFIG | `server/metrics.zig`, `cmd/admin_commands.zig` | M1 / M6 |

## 2. Garnet architecture baseline

### 2.1 Engineering and library layout

Garnet is a C#/.NET server organized around separate libraries: a host (`GarnetServer`), networking abstractions, the RESP server and session layer, command metadata (`RespCommandsInfo.json` and KeySpecs), the `Tsavorite` storage engine, an AOF layer (`TsavoriteLog`), cluster management, and extension points. Zarnet mirrors these responsibilities in Zig modules rather than projects/namespaces.

### 2.2 Layered request path

```text
Network transport -> connection/network sender
  -> RespServerSession: parse RESP messages, dispatch basic/array/admin commands
    -> API layer (IGarnetApi / database session)
      -> storage engine (Tsavorite KV, object log, read cache, checkpoint)
      -> AOF / transaction / pub/sub hooks
```

### 2.3 Key mechanisms used as alignment evidence

- **Command metadata is data, not scattered logic:** Garnet keeps command tables, flags, arity, and key specs as structured metadata. Zarnet makes this compile-time data in `specs.zig` (181 commands, packed `CommandFlags`, `CommandId`, `StaticStringMap`, `KeySpec`, `extractKeys`).
- **Storage is an abstraction above the command layer:** Garnet commands call an API interface over Tsavorite. Zarnet commands call `GarnetApi` over `StoreBackend`; no handler directly touches shard stores (completed in M1 batch 9).
- **Concurrency separates lock domains and avoids I/O under locks:** Garnet uses epoch-based memory reclamation and asynchronous network senders. Zarnet currently uses 64 shard key locks with fixed ordering plus per-connection bounded async senders; epoch/worker model refinements are M2+ work.
- **Persistence is log-structured with explicit record metadata:** Garnet's TsavoriteLog records carry types, lengths, commit metadata, and chunking. Zarnet's current RESP-text AOF is a transitional design; M3 introduces binary AOF v2 with headers, entry types, chunked records, commit metadata, and backpressure.
- **Cluster control is passive:** slot ownership, migration records, and failover are explicit primitives coordinated externally, not a built-in consensus system.
- **Observability is first-class:** SLOWLOG, LATENCY, CONFIG, INFO, and per-command metrics are part of the server. Zarnet already ships SLOWLOG, LATENCY HISTOGRAM, COMMAND GETKEYS, and sidecar persistence in M1.

## 3. Zarnet target architecture (Zig 0.17.1)

### 3.1 Design principles

- Explicit allocators everywhere; no hidden allocation in hot paths; request-scoped Arena reuse.
- Narrow error sets and `errdefer` chains for every ownership path.
- Compile-time metadata tables (commands, flags, key specs) with exhaustive routing via `moduleOf(id)`.
- Locks have a single documented global order and never cross blocking I/O.
- Storage and wire formats are versioned; incompatible changes increment versions.

### 3.2 Target module directory (evolution view)

```text
src/
  main.zig                  host/bootstrap
  server.zig                server state, client registry, sender wiring
  common/                   memory_budget, buffer_pool, glob, number, time, resp_write
  net/                      listener, handler, recv_buffer, sender, tls (M6)
  protocol/                 request parser, command table, resp codec
  session/                  resp_session, database_session, transaction
  api/                      api_types, garnet_api, store_backend
  storage/
    session/                storage_session, store_backend
    tsavorite/              kv, hash_index, log_allocator, log_record, device,
                            state_machine, checkpoint, recovery, object_log, compaction
  objects/                  string, list, set, hash, zset, geo, hll, bitmap (M2/M6 refactor)
  aof/                      aof_log, header, entry_type, chunk, commit_manager,
                            log_scan, backpressure (M3)
  cluster/                  config, hash_slot, session, commands, gossip,
                            migrate, replication, failover (M5)
  security/                 auth, acl, acl_parser (M6)
  scripting/                Lua runtime integration (M6)
  sync/                     striped_lock (current), epoch, watch_version_map (M2/M4)
  cmd_*.zig                 command handlers (current M1)
  specs.zig, commands.zig   compile-time command metadata and dispatch
  observability.zig         latency histogram + sidecar codecs
```

### 3.3 Current implementation mapping (0.1.0, M1 complete)

Current Zarnet is a single-node, in-memory server with:

- **Command metadata and dispatch:** `specs.zig` (181 commands, compile-time `CommandFlags`/`CommandId`/`StaticStringMap`), `commands.zig` (validation, auth, subscription mode, MULTI/EXEC/WATCH, KeySpec locking, AOF hook, `moduleOf`), 10 handler modules using static `switch(CommandId)`.
- **API boundary:** `api/api_types.zig`, `api/garnet_api.zig`, `storage/session/store_backend.zig`, `storage/session/storage_session.zig`. Every handler uses `GarnetApi`; incremental APIs are used for list/set/hash/zset/GEO writes, reads, pagination, random sampling, and set/sorted-set operations.
- **Storage:** `store.zig` with `Store -> []Database (default 16) -> 64 Shards`; each shard has `entries`, `versions`, `version_seq`. Values are owned Zig slices/maps; ZSET is `StringHashMap(f64)` with in-memory sorting at query time (skiplist planned M2).
- **Concurrency:** one reader + one bounded async Sender writer per connection; 64 shared shard locks (`Wyhash(key) & 63`); `ShardGuard` ascending lock/descending release; EXEC pre-locks WATCH + queued keys; no global server mutex; slow-client hard/soft limits and watchdog.
- **Persistence:** optional RESP-text AOF with replay, `SELECT` normalization, `PEXPIREAT` canonicalization, `SPOP` → `SREM` logging, torn-tail truncation; no AOF rewrite or RDB snapshots yet. SLOWLOG/LATENCY sidecars persist observability state separately.
- **Observability:** SLOWLOG, LATENCY LATEST/HISTORY/RESET/HISTOGRAM, COMMAND GETKEYS, CONFIG runtime thresholds, MEMORY/OBJECT, INFO keyspace.
- **Verification:** 84 Zig unit tests, 22 integration groups, redis-py RESP2/RESP3, three cross-compilation targets, recorded multi-client benchmarks.

### 3.4 Object layer status (`store.zig` → objects)

| Type | Current representation | Target evolution (M2) |
| --- | --- | --- |
| String | Owned `[]u8` | Record/log-backed byte value |
| List | `ArrayList([]u8)` | Object log / indexed list |
| Set | `StringHashMap(void)` | Hash-indexed set with object metadata |
| Hash | `StringHashMap([]u8)` | Hash-indexed field/value map |
| ZSet | `StringHashMap(f64)` + query-time sort | Skiplist + hash map for O(log n) range/rank |
| GEO | ZSet with 52-bit geohash scores | Reuse object layer, add encoding/query optimization |
| HLL | Fixed 12,304-byte dense string value | Same semantic format; sparse compatibility optional |

## 4. Zig 0.17.1 best-practice mapping

- `main(init: std.process.Init)`; std.Io based networking, clocks, random, and positional files.
- Explicit allocator parameters; no global allocators in library-style modules; Arena for request parsing with `retain_capacity`.
- Every fallible allocation followed by `errdefer` or a pre-allocation strategy so OOM never partially mutates user-visible state.
- Narrow error sets (e.g. `ApiError`) and explicit status enums instead of generic errors.
- Comptime tables for command metadata and routing; exhaustive switches checked by the compiler.
- No borrowed pointer escapes its lock or command scope; API docs state borrowed vs owned lifetimes (`deinit` for owned outputs).
- `zig fmt`, DebugAllocator leak checking, ReleaseSafe tests, and `zig build test` in every change.

## 5. Current state → target gap matrix

| Domain | Garnet baseline | Zarnet 0.1.0 current | Gap | Milestone |
| --- | --- | --- | --- | --- |
| Network buffers | LimitedFixedBufferPool size classes + native large buffers; sender stack + throttle | `BufferPool`, `MemoryBudget`, per-connection bounded async `Sender` (writer thread, hard/soft limits, watchdog, `shutdown(.both)`) | Output-block zero-copy/pooling, fixed I/O worker send stacks/throttle | M1 |
| Transport / connections | Pluggable NetworkHandler, async completion model, optional TLS | One reader thread + writer thread per connection, blocking IO | Worker/thread-model migration; TLS | M1/M3/M6 |
| RESP parsing | SIMD fast path + hash lookup + ArrayParseCommand | Incremental zero-copy `protocol/request.zig`, multibulk/inline, pipeline, RESP2/3, size limits | Additional fast dispatch path; stricter boundary checks; unified ArgSlice | M1 |
| Command table / introspection | Full `RespCommandsInfo.json` fields + KeySpecs; full COMMAND | 181 commands with compile-time packed flags, `CommandId`, `StaticStringMap`, `KeySpec/addKeyLocks/extractKeys`; static switch dispatch + exhaustive `moduleOf`; COMMAND GETKEYS implemented; COUNT/LIST/INFO/DOCS partially supported | Subcommand metadata/full DOCS and flag output parity | M1 |
| Command coverage | ~299 supported subcommands (GEO/HLL/Bitmap/ACL/Scripting/Cluster/Server); STREAM/FUNCTIONS/MODULE unsupported | 181 parent commands: string+bitmap, keys, list, hash, set, sorted set (32, all incremental), HyperLogLog, GEO (10, incremental), Pub/Sub, transactions, server/SLOWLOG/LATENCY/HISTOGRAM/GETKEYS; all handlers through `GarnetApi`; no snapshot calls on command paths | Streams/ACL/Cluster/Lua/blocking and remaining Garnet-supported commands | M5/M6 |
| Concurrency | Multi-threaded storage, bucket locks, epochs, async network | Per-connection reader + Sender writer; 64 shard key locks, fixed lock order, no global mutex; no socket write under locks | Epoch reclamation, target multi-worker network and thread model | M1/M2 |
| Storage structure | Tsavorite unified KV: hybrid log, hash index, object log, ReadCache, tiered, compaction, revivification, state-machine checkpoint/recovery | Per-DB `StringHashMap(Entry)`; owned heap values; no log/index/checkpoint | Replace/evolve into target storage engine (ADR-002) | M2 |
| Sorted sets | Ordered score/member structure | Hash map + query-time sort (O(n log n) ranges) | Skiplist + hash map | M2 |
| Expiry | Metadata + lazy + active cleanup | Lazy eviction on access + skip during scans; no active timer | Record metadata + sampled active expiry | M2 |
| Transactions / WATCH | TransactionManager: 2PL, AOF TxnStart/Commit markers, checkpoint coordination, Modified bits + version table | Client-local queue, `Database.versions`, EXECABORT, runtime error isolation, WATCH/UNWATCH | Key-spec 2PL, AOF transaction markers, checkpoint coordination, Modified bit | M4 |
| Pub/Sub | SubscribeBroker + async delivery | `pubsub_mu` + encode into target Sender queue only; slow-subscriber disconnect + metrics | Dedicated `server/pubsub.zig`, broker, target-worker delivery | M4 |
| Blocking commands | CollectionItemBroker event loop | Not implemented | Broker + BLPOP/BZPOPMIN family | M4 |
| AOF format | TsavoriteLog: 16 B header family, EntryType, chunked records, fast-commit, commit metadata, padding | RESP-text AOF (SET/PEXPIREAT/SREM), replay, torn-tail truncation, multi-DB SELECT | Binary AOF v2 + converter + backpressure | M3 |
| Checkpoint/recovery | State-machine checkpoints + file naming + index/log/object recovery + CCRO | SAVE/BGSAVE/LASTSAVE placeholders; recovery only AOF replay | State machine, CheckpointManager, recovery, compaction | M2/M3 |
| Multi-DB | Single/Multi DatabaseManager, per-DB directory/session | 16 DBs + SELECT | Manager/per-DB directory/AOF files/DB sessions; disabled in cluster | M4 |
| Cluster | 16384 slots, CRC16, gossip, MOVED/ASK/MIGRATING/IMPORTING/ASKING, 27 CLUSTER subcommands, passive control plane | Not implemented | Full implementation | M5 |
| Migration | MIGRATE (key/KEYS/SLOTS/SLOTSRANGE) + chunked records + background tasks/MTASKS/SLOTSTATE | Not implemented | Full implementation | M5 |
| Replication | AOF log shipping, full/partial sync, FAT/ODC, disk-based chunk/pipeline, WAIT/ROLE/INFO replication | Not implemented (ROLE/WAIT placeholders) | Full implementation | M5 |
| Security | AUTH policies + ACL 10 commands + TLS | Single `requirepass` + AUTH/HELLO AUTH/RESET + CONFIG SET requirepass | ACL users/parser; TLS | M6 |
| Lua/extensions | LuaRunner (EVAL/EVALSHA/SCRIPT); custom commands/transactions/modules | Not implemented | Lua or explicit unsupported decision (ADR-006); static extension registration | M6 |
| Observability | Metrics/INFO/CONFIG/CLIENT/SLOWLOG/LATENCY | INFO/CONFIG/CLIENT/COMMAND GETKEYS/MEMORY/OBJECT/DEBUG/SAVE; SLOWLOG + LATENCY + HISTOGRAM + runtime thresholds; sidecar persistence; network/slow-client counters | Unified metrics module, CONFIG REWRITE persistence, latency tracking polish | M1/M6 |
| Memory eviction | maxmemory + eviction policies | `maxmemory` returns configured value only; no eviction | Budget + eviction policies | M6 |
| Configuration | GarnetServerOptions + JSON + defaults + CONFIG runtime | CLI flags (port/bind/dir/AOF/requirepass/DB count/output limits) + partial CONFIG GET/SET | Unified options/JSON/config aliases | M1/M6 |

## 6. Migration mapping from current source

| Current source | Target modules | Notes |
| --- | --- | --- |
| `src/main.zig`, `src/server.zig` | host/network/server modules | Split accept loop, client lifecycle, sender wiring, observability sidecars; retain behavior during refactors |
| `src/commands.zig`, `src/specs.zig` | `protocol/command_table.zig`, `session/dispatch.zig` | Keep compile-time table and exhaustive routing; add subcommand metadata over time |
| `src/protocol/request.zig`, `src/resp.zig` | `protocol/*` | Keep zero-copy parser; add fast path and unified ArgSlice |
| `src/api/*`, `src/storage/session/*` | `api/*`, `storage/session/*` | Already the clean boundary; storage backend is swappable for Tsavorite-style engine |
| `src/store.zig` | `storage/tsavorite/*`, `objects/*` | Replace shard maps with log/index engine; add skiplist ZSET and object log |
| `src/cmd_*.zig` | `cmd/*` | Keep command semantics and behavior tests; migrate incrementally |
| `src/util.zig` | `common/glob.zig`, `common/number.zig`, `common/time.zig` | Split by responsibility; narrow error sets |
| `src/tests.zig`, `tests/*`, `bench/*` | `tests/`, `bench/` | Preserve as regression/benchmark baseline; add cluster/crash/fuzz harnesses later |

**Migration method:** keep the `StorageSession`/`GarnetApi` interface stable, then replace one subsystem per milestone (concurrency → storage → AOF → transactions/multi-DB → cluster/replication → security/scripting). Every stage keeps `zig build test`, `tests/integration.py`, and `tests/redis_py_test.py` green.

## 7. Phased roadmap and acceptance criteria

### M0 — Baseline (done, 0.1.0)

- Initial 155 commands, RESP2/3, transactions/WATCH, Pub/Sub, text AOF, expiry; early unit/integration/redis-py/cross-compile results.
- Exit criteria met; retained as a regression baseline.

### M1 — Network/protocol/concurrency foundation (done across 14 batches)

- Scope landed: pooled buffers and memory budget, zero-copy incremental parser, compile-time command metadata and static dispatch, 64-shard key locks with no global mutex, bounded async sender and slow-client policy, `GarnetApi` migration for all handlers, incremental list/set/hash/zset/GEO APIs, observability/histogram/sidecar persistence, 181 commands, benchmark suite.
- Acceptance evidence: 84/84 unit tests, 22/22 integration groups (Debug and ReleaseFast), redis-py RESP2/RESP3 OK, cross-compilation to `x86_64-linux-gnu`/`aarch64-linux-gnu`/`x86_64-windows-gnu` successful, recorded multi-client benchmarks showing no regression on the string hot path.
- Key exit condition: command handlers no longer access shard store directly; snapshot APIs remain only for tests/future use.

### M2 — Storage engine v1 (Tsavorite-style)

- Scope: `storage/tsavorite/{kv,hash_index,log_allocator,log_record,device,state_machine,checkpoint,recovery,object_allocator,object_log,compaction}.zig`, `sync/epoch.zig`; unified records and contexts; String/Object/Unified store functions; sorted sets to skiplist + hash; active expiry; basic checkpoint/recovery.
- Acceptance: unchanged command semantics across all data structures; epoch/compaction/checkpoint stress without UAF; write → checkpoint → write → kill -9 → recover equals checkpoint + tail; corrupted tail/metadata fallback; single-connection performance within 10% of M1 and better multi-thread scaling; device abstraction unit tests; cross-compilation green.
- Exit: default backend switches to `TsavoriteKV`; old `store.zig` becomes test/reference backend or is retired.

### M3 — Binary AOF v2 and persistence alignment

- Scope: binary AOF (16 B basic header, flags, EntryType, SpanByte framing, chunked records, negative-length commit record, commit metadata, fast commit, transaction/checkpoint markers), `--fast-commit-throttle` default 1000, text AOF converter, multi-DB AOF paths.
- Acceptance: byte-level header/record tests; torn-write/random truncation and commit-metadata corruption recovery; TxnStart without TxnCommit discarded; 100x kill -9 recovery loops; old text AOF conversion equivalence; backpressure stall/resume; AOF-on write benchmark recorded.
- Exit: binary AOF is default; recovery/fault-injection tests in regression.

### M4 — Multi-DB management, 2PL transactions, async Pub/Sub, blocking commands

- Scope: database manager/session, transaction manager with key-spec 2PL + WATCH modified/version table + AOF transaction markers + checkpoint preparation; Pub/Sub broker; blocking command family and collection item broker.
- Acceptance: full transaction semantics regression, concurrent WATCH CAS correctness, atomic transaction replay, checkpoint-long-transaction consistency; per-DB SELECT/MOVE/COPY/FLUSHDB/recovery; slow subscribers do not block writes; blocking command immediate/timeout/FIFO/wakeup/disconnect cleanup cases; redis-py both protocols green.
- Exit: M4 cases in CI/regression; no regression versus M3 benchmarks.

### M5 — Cluster, migration, and replication

- Scope: cluster config/provider/hash slot/session/commands/gossip, CRC16, MOVED/ASK/MIGRATING/IMPORTING/ASKING, 27 CLUSTER subcommands aligned with Garnet, MIGRATE with chunked records and background tasks, replication with AOF log shipping/full and partial sync/FAT/ODC/disk-based sync/WAIT/ROLE/INFO replication.
- Acceptance: multi-node cluster formation and slot assignment; redirection and CROSSSLOT semantics; slot migration with concurrent reads/writes and failure rollback; full/partial sync and WAIT offsets; passive failover primitives documented and tested; resharding stress without data loss/deadlock.
- Exit: cluster/replication integration scripts under `tests/`; compatibility matrix updated.

### M6 — Security, extensions, command parity, and operations

- Scope: ACL users/commands/parser, TLS, Lua scripting, compile-time extension registration, object-layer refactor (GEO/HLL/Bitmap already functionally landed in M1), unified metrics, CONFIG REWRITE persistence, maxmemory eviction, remaining Garnet-supported commands.
- Acceptance: ACL permission matrix; TLS handshake with redis-py/redis-cli; Lua atomicity/error/timeout/sandbox tests; HLL sparse compatibility review, GEO query optimization, object-layer restructuring; INFO/CLIENT/SLOWLOG/LATENCY field parity; eviction policy tests; unsupported categories documented via ADR.
- Exit: command parity checklist has zero unexplained gaps or explicit ADR exclusions.

## 8. Testing, performance, and acceptance strategy

- **Correctness:** unit tests for every new module (comptime metadata, codecs, data structures, concurrency guards); integration suite against the real binary over TCP; redis-py RESP2/RESP3; future compatibility comparison against Garnet's supported command list.
- **Concurrency verification:** lock order review for all shared state; multi-threaded clients verify exact final counters, CAS correctness, no deadlocks; ReleaseSafe runs for undefined-behavior checks.
- **Performance benchmarks:** record single-connection pipeline=100 SET/GET, 1/4/8/16/32-client throughput, memory peak; gate regressions >10% unless justified; add mixed workload, large values, multi-key, transactions, Pub/Sub, AOF on/off, and cluster resharding scenarios as features land; store results in `bench/RESULTS.md` (中文：`bench/RESULTS.zh-CN.md`).
- **Platform matrix:** verify `aarch64-macos` (local), `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-windows-gnu`; mark targets as cross-compiled only when not executed locally.
- **Compatibility:** real clients (redis-py, future redis-cli cluster/memtier where available) and a command × status × test-case matrix against Garnet's `api-compatibility.md`.

## 9. Risks and architecture decision records

### 9.1 Risk register

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Zig 0.17.1 std API evolves (`std.Io`, Reader/Writer) | Build breakage on toolchain upgrades | Pin 0.17.1 and record it; verify new APIs against local std source; milestone-level upgrade reviews |
| Tsavorite-class storage engine complexity | Long schedule, concurrency/recovery bugs | Phase M1 memory shards → M2 hybrid log; reuse tests; epoch/state-machine unit and stress tests; keep backend swappable |
| No borrow checker in Zig | Data races hard to detect | Strict lock order, no locks across I/O, minimal atomics, stress tests + ReleaseSafe, small mutation surfaces, review checklist |
| New binary AOF/checkpoint formats | Data corruption/lost writes | CRC/length validation, fault injection, old-format converter, version fields, safe defaults |
| Migration/replication chunking and backpressure | OOM, truncation, inconsistency | Align with Garnet chunk/accumulator design and watermark semantics; chunk/reassembly unit tests + large-value fault injection + budgets |
| Passive cluster control plane | Users expect automatic failover | Document and expose passive-control semantics in commands/INFO; test manual failover primitives and fencing |
| Lua/TLS need C dependencies (`std.crypto.tls` client-only in 0.17.1) | Breaks zero-dependency goal; cross-compilation complexity | ADR-006: isolate optional modules; evaluate before M6; explicitly mark unsupported if unacceptable |
| Command coverage definition (parent vs subcommands/preview) | Compatibility communication drift | Use Garnet `api-compatibility.md` supported set as the single checklist and record exclusions |
| Windows file/alignment differences | Device/checkpoint inconsistency | Device abstraction, sector alignment, cross-compile + platform CI/manual verification, documented limits |
| Performance regression | User-visible degradation | Per-milestone benchmark gates; recorded comparison table after M1 |

### 9.2 Architecture decision records

| ID | Decision | Rationale | Impact/tradeoff |
| --- | --- | --- | --- |
| ADR-001 | AOF/checkpoint/migration records are semantically/layout-aligned with Garnet plus own version fields; no binary interchange with Garnet files; v1 text AOF converter provided | Independent Zig implementation and long-term evolvability; direct binary compatibility would bind undocumented details | Cannot directly read Garnet files; upgrade path needs converter; version field supports future incompatible changes |
| ADR-002 | Storage engine in two stages: M1 in-memory HashMap shards + interface; M2 hybrid-log Tsavorite-style engine becomes default | Reduces big-bang rewrite risk and keeps every step testable | No tiered/checkpoint capability until M2; transitional backend/adapter needed |
| ADR-003 | Concurrency is lock-first (shard locks/bucket locks/2PL); atomics only for flags/epoch/counters; no I/O under locks, fixed lock order | Zig lacks borrow/data-race static checking; correctness first | Peak throughput below fine-grained lock-free; can scale via shards and epochs, optimize locally later |
| ADR-004 | M1 keeps one thread per connection; target moves to pluggable network layer + I/O worker pool aligned with Garnet | Fast removal of global mutex now; target supports many connections | Thread-model migration and measurement-driven switch in M3+ |
| ADR-005 | Cluster control plane remains passive (no leader election/quorum); failover external and fenced; no automatic failover claims | Matches Garnet official design; avoids split-brain overwrites | Ops needs external control plane (e.g. Kubernetes operator); Zarnet exposes primitives only |
| ADR-006 | Dependencies: Lua uses vendored Lua 5.4 C source compiled in `build.zig`, isolated in `scripting/`; TLS server uses controlled C dependency (OpenSSL/mbedTLS) isolated in `net/tls.zig`; if unacceptable, M6 explicitly marks unsupported | Keeps core free of third-party Zig packages; no fake compatibility | Adds C build/cross-compile complexity and license/security maintenance (Lua MIT, OpenSSL/mbedTLS licenses) |
| ADR-007 | AOF defaults to fast commit (commit record + throttle metadata file), with tiered flush/fsync policy and durability config | Aligns with Garnet AOF behavior and balances latency/durability | Negative-length commit record and metadata files need version compatibility; durability semantics documented |
| ADR-008 | Binary formats (AOF header, checkpoint metadata, migration records, object serialization) carry version numbers; incompatible changes increment version and reject mixed versions explicitly | Evolvability and failure diagnosis | Needs format-version test matrix |
| ADR-009 | Memory budget and backpressure prefer controlled rejection/blocking/disconnect over OOM crashes: `MemoryBudget`, AOF backpressure, network buffer budgets | Stability and predictability; aligned with Garnet `AofBackpressure` | Careful lock ordering (budget waits outside locks); slow-client policy configurable |
| ADR-010 | Command coverage follows Garnet `api-compatibility.md`; Garnet-unsupported categories (STREAM/FUNCTIONS/MODULE/CLIENT TRACKING etc.) are not mandatory targets; preview features optional | "Full alignment" means aligning with Garnet, not every Redis feature; avoids scope explosion | Compatibility doc must list exclusions; Streams users need separate decision |
| ADR-011 | Preserve Zarnet-specific option names (`--databases`/`--appendonly`) while mapping to Garnet option semantics (`--max-databases`/`--aof`) | Do not break 0.1.0 scripts | Requires aliases and unified CONFIG GET output |

## 10. References

- Microsoft Garnet: [repository](https://github.com/microsoft/garnet) and `website/docs/dev/*`, `website/docs/cluster/*`, `website/docs/commands/api-compatibility.md`, `libs/server/AOF/*`, `libs/common/HashSlotUtils.cs`.
- Zig 0.17.1 standard library sources and documentation (`std.Io`, `std.Thread`, `std.StringHashMap`, `std.atomic`).
- Project docs: [ARCHITECTURE.md](ARCHITECTURE.md) · [ARCHITECTURE.zh-CN.md](ARCHITECTURE.zh-CN.md) · [bench/RESULTS.md](../bench/RESULTS.md) · [bench/RESULTS.zh-CN.md](../bench/RESULTS.zh-CN.md).
- Full Chinese alignment record with every M1 batch: [ALIGNED_ARCHITECTURE.zh-CN.md](ALIGNED_ARCHITECTURE.zh-CN.md).
