[English](ARCHITECTURE.md) | [简体中文](ARCHITECTURE.zh-CN.md)

# Zarnet 架构说明

本文档描述 Zarnet 0.1.0 的模块边界、数据所有权、并发模型、协议处理与持久化流程，并记录 M1 已落地实现：第一批（内存预算与缓冲池、零拷贝增量解析、池化接收缓冲、编译期命令表索引）、第二批（64 分片键锁、去除全局 `Server.mutex`、`GarnetApi`/`StorageSession` 接口与存储后端适配、`KeySpec` 键元数据）、第三批（每连接有界异步发送队列 `net/sender.zig`、慢客户端硬/软上限策略、Pub/Sub 锁内只入队不写 socket）、第四批（编译期 packed `CommandFlags` + `CommandId` + `StaticStringMap` 静态查表、`cmd_string`/`cmd_key`/`cmd_pubsub` 切换 `switch(CommandId)`、`GarnetApi` 扩展 `keyInfo/overwrite/overflow` 与字符串/过期命令迁移、多客户端并发基准脚本与结果表）与第五批（`cmd_list`/`cmd_hash`/`cmd_set`/`cmd_zset`/`cmd_server` 全部切换 `switch(CommandId)`，`commands.zig` 新增穷尽 `moduleOf(id)` 静态路由与覆盖测试、混合大小写与 `COMMAND INFO` flags 集成回归）与第六批（位写入/APPEND/SETRANGE/INCRBYFLOAT 与 KEYS/SCAN/RENAME/COPY/MOVE 等非热路径命令迁移到 `GarnetApi`，新增 `listKeys/liveCount/renameKey/copyKey/moveKey`、`Status.already_exists` 与 `KeysOutput`，补充 TTL 保留、WRONGTYPE、冲突状态与复合类型深拷贝测试）与第七批（功能对齐：新增 `BITOP/BITPOS/BITFIELD/BITFIELD_RO`（Bitmap 扩展，经 `GarnetApi`）、`PFADD/PFCOUNT/PFMERGE`（`cmd_hll.zig`，Redis 风格 dense HLL 字符串值，经 `GarnetApi`）与 10 条 GEO 命令（`cmd_geo.zig`，以有序集合存储 52-bit geohash 分值，经 `GarnetApi` 的 `readZSet/upsertZSet` 读写），命令总数 155 → 172，新增 `HandlerModule.hll/.geo` 与 `moduleOf` 路由覆盖）与第八批（对齐补齐：`cmd_zset.zig` 新增 `ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP` 7 条组合/弹出命令并经 `readZSet/upsertZSet` 读写；新增 `ListOutput/ListUpsert/SetOutput/SetUpsert` 与 `readList/upsertList/readSet/upsertSet`，`cmd_list.zig`/`cmd_set.zig` 全部命令迁移到 `GarnetApi`；`cmd_server.zig` 新增 `SLOWLOG GET/LEN/RESET/HELP`、`LATENCY LATEST/HISTORY/RESET/HELP`、`COMMAND GETKEYS` 与 `slowlog-log-slower-than/slowlog-max-len/latency-monitor-threshold` 运行时配置，观测阈值改为原子变量并在 SLOWLOG/LATENCY 双关时跳过时钟读取；命令总数 172 → 181，模块路由计数 zset 32/server 23）与第九批（API 全量收口与观测增强：`cmd_hash.zig` 的写路径与单字段读路径改用新增的原地/单字段 API 且保留 `readHash/upsertHash` 整表快照；既有 25 条有序集合、`cmd_key.zig` 的 `FLUSHDB/FLUSHALL/SELECT` 与 `cmd_server.zig` 的 INFO keyspace/MEMORY/OBJECT 全部迁移到 `GarnetApi`，全部命令处理器不再直接访问分片 store；新增 Redis 7 风格 `LATENCY HISTOGRAM [command ...]` 条带原子分桶直方图、`CONFIG GET/SET latency-tracking` 与 `CONFIG RESETSTAT` 清零，SLOWLOG/LATENCY 事件以独立 `slowlog.state`/`latency.state` sidecar 持久化（不写 AOF，RESET/裁剪重写防复活），延迟事件细分为 `fast-command`/`command`）与第十批（列表与集合原地增量 API 与命令写路径迁移：`api_types.zig` 新增 `ListPushOutcome/ListSetStatus/ListRemOutcome/ListInsertOutcome/ListMoveStatus` 与 `SetAddOutcome/SetRemoveOutcome/SetMoveStatus`；`StoreBackend`/`GarnetApi` 新增 `listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom`（分片锁内原地执行、两阶段/预留容量避免 OOM 部分应用、保留 TTL、按 Redis 语义 bump 版本、弹空/删空自动删键，SPOP 由调用方 `randomSeed` + SplitMix64 洗牌）；`cmd_list.zig`/`cmd_set.zig` 写路径与 O(1) 查询改走增量接口，`LRANGE/LPOS` 与集合运算/`*STORE` 保留只读快照；新增 list/set 增量写生命周期单测 2 项（合计 76 单测），集成新增 LMOVE/SMOVE 双键 TTL 保留与 LREM/LSET/SADD/SREM WATCH 版本语义断言）与第十一批（列表/集合只读路径增量读取：`api_types.zig` 新增 `ListRangeView/ListPosQuery/ListPosOutput/SetMembersPage`；`StoreBackend`/`GarnetApi` 新增 `listRange`（借用区间视图，无拷贝）、`listPos`（原地扫描，仅返回命中索引，i128 防负 rank 溢出）、`setMembersPage`（HashMap 槽位游标分页、调用方缓冲、超容量游标钳制）、`setRandomMember`/`setRandomDistinct`（原地随机采样/蓄水池采样）；`cmd_list.zig` 的 LRANGE/LPOS 与 `cmd_set.zig` 的 SMEMBERS/SRANDMEMBER/SSCAN 迁移到这些接口并移除调用点 `readList` 快照，集合运算/`*STORE` 保留 `readSet/upsertSet` 快照；新增 2 项只读增量 API 单测（合计 78 单测），集成新增 LPOS MAXLEN、读命令 WATCH 不变性、SSCAN 超大游标与 150 成员多页 SMEMBERS/SSCAN 遍历断言）与第十二批（哈希只读路径增量分页：`api_types.zig` 新增 `HashPage`；`StoreBackend`/`GarnetApi` 新增 `hashEntriesPage`（HashMap 槽位游标分页，调用方缓冲，超容量游标钳制）、`hashRandomEntry`/`hashRandomDistinct`（原地随机采样/蓄水池采样）；`cmd_hash.zig` 的 HGETALL/HKEYS/HVALS/HSCAN 改用 `hashLen` + 栈缓冲分页、HRANDFIELD 改用随机采样 API，命令路径不再调用 `readHash`（该快照接口保留供测试/未来使用）；新增 2 项哈希分页/随机读取 API 单测（合计 80 单测），集成新增读命令 WATCH 不变性、HSCAN 超大游标、150 字段删除 130 后多页遍历、HRANDFIELD 边界、过期哈希与 WRONGTYPE 断言）与第十三批（集合运算与 `*STORE` 增量读写：`api_types.zig` 新增 `SetOpKind`/`SetOpMembers`；`StoreBackend`/`GarnetApi` 新增 `setOpMembers`（两阶段收集活集合指针后直接求交/并/差，结果成员借用源集合、外层数组由调用方释放）、`setInterCard`（原地计数并支持 LIMIT 提前停止，不分配结果列表）与 `setReplaceMembers`（已有集合增量写回：保留命中成员字节、仅删陈旧/复制缺失成员，空结果删除任意类型目标、非空覆盖清 TTL、OOM 前置失败不修改目标）；`cmd_set.zig` 删除本地快照结构，命令路径不再调用 `readSet/upsertSet`（保留为测试/未来接口）；新增 2 项单测（合计 82 单测），集成新增 150 成员大集合运算、`dest == source`、WRONGTYPE 优先、STORE WATCH/TTL、过期源集合与 SINTERCARD 边界断言）与第十四批（有序集合与 GEO 增量读写：`api_types.zig` 新增 `ZSetPage/ZSetAddStatus/ZSetAddOutcome/ZSetRemoveStatus/ZSetRemoveOutcome/ZSetOpKind/ZSetAggregate/ZSetOpResult`；`StoreBackend`/`GarnetApi` 新增 `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct/zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries/zsetOpEntries/zsetInterCard`；`cmd_zset.zig` 与 `cmd_geo.zig` 命令路径不再调用 `readZSet/upsertZSet`（保留为测试/未来接口），`ZSCAN` 改为哈希表槽位游标；新增 2 项单测（合计 84 单测），集成新增 ZSCAN 多页/游标、ZRANDMEMBER 正负 count 与 RESP2/3、ZADD 重复计数、STORE 别名/清 TTL、WATCH 不变性、过期 ZSET、200 成员大 ZSET、GEOADD 选项/WATCH、GEOSEARCHSTORE 别名缩减与空删断言）。

> 与 Garnet 全面对齐的目标架构、Zig 0.17.1 最佳实践映射、差距矩阵与分阶段路线图见 [ALIGNED_ARCHITECTURE.zh-CN.md](ALIGNED_ARCHITECTURE.zh-CN.md)（英文概览：[ALIGNED_ARCHITECTURE.md](ALIGNED_ARCHITECTURE.md)）。

## 1. 设计目标

1. **协议兼容**：任何标准 Redis 客户端应能直接连接并工作（RESP2/RESP3、内联、管道、二进制安全）。
2. **单机正确性优先**：数据操作在分片键锁下原子执行（固定锁序、逆序释放）；过期、多类型、事务和 AOF 语义可预测。
3. **显式内存所有权**：不使用 GC；所有键、值、容器元素在 `Value.deinit` / `Database.deinit` / `Client` 清理路径中有唯一所有者；请求级解析使用 Arena 并逐请求复用。
4. **Zig 0.17.1 惯用法**：入口为 `main(init: std.process.Init)`；网络使用 `std.Io.net.IpAddress.listen / Server.accept / Stream`；同步使用 `std.Io.Mutex`；随机数使用 `std.Io.random`；时间使用 `std.Io.Clock.real`；文件使用 `std.Io.Dir / File` 的 positional IO。

## 2. 模块图

| 文件 | 职责 |
| --- | --- |
| `src/main.zig` | 解析 CLI、创建 Server、打开并回放 AOF、加载 SLOWLOG/LATENCY sidecar（`loadObservabilityState`）、监听 TCP、accept 后为每个连接创建 Client 并启动线程 |
| `src/server.zig` | `Server`、`Client`、`Config`、`Aof` 定义；持有内存预算、缓冲池与各独立锁域（shard/aof/pubsub/clients/cfg/client.meta）；`Client` 内嵌 `Sender`；基于接收缓冲、增量解析器与异步发送队列的连接循环；客户端注册与销毁（有限时优雅排空发送队列）；Pub/Sub 注册表与只入队不写 socket 的发布投递；AOF 追加、解析与回放；SLOWLOG 环形缓冲与 LATENCY 事件样本（阈值/长度/`latency_tracking` 为原子变量，`observabilityEnabled` 快速路径；延迟直方图为 `[CommandId][16 stripes][21 buckets]` 原子计数数组，记录无锁 `fetchAdd`；超过延迟阈值记录 `fast-command`/`command` 事件；SLOWLOG/LATENCY 变更与裁剪写独立 sidecar，启动从 `slowlog.state`/`latency.state` 加载并容忍截断/损坏尾部；提供 `clearLatencyHistogram/latencyClear/latencyClearNames/writeLatencyHistogram`）；原子统计计数与配置读写辅助 |
| `src/commands.zig` | 命令调度管线：命令名大写化、`specs.lookup` 取得 `CommandId/Spec/CommandFlags`、arity 校验、基于枚举的认证/订阅模式限制/MULTI 排队、EXEC/WATCH、按 `KeySpec` 分片加锁与 EXEC 预锁合并（队列命令经 `lookup` 取 spec）、统计与按 `flags.write` 自动 AOF；穷尽 `moduleOf(id)` 静态路由到唯一处理器模块并传递 `CommandId`；顶层 `dispatch` 将解析出的 `CommandId` 传给 `observeCommand`（EXEC 仅按顶层命令记录一次，回放期间不记录观测数据） |
| `src/specs.zig` | 181 条命令元数据（名称、arity、flags 字符串、是否手工写 AOF、`KeySpec` 键位置与 `addKeyLocks` 锁提取、`extractKeys` 键名提取供 `COMMAND GETKEYS` 使用）；编译期把 `flags` 解析为 packed `CommandFlags`（未知 token 编译报错）、生成 `CommandId` 枚举并校验顺序/唯一性、`std.StaticStringMap(CommandId).initEnum()` O(1) 查表，`lookup/specOf/flagsOf/find` 同时服务于 `COMMAND` 自省与分片加锁 |
| `src/cmd_common.zig` | 错误消息常量、TTL 解析、排序集合收集与排序、随机与洗牌辅助函数 |
| `src/cmd_string.zig` | 字符串命令与位操作、数值增减；`switch(CommandId)` 静态分派；全部字符串命令（含 APPEND/SETRANGE/SETBIT/INCRBYFLOAT/BITCOUNT 与 Bitmap 扩展 BITOP/BITPOS/BITFIELD/BITFIELD_RO）均经 `GarnetApi`：APPEND/SETRANGE/SETBIT/INCRBYFLOAT/BITFIELD 先 `readString` 取旧值与 TTL，在独立缓冲生成新值后 `upsertString` 保留 TTL；空 SETRANGE 不改键、不创建键；BITOP 空结果删除 dest 并返回 0、非空写入清 TTL；BITPOS 支持 start/end 负索引与 BYTE/BIT；BITFIELD 先解析全部子命令（解析失败不产生部分写入）再在副本上执行，OVERFLOW WRAP/SAT/FAIL 仅作用于 INCRBY，`BITFIELD_RO` 仅允许 GET |
| `src/cmd_key.zig` | 通用键命令、过期、KEYS/SCAN、RENAME/COPY/MOVE、SELECT/FLUSH；`switch(CommandId)` 静态分派；全部经 `GarnetApi`（无直接分片 store 访问）：DEL/UNLINK/EXISTS/TOUCH/TYPE/TTL 家族/EXPIRE 家族/PERSIST/KEYS/SCAN/RANDOMKEY/DBSIZE/RENAME/RENAMENX/COPY/MOVE 使用对应 API，`FLUSHDB/FLUSHALL` 经 `flushDb/flushAll`（保留 ASYNC/SYNC 校验与全分片锁），`SELECT/COPY/MOVE` 的 DB 索引边界经 `dbCount` 校验 |
| `src/cmd_list.zig` | 列表命令；`switch(CommandId)` 静态分派；全部命令经 `GarnetApi`（无直接分片 store 访问）：`LPUSH/RPUSH/LPUSHX/RPUSHX` 经 `listPush`、`LPOP/RPOP` 经 `listPop`、`LLEN` 经 `listLen`、`LINDEX` 经 `listIndex`、`LSET` 经 `listSet`、`LREM` 经 `listRem`、`LTRIM` 经 `listTrim`、`LINSERT` 经 `listInsert`、`LMOVE/RPOPLPUSH` 经 `listMove` 原地增量执行（保留 TTL，弹空/删空删键，`LMOVE` 拥有副本由调用方释放）；`LRANGE` 经 `listRange` 借用区间视图直接编码（无拷贝），`LPOS` 经 `listPos` 原地扫描并仅返回命中索引（`ListPosOutput.deinit` 释放）；`upsertList` 保留供测试/未来整表写回 |
| `src/cmd_hash.zig` | 哈希命令、HRANDFIELD/HSCAN；`switch(CommandId)` 静态分派；`HSET/HMSET/HSETNX/HDEL/HINCRBY/HINCRBYFLOAT` 与 `HGET/HMGET/HEXISTS/HSTRLEN/HLEN` 经 `GarnetApi` 的 `hashSetFields/hashDeleteFields/hashField/hashLen` 原地/单字段执行（仅复制变化字段、保留 TTL、非空写 bump WATCH 版本、空写不变更、错误路径不写键），`HGETALL/HKEYS/HVALS/HSCAN` 经 `hashLen` + `hashEntriesPage` 栈缓冲游标分页、`HRANDFIELD` 经 `hashRandomEntry/hashRandomDistinct` 原地随机采样（正 count 钳制后蓄水池采样、负 count 流式），不再取整表快照；`readHash/upsertHash` 保留供测试/未来使用；无直接分片 store 访问 |
| `src/cmd_set.zig` | 集合命令、集合运算与 STORE 变体；`switch(CommandId)` 静态分派（`handleSetOp` 接收 `CommandId`）；全部命令经 `GarnetApi`（无直接分片 store 访问）：`SADD/SREM` 经 `setAdd/setRemove`、`SCARD` 经 `setLen`、`SISMEMBER/SMISMEMBER` 经 `setIsMember`、`SMOVE` 经 `setMove`、`SPOP` 经 `setPopRandom`（调用方 `randomSeed`，保留手动 AOF `SREM` 记录）原地增量执行（保留 TTL，删空删键）；`SMEMBERS` 先 `setLen` 后以 128 项栈缓冲循环 `setMembersPage` 编码，`SSCAN` 以 64 项栈缓冲按 `setMembersPage` 槽位游标分页并累积 MATCH 命中（COUNT 截止），`SRANDMEMBER` 无 count/负 count 流式调用 `setRandomMember`、正 count 用结果指针数组 + `setRandomDistinct`；`SINTER/SUNION/SDIFF/SINTERCARD` 与 `*STORE` 改为增量读写：`handleSetOp` 经 `setOpMembers` 在活集合上直接求交/并/差（结果成员借用源集合，外层数组由 `SetOpMembers.deinit` 释放），非 STORE 直接输出成员、STORE 经 `setReplaceMembers` 增量写回后输出结果长度（复用目标已有成员、清 TTL、空结果删除目标、`dest == source` 安全）；`handleInterCard` 经 `setInterCard` 原地计数并支持 `LIMIT` 提前停止；不再调用 `readSet/upsertSet`（保留为测试/未来接口） |
| `src/cmd_zset.zig` | 有序集合命令：范围/字典/分值查询、ZUNIONSTORE/ZINTERSTORE，以及 `ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP` 7 条组合/弹出命令（支持 WEIGHTS/AGGREGATE/WITHSCORES/LIMIT/COUNT、BYSCORE/BYLEX/REV、空结果删除目标、TTL 保留/清除与 `dest == source` 增量写回安全；含范围/字典边界与排序辅助单测）；`switch(CommandId)` 静态分派；全部 32 条命令均经增量 API（无直接分片 store 访问）：ZADD/ZINCRBY 经 `zsetLen/zsetScore/zsetAddEntries`、ZREM 与范围删除经 `zsetRemoveMembers`、ZPOPMIN/ZPOPMAX/ZMPOP 经 `zsetPopMinMax`、组合运算经 `zsetOpEntries/zsetInterCard`、`*STORE` 经 `zsetReplaceEntries`、点查/范围/排名/随机经 `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct`（范围/排名收集借用条目在内存排序，`ZSCAN` 使用哈希表槽位游标）；无变化不 bump 并保留原 TTL；`readZSet/upsertZSet` 保留为测试/未来快照接口，命令路径不再调用 |
| `src/cmd_hll.zig` | HyperLogLog：`PFADD/PFCOUNT/PFMERGE`；`switch(CommandId)` 静态分派；存储为 Redis 风格字符串值（`HYLL` 头 16 字节 + 16384×6-bit dense 寄存器区，总长 12,304 字节；MurmurHash64A seed `0xadc83b19`、低 14 位索引 + 高 50 位前导零 rank、alpha_m + 小基数线性计数）；全部经 `GarnetApi`（readString/upsertString），语义与 Redis 对齐（PFADD 修改保留 TTL；PFMERGE 保留 dest 已有 TTL、新建无 TTL，并严格校验 dest/source，非 HLL 字符串与 WRONGTYPE 报错） |
| `src/cmd_geo.zig` | GEO：`GEOADD/GEODIST/GEOHASH/GEOPOS/GEOSEARCH/GEOSEARCHSTORE/GEORADIUS(_RO)/GEORADIUSBYMEMBER(_RO)`；`switch(CommandId)` 静态分派；与 zset 共享表示（分值 = 26 bit×2 交错的 52-bit geohash，与 Redis 分数一致），全部命令经 `GarnetApi` 增量接口读写（无分片 store 直接访问，不再使用 `readZSet/upsertZSet` 快照）：GEOADD 以 `zsetLen` 判类型、先校验全部坐标，并用 `pending` 跟踪同命令前序三元组，再经 `zsetAddEntries` 原地增改（保留原 TTL、无变化不 bump）；GEODIST/GEOHASH/GEOPOS 经 `zsetScore/zsetLen` 点查；GEOSEARCH/GEORADIUS 查询经 `zsetEntriesPage` 收集借用条目；GEOSEARCHSTORE/GEORADIUS STORE 经 `zsetReplaceEntries` 覆盖任意类型并清 TTL，空结果删除目标，`dest == source` 安全；haversine（半径 6,372,797.560856 m）、单位 m/km/ft/mi、11 字符 geohash 输出、FROMMEMBER/FROMLONLAT + BYRADIUS/BYBOX + ASC/DESC + COUNT [ANY] + WITHCOORD/WITHDIST/WITHHASH + STORE/STOREDIST（`_RO` 禁止 STORE，STORE 与 WITH* 冲突报错）；派生纯函数带 6 项单测 |
| `src/cmd_pubsub.zig` | SUBSCRIBE/UNSUBSCRIBE/PSUBSCRIBE/PUNSUBSCRIBE/PUBLISH/PUBSUB；`switch(CommandId)` 静态分派 |
| `src/cmd_server.zig` | PING/ECHO/QUIT、AUTH/HELLO/RESET、CLIENT、CONFIG（多 pattern GET，支持 `slowlog-log-slower-than/slowlog-max-len/latency-monitor-threshold/latency-tracking` 运行时参数；`RESETSTAT` 清零统计计数与延迟直方图）、INFO（Keyspace 经 `dbCount/dbStats`）、COMMAND（含 `COMMAND GETKEYS`，按 `Spec.extractKeys` 返回键名）、TIME、SAVE、MEMORY USAGE/OBJECT（经 `keyInfo`/`memory_bytes`）、SLOWLOG（GET/LEN/RESET/HELP，RESET 经 `slowlogClear` 持久化）、LATENCY（HISTOGRAM/LATEST/HISTORY/RESET/HELP，RESET 经 `latencyClear/latencyClearNames` 持久化）等；`switch(CommandId)` 静态分派；无直接分片 store 访问 |
| `src/observability.zig` | Redis 7 风格 21 桶微秒延迟直方图（桶上界表、`bucketIndexFor`、`cumulativeCounts`、`nonEmptyBucketCount`、16 条带、`latency_samples_max=160`）与 SLOWLOG/LATENCY sidecar 二进制编解码（`ZNSLOW01`/`ZNLAT001`，小端长度前缀，逐字节截断/损坏恢复），含纯逻辑单测 |
| `src/resp.zig` | RESP2/RESP3 回复编码器 `Out` 与命令编码 `encodeCommand`（请求解析已迁至 `protocol/request.zig`） |
| `src/common/memory_budget.zig` | 无锁原子内存预算记账（已用/峰值/可选上限）；供网络缓冲、后续 AOF/对象堆共用 |
| `src/common/buffer_pool.zig` | 2 的幂大小类（256 B–1 MiB）缓冲区池，每类独立 `std.Io.Mutex` 空闲链与缓存上限；大块直通分配；预算记账 |
| `src/protocol/request.zig` | 增量零拷贝 RESP 解析器：multibulk 参数指向输入缓冲，inline 分词进 Arena；返回 `need_more(NeedMore{hint,consumed})`/`command`/`protocol_error` |
| `src/net/recv_buffer.zig` | 每连接池化接收缓冲：保留数据增长（单步 ≤8×、受 `max_frame_len` 限制）、compaction、空闲收缩回初始大小 |
| `src/net/sender.zig` | 每连接有界异步发送队列 `Sender`：`Mutex/Condition` 保护的块队列（队列字节与写者在途字节分开记账）、写者线程按序写 socket 且队列空时 flush、`MemoryBudget` 记账、硬上限/软上限（入队检查 + 懒启动看门狗线程）/分配失败触发 abort + `stream.shutdown(.both)` + `slow_client_disconnects`、`drain/abort` 关闭与 join |
| `src/sync/striped_lock.zig` | 跨 DB 共享的 64 分片锁数组 `ShardLocks` 与位图守卫 `ShardGuard`（按分片号升序加锁、降序释放、支持单键/多键/全分片）；`shardForKey` 使用 Wyhash 与存储分片一致 |
| `src/api/api_types.zig` | `Status`（含 `overflow`/`already_exists`）、`ApiError`、`ValueType`、`StringOutput`（借用生命周期说明）、`StringUpsert`（含 `overwrite`）、`KeyInfo`、`KeysOutput`（借用键数组，外层 slice 由调用方 allocator 释放）、`ZSetEntry`、`ZSetOutput`（拥有成员副本，`deinit` 释放）、`ZSetUpsert`（含 `overwrite`，空 entries 表示删除目标）、`ListOutput`/`SetOutput`（拥有元素副本，`deinit` 释放）、`ListUpsert`/`SetUpsert`（含 `overwrite`，空 items/members 表示删除目标）、`HashEntry`/`HashOutput`（拥有 field/value 副本，按字段字典序，`deinit` 释放）/`HashUpsert`（空 entries 删除任意类型目标）、`HashSetOutcome`/`HashDeleteOutcome`（原地写/删结果与计数）、`ListPushOutcome`/`ListSetStatus`/`ListRemOutcome`/`ListInsertOutcome`/`ListMoveStatus`（列表增量写结果与状态）、`ListRangeView`（借用区间视图）、`ListPosQuery`/`ListPosOutput`（LPOS 查询参数与拥有索引结果）、`SetAddOutcome`/`SetRemoveOutcome`/`SetMoveStatus`（集合增量写结果与状态）、`SetMembersPage`（调用方缓冲的借用成员页与 next_cursor）、`DbStats`；`KeyInfo.memory_bytes` 为 MEMORY USAGE 提供确定性估算 |
| `src/api/garnet_api.zig` | 编译期泛型 `GarnetApi(Backend)` 统一接口与默认实现 `Default = GarnetApi(StoreBackend)`；方法含 `readString/exists/valueType/keyInfo/upsertString/delete/incrementInt/setExpireAt/watchVersion/listKeys/liveCount/dbCount/flushDb/flushAll/dbStats/renameKey/copyKey/moveKey/readZSet/upsertZSet/readList/upsertList/readSet/upsertSet/readHash/upsertHash/hashField/hashLen/hashEntriesPage/hashRandomEntry/hashRandomDistinct/hashSetFields/hashDeleteFields/listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove/setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom/listRange/listPos/setMembersPage/setRandomMember/setRandomDistinct/setOpMembers/setInterCard/setReplaceMembers/zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct/zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries/zsetOpEntries/zsetInterCard`；含字符串生命周期、错误类型、过期、版本、`keyInfo`/`overwrite`/溢出、键枚举过滤排序与过期跳过、重命名/复制/移动 TTL/版本/冲突/复合类型深拷贝、zset 与 list/set 快照生命周期（排序、覆盖任意类型、空写入删除、TTL/过期/版本）、hash 快照与原地写/单字段查询/重复字段计数/非空写 bump/TTL 保留/类型错误/键删除、`hashEntriesPage` 分页游标/空缓冲/超容量钳制与 `hashRandomEntry/hashRandomDistinct` 采样去重/边界/TTL 不 bump、list/set 增量写状态/边界/重复成员/越界/旋转/随机弹出/TTL/版本（含 TTL 与版本保留单测 2 项）、`listRange/listPos` 借用区间与 LPOS 参数/越界/rank 极值、`setMembersPage` 分页游标/空缓冲/超容量钳制与 `setRandomMember/setRandomDistinct` 采样去重/边界、`setOpMembers/setInterCard/setReplaceMembers` 集合运算增量读取（交/并/差、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）与增量写回（保留成员字节复用、重复输入去重、dest==source 别名、覆盖任意类型/TTL 清除/空删/缺失创建/过期目标、FailingAllocator OOM 原子性）、`zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct` 只读增量（点查/分页游标/空缓冲/超容量钳制/随机采样去重/大集合、WRONGTYPE、只读不 bump WATCH 版本、借用指针有效、同分片过期两阶段安全）、`zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries` 增量写（创建/更新/去重计数/不变不 bump/类型错误、删除各状态、弹出顺序/TTL/删空、STORE 复用成员字节/TTL 清除/空删任意类型/dest==source/过期重建、FailingAllocator OOM 原子性）、`zsetOpEntries/zsetInterCard` 集合运算增量读取（交/并/差、WEIGHTS/AGGREGATE、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）、`dbCount/flushDb/flushAll/dbStats` 与 `keyInfo.memory_bytes`、并发计数单测（另含 `cmd_string.zig` 2 项、`cmd_hll.zig` 5 项、`cmd_geo.zig` 6 项与 `cmd_zset.zig` 1 项纯函数单测） |
| `src/storage/session/storage_session.zig` | `StorageSession{store, db_index, now_ms}`：DB 选择、显式 DB 访问、时间戳与 DB 索引校验 |
| `src/storage/session/store_backend.zig` | `StoreBackend`：在分片内存 store 上实现 `readString/exists/valueType/keyInfo/upsertString/delete/incrementInt/setExpireAt/watchVersion/listKeys/liveCount/renameKey/copyKey/moveKey/readZSet/upsertZSet/readList/upsertList/readSet/upsertSet/listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove/setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom/listRange/listPos/setMembersPage/setRandomMember/setRandomDistinct/setOpMembers/setInterCard/setReplaceMembers/zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct/zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries/zsetOpEntries/zsetInterCard/hashEntriesPage/hashRandomEntry/hashRandomDistinct`（调用方持分片锁）；`upsertString` 支持 `overwrite` 覆盖非字符串，`incrementInt` 用 `util.parseInt` 并对齐 `invalid_value`/`overflow`；`listKeys` 跳过过期键并按 glob/类型过滤排序后返回借用键切片；`copyKey` 先深拷贝源值再查目标避免 rehash 悬垂并保留 TTL/只 bump 目标版本；`renameKey` 同键不 bump 版本；`moveKey` 跨 DB 移动并 bump 两端版本；`readZSet/upsertZSet` 保留为测试/未来快照接口（`readZSet` 克隆并按成员排序、`deinit` 释放；`upsertZSet` 空 entries 删除目标、支持 `overwrite` 覆盖非 zset、复制成员并 bump 版本/设置 TTL），命令路径不再调用；`zsetLen/zsetScore` 提供 O(1) 计数与分值点查；`zsetEntriesPage` 使用 `StringHashMap` 迭代器槽位游标与调用方 `ZSetEntry` 缓冲分页（超容量钳制为空页 + next 0，O(page) 内存）；`zsetRandomEntry` 按 seed 选定迭代下标借用成员/分值，`zsetRandomDistinct` 蓄水池采样写入结果缓冲；`zsetAddEntries` 原地增改（预复制缺失成员并 `ensureTotalCapacity` 后无失败提交：仅更新变化分值、`getOrPutAssumeCapacity` 加拷贝、按顺序返回 `ZSetAddOutcome{status, added, changed}`、无变化不 bump、保留已有成员字节与 TTL、新键无 TTL、OOM 前置失败不改目标）；`zsetRemoveMembers` 原地删除并释放成员（无匹配 `.unchanged` 不 bump、剩余保留 TTL、删空 `db.remove` 并 bump 返回 `.deleted`、缺失/类型错误返回 `.not_found`/`.wrong_type`）；`zsetPopMinMax` 收集借用条目按 `(score, member)` 排序后 `fetchRemove` 转移成员所有权到调用方 `ZSetOutput`（min 升序/max 降序、保留剩余 TTL、弹空删键、count==0 不变、OOM 前置失败）；`zsetReplaceEntries` STORE 增量写回（空输入删除任意类型目标并 bump/`.not_found`；已有 zset 保留命中成员字节、更新分值、删陈旧、复制缺失、`ensureTotalCapacity` 后无失败提交、清 TTL、bump、`.updated`；非 zset 或缺失新建 map + `putEntry` 清 TTL；`dest == source` 安全；OOM 前置失败不改目标）；`zsetOpEntries` 经 `collectZSetPointers` 两阶段校验类型与惰性过期删除后收集活 zset 指针（避免同分片过期删除悬垂；wrong_type 优先于 missing），diff 遍历首 zset、union 临时 map 聚合、inter 选最小 driver，权重按源索引并支持 sum/min/max，结果成员借用源集合、外层数组由调用方释放、按 `(score, member)` 排序、只读不 bump；`zsetInterCard` 同法收集后选最小 driver 计数，`limit>0` 提前停止，只读不 bump；`readList/readSet` 克隆元素并分别按原序/成员字典序返回（`deinit` 释放），`upsertList/upsertSet` 空集合删除任意类型目标并忽略 `overwrite`、非空 `overwrite=false` 拒绝非目标类型而 `true` 覆盖任意类型，写入复制字节、设置/保留 TTL 并 bump 版本；`readHash` 克隆并按字段排序（`deinit` 释放），`upsertHash` 空 entries 删除任意类型目标并忽略 `overwrite`、非空 `overwrite=false` 拒绝非哈希、`true` 覆盖任意类型；`hashField` 借用单字段值与类型状态，`hashLen` 返回字段数；`hashEntriesPage` 使用 `StringHashMap` 迭代器槽位游标与调用方 `HashEntry` 缓冲逐页返回借用字段/值对（游标超容量钳制为空页 + next 0，O(page) 内存）；`hashRandomEntry` 按 seed 选定迭代下标借用字段/值对，`hashRandomDistinct` 蓄水池采样写入结果缓冲；`hashSetFields` 在分片锁内原地增删改字段（只复制变化字段、分配失败不悬垂、重复字段顺序应用、保留 TTL、非空写 bump 版本、空写不变更、空结果不建键、返回 `HashSetOutcome{status, added}`），`hashDeleteFields` 原地删除并释放字段/值、删空即删键并 bump（`HashDeleteOutcome{status, removed}`，重复字段只计一次）；`listLen/listIndex` O(1) 返回列表长度/索引（越界 `.found` + null），`listPush`（LPUSH 反序前插、仅创建/更新/不变时 bump）、`listPop`（弹出顺序拥有副本、count==0 不变、弹空删键）、`listSet`（无条件 bump 对齐 Redis LSET）、`listRem`（原地压缩、count<0 用 i128 防溢出、无匹配不 bump、删空删键）、`listTrim`（整段范围也 bump、空范围删键）、`listInsert`（pivot 缺失不改）、`listMove`（同键同侧/单元素 `.no_op` 不 bump、跨键先校验目标类型并在缺目标建键后重取源、`.moved/.no_op` 返回拥有副本）、`setLen/setIsMember` O(1) 查询、`setAdd`（两阶段去重+预留容量后提交、全重复不 bump）、`setRemove`（无匹配不 bump、删空删键）、`setMove`（src==dst 存在 `.no_op`、目标已含成员时仅删源并仅 bump 源、OOM 前不改源）、`setPopRandom`（调用方 seed 的 SplitMix64 洗牌、count>=n 删键、count==0 不变）原地保 TTL 并按 Redis 语义 bump；`listRange` 返回 `normalizeRange` 后的借用切片（越界为空）；`listPos` 线性扫描并按 RANK/COUNT/MAXLEN 收集命中索引（i128 处理负 rank，不复制元素）；`setMembersPage` 使用 `StringHashMap` 迭代器槽位游标与调用方缓冲逐页返回借用成员（游标超容量钳制为空页 + next 0，O(page) 内存）；`setRandomMember` 按 seed 选定迭代下标借用返回，`setRandomDistinct` 蓄水池采样写入结果指针缓冲；`setOpMembers` 两阶段调用 `getEntry`（先全量校验类型并触发惰性过期删除，再收集 set 指针，避免同分片过期删除导致外层 map 变动悬垂）计算交/并/差，missing 视为空集、任一非集合返回 `.wrong_type`（即使前面 missing），成员借用源集合、外层数组由调用方 allocator 分配并 `deinit` 释放；`setInterCard` 同法收集后选最小集合为 driver 计数，`limit>0` 达限提前停止、`limit==0` 不限，不分配结果列表；`setReplaceMembers` 空输入删除任意类型目标并返回 `.deleted`/`.not_found`，已有 set 增量写回（`wanted` 借用去重、收集陈旧成员、预复制缺失成员、`ensureTotalCapacity` 预留容量后无失败提交：删陈旧释放、`getOrPutAssumeCapacity` 加拷贝、清 TTL、bump、`.updated`；OOM 前不改动目标），非 set 或缺失则新建 map + `putEntry`（清 TTL、bump、`.updated`/`.created`）；`readSet/upsertSet` 保留为测试/未来快照接口（命令路径不再调用）；`dbCount/flushDb/flushAll/dbStats` 服务库边界/清库/INFO keyspace；`keyInfo` 填充各类型近似 `memory_bytes` |
| `src/store.zig` | `Store`、`Database`（64 个 `Shard`）、`Shard`、`Entry`、`Value`（string/list/set/hash/zset）、`ZSet`、`takeEntry/entryPtr/liveStats`、版本号与集合操作辅助 |
| `src/util.zig` | glob 匹配、整数/浮点解析、浮点格式化、范围归一化、inline 分词 |
| `src/tests.zig` | 单元测试聚合入口 |

## 3. 请求生命周期

```
Client thread:
  recv = RecvBuffer.init(&server.buffer_pool, 64 KiB, max_frame_len)
  loop:
    while recv.len() > 0:
      arena.reset(.retain_capacity)
      parsed = request.parse(arena, recv.data())       // 零拷贝：multibulk 参数指向 recv.buf
      switch parsed:
        need_more(nm)   -> 若 nm.consumed > 0 则 recv.consume(nm.consumed); break
        protocol_error  -> 回复 -ERR Protocol error 并关闭
        command         -> recv.consume(consumed)
          out.clear(); out.proto = client.proto
          commands.dispatch(server, client, args, &out)
            // 内部按 spec.addKeyLocks 收集分片并 guard.lock()
            // EXEC 预锁 WATCH 键 + 队列命令键并集，嵌套不再加锁
          client.sender.enqueue(out.bytes())           // 复制入队并唤醒写者线程，不写 socket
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

关键点：

- **读阶段不持锁**：socket 阻塞读取发生在所有锁之外；接收缓冲来自 `BufferPool`（初始 64 KiB），仅在写满时按已收字节倍增（单步不超过 8 倍且不超过 `max_frame_len` = 1 GiB），不在仅收到声明长度的头部时预分配整帧；处理完大请求且缓冲排空后收缩回初始大小。
- **参数生命周期**：multibulk 参数切片指向接收缓冲，仅在本次 `dispatch` 调用期间有效；跨命令保留状态（MULTI 队列、WATCH 键、订阅名、CLIENT 名称等）由所有者复制；inline 分词从请求级 Arena 分配。
- **按命令键加锁**：`specs.Spec.key` 描述每类命令的键位置（`range` / `numkeys` / `all_shards` / `none`）；`ShardGuard` 以位图收集分片号并按升序加锁、降序释放，多键命令与不同参数顺序不会死锁。仅锁真正是键的参数（如 `MSET` 隔位取键、`ZUNIONSTORE` 按 `numkeys` 截断、`SINTERCARD` 无目标键），值为非键参数时不会造成锁热点。
- **写回复在分片锁外且不直接写 socket**：命令层只把 RESP 字节追加到内存缓冲区，释放分片锁后调用 `client.sender.enqueue` 复制入队并唤醒写者线程；写者线程按序批量写 socket 并在队列清空时 flush。任何锁内都不执行跨阻塞写，慢客户端不会阻塞持有分片锁的其它命令。
- **Pub/Sub 只编码入队**：`PUBLISH` 在 `pubsub_mu` 内遍历目标，按目标 `proto`（短暂获取目标 `meta_mu`）把消息编码到复用的 `Out`，再调用 `target.sender.enqueue`；队列满/超时直接走 Sender 慢客户端断开路径（丢弃队列、`shutdown(.both)`、计数），不会在锁内写 socket。`pubsub_mu` 在入队期间保持，确保订阅者指针在清理完成前不会被释放（UAF）；写者线程独立于该锁。锁序统一为 `shard_locks → {aof_mu, pubsub_mu, clients_mu, cfg_mu, client.meta_mu}`、`clients_mu → pubsub_mu → client.meta_mu`、`pubsub_mu → client.meta_mu`，`Sender.mu` 为不跨越其它锁的叶子锁，无环。
- **错误隔离**：`dispatch` 捕获处理函数返回的内部错误（如 OOM），回滚本次追加的部分回复并返回 `-ERR internal error: ...`，连接保持可用。

## 4. 命令管线（commands.zig）

1. 命令名：不超过 64 字节时复制为大写到栈缓冲，查 `specs.find`；未知命令在 MULTI 中会把 `multi_error` 置位。
2. arity 校验：表中正数表示精确参数个数（含命令名），负数表示最少个数。
3. 认证：`requirepass` 存在且客户端未认证时，除 `AUTH/HELLO/QUIT/RESET` 外返回 `NOAUTH`。
4. 订阅模式：RESP2 客户端处于订阅状态时，只允许订阅族命令 + `PING/QUIT/RESET`；RESP3 客户端不受限制。
5. 事务排队：`in_multi && !from_exec` 且命令不在 `MULTI/EXEC/DISCARD/WATCH/RESET/QUIT` 时，在 `client.meta_mu` 下把参数深拷贝入队、更新 `last_cmd` 并返回 `+QUEUED`。
6. 事务控制命令单独处理：
   - `MULTI`：嵌套报错；状态变更在 `client.meta_mu` 下完成。
   - `DISCARD`：在 `client.meta_mu` 下清空队列与 WATCH。
   - `EXEC`：有排队错误 → `EXECABORT`；否则构造 `ShardGuard`，加入所有 WATCH 键与队列命令由 `KeySpec` 提取的键（任一 `.all_shards` 则全部分片），先一次性加锁；随后通过 `GarnetApi.watchVersion` 校验 WATCH 版本（不匹配 → 空数组并计数）；否则在 `client.meta_mu` 下取走队列，先写数组头，再以 `from_exec=true` 且传入同一 guard 递归执行每条命令（嵌套命令不重复加锁）并汇入同一回复缓冲。
   - `WATCH`：按 `KeySpec` 加锁键后通过 `GarnetApi.watchVersion` 记录当前 DB 和键版本，并在 `client.meta_mu` 下追加到 watched；`UNWATCH` 在元数据锁下清空。
7. 普通命令：按 `spec.addKeyLocks` 收集分片并加锁（若是 EXEC 嵌套则复用外层 guard）；`dispatchHandlers` 通过穷尽 `moduleOf(id)`（编译期要求每个 `CommandId` 恰好命中一个模块，事务控制命令不进入）直接调用归属模块的 `dispatch(srv, cl, id, args, out)`，各模块内部再以 `switch(CommandId)` 静态分派；返回 `true` 表示已处理；随后在 `client.meta_mu` 下更新 `last_cmd` 并原子递增 `commands_processed`。
8. 统计与 AOF：回复首字节不是 `-`（即未返回错误）时，若 `flags.write` 为真且非 `manual_aof`，在仍持有相关分片锁时调用 `server.aofLog(client.db, args)`（内部用 `aof_mu` 串行化 offset 与文件写入）。

### 手工 AOF 命令

相对时间命令与随机命令必须写规范化记录：

- `SET` 带 `EX/PX/EXAT/PXAT`：写 `SET key value`，再写 `PEXPIREAT key abs_ms`；无过期则写原命令。
- `SETEX/PSETEX`：同上。
- `GETEX`：只有带过期/PERSIST 选项时才写 `PEXPIREAT/PERSIST`。
- `EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT`：写 `PEXPIREAT key abs_ms`（即使条件是 `NX` 等，执行成功后的最终状态一致）。
- `SPOP`：把实际弹出的成员记录为 `SREM key member...`。

`aofLog` 会跟踪 `Aof.last_db`，跨 DB 时自动前置 `SELECT db` 记录。AOF 写入失败时关闭文件并禁用 AOF，避免继续在损坏日志上追加。同一键的多条记录（如 `SET` + `PEXPIREAT`）在分片锁内保持顺序；不同键的记录可能交错，但互相独立、语义等价。

## 5. 存储模型与所有权

```
Server
 └── Store
      └── dbs: []Database                  // 默认 16 个
           └── shards: []Shard             // 固定 64 个，索引 = Wyhash(key) & 63
                ├── entries: StringHashMap(Entry)   // key 由 map 拥有（dupe）
                │    └── Entry { value: Value, expire_at: ?i64 }
                │         └── Value = string | list | set | hash | zset
                ├── versions: StringHashMap(u64)    // WATCH 版本号
                └── version_seq: u64
```

- `Value.string: []u8` —— 独占字节切片。
- `Value.list: ArrayList([]u8)` —— 非托管列表，元素独占；左/右插入、弹出、删除均正确释放。
- `Value.set: StringHashMap(void)` —— 键独占，`fetchRemove` 后释放键。
- `Value.hash: StringHashMap([]u8)` —— 字段名与值均独占。
- `Value.zset: ZSet { scores: StringHashMap(f64) }` —— 成员名独占；范围查询通过 `collectSorted` 临时收集 `{member, score}` 并按 `(score, member)` 排序。
- **分片路由**：所有 `Database` 操作按 `striped.shardForKey(key)` 路由到对应 `Shard`；`getEntry/remove/takeEntry/putEntry/entryPtr/bumpVersion/watchVersion` 均只触碰该键所属分片。`liveCount/liveStats/clear` 以及 `KEYS/SCAN/RANDOMKEY` 遍历全部分片（由 `.all_shards` 锁保护）。同一键在所有逻辑 DB 中映射到同一分片索引，跨 DB 命令（`MOVE/COPY`）由同一分片锁保护。
- **所有权迁移**：`takeEntry(key)` 从分片 map 取出并返回拥有所有权的 `Entry`（释放旧 key 副本），由 `StoreBackend.renameKey/moveKey` 经 `GarnetApi` 调用以移动值；`putEntry` 接管所有权或重新复制 key。`errdefer moved.deinit` 保证 `putEntry` 失败时不泄漏。
- **过期**：`Database.getEntry(key, now)` 在访问时发现 `expire_at <= now` 即删除该键并递增版本号；`liveCount / KEYS / SCAN / RANDOMKEY / INFO Keyspace` 遍历时跳过已过期项。
- **集合类型为空时删除键**：`maybeDeleteEmpty*` 在列表/集合/哈希/有序集合变空后删除 key 并递增版本号，与 Redis 行为一致。
- **版本号**：`bumpVersion` 递增 `version_seq` 并写入 `versions[key]`；删除键后版本条目保留，因此「观察到不存在 → 先创建后删除」仍会与 WATCH 记录的快照不匹配。

## 6. 并发模型

- **每连接读写各一线程 + 懒看门狗**：accept 后 `addClient` 创建 `Client` 与 `Sender` 并启动其写者线程，`main` 再 `std.Thread.spawn(.{}, Server.clientThread, .{client})` 后 `detach()`；Sender 仅在首次越过软上限时懒启动看门狗线程（等待条件变量/带超时），关闭时 join。连接结束时 `cleanupClient` 先在 `pubsub_mu` 下移除全部订阅，再在 `clients_mu` 下从注册表摘除（此后其它线程不再可达该客户端），随后 `sender.stop(.drain)`（默认最多等待 1000 ms 冲刷队列，超时转 abort + `shutdown(.both)`）并 `sender.deinit()`，最后释放私有状态、关闭 socket。
- **分片键锁（主存储锁域）**：`Server.shard_locks: ShardLocks`（64 个 `std.Io.Mutex`，全局跨 DB 共享）保护所有 `Shard`。单键命令只拿 1 把；多键命令按 `KeySpec` 收集后以 `ShardGuard` 升序加锁、降序释放；`EXEC` 一次性预锁 WATCH 键与队列命令键的并集，嵌套执行不再加锁。`INCR` 等读改写命令在对应分片锁内原子完成，无需全局锁。
- **其它独立锁域（固定锁序）**：
  - `aof_mu`：串行化 AOF `offset/last_db` 与 positional 写入；在分片锁内获取。
  - `pubsub_mu`：保护频道/模式映射与每客户端订阅列表；`PUBLISH` 在整个投递期间保持该锁，防止客户端在入队期间被销毁（UAF）；读目标协议版本时短暂获取 `client.meta_mu`，目标 `Sender.enqueue` 只做内存入队/唤醒（溢出时 `shutdown(.both)` 为非阻塞系统调用），不执行阻塞 socket 写。
  - `clients_mu`：保护客户端注册表与 `next_client_id`；`CLIENT LIST` 在整个遍历期间持有，并在每个客户端上按 `pubsub_mu`（读订阅计数）→ `client.meta_mu`（格式化字段）顺序短暂取锁。
  - `cfg_mu`：保护 `requirepass` 的读取、比较与 `CONFIG SET` 替换；AUTH/HELLO/RESET/CONFIG GET 走加锁辅助函数。
  - `client.meta_mu`：保护可被其它线程读取的客户端元数据（`proto/db/name/authed/in_multi/multi_queue/last_cmd`）；只在短临界区持有，绝不跨越 pub/sub 调用或存储访问。
  - 锁序：`shard_locks → {aof_mu, pubsub_mu, clients_mu, cfg_mu, client.meta_mu}`；`clients_mu → pubsub_mu → client.meta_mu`；`pubsub_mu → client.meta_mu`。
- **原子统计与时间戳**：`connections_received/commands_processed/keyspace_hits/keyspace_misses/expired_keys/network_input_bytes/network_output_bytes/slow_client_disconnects`（`std.atomic.Value(u64)`）与 `lastsave_ms`（`std.atomic.Value(i64)`）用 `.fetchAdd/.store/.load(.monotonic)` 访问；`CONFIG RESETSTAT` 原子归零。
- **客户端有界异步发送队列（`Sender`）**：每个连接拥有独立队列与写者线程（取代旧的 `Client.out_mu` + 同步 `sendRaw`）。`enqueue` 在 `Sender.mu` 内检查硬上限与软上限（累计 `queued_bytes + inflight_bytes`）、把字节分配到独立块并记账到 `Server.memory_budget`，然后 `Condition.broadcast` 唤醒写者；写者先摘除队头块（把字节计入 `inflight_bytes`，因此 abort/overflow 丢弃剩余队列时不会释放正在写的块），释放锁后 `writeAll`，队列空时 `flush`，成功后累计 `network_output_bytes` 并释放块。硬上限超限、软上限持续超过 `soft_limit_seconds`（入队路径与懒启动看门狗都会检查，无新数据时也能触发）、预算/分配失败都会置 `aborted`、丢弃队列、在锁外 `stream.shutdown(.both)` 以唤醒阻塞中的读/写线程；仅硬/软上限溢出计数 `slow_client_disconnects`。`stop(.drain)` 设置 `draining` 并有限时等待 `writer_done`，超时转 abort；`stop(.abort)` 立即丢弃队列并 shutdown 后 join。写者与看门狗都在 `cleanupClient` 中 join，随后才关闭 socket 与释放 `Client`。
- **分配器与内存预算**：主进程使用 `std.process.Init.gpa`（线程安全、Debug 下带泄漏检查）；`Server` 持有 `memory_budget`（原子记账，上限 0 表示不限）与 `buffer_pool`（小缓冲按 2 的幂大小类缓存并保持预算记账，大块由预算记账后直通分配器、释放即归还）；每个连接线程使用独立 `ArenaAllocator` 处理请求临时参数，`.retain_capacity` 复用。
- **GarnetApi / StorageSession 适配**：`StorageSession` 绑定存储指针、逻辑 DB 与命令时间戳；`StoreBackend` 在其上实现读/写/删/类型/键信息/整数增减/过期/版本操作，要求调用方已持对应分片锁；`GarnetApi(Backend)` 为编译期泛型门面，默认 `GarnetApi(StoreBackend)`。`WATCH/EXEC` 版本校验、`TYPE/EXISTS/TOUCH/DEL/UNLINK`、TTL/过期时间/PERSIST/EXPIRE 家族、全部字符串命令（含 `APPEND/SETRANGE/SETBIT/INCRBYFLOAT/BITCOUNT`）与 `KEYS/SCAN/RANDOMKEY/DBSIZE/RENAME/RENAMENX/COPY/MOVE` 已使用该接口；`StringUpsert.overwrite` 支持 SET 家族覆盖非字符串，`KeyInfo`/`keyInfo` 提供任意键类型与过期时间，`incrementInt` 区分非法值与溢出，`listKeys` 返回借用键切片（持全分片锁期间有效，外层数组由调用方释放），`renameKey/copyKey/moveKey` 保留 TTL 与既有版本 bump 语义；`readZSet/upsertZSet` 保留为有序集合快照（调用方释放 `ZSetOutput`）与替换（`overwrite`/空删除/TTL）接口供测试/未来使用，命令路径不再调用；有序集合与 GEO 全部命令改经增量接口：`zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct` 读取、`zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries` 原地写、`zsetOpEntries/zsetInterCard` 在活 zset 上求交/并/差与计数（结果成员借用源集合、仅外层数组分配，`ZSCAN` 使用哈希表槽位游标）；`readList/upsertList` 保留同构拥有快照供测试/未来使用，`readSet/upsertSet` 保留同构快照与写回语义（空集合删除任意类型并忽略 `overwrite`、非空 `overwrite=false` 拒绝非目标类型、`true` 覆盖任意类型、TTL 保留/清除、bump 版本）供测试/未来使用（命令路径不再调用）；集合运算 `SINTER/SUNION/SDIFF` 与 `SINTERCARD` 分别走 `setOpMembers`/`setInterCard` 在活集合上计算，`*STORE` 走 `setReplaceMembers` 增量写回（复用目标已有成员、清 TTL、空结果删除目标）；`cmd_list.zig`/`cmd_set.zig` 的写路径与 O(1) 查询走 `listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setAdd/setRemove/setMove/setPopRandom` 增量接口，`LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN` 走 `listRange/listPos/setMembersPage/setRandomMember/setRandomDistinct` 增量读取接口（无整表快照拷贝）；`cmd_hash.zig` 的 `HGETALL/HKEYS/HVALS/HSCAN` 走 `hashLen/hashEntriesPage` 分页、`HRANDFIELD` 走 `hashRandomEntry/hashRandomDistinct` 随机采样（无整表快照拷贝，`readHash/upsertHash` 保留供测试/未来使用）；全部命令处理器均不再直接访问分片 store；Pub/Sub 不走存储 API（使用独立频道/模式注册表与发送队列）。
- **当前限制**：分片锁数量固定为 64（不同键可能哈希到同一分片而共享锁）；发送队列每连接一个写者线程且块为按回复复制（尚未做输出块零拷贝复用/池化）；默认硬上限 64 MiB 小于协议单值上限 512 MiB，单条回复编码后超过硬上限会按溢出断开，需要更大回复时应调高 `--client-output-buffer-limit-hard`；`CommandId/CommandFlags` 查表、全部处理器模块的 `switch(CommandId)` 静态分派（`moduleOf` 穷尽路由）与全部命令处理器的 `GarnetApi` 迁移已落地；剩余限制是输出块复用、有序集合仍为哈希表+查询时排序（待换跳表；`readZSet/upsertZSet` 与 `readSet/upsertSet` 保留为测试/未来接口，命令路径不再调用）、延迟直方图为内存态、AOF 重写/快照等。

## 7. RESP 协议实现（resp.zig）

- **请求解析（`protocol/request.zig`）**：增量解析器接受 multibulk（`*N` + N 个 `$len` 块）与 inline 命令。采用两遍扫描：先完成全部校验并计算帧边界（不分配），完整后才分配参数指针数组；multibulk 参数切片直接指向接收缓冲（零拷贝），inline 使用 `util.splitInline` 分词并从请求级 Arena 分配。严格校验长度上限（数组 1,048,576、单个 bulk 512 MB、帧上限 1 GiB，对齐 Redis client-query-buffer-limit 默认值）、`\r\n` 终止符与头部格式；空行/空数组被跳过；不完整输入返回 `need_more`（携带已可丢弃的前导空行 `consumed` 与已知 payload 长度提示 `hint`）；格式错误返回 `protocol_error`，连接回复 `-ERR Protocol error` 后关闭。
- **回复编码器 `Out`**：`proto=2` 或 `3`。RESP3 下 `nil`/`nilArray` 输出 `_`，`mapLen(n)` 输出 `%n`（RESP2 退化为 `*2n`），`double` 输出 `,` 类型。`HELLO 3` 与 `RESET` 会同步切换 `Out.proto`。
- **内联分词**：`util.splitInline` 支持单/双引号、`\n \r \t \b \a \xHH` 转义。

## 8. 事务与 WATCH

- WATCH 保存在 `Client.watched: ArrayList(Watch{db, key, version})`（在 `client.meta_mu` 下维护）。
- `WATCH` 时对目标键分片加锁并通过 `GarnetApi.watchVersion(sess, key)` 记录版本（读取触发过期淘汰视为修改）。
- `EXEC` 先合并加锁 WATCH 键与队列命令键，持有全部分片锁后逐个校验版本（`StorageSession` 指向 `w.db`），失败返回空数组并放弃执行；成功则在锁保护下顺序执行队列命令，嵌套不重复加锁。
- WATCH 是对「键版本」的乐观检查：任意写命令只要修改/删除了该键都会触发中止；未修改该键的其它写入不影响事务（同 Redis 语义）。
- 事务队列命令参数由 client 深拷贝拥有，EXEC 后统一释放；`DISCARD`/`RESET`/连接断开同样释放。

## 9. 发布订阅

- `Server.pubsub_channels` / `pubsub_patterns`：`StringHashMap(ArrayList(*Client))`；map 键由 map 拥有（首个子订阅者时 dupe），列表存放客户端裸指针。
- 客户端自身保存已订阅名称副本（用于计数、去重、`UNSUBSCRIBE` 无参枚举）。
- 模式匹配使用 `util.globMatch`（`*`、`?`、字符类、取反、范围、转义）。
- 计数规则：`subCount = 频道数 + 模式数`；重复订阅不增加计数但仍回复确认；取消不存在的频道回复当前计数；无参取消且无订阅时回复 `[unsubscribe, nil, 0]`。
- 消息格式：频道订阅推送 `["message", channel, payload]`；模式订阅推送 `["pmessage", pattern, channel, payload]`；按目标客户端的 RESP 版本编码。
- `PUBSUB CHANNELS [pattern]`、`NUMSUB [channels...]`、`NUMPAT` 通过 `Server` 的加锁辅助函数访问注册表（CHANNELS 返回匹配频道名的副本切片，调用方负责释放）。
- 所有订阅表改动与发布投递的编码/入队均在 `pubsub_mu` 内完成；`cleanupClient`/`RESET` 在 `pubsub_mu` 下摘除订阅，保证发布者在入队期间持有的客户端指针始终有效。消息只追加到目标 `Sender` 的有界队列（按目标 RESP 版本编码），由目标写者线程执行 socket 写；慢订阅者队列超限或软超时会断开并计入 `slow_client_disconnects`，`PUBLISH` 调用方不会因慢订阅者阻塞。

## 10. 持久化（AOF）

写入流程（持相关分片键锁；`aof_mu` 串行化写入）：

1. 每个命令成功后，由调度层自动或命令手工调用 `Server.aofLog(db, args)`。
2. 需要时前置 `SELECT` 记录；将命令编码为 RESP 数组（`*N\r\n$len\r\n...`）。
3. `File.writePositionalAll(io, bytes, aof.offset)` 追加，更新 offset。

启动流程（`openAndLoadAof`）：

1. `createFile(io, path, .{ .read = true, .truncate = false })` 打开/创建文件；`file.length(io)` 得到长度。
2. 读取全部内容 → `parseAofCommand` 逐条解析（纯内存解析，解析出参数数组）→ 以临时 `replay_client` 调用 `commands.dispatch` 回放（单线程执行，仍走分片锁路径）；`Server.replaying = true` 期间 `aofLog` 为空操作，避免重复追加。
3. 若尾部存在不完整记录（崩溃残留），`file.setLength(io, valid_len)` 截断到最后一个完整命令边界。
4. 设置 `aof.offset = valid_len` 继续追加。

### 观测数据 sidecar

- SLOWLOG 条目（含 `next_id`）写入 `<dir>/slowlog.state`，LATENCY 事件与样本写入 `<dir>/latency.state`；两者独立于 AOF，不参与命令回放，也不写入 AOF。
- 启动时 `main.zig` 在 `openAndLoadAof()` 之后调用 `Server.loadObservabilityState()`；缺失文件视为空状态，magic 错误或截断/损坏尾部保留最后一个完整记录。
- 每次 SLOWLOG 记录、`SLOWLOG RESET`、`CONFIG SET slowlog-max-len` 裁剪，以及 LATENCY 记录、`LATENCY RESET [event ...]` 都会重写对应 sidecar（清空时写入空状态），使重启后不会复活已清除的数据；配置阈值不写入 sidecar，重启使用当前配置/默认值。
- 延迟直方图（按命令累计分桶计数）仅保存在内存中，`CONFIG RESETSTAT` 清零，不随 sidecar 持久化；AOF 回放（`replaying`）期间跳过观测记录。

## 11. 测试策略

- **单元测试**（`zig build test`，共 84 项）：`util`（glob、解析、浮点格式化）、`resp`（回复编码）、`store`（过期、版本、深拷贝、64 分片隔离与 `takeEntry`/`clear`）、`specs`（名称唯一、`CommandId`/`CommandFlags` 静态查表与字符串 flags 一致性、全部命令 `KeySpec` 覆盖与无键白名单、MSET/ZUNIONSTORE/SINTERCARD/FLUSHDB/MEMORY/WATCH 键提取、`extractKeys` 与 `KeySpec` 一致性）、`sync/striped_lock`（映射确定性/分布、guard 升序加锁/逆序释放、4 线程同键原子计数）、`storage/session/storage_session`（DB 选择/时间戳/索引校验）、`api/garnet_api`（字符串生命周期/类型错误/过期/版本、`keyInfo`、`overwrite` 覆盖非字符串、溢出与非法整数区分及 4 线程并发 `incrementInt` 精确值、`listKeys` 模式/类型过滤/字典序/过期跳过/空结果与 `liveCount`、`renameKey/copyKey/moveKey` 冲突状态/TTL 保留/版本语义/复合类型深拷贝、保留的 `readZSet/upsertZSet` 与 `readList/upsertList/readSet/upsertSet` 快照所有权/排序/覆盖任意类型/空写入删除/TTL/过期/版本、`listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom` 增量写/边界/重复成员/旋转/随机弹出/TTL/版本、`listRange/listPos` 借用区间/LPOS 参数/越界/rank 极值、`setMembersPage` 游标分页/空缓冲/超容量钳制与 `setRandomMember/setRandomDistinct` 采样/去重/边界、`setOpMembers/setInterCard/setReplaceMembers` 集合运算增量读取（交/并/差、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）与增量写回（保留成员字节复用、重复输入去重、dest==source 别名、覆盖任意类型/TTL 清除/空删/缺失创建/过期目标、FailingAllocator OOM 原子性）、`zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct` 只读增量（点查/分页游标/空缓冲/超容量钳制/随机采样去重/大集合、WRONGTYPE、只读不 bump、借用指针有效、同分片过期两阶段安全）、`zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries` 增量写（创建/更新/去重计数/不变不 bump/类型错误、删除各状态、弹出顺序/TTL/删空、STORE 复用成员字节/TTL 清除/空删任意类型/dest==source/过期重建、FailingAllocator OOM 原子性）、`zsetOpEntries/zsetInterCard` 集合运算增量读取（交/并/差、WEIGHTS/AGGREGATE、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）、`hashEntriesPage` 分页游标/空缓冲/超容量钳制与 `hashRandomEntry/hashRandomDistinct` 采样/去重/边界/TTL 不 bump、`readHash/upsertHash` 与 `hashField/hashLen/hashSetFields/hashDeleteFields` 原地写/重复字段计数/非空写 bump/TTL 保留/类型错误/键删除、`dbCount/flushDb/flushAll/dbStats/keyInfo.memory_bytes` 库级控制与统计）、`observability`（21 桶延迟直方图桶边界/累计计数/条带原子计数与 SLOWLOG/LATENCY sidecar 编解码往返/逐字节截断与损坏恢复）、`server`（延迟事件 `fast-command`/`command` 分类、直方图计数/重置/格式化、`latency-tracking` 开关、sidecar 持久化/重载/裁剪/重置）、`commands`（`moduleOf` 穷尽路由覆盖全部 181 个 `CommandId` 与 10 个处理器模块、事务命令 5 条、各模块代表命令映射与命令名顺序一致性）、`cmd_string`（Bitfield i64/u63 类型与非法类型、`#` 偏移与 512 MiB 上限、跨字节位域读写、i8/u8 与 i64 边界 WRAP/SAT/FAIL 单测）、`cmd_hll`（6-bit 寄存器跨字节打包往返全量扫描、MurmurHash64A 确定性/尾块、可重复添加与 2000 元素估算精度、点阵 max 合并与并集估算、头部布局与缓存基数）、`cmd_geo`（52-bit geohash 编码与 Redis 分数一致/解码往返/亚米级精度、haversine 距离、单位解析、11 字符 geohash 字符串、固定小数格式化）、`cmd_zset`（范围/字典边界与排序辅助：scoreInBounds/lexInBounds/entryScoreLess/entryMemberLess）、`common/memory_budget`（预算上限/峰值/并发）、`common/buffer_pool`（大小类复用/预算/并发/大块直通）、`protocol/request`（零拷贝、逐字节分片、管线、inline、空数组、协议错误、超长头部）、`net/recv_buffer`（consume/compact/grow/shrink 与上限）、`net/sender`（loopback 顺序写与优雅排空、硬上限溢出断开与计数、abort 丢弃与零泄漏、软上限看门狗无新数据断开）。
- **集成测试**（`tests/integration.py`）：启动真实二进制，使用自实现 RESP2/RESP3 客户端通过 TCP 验证 22 组场景，包括：
  - 协议分片到达、跨发送管道、空白行内联命令、空数组跳过、1.6 MiB 大值接收缓冲增长与空闲收缩、协议错误回复后断开
  - 内联命令、管道、二进制值
  - 所有数据类型的主要命令与边界（负索引、空容器删键、错误类型、arity）
  - 过期（相对/绝对/条件选项/真实等待淘汰）
  - 发布订阅（RESP2 限制、RESP3 推送、模式匹配、取消订阅、PUBSUB 查询）
  - 事务（排队错误、执行期错误、WATCH 正常/被其它客户端修改/UNWATCH）
  - 认证、HELLO AUTH、运行时 CONFIG SET requirepass、RESET 去认证
  - AOF 跨重启恢复（多 DB、TTL、各类数据结构、SPOP 规范化、崩溃 kill -9 后回放、残缺尾部记录截断后继续追加）
  - 8 线程并发 INCR、6 线程并发 HSET 与分片锁压力组：12 线程混合 INCR/HSET/ZINCRBY/SET、逆序多键 MSET 防死锁、6 线程 `WATCH/MULTI/EXEC` CAS 重试最终值精确
  - 异步发送慢客户端组：硬上限（小限额独立服务器）下慢订阅者被断开且 `slow_client_disconnects` 递增、慢订阅者不阻塞 `PUBLISH`、健康订阅者持续收到全部消息并继续可用；软上限 1 秒看门狗在无新发布时仍会断开慢订阅者
  - 静态分派路由：混合大小写命令名跨处理器模块执行成功，`COMMAND INFO` 对 `GET/GETBIT/SET` 的 flags 输出与编译期字符串真源一致
  - 非热路径 API 迁移回归：`APPEND/SETRANGE/SETBIT/INCRBYFLOAT` 修改后 TTL 保留与 `WRONGTYPE`、`BITCOUNT` 类型错误、`RENAME/RENAMENX` 同键不报错/缺键报错、`COPY` 缺源与 TTL 复制、`MOVE` 复合类型与 TTL、空库 `RANDOMKEY` 返回 nil
  - 第七批功能对齐组：`BITOP`（AND/OR/XOR/NOT、缺失源、空结果删 dest、清 TTL、NOT 多源/未知 op/WRONGTYPE）、`BITPOS`（字节/位范围、负索引、缺键、非法 bit、WRONGTYPE）、`BITFIELD(_RO)`（u8/i8/`#` 偏移/跨字节、OVERFLOW WRAP/SAT/FAIL、混合 GET/SET/INCRBY、TTL 保留、缺键不创建、非法类型/只读限制/WRONGTYPE）、HLL（PFADD 幂等/TYPE string/HYLL 头、PFCOUNT 估算区间与缺键 0、PFMERGE 并集、目标 TTL 保留与非法 dest/源校验、非法 HLL 格式、WRONGTYPE）、GEO（GEOADD NX/XX/CH、TYPE zset、GEODIST 米/千米与缺 member、GEOPOS、GEOHASH 11 字符、GEOSEARCH 半径/矩形 + WITHCOORD/WITHDIST/WITHHASH、GEOSEARCHSTORE/STOREDIST、GEORADIUS(_RO)/GEORADIUSBYMEMBER(_RO)、STORE、非法经纬度/单位与 WRONGTYPE），以及 GEO API 迁移回归（GEOADD 保留 TTL、GEOSEARCHSTORE `dest == source`、覆盖任意类型并清 TTL、空结果删除任意类型目标）
  - 第八批对齐回归：`ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP` 的权重/聚合/LIMIT/COUNT、TTL 保留与清除、空结果删除目标、`dest == source` 与 AOF 回放；LIST/SET API 迁移的 TTL 保留与 STORE 覆盖/空结果语义；`SLOWLOG`（默认配置、阈值触发、条目裁剪、RESET、HELP）、`LATENCY`（空结果、阈值触发、RESET、HELP）、`COMMAND GETKEYS` 与相关 `CONFIG GET/SET` 参数
  - 第九批对齐回归：哈希/ZSET 原地写保留 TTL、重复 HSET 仍 bump WATCH 版本、无操作 ZADD 不 bump WATCH 版本、HDEL 清空删键、`LATENCY HISTOGRAM` 累计分桶与命令过滤/去重、`CONFIG RESETSTAT` 清零直方图、`CONFIG GET/SET latency-tracking` 开关、独立 `slowlog.state`/`latency.state` sidecar 跨重启恢复与 RESET 后不复活
  - 第十批对齐回归：`LMOVE`/`SMOVE` 跨列表/集合 TTL 保留，`LREM` 无匹配不 bump、`LSET` 同值仍 bump，`SADD` 重复与 `SREM` 无匹配不 bump、真实 `SADD`/`SREM` 变更 bump WATCH 版本，单元素 `LMOVE` 同键旋转与 `SPOP 0`/`SMOVE` 同键不 bump
  - 第十一批对齐回归：`LPOS MAXLEN` 边界、LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN 读命令不 bump WATCH 版本、`SSCAN` 超大游标返回 `["0", []]`、150 成员多页 `SMEMBERS` 与 `MATCH`/`COUNT` 分页 `SSCAN` 完整遍历
  - 第十二批对齐回归：HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD 读命令不 bump WATCH 版本、`HSCAN` 超大游标返回 `["0", []]`、150 字段删除 130 后的多页 `HGETALL`/`HKEYS`/`HVALS` 与 `MATCH`/`COUNT` 分页 `HSCAN` 完整遍历、`HRANDFIELD` 正/负 count 与 `WITHVALUES` 及 0 边界、过期哈希各读取路径返回空、WRONGTYPE
  - 第十三批对齐回归：SINTER/SUNION/SDIFF/SINTERCARD 与 *STORE 增量读写（150 成员大集合交/并/差与 LIMIT、`dest == source` 三种 STORE、只读运算不 bump WATCH、STORE 含相同结果仍 bump WATCH 并清 TTL、WRONGTYPE 优先于 missing 且不改 STORE 目标、空结果删除非集合目标、过期源集合按空集合处理、SINTERCARD 错误参数）
  - 第十四批对齐回归：ZSET 与 GEO 增量读写（ZSCAN 哈希槽位游标多页/COUNT/MATCH/超容量/missing/过期/WRONGTYPE，ZRANDMEMBER 正负 count/WITHSCORES RESP2+RESP3/0/缺键/溢出，ZPOPMIN/ZPOPMAX/ZMPOP count 0/同级排序/TTL 保留/弹空删键，ZADD 重复成员与 NX/XX/CH 计数，ZINCRBY 0/nan/inf，ZMSCORE 缺键全 nil，ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE/ZRANGESTORE `dest == source`/清 TTL/覆盖非 zset/空结果删任意类型，WATCH 下只读与无操作写不 bump、修改性删除中止事务，过期 ZSET 读取与重建，200 成员大 ZSET 多页 ZRANGE/ZRANK/ZCOUNT/ZRANDMEMBER/ZSCAN/ZPOPMIN/ZPOPMAX，GEOADD NX/XX/CH 与重复三元组、无操作 GEOADD 不 bump WATCH，GEOSEARCHSTORE `dest == source` 缩减成员/清 TTL/空结果自删）
- **真实客户端测试**（`tests/redis_py_test.py`，可选依赖 `redis` 包）：使用 redis-py 分别以 RESP2/RESP3 验证管道、事务与 WATCH、Pub/Sub、SCAN、各数据类型及错误返回。

## 12. 后续路线

1. **性能与并发**：已完成池化接收缓冲、零拷贝请求解析、`specs.zig` 的 `CommandId/CommandFlags` 静态查表与全部 10 个处理器模块的 `switch(CommandId)` 静态分派（穷尽 `moduleOf` 路由）、64 分片键锁替换全局 `Server.mutex`、`KeySpec` 键元数据与扩展 `GarnetApi`/`StorageSession` 适配（`keyInfo/overwrite/overflow/listKeys/liveCount/renameKey/copyKey/moveKey`，字符串与键命令含非热路径迁移完成）、每连接有界异步发送队列与慢客户端策略（硬/软上限 + 看门狗 + 指标，Pub/Sub 锁内仅入队）、多客户端并发基准脚本与结果表；下一步零拷贝 RESP 写出/输出块池化、既有有序集合原地写优化、有序集合改为跳表、延迟分位数指标（列表/集合原地写、列表/集合/哈希只读分页与集合运算增量读写已落地）。
2. **持久化**：AOF 重写（BGREWRITEAOF）、RDB/快照、可配置 fsync 策略、复制与主从同步。
3. **Garnet 高级特性**：集群分片与键迁移、Checkpoint、共享内存日志（Tsavorite 风格混合日志）、多线程存储引擎。
4. **生态完整度**：Lua EVAL、Streams、ACL 多用户、TLS、内存淘汰策略。
