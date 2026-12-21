<div align="center">
  <img src="docs/assets/banner.svg" alt="Zarnet banner" width="100%" />
</div>

<p align="center">
  <a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Zig-0.17.1-f7a41d?logo=zig&logoColor=111" alt="Zig 0.17.1" />
  <img src="https://img.shields.io/badge/license-MIT-22c55e" alt="MIT license" />
  <img src="https://img.shields.io/badge/RESP-2%20%26%203-0ea5e9" alt="RESP2 and RESP3" />
  <img src="https://img.shields.io/badge/commands-181-34d399" alt="181 commands" />
  <img src="https://img.shields.io/badge/runtime%20dependencies-0-38bdf8" alt="Zero runtime dependencies" />
  <img src="https://img.shields.io/github/stars/chy3xyz/zarnet?style=social" alt="GitHub stars" />
</p>

**Zarnet** is a Redis-compatible in-memory data store written from scratch in Zig 0.17.1. It compiles to a single binary with zero third-party runtime dependencies, speaks RESP2 and RESP3, and implements 181 commands across strings, bitmaps, lists, hashes, sets, sorted sets, HyperLogLog, geospatial indexes, Pub/Sub, transactions, and server operations.

Zarnet is an independent Zig implementation inspired by [Microsoft Garnet](https://github.com/microsoft/garnet) and the Redis protocol. It contains no copied Garnet source code (see [NOTICE](NOTICE)).

> [!NOTE]
> **Project status:** v0.1.0, under active development. Zarnet targets single-node Redis-compatible workloads today. Cluster, replication, Lua, Streams, ACL, TLS, RDB snapshots, and AOF rewrite are intentionally *not* implemented yet — see [Limitations & roadmap](#limitations--roadmap).

## Contents

- [Why Zarnet](#why-zarnet)
- [Quick start](#quick-start)
- [Performance](#performance)
- [Commands](#commands)
- [Architecture](#architecture)
- [Testing](#testing)
- [Limitations & roadmap](#limitations--roadmap)
- [Contributing & security](#contributing--security)
- [License & acknowledgements](#license--acknowledgements)

## Why Zarnet

- **Redis protocol, without the baggage.** RESP2 and RESP3 (`HELLO 2/3`, RESP3 null/map/double/push types), pipelining, inline commands, and binary-safe keys and values. Verified with real `redis-py` over both protocol versions.
- **181 commands for real workloads.** Strings and full bitmap operations, keys and expiry, lists, hashes, sets, sorted sets (including `ZDIFF`/`ZINTER`/`ZUNION`/`ZRANGESTORE`/`ZMPOP`/`ZINTERCARD`), HyperLogLog, GEO, Pub/Sub, `MULTI/EXEC/WATCH`, and server/observability commands including `SLOWLOG`, `LATENCY HISTOGRAM`, and `COMMAND GETKEYS`.
- **Single binary, zero third-party dependencies.** Built only on the Zig 0.17.1 standard library. Cross-compiles to Linux, macOS, and Windows from one machine.
- **Concurrency designed for many clients.** One reader thread and one bounded async sender thread per connection; 64 key-locked shards (Wyhash, ordered lock acquisition, no global server mutex); `EXEC` pre-locks WATCH and queued keys; replies are enqueued, never written to sockets while holding shard locks. Slow clients are bounded by configurable hard/soft limits and a watchdog.
- **Durability and expiry you can reason about.** Optional append-only file with replay on startup, canonical `PEXPIREAT` records for relative TTL commands, torn-tail truncation, and lazy expiry. `SLOWLOG`/`LATENCY` state is persisted in sidecar files.
- **Built to be inspected.** Static compile-time command metadata and dispatch, a clean `GarnetApi` storage boundary, explicit ownership with `errdefer` cleanup, 84 unit tests, 22 end-to-end integration groups, and reproducible benchmarks.

## Quick start

### Requirements

- **Zig 0.17.1**
- Python 3 (optional, stdlib only) for the integration tests
- `redis` Python package (optional) for the real-client compatibility test

### Build from source

```bash
git clone https://github.com/chy3xyz/zarnet.git
cd zarnet

# Optimized build
zig build -Doptimize=ReleaseFast

# Unit tests
zig build test --summary all

# End-to-end integration tests (Python 3 standard library only)
python3 tests/integration.py
```

The binary is written to `zig-out/bin/zarnet`.

### Run the server

```bash
# Foreground server on 127.0.0.1:6379
./zig-out/bin/zarnet

# Custom port, bind address, AOF persistence, and password
./zig-out/bin/zarnet --port 6380 --bind 0.0.0.0 --dir ./data --appendonly yes --requirepass s3cret
```

The default port is `6379`. If a local Redis server is already using it, pass `--port 6380` or another free port.

### Connect with any Redis client

```bash
redis-cli -p 6379
```

```text
127.0.0.1:6379> PING
PONG
127.0.0.1:6379> SET greeting "hello zarnet"
OK
127.0.0.1:6379> GET greeting
"hello zarnet"
127.0.0.1:6379> ZADD board 100 alice 90 bob
(integer) 2
127.0.0.1:6379> ZREVRANGE board 0 -1 WITHSCORES
1) "alice"
2) "100"
3) "bob"
4) "90"
```

Python example:

```python
from redis import Redis

client = Redis(host="127.0.0.1", port=6379)
client.set("greeting", "hello zarnet")
print(client.get("greeting"))  # b'hello zarnet'
```

### Command-line options

| Option | Default | Description |
| --- | --- | --- |
| `-p, --port <port>` | `6379` | TCP listen port |
| `-b, --bind <address>` | `127.0.0.1` | Bind address (IPv4 / IPv6 literal) |
| `--dir <path>` | `.` | Working directory for AOF and observability sidecar files |
| `--appendonly <yes\|no>` | `no` | Enable/disable AOF persistence |
| `--appendfilename <name>` | `appendonly.aof` | AOF file name |
| `--requirepass <password>` | none | Enable `AUTH` authentication |
| `--databases <n>` | `16` | Number of logical databases (`SELECT 0..n-1`) |
| `--client-output-buffer-limit-hard <bytes>` | `67108864` | Per-client hard output limit; excess disconnects the client and increments `slow_client_disconnects` (0 = unlimited) |
| `--client-output-buffer-limit-soft <bytes>` | `8388608` | Slow-client soft limit (enabled when both bytes and seconds > 0) |
| `--client-output-buffer-limit-soft-seconds <seconds>` | `60` | Seconds above the soft limit before disconnecting |
| `-v, --version` | | Print version |
| `-h, --help` | | Print help |

Runtime configuration is available through `CONFIG GET/SET`; `CONFIG SET requirepass` rotates the password dynamically.

## Performance

Measured on **Apple M5 Max (18 cores), macOS 27.2.1, Zig 0.17.1, ReleaseFast**, loopback `127.0.0.1`, 64-byte values. Single-connection runs use pipeline depth 100; concurrent runs use independent keys and connections per client, 50,000 operations per client.

| Workload | SET ops/sec | GET ops/sec |
| --- | ---: | ---: |
| Single connection (`bench.py 100000`) | 1,365,920 | 1,223,210 |
| 1 client | 1,536,659 | 1,238,021 |
| 4 clients | 2,219,988 | 2,803,249 |
| 8 clients | 2,472,779 | 3,165,065 |
| 16 clients | 2,459,869 | 3,128,139 |
| 32 clients | 2,431,686 | 3,140,171 |

Run it yourself:

```bash
./zig-out/bin/zarnet --port 6379 &
python3 bench/bench.py 6379 100000
python3 bench/bench_concurrent.py 6379 50000 100 1,4,8,16,32
```

> **Methodology note:** The benchmark client is a Python thread script and becomes limited by the GIL and response parsing; results vary by roughly ±10–20% between runs. These numbers validate that Zarnet scales across concurrent connections and does not regress — they are **not** a head-to-head comparison against Redis, Garnet, or Dragonfly. Environment details, historical runs, and caveats live in [bench/RESULTS.md](bench/RESULTS.md).

## Commands

Zarnet implements **181 top-level commands** across 11 modules:

| Module | Commands | Highlights |
| --- | ---: | --- |
| Strings & Bitmaps | 28 | `GET/SET` with `NX/XX/GET/EX/PX/KEEPTTL`, `MGET/MSET`, `INCR` family, `APPEND/SETRANGE`, `SETBIT/GETBIT/BITCOUNT`, `BITOP/BITPOS`, `BITFIELD(_RO)` |
| Keys & Expiry | 25 | `DEL/UNLINK`, `KEYS/SCAN/RANDOMKEY`, `RENAME/COPY/MOVE`, `EXPIRE` family with `NX/XX/GT/LT`, `TTL/PTTL`, `PERSIST`, `SELECT`, `FLUSHDB/FLUSHALL` |
| Lists | 16 | `LPUSH/RPUSH` family, `LPOP/RPOP`, `LRANGE/LINDEX/LSET`, `LREM/LTRIM`, `LPOS` with `RANK/COUNT/MAXLEN`, `LMOVE/RPOPLPUSH`, `LINSERT` |
| Hashes | 16 | `HSET/HMSET/HSETNX`, `HGET/HMGET/HGETALL`, `HDEL/HEXISTS/HLEN/HSTRLEN`, `HKEYS/HVALS`, `HINCRBY/HINCRBYFLOAT`, `HRANDFIELD/HSCAN` |
| Sets | 17 | `SADD/SREM/SMOVE`, `SMEMBERS/SISMEMBER/SMISMEMBER/SCARD`, `SPOP/SRANDMEMBER`, `SINTER/SUNION/SDIFF`, `SINTERSTORE/SUNIONSTORE/SDIFFSTORE`, `SINTERCARD/SSCAN` |
| Sorted Sets | 32 | `ZADD` (`NX/XX/GT/LT/CH/INCR`), `ZRANGE` family (`BYSCORE/BYLEX/REV/LIMIT/WITHSCORES`), `ZRANK/ZREVRANK`, `ZPOPMIN/ZPOPMAX/ZMPOP`, `ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE/ZRANGESTORE`, `ZRANDMEMBER/ZSCAN` |
| HyperLogLog | 3 | `PFADD/PFCOUNT/PFMERGE` — Redis-style dense HLL string values |
| Geospatial | 10 | `GEOADD` (`NX/XX/CH`), `GEODIST/GEOHASH/GEOPOS`, `GEOSEARCH` (`BYRADIUS/BYBOX/COUNT/WITH*`), `GEOSEARCHSTORE`, `GEORADIUS(_RO)/GEORADIUSBYMEMBER(_RO)` |
| Pub/Sub | 6 | `SUBSCRIBE/UNSUBSCRIBE/PSUBSCRIBE/PUNSUBSCRIBE`, `PUBLISH/PUBSUB` |
| Transactions | 5 | `MULTI/EXEC/DISCARD/WATCH/UNWATCH` with optimistic version locking and `EXECABORT` |
| Connection & Server | 23 | `PING/ECHO/AUTH/HELLO/RESET`, `CLIENT/CONFIG/INFO/COMMAND/TIME/SAVE/BGSAVE/LASTSAVE/SHUTDOWN/DEBUG/MEMORY/OBJECT/ROLE/WAIT/LOLWUT`, `SLOWLOG`, `LATENCY` |

<details>
<summary><b>Browse all 181 commands</b></summary>

- **Strings / Bitmap (28):** `GET` `SET` `SETNX` `SETEX` `PSETEX` `GETSET` `GETDEL` `GETEX` `MGET` `MSET` `MSETNX` `APPEND` `STRLEN` `GETRANGE` `SUBSTR` `SETRANGE` `INCR` `DECR` `INCRBY` `DECRBY` `INCRBYFLOAT` `SETBIT` `GETBIT` `BITCOUNT` `BITOP` `BITPOS` `BITFIELD` `BITFIELD_RO`
- **Keys (25):** `DEL` `UNLINK` `EXISTS` `TOUCH` `TYPE` `KEYS` `SCAN` `RANDOMKEY` `RENAME` `RENAMENX` `COPY` `MOVE` `EXPIRE` `PEXPIRE` `EXPIREAT` `PEXPIREAT` `TTL` `PTTL` `EXPIRETIME` `PEXPIRETIME` `PERSIST` `DBSIZE` `FLUSHDB` `FLUSHALL` `SELECT`
- **Lists (16):** `LPUSH` `RPUSH` `LPUSHX` `RPUSHX` `LPOP` `RPOP` `LLEN` `LRANGE` `LINDEX` `LSET` `LREM` `LTRIM` `LPOS` `LMOVE` `RPOPLPUSH` `LINSERT`
- **Hashes (16):** `HSET` `HMSET` `HSETNX` `HGET` `HMGET` `HGETALL` `HDEL` `HKEYS` `HVALS` `HLEN` `HEXISTS` `HSTRLEN` `HINCRBY` `HINCRBYFLOAT` `HRANDFIELD` `HSCAN`
- **Sets (17):** `SADD` `SREM` `SMEMBERS` `SISMEMBER` `SMISMEMBER` `SCARD` `SPOP` `SRANDMEMBER` `SMOVE` `SINTER` `SUNION` `SDIFF` `SINTERSTORE` `SUNIONSTORE` `SDIFFSTORE` `SINTERCARD` `SSCAN`
- **Sorted Sets (32):** `ZADD` `ZREM` `ZSCORE` `ZMSCORE` `ZCARD` `ZCOUNT` `ZRANK` `ZREVRANK` `ZRANGE` `ZREVRANGE` `ZRANGEBYSCORE` `ZREVRANGEBYSCORE` `ZRANGEBYLEX` `ZREVRANGEBYLEX` `ZLEXCOUNT` `ZINCRBY` `ZPOPMIN` `ZPOPMAX` `ZREMRANGEBYRANK` `ZREMRANGEBYSCORE` `ZREMRANGEBYLEX` `ZUNIONSTORE` `ZINTERSTORE` `ZDIFF` `ZDIFFSTORE` `ZINTER` `ZINTERCARD` `ZUNION` `ZRANGESTORE` `ZMPOP` `ZRANDMEMBER` `ZSCAN`
- **HyperLogLog (3):** `PFADD` `PFCOUNT` `PFMERGE`
- **GEO (10):** `GEOADD` `GEODIST` `GEOHASH` `GEOPOS` `GEOSEARCH` `GEOSEARCHSTORE` `GEORADIUS` `GEORADIUS_RO` `GEORADIUSBYMEMBER` `GEORADIUSBYMEMBER_RO`
- **Pub/Sub (6):** `SUBSCRIBE` `UNSUBSCRIBE` `PSUBSCRIBE` `PUNSUBSCRIBE` `PUBLISH` `PUBSUB`
- **Transactions (5):** `MULTI` `EXEC` `DISCARD` `WATCH` `UNWATCH`
- **Connection / Server (23):** `PING` `ECHO` `QUIT` `AUTH` `HELLO` `RESET` `CLIENT` `CONFIG` `INFO` `COMMAND` `TIME` `SAVE` `BGSAVE` `LASTSAVE` `SHUTDOWN` `DEBUG` `MEMORY` `OBJECT` `ROLE` `WAIT` `LOLWUT` `SLOWLOG` `LATENCY`

</details>

## Architecture

```mermaid
flowchart TB
    Client["Redis clients<br/>redis-cli · redis-py · ioredis"] -->|"TCP · RESP2 / RESP3"| Net["Connection threads<br/>pooled recv buffer · zero-copy incremental parser"]
    Net --> Server["Server<br/>64 shard key locks · bounded async sender"]
    Server --> Cmd["commands.zig<br/>validation · MULTI/EXEC · KeySpec lock collection"]
    Cmd --> Handlers["cmd_* modules<br/>static switch dispatch"]
    Handlers --> API["GarnetApi / StorageSession<br/>StoreBackend"]
    API --> DB["16 logical databases"]
    DB --> Shards["64 shards · Wyhash(key) & 63"]
    Shards --> Entries["Entry: string · list · set · hash · zset<br/>optional expiry"]
    Server --> AOF["AOF append log<br/>replay + torn-tail recovery"]
    Server --> Obs["SLOWLOG / LATENCY<br/>in-memory + sidecar files"]
    Server --> PubSub["Pub/Sub registries<br/>enqueue-only delivery"]
```

- **Sharded key locking:** 64 `std.Io.Mutex` locks are shared across all databases; the shard index is `Wyhash(key) & 63`. Multi-key commands collect shard IDs from compile-time `KeySpec` metadata, acquire in ascending order, and release in reverse. `EXEC` pre-locks the union of WATCH keys and queued command keys.
- **Non-blocking reply path:** command handlers write RESP bytes to a reusable buffer, release shard locks, then enqueue into the connection's bounded async sender. A dedicated writer thread batches socket writes. Hard/soft limits and a lazy watchdog disconnect abusive slow clients without stalling publishers or lock holders.
- **Persistence:** writes are appended to an AOF after success; relative expiry commands are canonicalized to `PEXPIREAT`, `SPOP` is logged as `SREM`, and database switches insert `SELECT`. Startup replays the log and truncates a torn trailing record. `slowlog.state` and `latency.state` sidecars persist observability state outside the AOF.
- **Memory and ownership:** explicit allocators and `errdefer` chains throughout; a `MemoryBudget` tracks allocations, and a size-class `BufferPool` reuses request buffers. Values use explicit Zig ownership with recursive `deinit`.
- **Observability:** `SLOWLOG GET/LEN/RESET`, `LATENCY LATEST/HISTORY/RESET/HISTOGRAM`, `CONFIG GET/SET` runtime thresholds, `MEMORY USAGE/DOCTOR/STATS`, and `COMMAND GETKEYS`.

Deep dives: [Architecture (English)](docs/ARCHITECTURE.md) · [架构说明（中文）](docs/ARCHITECTURE.zh-CN.md) · [Garnet alignment overview (English)](docs/ALIGNED_ARCHITECTURE.md) · [完整对齐方案（中文）](docs/ALIGNED_ARCHITECTURE.zh-CN.md)

## Testing

```bash
zig build test --summary all          # 84 unit tests
python3 tests/integration.py          # 22 end-to-end groups
python3 tests/redis_py_test.py [port] # optional: real redis-py, RESP2 + RESP3
```

| Check | Latest verified result |
| --- | --- |
| Zig unit tests | **84/84 passed** |
| Integration suite (Debug and ReleaseFast) | **22 passed, 0 failed** |
| redis-py compatibility (RESP2 and RESP3) | **OK** |
| Cross-compilation (ReleaseSafe) | `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-windows-gnu` build successfully |

Tests are run on macOS arm64; Linux and Windows targets are cross-compiled but not executed in this environment. The integration suite launches the real binary and covers protocol framing, all data types, expiry, Pub/Sub, transactions/WATCH, auth, AOF restart and torn-record recovery, concurrency and sharded locking, observability persistence, slow-client policy, and per-batch regression cases.

## Limitations & roadmap

### Current limitations

- **Single node only:** no cluster slots/resharding/`MIGRATE`, no replication, no automatic failover.
- **Not yet implemented:** Lua (`EVAL`), Redis Streams, ACL users, TLS, RDB snapshots, `BGREWRITEAOF`, blocking commands (`BLPOP` etc.). `SAVE`/`BGSAVE`/`LASTSAVE` are placeholders, and `maxmemory` eviction policies are not enforced yet.
- **Sorted sets use a hash map + sort on read:** point lookup and membership are O(1), while range/rank queries collect entries and sort in memory (O(n log n)); a skiplist is planned for M2.
- **HyperLogLog is dense-only:** fixed 12,304-byte Redis-style `HYLL` strings; Redis sparse HLL payloads are not read.
- **GEO queries scan collected entries** and compute haversine distance in memory — suitable for small to medium geo sets.
- **Scan cursors are internal offsets:** `SCAN` uses a key-list offset and `HSCAN/SSCAN/ZSCAN` use hash-table slot offsets rather than Redis reverse-binary cursors. Concurrent mutations during iteration may duplicate or skip entries; static datasets traverse completely.
- **Per-connection threads:** one reader and one writer thread per connection, not a shared multi-worker I/O model yet.

### Roadmap

| Milestone | Focus |
| --- | --- |
| M1 — Complete | Network/protocol/concurrency foundation, 181 commands, incremental API migration, observability, benchmarks |
| M2 | Storage engine v1 (Tsavorite-style), skiplist sorted sets, active expiry |
| M3 | Binary AOF v2, checkpoints/recovery, fast-commit and backpressure |
| M4 | Multi-DB manager, 2PL transactions, blocking commands |
| M5 | Cluster, migration, replication |
| M6 | ACL, TLS, Lua, memory eviction, remaining command parity |

See [docs/ALIGNED_ARCHITECTURE.md](docs/ALIGNED_ARCHITECTURE.md) for the English architecture/alignment overview and [docs/ALIGNED_ARCHITECTURE.zh-CN.md](docs/ALIGNED_ARCHITECTURE.zh-CN.md) for the full Chinese record, including every M1 batch and acceptance criteria.

## Contributing & security

Contributions are welcome — bug reports, protocol compatibility cases, performance fixes, documentation improvements, and tests are all valuable. Read [CONTRIBUTING.md](CONTRIBUTING.md) (中文: [CONTRIBUTING.zh-CN.md](CONTRIBUTING.zh-CN.md)) before opening a large pull request.

- Keep `zig build test`, `python3 tests/integration.py`, and `zig fmt --check` green.
- Include a focused regression test for behavior changes.
- Report security issues privately as described in [SECURITY.md](SECURITY.md) (中文: [SECURITY.zh-CN.md](SECURITY.zh-CN.md)).

## License & acknowledgements

- Licensed under the [MIT License](LICENSE).
- Independent rewrite inspired by [Microsoft Garnet](https://github.com/microsoft/garnet); see [NOTICE](NOTICE) for attribution and upstream license details.
- Benchmark history and caveats: [bench/RESULTS.md](bench/RESULTS.md) · [bench/RESULTS.zh-CN.md](bench/RESULTS.zh-CN.md).
