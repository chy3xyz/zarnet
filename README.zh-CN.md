<div align="center">
  <img src="docs/assets/banner.svg" alt="Zarnet 横幅" width="100%" />
</div>

<p align="center">
  <a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Zig-0.17.1-f7a41d?logo=zig&logoColor=111" alt="Zig 0.17.1" />
  <img src="https://img.shields.io/badge/license-MIT-22c55e" alt="MIT 许可证" />
  <img src="https://img.shields.io/badge/RESP-2%20%26%203-0ea5e9" alt="RESP2 与 RESP3" />
  <img src="https://img.shields.io/badge/commands-181-34d399" alt="181 条命令" />
  <img src="https://img.shields.io/badge/runtime%20dependencies-0-38bdf8" alt="零运行时依赖" />
  <img src="https://img.shields.io/github/stars/chy3xyz/zarnet?style=social" alt="GitHub stars" />
</p>

**Zarnet** 是一个使用 **Zig 0.17.1** 从零实现的 Redis 兼容内存数据存储。它编译为单个二进制的可执行程序，零第三方运行时依赖，支持 RESP2 与 RESP3，实现 **181 条命令**，覆盖字符串、位图、列表、哈希、集合、有序集合、HyperLogLog、地理空间索引、发布订阅、事务与服务器运维命令。

Zarnet 是受 [Microsoft Garnet](https://github.com/microsoft/garnet) 与 Redis 协议启发的独立 Zig 实现，未复制 Garnet 的 C# 源码（见 [NOTICE](NOTICE)）。

> [!NOTE]
> **项目状态：** v0.1.0，正在积极开发。目前聚焦单机 Redis 兼容场景；集群、复制、Lua、Streams、ACL、TLS、RDB 快照与 AOF 重写尚未实现——详见[当前限制与路线图](#当前限制与路线图)。

## 目录

- [为什么选择 Zarnet](#为什么选择-zarnet)
- [快速开始](#快速开始)
- [性能](#性能)
- [命令列表](#命令列表)
- [架构](#架构)
- [测试](#测试)
- [当前限制与路线图](#当前限制与路线图)
- [贡献与安全](#贡献与安全)
- [许可证与致谢](#许可证与致谢)

## 为什么选择 Zarnet

- **Redis 协议，轻装上阵。** 支持 RESP2 与 RESP3（`HELLO 2/3`、RESP3 空值/映射/浮点/推送类型）、管道、内联命令与二进制安全键值；通过真实 `redis-py` 客户端在两种协议下验证。
- **181 条命令覆盖真实负载。** 字符串与完整位图操作、键与过期、列表、哈希、集合、有序集合（含 `ZDIFF`/`ZINTER`/`ZUNION`/`ZRANGESTORE`/`ZMPOP`/`ZINTERCARD`）、HyperLogLog、GEO、发布订阅、`MULTI/EXEC/WATCH`，以及含 `SLOWLOG`、`LATENCY HISTOGRAM`、`COMMAND GETKEYS` 的服务器与可观测命令。
- **单二进制，零第三方依赖。** 仅依赖 Zig 0.17.1 标准库，一台机器即可交叉编译到 Linux、macOS 与 Windows。
- **为多客户端并发而设计。** 每连接一个读线程 + 一个有界异步发送写者线程；64 分片键锁（Wyhash 映射、固定升序加锁、无全局 server 锁）；`EXEC` 预锁 WATCH 键与队列命令键的并集；回复只在内存入队，持分片锁期间不写 socket；慢客户端由可配置硬/软上限与看门狗保护。
- **可预期的持久化与过期。** 可选 AOF 追加日志与启动回放，相对过期时间规范化为 `PEXPIREAT`，崩溃残留半条记录自动截断，惰性淘汰过期键；`SLOWLOG`/`LATENCY` 状态落盘到独立 sidecar。
- **便于检查与审计。** 编译期静态命令元数据与分派、清晰的 `GarnetApi` 存储边界、显式所有权与 `errdefer` 清理、84 项单测、22 组端到端集成测试，以及可复现基准。

## 快速开始

### 环境要求

- **Zig 0.17.1**
- Python 3（可选，仅标准库）用于集成测试
- `redis` Python 包（可选）用于真实客户端兼容性测试

### 从源码构建

```bash
git clone https://github.com/chy3xyz/zarnet.git
cd zarnet

# 发布构建
zig build -Doptimize=ReleaseFast

# 单元测试
zig build test --summary all

# 端到端集成测试（仅需 Python 3 标准库）
python3 tests/integration.py
```

构建产物：`zig-out/bin/zarnet`。

### 启动服务

```bash
# 前台启动，默认监听 127.0.0.1:6379
./zig-out/bin/zarnet

# 自定义端口、绑定地址、AOF 持久化与密码
./zig-out/bin/zarnet --port 6380 --bind 0.0.0.0 --dir ./data --appendonly yes --requirepass s3cret
```

默认端口为 `6379`。如果本机已有 Redis 占用该端口，请使用 `--port 6380` 或其他空闲端口。

### 使用任意 Redis 客户端连接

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

Python 示例：

```python
from redis import Redis

client = Redis(host="127.0.0.1", port=6379)
client.set("greeting", "hello zarnet")
print(client.get("greeting"))  # b'hello zarnet'
```

### 命令行参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `-p, --port <port>` | `6379` | TCP 监听端口 |
| `-b, --bind <address>` | `127.0.0.1` | 绑定地址（IPv4 / IPv6 字面量） |
| `--dir <path>` | `.` | AOF 与可观测 sidecar 文件工作目录 |
| `--appendonly <yes\|no>` | `no` | 开启/关闭 AOF 持久化 |
| `--appendfilename <name>` | `appendonly.aof` | AOF 文件名 |
| `--requirepass <password>` | 无 | 启用 `AUTH` 认证 |
| `--databases <n>` | `16` | 逻辑数据库数量（`SELECT 0..n-1`） |
| `--client-output-buffer-limit-hard <bytes>` | `67108864` | 每客户端待发送字节硬上限，超限断开并计入 `slow_client_disconnects`（0 表示不限） |
| `--client-output-buffer-limit-soft <bytes>` | `8388608` | 慢客户端软上限（需与秒数同时大于 0 才启用） |
| `--client-output-buffer-limit-soft-seconds <seconds>` | `60` | 持续超过软上限多少秒后断开 |
| `-v, --version` | | 打印版本 |
| `-h, --help` | | 打印帮助 |

运行时可通过 `CONFIG GET/SET` 读取配置，`CONFIG SET requirepass` 可动态修改密码。

## 性能

测试环境：**Apple M5 Max（18 核）、macOS 27.2.1、Zig 0.17.1、ReleaseFast**，回环 `127.0.0.1`，64 字节值。单连接测试使用 pipeline=100；并发测试每客户端使用独立键与连接、每客户端 50,000 次操作。

| 负载 | SET ops/sec | GET ops/sec |
| --- | ---: | ---: |
| 单连接（`bench.py 100000`） | 1,365,920 | 1,223,210 |
| 1 客户端 | 1,536,659 | 1,238,021 |
| 4 客户端 | 2,219,988 | 2,803,249 |
| 8 客户端 | 2,472,779 | 3,165,065 |
| 16 客户端 | 2,459,869 | 3,128,139 |
| 32 客户端 | 2,431,686 | 3,140,171 |

自行复现：

```bash
./zig-out/bin/zarnet --port 6379 &
python3 bench/bench.py 6379 100000
python3 bench/bench_concurrent.py 6379 50000 100 1,4,8,16,32
```

> **测试方法说明：** 基准客户端是 Python 线程脚本，会受 GIL 与回复解析限制，不同运行间存在约 ±10–20% 波动。这些数字用于验证 Zarnet 在多连接下的扩展性且无回退，**不是**与 Redis、Garnet 或 Dragonfly 的横向对比。完整环境、历史记录与注意事项见 [bench/RESULTS.zh-CN.md](bench/RESULTS.zh-CN.md)。

## 命令列表

Zarnet 在 11 个模块中实现 **181 条顶层命令**：

| 模块 | 命令数 | 亮点 |
| --- | ---: | --- |
| 字符串与位图 | 28 | `GET/SET`（`NX/XX/GET/EX/PX/KEEPTTL`）、`MGET/MSET`、`INCR` 家族、`APPEND/SETRANGE`、`SETBIT/GETBIT/BITCOUNT`、`BITOP/BITPOS`、`BITFIELD(_RO)` |
| 通用键与过期 | 25 | `DEL/UNLINK`、`KEYS/SCAN/RANDOMKEY`、`RENAME/COPY/MOVE`、`EXPIRE` 家族（`NX/XX/GT/LT`）、`TTL/PTTL`、`PERSIST`、`SELECT`、`FLUSHDB/FLUSHALL` |
| 列表 | 16 | `LPUSH/RPUSH` 家族、`LPOP/RPOP`、`LRANGE/LINDEX/LSET`、`LREM/LTRIM`、`LPOS`（`RANK/COUNT/MAXLEN`）、`LMOVE/RPOPLPUSH`、`LINSERT` |
| 哈希 | 16 | `HSET/HMSET/HSETNX`、`HGET/HMGET/HGETALL`、`HDEL/HEXISTS/HLEN/HSTRLEN`、`HKEYS/HVALS`、`HINCRBY/HINCRBYFLOAT`、`HRANDFIELD/HSCAN` |
| 集合 | 17 | `SADD/SREM/SMOVE`、`SMEMBERS/SISMEMBER/SMISMEMBER/SCARD`、`SPOP/SRANDMEMBER`、`SINTER/SUNION/SDIFF`、`SINTERSTORE/SUNIONSTORE/SDIFFSTORE`、`SINTERCARD/SSCAN` |
| 有序集合 | 32 | `ZADD`（`NX/XX/GT/LT/CH/INCR`）、`ZRANGE` 家族（`BYSCORE/BYLEX/REV/LIMIT/WITHSCORES`）、`ZRANK/ZREVRANK`、`ZPOPMIN/ZPOPMAX/ZMPOP`、`ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE/ZRANGESTORE`、`ZRANDMEMBER/ZSCAN` |
| HyperLogLog | 3 | `PFADD/PFCOUNT/PFMERGE`——Redis 风格 dense HLL 字符串值 |
| 地理空间 | 10 | `GEOADD`（`NX/XX/CH`）、`GEODIST/GEOHASH/GEOPOS`、`GEOSEARCH`（`BYRADIUS/BYBOX/COUNT/WITH*`）、`GEOSEARCHSTORE`、`GEORADIUS(_RO)/GEORADIUSBYMEMBER(_RO)` |
| 发布订阅 | 6 | `SUBSCRIBE/UNSUBSCRIBE/PSUBSCRIBE/PUNSUBSCRIBE`、`PUBLISH/PUBSUB` |
| 事务 | 5 | `MULTI/EXEC/DISCARD/WATCH/UNWATCH`，支持乐观版本锁与 `EXECABORT` |
| 连接与服务器 | 23 | `PING/ECHO/AUTH/HELLO/RESET`、`CLIENT/CONFIG/INFO/COMMAND/TIME/SAVE/BGSAVE/LASTSAVE/SHUTDOWN/DEBUG/MEMORY/OBJECT/ROLE/WAIT/LOLWUT`、`SLOWLOG`、`LATENCY` |

<details>
<summary><b>展开全部 181 条命令</b></summary>

- **字符串 / 位图（28）：** `GET` `SET` `SETNX` `SETEX` `PSETEX` `GETSET` `GETDEL` `GETEX` `MGET` `MSET` `MSETNX` `APPEND` `STRLEN` `GETRANGE` `SUBSTR` `SETRANGE` `INCR` `DECR` `INCRBY` `DECRBY` `INCRBYFLOAT` `SETBIT` `GETBIT` `BITCOUNT` `BITOP` `BITPOS` `BITFIELD` `BITFIELD_RO`
- **通用键（25）：** `DEL` `UNLINK` `EXISTS` `TOUCH` `TYPE` `KEYS` `SCAN` `RANDOMKEY` `RENAME` `RENAMENX` `COPY` `MOVE` `EXPIRE` `PEXPIRE` `EXPIREAT` `PEXPIREAT` `TTL` `PTTL` `EXPIRETIME` `PEXPIRETIME` `PERSIST` `DBSIZE` `FLUSHDB` `FLUSHALL` `SELECT`
- **列表（16）：** `LPUSH` `RPUSH` `LPUSHX` `RPUSHX` `LPOP` `RPOP` `LLEN` `LRANGE` `LINDEX` `LSET` `LREM` `LTRIM` `LPOS` `LMOVE` `RPOPLPUSH` `LINSERT`
- **哈希（16）：** `HSET` `HMSET` `HSETNX` `HGET` `HMGET` `HGETALL` `HDEL` `HKEYS` `HVALS` `HLEN` `HEXISTS` `HSTRLEN` `HINCRBY` `HINCRBYFLOAT` `HRANDFIELD` `HSCAN`
- **集合（17）：** `SADD` `SREM` `SMEMBERS` `SISMEMBER` `SMISMEMBER` `SCARD` `SPOP` `SRANDMEMBER` `SMOVE` `SINTER` `SUNION` `SDIFF` `SINTERSTORE` `SUNIONSTORE` `SDIFFSTORE` `SINTERCARD` `SSCAN`
- **有序集合（32）：** `ZADD` `ZREM` `ZSCORE` `ZMSCORE` `ZCARD` `ZCOUNT` `ZRANK` `ZREVRANK` `ZRANGE` `ZREVRANGE` `ZRANGEBYSCORE` `ZREVRANGEBYSCORE` `ZRANGEBYLEX` `ZREVRANGEBYLEX` `ZLEXCOUNT` `ZINCRBY` `ZPOPMIN` `ZPOPMAX` `ZREMRANGEBYRANK` `ZREMRANGEBYSCORE` `ZREMRANGEBYLEX` `ZUNIONSTORE` `ZINTERSTORE` `ZDIFF` `ZDIFFSTORE` `ZINTER` `ZINTERCARD` `ZUNION` `ZRANGESTORE` `ZMPOP` `ZRANDMEMBER` `ZSCAN`
- **HyperLogLog（3）：** `PFADD` `PFCOUNT` `PFMERGE`
- **GEO（10）：** `GEOADD` `GEODIST` `GEOHASH` `GEOPOS` `GEOSEARCH` `GEOSEARCHSTORE` `GEORADIUS` `GEORADIUS_RO` `GEORADIUSBYMEMBER` `GEORADIUSBYMEMBER_RO`
- **发布订阅（6）：** `SUBSCRIBE` `UNSUBSCRIBE` `PSUBSCRIBE` `PUNSUBSCRIBE` `PUBLISH` `PUBSUB`
- **事务（5）：** `MULTI` `EXEC` `DISCARD` `WATCH` `UNWATCH`
- **连接 / 服务器（23）：** `PING` `ECHO` `QUIT` `AUTH` `HELLO` `RESET` `CLIENT` `CONFIG` `INFO` `COMMAND` `TIME` `SAVE` `BGSAVE` `LASTSAVE` `SHUTDOWN` `DEBUG` `MEMORY` `OBJECT` `ROLE` `WAIT` `LOLWUT` `SLOWLOG` `LATENCY`

</details>

## 架构

```mermaid
flowchart TB
    Client["Redis 客户端<br/>redis-cli · redis-py · ioredis"] -->|"TCP · RESP2 / RESP3"| Net["连接线程<br/>池化接收缓冲 · 零拷贝增量解析"]
    Net --> Server["Server<br/>64 分片键锁 · 有界异步发送队列"]
    Server --> Cmd["commands.zig<br/>校验 · MULTI/EXEC · KeySpec 锁收集"]
    Cmd --> Handlers["cmd_* 模块<br/>静态 switch 分派"]
    Handlers --> API["GarnetApi / StorageSession<br/>StoreBackend"]
    API --> DB["16 个逻辑数据库"]
    DB --> Shards["64 分片 · Wyhash(key) & 63"]
    Shards --> Entries["Entry: string · list · set · hash · zset<br/>可选过期时间"]
    Server --> AOF["AOF 追加日志<br/>回放 + 残缺尾部截断"]
    Server --> Obs["SLOWLOG / LATENCY<br/>内存态 + sidecar 文件"]
    Server --> PubSub["发布订阅注册表<br/>仅入队投递"]
```

- **分片键锁：** 64 把 `std.Io.Mutex` 在所有数据库间共享，分片号由 `Wyhash(key) & 63` 决定。多键命令从编译期 `KeySpec` 元数据收集分片，按升序加锁、逆序释放；`EXEC` 预锁 WATCH 键与队列命令键的并集。
- **非阻塞回复路径：** 命令处理器把 RESP 字节写入复用缓冲，释放分片锁后再入队到连接的有界异步发送器，由独立写者线程批量写 socket。硬/软上限与懒启动看门狗会断开恶意慢客户端，不阻塞发布者或持锁线程。
- **持久化：** 写命令成功后追加 AOF；相对过期命令规范化为 `PEXPIREAT`，`SPOP` 记录为 `SREM`，跨 DB 自动插入 `SELECT`。启动时回放并截断损坏尾部记录；`slowlog.state` 与 `latency.state` 独立 sidecar 持久化可观测状态，不写入 AOF。
- **内存与所有权：** 全项目显式 allocator 与 `errdefer` 链；`MemoryBudget` 跟踪分配，按大小类复用的 `BufferPool` 管理请求缓冲；值采用显式 Zig 所有权并递归 `deinit`。
- **可观测性：** `SLOWLOG GET/LEN/RESET`、`LATENCY LATEST/HISTORY/RESET/HISTOGRAM`、`CONFIG GET/SET` 运行时阈值、`MEMORY USAGE/DOCTOR/STATS` 与 `COMMAND GETKEYS`。

深入阅读：[Architecture (English)](docs/ARCHITECTURE.md) · [架构说明（中文）](docs/ARCHITECTURE.zh-CN.md) · [Garnet alignment overview (English)](docs/ALIGNED_ARCHITECTURE.md) · [完整对齐方案（中文）](docs/ALIGNED_ARCHITECTURE.zh-CN.md)

## 测试

```bash
zig build test --summary all          # 84 项单元测试
python3 tests/integration.py          # 22 组端到端集成测试
python3 tests/redis_py_test.py [port] # 可选：真实 redis-py，RESP2 + RESP3
```

| 检查项 | 最新验证结果 |
| --- | --- |
| Zig 单元测试 | **84/84 通过** |
| 集成测试（Debug 与 ReleaseFast） | **22 passed, 0 failed** |
| redis-py 兼容性（RESP2 与 RESP3） | **OK** |
| 交叉编译（ReleaseSafe） | `x86_64-linux-gnu`、`aarch64-linux-gnu`、`x86_64-windows-gnu` 均构建成功 |

测试在 macOS arm64 上运行；Linux 与 Windows 目标仅做交叉编译验证，未在本环境实际执行。集成测试会启动真实二进制，覆盖协议分片、全部数据类型、过期、发布订阅、事务/WATCH、认证、AOF 重启与残缺记录恢复、并发与分片锁、可观测持久化、慢客户端策略与各批次回归用例。

## 当前限制与路线图

### 当前限制

- **仅支持单机：** 无集群 slot/迁移（`MIGRATE`）、无复制、无自动故障转移。
- **尚未实现：** Lua（`EVAL`）、Redis Streams、ACL 用户、TLS、RDB 快照、`BGREWRITEAOF`、阻塞命令（`BLPOP` 等）；`SAVE`/`BGSAVE`/`LASTSAVE` 为占位实现，`maxmemory` 淘汰策略尚未生效。
- **有序集合为哈希表 + 查询时排序：** 点查与成员判断 O(1)，范围/排名查询会收集条目并在内存中排序（O(n log n)）；计划在 M2 换为跳表。
- **HyperLogLog 仅 dense 编码：** 固定 12,304 字节的 Redis 风格 `HYLL` 字符串，不读取 Redis sparse 编码的 HLL 值。
- **GEO 查询会扫描收集条目** 并在内存中计算 haversine 距离，适合中小规模地理集合。
- **扫描游标为内部偏移：** `SCAN` 使用键列表偏移，`HSCAN/SSCAN/ZSCAN` 使用哈希表槽位偏移，并非 Redis 反向二进制游标；迭代期间并发修改可能产生重复或遗漏，静态数据集可完整遍历。
- **每连接线程模型：** 每连接一个读线程与一个写者线程，尚未采用共享多 worker I/O 模型。

### 路线图

| 里程碑 | 重点 |
| --- | --- |
| M1 — 已完成 | 网络/协议/并发基础、181 条命令、增量 API 迁移、可观测性、基准 |
| M2 | 存储引擎 v1（Tsavorite 风格）、跳表有序集合、主动过期 |
| M3 | 二进制 AOF v2、checkpoint/恢复、fast-commit 与背压 |
| M4 | 多 DB 管理器、2PL 事务、阻塞命令 |
| M5 | 集群、迁移、复制 |
| M6 | ACL、TLS、Lua、内存淘汰与剩余命令对齐 |

英文架构对齐摘要见 [docs/ALIGNED_ARCHITECTURE.md](docs/ALIGNED_ARCHITECTURE.md)，完整中文记录（含每个 M1 批次与验收标准）见 [docs/ALIGNED_ARCHITECTURE.zh-CN.md](docs/ALIGNED_ARCHITECTURE.zh-CN.md)。

## 贡献与安全

欢迎贡献——缺陷报告、协议兼容用例、性能修复、文档改进与测试都很有价值。提交较大的 pull request 前请阅读 [CONTRIBUTING.zh-CN.md](CONTRIBUTING.zh-CN.md)（English: [CONTRIBUTING.md](CONTRIBUTING.md)）。

- 保持 `zig build test`、`python3 tests/integration.py` 与 `zig fmt --check` 全部通过。
- 行为变更请附带聚焦的回归测试。
- 安全问题请按 [SECURITY.zh-CN.md](SECURITY.zh-CN.md)（English: [SECURITY.md](SECURITY.md)）私下报告。

## 许可证与致谢

- 使用 [MIT 许可证](LICENSE)。
- 受 [Microsoft Garnet](https://github.com/microsoft/garnet) 启发的独立重写；版权归属与上游许可证见 [NOTICE](NOTICE)。
- 基准历史与注意事项：[bench/RESULTS.zh-CN.md](bench/RESULTS.zh-CN.md) · [bench/RESULTS.md](bench/RESULTS.md)。
