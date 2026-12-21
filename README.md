# Zarnet

**Zarnet** 是 [Microsoft Garnet](https://github.com/microsoft/garnet) 的 **Zig 0.17.1** 重写版：一个兼容 Redis 协议（RESP2 / RESP3）的高性能内存缓存与键值存储服务器，单文件可执行程序，零第三方依赖。

Zarnet 使用 Zig 0.17.1 标准库（`std.Io`、`std.Thread`、`std.Io.Mutex`、`std.StringHashMap` 等）从零实现，保留了 Garnet/Redis 客户端无需修改即可连接的特性。

## 特性

- **Redis 协议兼容**：RESP2 与 RESP3（`HELLO 2/3`、RESP3 空值 `_`、Map `%`、Double `,`），支持数组命令、内联命令（inline command）、管道（pipelining）与二进制安全键值。
- **181 个命令**：字符串（含完整 Bitmap 位操作扩展）、通用键/过期、列表、哈希、集合、有序集合（含 `ZDIFF/ZINTER/ZUNION/ZRANGESTORE/ZMPOP` 等组合与弹出命令）、HyperLogLog、GEO、发布订阅、事务（MULTI/EXEC/WATCH）、连接与运维命令（含 `SLOWLOG/LATENCY/COMMAND GETKEYS`，`LATENCY` 提供 Redis 7 风格分桶直方图 `LATENCY HISTOGRAM`）。
- **毫秒级过期**：`EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT` 支持 `NX/XX/GT/LT`，惰性淘汰过期键。
- **AOF 持久化**：`--appendonly yes` 开启，追加式日志 + 启动回放，自动修正相对过期时间为绝对 `PEXPIREAT`，支持多 DB 回放，崩溃残留的半条记录会被截断。
- **多客户端并发**：每连接一个读线程 + 一个有界异步发送写者线程；存储按 64 个分片使用键锁（Wyhash 映射、固定升序加锁、逆序释放），多键命令按命令键元数据加锁，`EXEC` 对 WATCH 键与队列命令键集合做合并预锁；AOF、Pub/Sub、客户端注册表、配置与每客户端元数据使用独立锁域，统计计数与时间戳为原子变量；发布订阅只在 `pubsub_mu` 内按目标协议编码并追加到各订阅者的有界发送队列（唤醒其写者线程批量写回），不在锁内写 socket。
- **静态命令元数据**：181 条命令由编译期表驱动，`Spec.flags` 字符串在编译期解析为 packed `CommandFlags` 位集并校验未知标志；`CommandId` 枚举与 `std.StaticStringMap` 提供 O(1) 名称查表，命令名/顺序在编译期与表强校验。全部 10 个处理器模块（字符串、键、列表、哈希、集合、有序集合、Pub/Sub、服务器、HyperLogLog、GEO）均已切换为 `switch(CommandId)` 静态分派；`commands.zig` 的穷尽 `moduleOf(id)` 路由在编译期保证 181 条命令每条恰好归属一个模块。全部命令处理器均经 `GarnetApi` 访问存储，不再直接操作分片 store：字符串（含位读写/数值增减、`BITOP/BITPOS/BITFIELD(_RO)`）、HyperLogLog（`PFADD/PFCOUNT/PFMERGE`）、通用键与库级控制（`FLUSHDB/FLUSHALL` 经 `flushDb/flushAll`、库边界经 `dbCount`）、列表（写路径与 O(1) 查询经 `listPush/listPop/listLen/listIndex/listSet/listRem/listTrim/listInsert/listMove` 原地增量执行，`LRANGE` 经借用视图 `listRange`、`LPOS` 经原地 `listPos` 仅返回命中索引）、集合（写路径与 O(1) 查询经 `setAdd/setRemove/setLen/setIsMember/setMove/setPopRandom` 原地增量执行，`SMEMBERS`/`SSCAN` 经 `setMembersPage` 游标分页、`SRANDMEMBER` 经 `setRandomMember`/`setRandomDistinct` 原地随机采样；`SINTER/SUNION/SDIFF` 经 `setOpMembers` 直接在活集合上求交/并/差、`SINTERCARD` 经 `setInterCard` 原地计数并支持 LIMIT 提前停止、`*STORE` 经 `setReplaceMembers` 增量写回（复用目标已有成员、清 TTL、空结果删除目标），命令路径不再调用 `readSet/upsertSet` 快照）、哈希（单字段读写与 `HSET/HMSET/HSETNX/HDEL/HINCRBY/HINCRBYFLOAT` 经 `hashField/hashLen/hashSetFields/hashDeleteFields` 原地执行，保留 TTL 且非空写 bump 版本（重复写相同值也 signal 修改，对齐 Redis）；`HGETALL/HKEYS/HVALS/HSCAN` 经 `hashLen/hashEntriesPage` 游标分页、`HRANDFIELD` 经 `hashRandomEntry/hashRandomDistinct` 原地随机采样，不再取整表快照）以及有序集合全部 32 条命令（写路径经 `zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries` 原地增量执行；O(1) 查询与分页/随机读取经 `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct`；集合运算经 `zsetOpEntries/zsetInterCard` 在活 zset 上求交/并/差并支持 WEIGHTS/AGGREGATE/LIMIT；`ZSCAN` 使用哈希表槽位游标；`readZSet/upsertZSet` 保留为测试/未来快照接口，命令路径不再调用）；GEO 以 zset 存储（52-bit geohash 分值），10 条命令同样经增量接口读写（GEOADD 原地增改、单点/范围查询经 `zsetScore/zsetLen/zsetEntriesPage` 借用读取、STORE 经 `zsetReplaceEntries` 增量写回）。
- **无外部依赖**：仅依赖 Zig 0.17.1 标准库，Linux / macOS / Windows 均可编译。

## 构建

需要 **Zig 0.17.1**。

```bash
# 调试构建
zig build

# 发布构建（推荐）
zig build -Doptimize=ReleaseFast

# 运行单元测试
zig build test --summary all

# 运行端到端集成测试（Python 3，仅标准库）
python3 tests/integration.py
```

构建产物：`zig-out/bin/zarnet`。

## 快速开始

```bash
# 前台启动，默认监听 127.0.0.1:6379
./zig-out/bin/zarnet

# 自定义端口、开启 AOF、设置密码
./zig-out/bin/zarnet --port 6380 --bind 0.0.0.0 --dir ./data --appendonly yes --requirepass s3cret
```

使用任意 Redis 客户端连接（redis-cli、redis-py、ioredis、StackExchange.Redis 等）：

```bash
redis-cli -p 6379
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

Python 原始 socket 示例：

```python
import socket
s = socket.create_connection(("127.0.0.1", 6379))
s.sendall(b"*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n")
print(s.recv(64))  # b'+OK\r\n'
```

## 命令行参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `-p, --port <port>` | `6379` | TCP 监听端口 |
| `-b, --bind <address>` | `127.0.0.1` | 绑定地址（IPv4 / IPv6 字面量） |
| `--dir <path>` | `.` | AOF 工作目录 |
| `--appendonly <yes\|no>` | `no` | 开启/关闭 AOF 持久化 |
| `--appendfilename <name>` | `appendonly.aof` | AOF 文件名 |
| `--requirepass <password>` | 无 | 启用 `AUTH` 认证 |
| `--databases <n>` | `16` | 逻辑数据库数量（`SELECT 0..n-1`） |
| `--client-output-buffer-limit-hard <bytes>` | `67108864` | 每客户端待发送/在途字节硬上限，超限立即断开并计入 `slow_client_disconnects`（单条回复编码后超过该值也会断开；0 表示不限） |
| `--client-output-buffer-limit-soft <bytes>` | `8388608` | 慢客户端软上限（需与秒数同时大于 0 才启用） |
| `--client-output-buffer-limit-soft-seconds <seconds>` | `60` | 输出队列持续高于软上限的超时秒数 |
| `-v, --version` | | 打印版本 |
| `-h, --help` | | 打印帮助 |

运行时也可通过 `CONFIG GET/SET` 读取配置，`CONFIG SET requirepass` 可动态修改密码。

## 命令列表（181 个）

### 字符串与位图（Strings / Bitmap）
`GET` `SET`（NX/XX/GET/EX/PX/EXAT/PXAT/KEEPTTL） `SETNX` `SETEX` `PSETEX` `GETSET` `GETDEL` `GETEX` `MGET` `MSET` `MSETNX` `APPEND` `STRLEN` `GETRANGE` `SUBSTR` `SETRANGE` `INCR` `DECR` `INCRBY` `DECRBY` `INCRBYFLOAT` `SETBIT` `GETBIT` `BITCOUNT` `BITOP`（AND/OR/XOR/NOT） `BITPOS`（BYTE/BIT、负索引） `BITFIELD`（GET/SET/INCRBY/OVERFLOW WRAP|SAT|FAIL、`#` 偏移） `BITFIELD_RO`

### 通用键与过期（Keys）
`DEL` `UNLINK` `EXISTS` `TOUCH` `TYPE` `KEYS` `SCAN`（MATCH/COUNT/TYPE） `RANDOMKEY` `RENAME` `RENAMENX` `COPY`（DB/REPLACE） `MOVE` `EXPIRE` `PEXPIRE` `EXPIREAT` `PEXPIREAT`（NX/XX/GT/LT） `TTL` `PTTL` `EXPIRETIME` `PEXPIRETIME` `PERSIST` `DBSIZE` `FLUSHDB` `FLUSHALL` `SELECT`

### 列表（Lists）
`LPUSH` `RPUSH` `LPUSHX` `RPUSHX` `LPOP` `RPOP` `LLEN` `LRANGE` `LINDEX` `LSET` `LREM` `LTRIM` `LPOS`（RANK/COUNT/MAXLEN） `LMOVE` `RPOPLPUSH` `LINSERT`

### 哈希（Hashes）
`HSET` `HMSET` `HSETNX` `HGET` `HMGET` `HGETALL` `HDEL` `HKEYS` `HVALS` `HLEN` `HEXISTS` `HSTRLEN` `HINCRBY` `HINCRBYFLOAT` `HRANDFIELD` `HSCAN`

### 集合（Sets）
`SADD` `SREM` `SMEMBERS` `SISMEMBER` `SMISMEMBER` `SCARD` `SPOP` `SRANDMEMBER` `SMOVE` `SINTER` `SUNION` `SDIFF` `SINTERSTORE` `SUNIONSTORE` `SDIFFSTORE` `SINTERCARD` `SSCAN`

### 有序集合（Sorted Sets）
`ZADD`（NX/XX/GT/LT/CH/INCR） `ZREM` `ZSCORE` `ZMSCORE` `ZCARD` `ZCOUNT` `ZRANK` `ZREVRANK`（WITHSCORE） `ZRANGE`（BYSCORE/BYLEX/REV/LIMIT/WITHSCORES） `ZREVRANGE` `ZRANGEBYSCORE` `ZREVRANGEBYSCORE` `ZRANGEBYLEX` `ZREVRANGEBYLEX` `ZLEXCOUNT` `ZINCRBY` `ZPOPMIN` `ZPOPMAX` `ZREMRANGEBYRANK` `ZREMRANGEBYSCORE` `ZREMRANGEBYLEX` `ZUNIONSTORE` `ZINTERSTORE`（WEIGHTS/AGGREGATE） `ZDIFF` `ZDIFFSTORE` `ZINTER` `ZINTERCARD` `ZUNION` `ZRANGESTORE` `ZMPOP` `ZRANDMEMBER` `ZSCAN`

### HyperLogLog（HyperLogLog）
`PFADD` `PFCOUNT` `PFMERGE` —— 存储为 Redis 风格字符串值（`HYLL` 头 + 16384 个 6-bit 寄存器 dense 编码，MurmurHash64A 哈希、线性计数小基数修正），支持多键合并估算与 TTL 保留。

### 地理空间（GEO）
`GEOADD`（NX/XX/CH） `GEODIST` `GEOHASH` `GEOPOS` `GEOSEARCH`（FROMMEMBER/FROMLONLAT、BYRADIUS/BYBOX、ASC/DESC、COUNT [ANY]、WITHCOORD/WITHDIST/WITHHASH） `GEOSEARCHSTORE`（STOREDIST） `GEORADIUS` `GEORADIUS_RO` `GEORADIUSBYMEMBER` `GEORADIUSBYMEMBER_RO` —— 底层以有序集合存储 52-bit geohash 分值，全部经 `GarnetApi` 增量读写（GEOADD 经 `zsetAddEntries` 原地增改、GEODIST/GEOHASH/GEOPOS 经 `zsetScore/zsetLen` 点查、GEOSEARCH/GEORADIUS 查询经 `zsetEntriesPage` 收集借用条目、STORE 经 `zsetReplaceEntries` 增量写回并清 TTL/空结果删除目标），haversine 距离计算，单位支持 m/km/ft/mi。

### 发布订阅（Pub/Sub）
`SUBSCRIBE` `UNSUBSCRIBE` `PSUBSCRIBE` `PUNSUBSCRIBE` `PUBLISH` `PUBSUB`（CHANNELS/NUMSUB/NUMPAT）

### 事务（Transactions）
`MULTI` `EXEC` `DISCARD` `WATCH` `UNWATCH` —— 支持排队期错误触发 `EXECABORT`、执行期错误不影响其它命令、基于键版本号的乐观锁。

### 连接与服务器（Connection / Server）
`PING` `ECHO` `QUIT` `AUTH` `HELLO` `RESET` `CLIENT`（SETNAME/GETNAME/ID/INFO/LIST/SETINFO/GETREDIR/NO-EVICT/NO-TOUCH/REPLY） `CONFIG`（GET/SET/RESETSTAT/REWRITE） `INFO` `COMMAND`（COUNT/LIST/INFO/DOCS/GETKEYS） `TIME` `SAVE` `BGSAVE` `LASTSAVE` `SHUTDOWN` `DEBUG` `MEMORY`（USAGE/DOCTOR/PURGE/STATS） `OBJECT`（ENCODING/REFCOUNT/IDLETIME/FREQ） `ROLE` `WAIT` `LOLWUT` `SLOWLOG`（GET/LEN/RESET/HELP） `LATENCY`（LATEST/HISTORY/RESET/HELP）

## 架构速览

```
                +----------------------------------------------+
   TCP clients  |  main.zig    accept loop -> thread/client    |
                +----------------------+-----------------------+
                                       v
                +----------------------------------------------+
                |  server.zig  Server / Client / PubSub / AOF  |
                |  独立锁域: shard / aof / pubsub / clients /  |
                |  cfg / per-client meta + 原子统计            |
                +----------------------+-----------------------+
                                       v
                +----------------------------------------------+
                |  commands.zig  validation -> MULTI/EXEC ->   |
                |  KeySpec 分片加锁 -> API -> handler -> AOF   |
                +----------------------+-----------------------+
                                       v
                +----------------------------------------------+
                |  cmd_*.zig  string / key / list / hash /     |
                |  set / zset / hll / geo / pubsub / server    |
                +----------------------+-----------------------+
                                       v
                +----------------------------------------------+
                |  api/GarnetApi + storage/session             |
                |  StoreBackend -> store.zig                   |
                |  Store -> [Database] -> 64 x Shard -> Entry  |
                |  string | list | set | hash | zset + expiry  |
                +----------------------------------------------+
```

- **请求生命周期**：每连接线程使用池化接收缓冲（`net/recv_buffer.zig`，初值 64 KiB，写满时按已收字节倍增、单步不超过 8 倍，空闲时收缩）读入字节流 → `protocol/request.zig` 增量零拷贝解析（multibulk 参数指向接收缓冲；inline 分词进请求级 Arena）→ 大写化后经 `specs.lookup` 的 `StaticStringMap(CommandId)` O(1) 查表取得命令 id、`Spec` 与 packed `CommandFlags`，并校验参数个数 → 基于 `CommandId`/`CommandFlags` 的鉴权、订阅模式限制与 MULTI 排队 → 事务控制或执行 → 按 `KeySpec` 提取键并由 `ShardGuard` 升序加锁（`EXEC` 预锁 WATCH 键与队列键的并集）→ `dispatchHandlers` 经穷尽 `moduleOf(id)` 直接路由到归属模块，全部处理器模块按 `switch(CommandId)` 静态分派，全部命令处理器均经 `GarnetApi` 访问存储（列表/集合写路径用 `listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setAdd/setRemove/setMove/setPopRandom`，`LRANGE`/`LPOS` 用 `listRange`/`listPos`，`SMEMBERS`/`SSCAN` 用 `setMembersPage` 分页、`SRANDMEMBER` 用 `setRandomMember`/`setRandomDistinct`，集合运算用 `setOpMembers`/`setInterCard` 在活集合上计算、`*STORE` 用 `setReplaceMembers` 增量写回；哈希增量写用 `hashField/hashLen/hashSetFields/hashDeleteFields`、整表读取用 `hashEntriesPage` 分页与 `hashRandomEntry`/`hashRandomDistinct` 随机采样，有序集合全部 32 条命令与 GEO 10 条命令经增量接口 `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct/zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries/zsetOpEntries/zsetInterCard`（`readZSet/upsertZSet` 保留为测试/未来接口），`FLUSHDB/FLUSHALL/SELECT` 与服务器管理用 `dbCount/flushDb/flushAll/dbStats/keyInfo`），不再直接访问分片 store；Pub/Sub 使用独立频道注册表与发送队列→ 写入内存回复缓冲区 → 释放分片锁 → 追加到连接的有界发送队列（`net/sender.zig`）并唤醒写者线程批量写回 socket。
- **存储**：16 个逻辑 DB（可配置），每个 DB 分为 64 个分片（`Database.shards`），每个 `Shard` 拥有独立的 `entries` / `versions` / `version_seq`；键的分片号由 `Wyhash(key) & 63` 决定，与分片锁数组完全一致，因此同一键在所有 DB 中共享同一把锁，天然覆盖 `MOVE`/`COPY` 跨 DB 与事务预锁。`Entry` 包含类型化 `Value` 与可选毫秒过期时间。所有键、值、集合元素都有明确所有权，`deinit` 递归释放。
- **API 层**：`storage/session/storage_session.zig` 提供 `StorageSession`（存储指针、当前 DB、命令时间戳）；`storage/session/store_backend.zig` 在分片 store 上实现 `readString/exists/valueType/keyInfo/upsertString/delete/incrementInt/setExpireAt/watchVersion/listKeys/liveCount/dbCount/flushDb/flushAll/dbStats/renameKey/copyKey/moveKey/readZSet/upsertZSet/readList/upsertList/readSet/upsertSet/listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove/setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom/listRange/listPos/setMembersPage/setRandomMember/setRandomDistinct/setOpMembers/setInterCard/setReplaceMembers/zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct/zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries/zsetOpEntries/zsetInterCard/readHash/upsertHash/hashField/hashLen/hashEntriesPage/hashRandomEntry/hashRandomDistinct/hashSetFields/hashDeleteFields`；`upsertString` 通过 `StringUpsert.overwrite` 区分“仅替换字符串”与 SET 家族覆盖任意类型，`incrementInt` 用 `util.parseInt` 解析存储文本并区分 `.invalid_value` 与 `.overflow`，`keyInfo` 返回任意存活键的类型与过期时间；`listKeys` 按 glob/类型过滤存活键并字典序排序，借用的键切片仅在持有全分片锁期间有效、外层数组由调用方 allocator 释放；`renameKey/copyKey/moveKey` 用 `Status.already_exists` 表达目标冲突，保留 TTL 与原有版本 bump 规则（`copyKey` 先深拷贝源值再查目标，避免目标过期删除触发 rehash 使源指针悬垂）；`readZSet/upsertZSet` 保留为同构整表快照接口供测试/未来使用（`readZSet` 克隆按成员排序的 `ZSetOutput`，`deinit` 归还；`upsertZSet` 支持 `overwrite`/空删除/TTL/bump），命令路径不再调用；新增 `zsetLen`/`zsetScore`（O(1) 计数与分值点查）、`zsetEntriesPage`（HashMap 槽位游标分页，填充调用方 `ZSetEntry` 缓冲，O(page) 内存）、`zsetRandomEntry`/`zsetRandomDistinct`（原地随机采样/蓄水池采样）、`zsetAddEntries`（原地增改：预复制缺失成员并预留容量后无失败提交，按顺序返回 `added/changed`，保留已有成员字节与 TTL、无变化不 bump、OOM 前置失败不改目标）、`zsetRemoveMembers`（原地删除并释放成员，返回 `.deleted/.updated/.unchanged/.not_found/.wrong_type`，无匹配不 bump、删空删键、剩余保留 TTL）、`zsetPopMinMax`（按 `(score, member)` 排序弹出至多 count 个到调用方拥有的 `ZSetOutput`，保留剩余 TTL、弹空删键、OOM 前置失败）、`zsetReplaceEntries`（STORE 语义增量写回：复用命中成员字节、更新分值、删陈旧/复制缺失、清 TTL、bump，空输入删除任意类型目标，非空覆盖任意类型，`dest == source` 安全，OOM 前置失败不改目标）、`zsetOpEntries`（两阶段 `collectZSetPointers` 校验类型并触发惰性过期删除后收集活 zset 指针，直接求交/并/差并支持 WEIGHTS/AGGREGATE，结果成员借用源 zset、外层数组由调用方 `ZSetOpResult.deinit` 释放，按 `(score, member)` 排序）与 `zsetInterCard`（最小集合 driver 计数，LIMIT 提前停止，只读不 bump）；`listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom` 在分片锁内原地增量执行列表/集合写与 O(1) 查询（保留 TTL、按 Redis 语义 bump 版本、OOM 前预分配/暂存避免部分应用、弹空/删空自动删键，SPOP 由调用方 `randomSeed` 驱动 SplitMix64 洗牌）；新增 `listRange`（借用区间切片，无拷贝）、`listPos`（原地扫描并仅返回命中索引）、`setMembersPage`（HashMap 槽位游标分页，填充调用方缓冲，O(page) 内存）、`setRandomMember`/`setRandomDistinct`（原地随机采样，蓄水池采样仅用结果指针缓冲）；`readList/upsertList` 与 `readSet/upsertSet` 保留同构拥有快照供测试/未来使用（`ListOutput/SetOutput` 由调用方 `deinit`，`readSet` 按成员字典序排序；旧 upsert 语义为空写入删除任意类型、`overwrite` 覆盖、TTL 保留/清除、bump 版本），命令路径不再调用；新增 `setOpMembers`（两阶段校验/收集活集合指针后直接求交/并/差，结果成员借用源集合、外层数组由调用方 `SetOpMembers.deinit` 释放，missing 视为空集、任一非集合返回 `.wrong_type`）、`setInterCard`（单次扫描计数并支持 `limit>0` 提前停止，不分配结果列表）与 `setReplaceMembers`（已有集合增量写回：保留命中成员字节、仅删陈旧/复制缺失成员，`ensureTotalCapacity` 后无失败提交，空结果删除任意类型目标并 bump、非空覆盖任意类型并清 TTL、OOM 前置失败不改目标）；`readHash`（克隆按字段排序的 `HashOutput`，`deinit` 释放）与 `upsertHash` 为保留的同构快照接口供测试/未来使用（命令路径不再调用）；新增 `hashEntriesPage`（HashMap 槽位游标分页，填充调用方 `HashEntry` 缓冲，O(page) 内存）、`hashRandomEntry`（SplitMix64 选槽借用字段/值对）与 `hashRandomDistinct`（蓄水池采样，仅用结果缓冲）；`hashField/hashLen` 提供 O(1) 单字段查询与字段计数，`hashSetFields/hashDeleteFields` 在分片锁内原地增删字段（仅复制变化字段、保留现有 TTL、非空写 bump 版本、空写不变更、空哈希删键），`dbCount/flushDb/flushAll/dbStats` 与 `KeyInfo.memory_bytes` 支撑库级控制、INFO keyspace 与 MEMORY USAGE。`api/garnet_api.zig` 通过编译期泛型 `GarnetApi(Backend)` 暴露统一接口，默认实现为 `StoreBackend`。`WATCH/EXEC` 版本校验、`TYPE/EXISTS/TOUCH/DEL/UNLINK`、TTL/过期时间/PERSIST/EXPIRE 家族，`GET/SET/SETNX/SETEX/PSETEX/GETSET/GETDEL/GETEX/MGET/MSET/MSETNX/APPEND/STRLEN/GETRANGE/SUBSTR/SETRANGE/SETBIT/GETBIT/BITCOUNT/INCR/DECR/INCRBY/DECRBY/INCRBYFLOAT`，`BITOP/BITPOS/BITFIELD/BITFIELD_RO`、`PFADD/PFCOUNT/PFMERGE`，以及 `KEYS/SCAN/RANDOMKEY/DBSIZE/RENAME/RENAMENX/COPY/MOVE`、列表与集合全部命令已走该接口（写路径、O(1) 查询、`LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN` 只读路径与集合运算/`*STORE` 均经增量接口，`readSet/upsertSet` 保留为测试/未来快照接口，命令路径不再调用）；全部命令处理器仅通过该接口访问存储（哈希含原地写命令、有序集合与 GEO 增量接口，`FLUSHDB/FLUSHALL` 经 `flushDb/flushAll`、`SELECT` 边界经 `dbCount`、`INFO keyspace` 经 `dbStats`，GEO 与 zset 共享 52-bit geohash 分值表示）；Pub/Sub 不走存储 API，使用独立频道/模式注册表与发送队列。
- **事务**：`WATCH` 记录每个键在分片 `versions` 中的版本号；任何写命令通过 `bumpVersion` 递增；`EXEC` 先合并加锁 WATCH 键与队列命令的键，再校验版本（不一致返回空数组并放弃执行），嵌套命令复用外层 guard 不重复加锁。
- **发布订阅**：`Server.pubsub_channels` / `pubsub_patterns` 维护频道/模式到客户端列表的映射；`PUBLISH` 在 `pubsub_mu` 内遍历目标，按目标协议编码到复用的 `Out` 后调用 `target.sender.enqueue`（只复制入队并唤醒写者，不写 socket；保持该锁确保订阅者指针在入队期间有效；读目标协议短暂获取 `meta_mu`）。锁序固定为 `shard_locks -> {aof_mu, pubsub_mu, clients_mu, cfg_mu, client.meta_mu}`、`clients_mu -> pubsub_mu -> client.meta_mu`、`pubsub_mu -> client.meta_mu`，`Sender.mu` 为叶子锁且不跨越其它锁，不会死锁。
- **有界异步发送与慢客户端策略**：每个连接内嵌 `net/sender.zig` 的 `Sender`，包含 `std.Io.Mutex/Condition` 保护的 `ArrayList([]u8)` 队列、`queued_bytes/inflight_bytes`、`soft_since_ms` 与硬/软限制；写者线程按序取块写 socket 并在队列清空时 `flush`，队列字节同步记账到 `Server.memory_budget` 并累计 `network_output_bytes`；硬上限超限、软上限持续超过 `soft_limit_seconds`（入队时检查 + 懒启动看门狗线程，无新数据也会触发）或入队分配失败时，丢弃队列、`stream.shutdown(.both)` 唤醒读写线程并计入 `slow_client_disconnects`；关闭时有限时优雅排空，超时转强制 abort。
- **持久化**：写命令在成功后追加到 AOF；相对时间命令（`SET EX/PX`、`SETEX`、`EXPIRE` 等）转换为规范的 `SET` + `PEXPIREAT` 记录，`SPOP` 转换为 `SREM` 记录，多 DB 写入前自动插入 `SELECT`。启动时完整回放并截断损坏的尾部记录。SLOWLOG 与 LATENCY 事件分别持久化到配置目录下的独立 sidecar（`slowlog.state`/`latency.state`，小端二进制、长度前缀，不写入 AOF，不参与 AOF 回放），启动时在 AOF 回放后加载（截断/损坏尾部保留有效前缀）；`SLOWLOG RESET`、`LATENCY RESET` 与日志裁剪会重写或清空 sidecar 以防重启复活；延迟直方图为运行期条带原子计数（`CONFIG RESETSTAT` 清零），阈值配置不持久化。
- **内存预算与缓冲池**：`common/memory_budget.zig` 提供原子预算记账、峰值与上限；`common/buffer_pool.zig` 按 2 的幂大小类（256 B–1 MiB）复用缓冲并记账，大块请求直接向分配器申请、释放即归还。

更详细的设计说明见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)；面向 Garnet 全对齐的目标架构与演进路线见 [docs/ALIGNED_ARCHITECTURE.md](docs/ALIGNED_ARCHITECTURE.md)。

## 测试

- `zig build test`：84 个 Zig 单元测试（glob 匹配、RESP 编解码、存储/过期/版本、64 分片隔离与迁移、数据结构克隆、命令表唯一性与静态 `CommandId/CommandFlags` 查表一致性（含字符串 flags 与 packed flags 逐项比对）、穷尽 `moduleOf` 路由覆盖全部 181 个 CommandId 且事务命令恰好 5 条、全部 181 命令的 `KeySpec` 覆盖与无键白名单、MSET/ZUNIONSTORE/SINTERCARD/FLUSHDB/MEMORY/WATCH 键提取、分片锁映射/固定锁序与并发串行化、StorageSession 选择与时间戳、GarnetApi 字符串生命周期/类型错误/过期/版本、`keyInfo`/`upsertString.overwrite`/`incrementInt` 溢出与非法文本区分及 4 线程并发原子计数、`listKeys` 模式/类型过滤/字典序/过期跳过/空结果与 `liveCount`、`renameKey/copyKey/moveKey` 冲突状态/TTL 保留/版本语义/复合类型深拷贝、保留的 `readZSet/upsertZSet` 与 `readList/upsertList/readSet/upsertSet` 快照所有权/顺序与排序/覆盖任意类型/空写入删除/TTL/过期与版本、`listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom` 增量写状态/边界/重复成员/TTL/版本、`listRange/listPos` 借用区间与 LPOS 查询参数/极值、`setMembersPage` 游标分页/空缓冲/超容量钳制与 `setRandomMember/setRandomDistinct` 采样去重/边界、`setOpMembers/setInterCard/setReplaceMembers` 集合运算增量读取（交/并/差、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）与增量写回（保留成员字节复用、重复输入去重、dest==source 别名、覆盖任意类型/TTL 清除/空删/缺失创建/过期目标、FailingAllocator OOM 原子性）、`zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct` 只读增量（点查/分页游标/空缓冲/超容量钳制/随机采样去重/大集合、WRONGTYPE、只读不 bump WATCH 版本、借用指针有效、同分片过期两阶段安全）、`zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries` 增量写（创建/更新/去重计数/不变不 bump/类型错误、删除各状态、弹出顺序/TTL/删空、STORE 复用成员字节/TTL 清除/空删任意类型/dest==source/过期重建、FailingAllocator OOM 原子性）、`zsetOpEntries/zsetInterCard` 集合运算增量读取（交/并/差、WEIGHTS/AGGREGATE、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）、`hashEntriesPage` 分页游标/空缓冲/超容量钳制与 `hashRandomEntry/hashRandomDistinct` 采样去重/边界/TTL 不 bump、`readHash/upsertHash` 与 `hashField/hashLen/hashSetFields/hashDeleteFields` 原地写生命周期/重复字段计数/非空写 bump/TTL 保留/类型错误/键删除、`dbCount/flushDb/flushAll/dbStats/keyInfo.memory_bytes` 库级控制与统计、`observability` 21 桶延迟直方图桶边界/累计计数/条带原子计数与 SLOWLOG/LATENCY sidecar 编解码往返/逐字节截断与损坏恢复、Server 直方图重置/延迟事件分类与 sidecar 重载/重置/裁剪、`extractKeys`（COMMAND GETKEYS 元数据）与 `cmd_zset` 范围/字典边界与排序辅助、Bitmap 位域类型/偏移边界与位域打包/溢出 WRAP|SAT|FAIL 一致性（2 项）、HyperLogLog 寄存器打包往返/哈希确定性/基数估算与合并/头部布局（5 项）、GEO geohash 编码与 Redis 分数一致/解码误差/距离单位/geohash 字符串/格式化（6 项）、内存预算并发、缓冲池复用/预算/并发、零拷贝 RESP 解析分片与协议错误、接收缓冲增长与收缩、Sender 顺序写/硬上限溢出/abort 丢弃/软上限看门狗等）。
- `python3 tests/integration.py`：22 组端到端集成测试，覆盖 RESP2/RESP3、内联命令、管道、二进制安全、分片到达与大值（1.6 MiB）接收缓冲增长、协议错误断开、字符串/键/列表/哈希/集合/有序集合全命令、过期语义、发布订阅、事务/WATCH、认证、AOF 重启恢复与残缺尾部记录截断、8 线程并发 INCR、12 线程混合 INCR/HSET/ZINCRBY/SET、逆序多键 MSET 防死锁、6 线程 WATCH/MULTI/EXEC CAS 重试精确计数，异步发送慢客户端组（硬上限断开慢订阅者且 `PUBLISH` 不阻塞、健康订阅者持续收消息、无新发布时软上限看门狗超时断开）、混合大小写命令名跨模块静态路由与 `COMMAND INFO` flags（`GET`/`GETBIT`/`SET`）回归，以及迁移路径回归（`SET KEEPTTL` 覆盖非字符串并保留 TTL、`SET GET` 遇非字符串报错且不覆盖、`INCR` 拒绝 `1_0`、`GETEX` 缺键不写过期、`EXPIRE GT/LT` 无过期键语义、`PERSIST` 作用于列表），第六批非热路径迁移回归（`APPEND/SETRANGE/SETBIT/INCRBYFLOAT` 修改后 TTL 保留与 `WRONGTYPE`、`BITCOUNT` 类型错误、`RENAME/RENAMENX` 同键与缺键、`COPY` 缺源与 TTL 复制、`MOVE` 复合类型与 TTL、空库 `RANDOMKEY`），以及第七批功能对齐组（`BITOP` AND/OR/XOR/NOT 与缺失源/空结果删除 dest/清 TTL/错误，`BITPOS` 字节/位范围、负索引、缺键与非法 bit，`BITFIELD(_RO)` u8/i8/`#` 偏移/跨字节/OVERFLOW WRAP|SAT|FAIL/混合 GET-SET-INCRBY/TTL/缺键不创建/错误，`PFADD/PFCOUNT/PFMERGE` 基数区间、PFADD 与 PFMERGE 目标 TTL 保留、非法格式与目标/源类型校验，`GEOADD/GEODIST/GEOHASH/GEOPOS/GEOSEARCH/GEOSEARCHSTORE/GEORADIUS(_RO)/GEORADIUSBYMEMBER(_RO)` 坐标精度、距离单位、WITH* 选项、STORE/STOREDIST 与错误，GEO API 迁移回归（GEOADD 保留 TTL、GEOSEARCHSTORE `dest == source` 增量写回安全、覆盖任意类型并清 TTL、空结果删除任意类型目标），以及第八批对齐回归（`ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP` 的权重/聚合/LIMIT/COUNT、TTL 保留与清除、空结果删除目标、`dest == source` 与 AOF 回放；LIST/SET API 迁移的 TTL 保留与 STORE 覆盖/空结果语义；`SLOWLOG`、`LATENCY`、`COMMAND GETKEYS` 与相关 `CONFIG GET/SET` 参数），以及第九批对齐回归（哈希/ZSET 原地写保留 TTL、重复 HSET 仍 bump WATCH 版本、无操作 ZADD 不 bump WATCH 版本、HDEL 清空删键、`LATENCY HISTOGRAM` 累计分桶/命令过滤/去重/`CONFIG RESETSTAT` 清零/`latency-tracking` 开关、`CONFIG GET/SET latency-tracking`，以及独立 `slowlog.state`/`latency.state` sidecar 跨重启恢复与 RESET 后不复活），以及第十批对齐回归（`LMOVE`/`SMOVE` 双键 TTL 保留，`LREM` 无匹配不 bump、`LSET` 同值仍 bump，`SADD` 重复与 `SREM` 无匹配不 bump、真实 `SADD`/`SREM` 变更 bump WATCH 版本，单元素 `LMOVE` 同键旋转与 `SPOP 0`/`SMOVE` 同键不 bump），以及第十一批对齐回归（`LPOS MAXLEN` 边界、LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN 读命令不 bump WATCH 版本、SSCAN 超大游标返回 `["0", []]`、150 成员多页 SMEMBERS 与 MATCH/COUNT 分页 SSCAN 完整遍历），以及第十二批对齐回归（HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD 读命令不 bump WATCH 版本、HSCAN 超大游标返回 `["0", []]`、150 字段删除 130 后的多页 HGETALL/HKEYS/HVALS 与 MATCH/COUNT 分页 HSCAN 完整遍历、HRANDFIELD 正/负 count 与 WITHVALUES 及 0 边界、过期哈希各读取路径返回空、WRONGTYPE），以及第十三批对齐回归（SINTER/SUNION/SDIFF/SINTERCARD 与 *STORE 增量读写：150 成员大集合交/并/差与 LIMIT、dest == source 三种 STORE、只读运算不 bump WATCH、STORE 含相同结果仍 bump WATCH 并清 TTL、WRONGTYPE 优先于 missing 且不改 STORE 目标、空结果删除非集合目标、过期源集合按空集合处理、SINTERCARD 错误参数），以及第十四批对齐回归（ZSET 与 GEO 增量读写：ZSCAN 槽位游标多页/COUNT/MATCH/超容量游标/missing/过期/WRONGTYPE，ZRANDMEMBER 正负 count/WITHSCORES RESP2+RESP3/0/缺键/溢出，ZPOPMIN/ZPOPMAX/ZMPOP count 0、TTL 保留与弹空删键、同级成员排序，ZADD 重复成员/CH/NX/XX 预状态计数，ZINCRBY 0/nan/inf，ZMSCORE 缺键全 nil，ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE/ZRANGESTORE `dest == source`/清 TTL/覆盖非 zset/空结果删任意类型，WATCH 下只读与无操作写不 bump、修改性删除中止事务，过期 ZSET 读取与重建，200 成员大 ZSET 多页 ZRANGE/ZRANK/ZCOUNT/ZRANDMEMBER/ZSCAN/ZPOPMIN/ZPOPMAX，GEOADD NX/XX/CH 与重复三元组，无操作 GEOADD 不 bump WATCH，GEOSEARCHSTORE `dest == source` 缩减成员/清 TTL/空结果自删）。当前结果：**22 passed, 0 failed**。
- `python3 tests/redis_py_test.py [port]`（可选，需要 `pip install redis`）：使用真实 `redis-py` 客户端分别以 RESP2 与 RESP3 验证连接、管道、事务、WATCH、Pub/Sub、SCAN、各数据类型与错误类型。当前结果：**protocol=2 OK, protocol=3 OK**。
- 交叉编译验证：`x86_64-linux-gnu`、`aarch64-linux-gnu`、`x86_64-windows-gnu` 均可通过 `zig build -Dtarget=...` 编译（运行测试在 macOS arm64 本机完成）。

## 性能

`bench/bench.py` 使用 100 条命令管道、64 字节值进行单连接回环压测；`bench/bench_concurrent.py` 使用每客户端独立键与连接测量 1/4/8/16/32 客户端的聚合吞吐。以下为 Apple M5 Max（18 核）、macOS 27.2.1、ReleaseFast 实测数据（完整环境与说明见 [bench/RESULTS.md](bench/RESULTS.md)）：

```bash
./zig-out/bin/zarnet --port 6379 &
python3 bench/bench.py 6379 100000
# SET: 100000 ops in 0.069s = 1440471 ops/sec (pipeline=100)
# GET: 100000 ops in 0.063s = 1575000 ops/sec (pipeline=100)
python3 bench/bench_concurrent.py 6379 50000 100 1,4,8,16,32
# clients=1  SET 1694903 ops/sec | GET 1505472 ops/sec
# clients=8  SET 2848277 ops/sec | GET 2942367 ops/sec
# clients=32 SET 3405821 ops/sec | GET 2709174 ops/sec
```

上表为第四批后的基准记录。最新一轮（M1 第十四批：ZSET 与 GEO 全部改为增量读写）后的复跑数据：单连接 SET 1,365,920 / GET 1,223,210 ops/sec，1/8/32 客户端 SET 1,536,659 / 2,472,779 / 2,431,686、GET 1,238,021 / 3,165,065 / 3,140,171（完整 1/4/8/16/32 表见 [bench/RESULTS.md](bench/RESULTS.md)）。

吞吐取决于机器、客户端管道深度与基准脚本实现，建议在自己的环境实测。

## 与 Garnet 的关系 / 当前范围

Zarnet 是行为与目标层面的独立重写：参考了 Garnet 作为 Redis 兼容缓存存储的定位、命令语义和模块划分，但全部代码使用 Zig 0.17.1 编写，未复制 Garnet 的 C# 源码。

当前版本聚焦**单机 Redis 兼容核心**，以下 Garnet 高级能力尚未实现（路线图）：

- 集群分片 / slot 迁移、Garnet 特有的键迁移与复制（replication）
- TLS、ACL 用户系统、Lua 脚本（EVAL）、Redis Streams
- RDB 快照、AOF 重写（BGREWRITEAOF）、输出块零拷贝/池化（M1 剩余项：`specs.zig` 的 `CommandId/CommandFlags` 静态查表、全部处理器模块的 `switch(CommandId)` 静态分派与穷尽 `moduleOf` 路由、全部命令处理器的 `GarnetApi` 迁移（含哈希原地写与只读分页、有序集合与 GEO 增量读写、服务器管理与 `FLUSHDB/FLUSHALL/SELECT`）、有序集合跳表与其余性能优化待做（哈希单字段与列表/集合/有序集合/GEO 写路径原地增量、列表/集合/有序集合/哈希只读分页与集合运算/`*STORE` 增量读写已落地）、分片键锁、去除全局 `Server.mutex`、异步发送队列与慢客户端策略、观测 sidecar 持久化与 `LATENCY HISTOGRAM`、多客户端基准对比表已落地；GEO/HyperLogLog/Bitmap 扩展与有序集合组合命令已补齐）
- HyperLogLog 仅实现 dense 编码（固定 12,304 字节字符串值），不兼容 Redis sparse 编码的 HLL 字符串；GEO 半径/矩形查询为全量扫描+haversine 计算，但已改用增量读写（GEOADD 经 `zsetAddEntries` 原地增改，查询经 `zsetEntriesPage/zsetScore` 借用读取，`*STORE` 经 `zsetReplaceEntries` 增量写回），适合中小规模集合；列表/集合写路径、O(1) 查询与 `LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN` 只读路径均经增量 API 原地读取/分页（保留 TTL，不再复制整表元素；`SMEMBERS`/`SSCAN` 用栈页缓冲、`SRANDMEMBER` 蓄水池采样仅用结果指针缓冲）；集合运算 `SINTER/SUNION/SDIFF/SINTERCARD` 与 `*STORE` 已在活集合上增量读取/写回（`setOpMembers/setInterCard/setReplaceMembers`，结果成员借用源集合、仅外层数组分配；`readSet/upsertSet` 保留为测试/未来快照接口，命令路径不再调用）；有序集合全部 32 条命令与 GEO 10 条命令已改为增量读写（ZADD/ZINCRBY/GEOADD 经 `zsetAddEntries` 原地增改，ZREM/范围删除经 `zsetRemoveMembers`，ZPOPMIN/ZPOPMAX/ZMPOP 经 `zsetPopMinMax`，`*STORE` 经 `zsetReplaceEntries`，点查/分页/随机经 `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct`，集合运算经 `zsetOpEntries/zsetInterCard`，`ZSCAN` 使用哈希表槽位游标；`readZSet/upsertZSet` 保留为测试/未来快照接口，命令路径不再调用），范围/排名查询仍收集借用条目在内存排序（哈希表+查询时排序，待换跳表）；哈希单字段读写、增量写与 `HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD` 只读路径均为原地/分页（`HGETALL/HKEYS/HVALS/HSCAN` 用栈页缓冲、`HRANDFIELD` 蓄水池采样仅用结果缓冲，保留 TTL）；`readHash/upsertHash` 仍保留为测试/未来使用的整表快照接口（命令路径不再调用）
- 内存上限淘汰策略（maxmemory-policy 目前仅返回配置值）
- 有序集合为「哈希表 + 查询时排序」，适合中等规模数据；超大规模场景可替换为跳表实现
- `SCAN` 的游标是键列表偏移量、`HSCAN`/`SSCAN`/`ZSCAN` 的游标是哈希表槽位偏移量（均非 Redis 迭代器游标），在迭代期间键集合变化时可能出现重复或遗漏；静态数据集下可完整遍历

## 许可证

[MIT](LICENSE)。Garnet 本身同样采用 MIT 许可证，版权归属与许可声明见 [NOTICE](NOTICE)。
