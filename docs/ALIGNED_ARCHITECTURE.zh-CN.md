[English overview](ALIGNED_ARCHITECTURE.md) | 简体中文

> **版本说明：** 本文件为完整中文对齐方案与 M1 各批次实施记录；英文默认版为架构原则、目标模块、差距矩阵、路线图、风险与 ADR 概览，见 [ALIGNED_ARCHITECTURE.md](ALIGNED_ARCHITECTURE.md)。

# Zarnet 全对齐架构方案

> **对齐对象**：[Microsoft Garnet](https://github.com/microsoft/garnet)（main 分支架构基线）
> **实现语言**：Zig 0.17.1
> **文档定位**：目标架构与演进方案（设计基线，非现状实现说明；0.1.0 现状见 `docs/ARCHITECTURE.zh-CN.md`）
> **参考快照**：Garnet `website/docs/dev/*`、`website/docs/cluster/*`、`website/docs/commands/api-compatibility.md` 与 `libs/server/AOF/*`、`libs/common/HashSlotUtils.cs` 源码

## 0. 阅读指引

本文回答三个问题：

1. **Garnet 的真实技术架构是什么**：按层列出网络、会话/处理、API、存储引擎、AOF/Checkpoint、事务、Pub/Sub、多 DB、集群、复制、迁移、安全与扩展机制，并标注其真实源码模块与关键数据布局。
2. **Zarnet 在 Zig 0.17.1 下应当长成什么样**：给出对齐后的目标分层、模块目录、接口、数据结构、并发模型、持久化与集群设计，并逐条说明如何用 Zig 最佳实践实现。
3. **从 0.1.0 怎么走到目标**：给出差距矩阵、现有 `src/*.zig` 到目标模块的迁移映射、M1–M6 里程碑与可验证的验收标准，以及风险与架构决策记录（ADR）。

“全对齐”指 **架构层、语义层、工程层** 三个维度的对齐，不要求对 Garnet C# 源码做逐行移植，也不要求磁盘格式与 Garnet 二进制互通（详见 §1）。

## 1. 对齐原则与范围

### 1.1 三条对齐主线

| 维度 | 对齐含义 | 验证方式 |
| --- | --- | --- |
| 架构对齐 | 分层、职责边界、模块命名与 Garnet 一一对应：网络层、处理/会话层、API 层、存储引擎、AOF/Checkpoint、集群层、扩展层 | 每个 Garnet 子系统在 `3 有唯一归属模块；`5 差距矩阵无空缺 |
| 语义对齐 | RESP2/RESP3、命令语义、过期、事务/WATCH、Pub/Sub、AOF/恢复、多 DB、集群重定向、迁移与复制语义与 Garnet 一致 | 集成测试 + redis-py + 对拍 Garnet 支持的 `api-compatibility.md` 命令集 + 集群/故障注入测试 |
| 工程对齐 | Zig 0.17.1 最佳实践：显式 allocator、errdefer 链、窄错误集、std.Io 贯穿、comptime 元数据、显式序列化、无隐藏分配 | §4 规则表逐条落到模块；DebugAllocator 零泄漏；ReleaseSafe 测试；交叉编译矩阵 |

### 1.2 非目标与边界

1. **不逐行复制 C# 源码**：Zarnet 是独立 Zig 实现，参考 Garnet 的架构、语义、数据布局与算法选择。
2. **磁盘/线格式“语义与布局对齐”，不做二进制互通**：AOF、迁移/复制记录的字段、大小、标志位、分块规则与 Garnet 对齐，并保留 version 字段；Zarnet 不承诺直接加载 Garnet 的 AOF/Checkpoint 文件（见 ADR-001）。
3. **集群控制面保持“被动式”**：Garnet 不实现 leader 选举或 quorum 故障转移，所有权衡与 failover 串行化由外部控制面负责；Zarnet 保持一致，只提供服务端原语（`CLUSTER FAILOVER` 等），不宣称自动故障转移（见 ADR-005）。
4. **命令覆盖以 Garnet 支持集为基线**：Garnet 的 `api-compatibility.md` 中标记为不支持的类别（如 STREAM、FUNCTIONS、MODULE、CLIENT TRACKING 等），不列为 Zarnet 目标；Garnet 支持的类别（含 GEO、HyperLogLog、ACL、Lua 等）才是补齐目标。
5. **依赖最小化**：运行时不引入第三方 Zig 包；Lua 与 TLS 服务端是仅有的两个受控依赖决策点（见 `3.14、`3.15 与 ADR-006）。
6. **不以牺牲正确性换取性能**：先锁正确、后细化为 epoch/原子；任何优化必须有基准与回归测试支撑。

### 1.3 对齐维度总览

| 维度 | Garnet 基线 | Zarnet 目标 | 里程碑 |
| --- | --- | --- | --- |
| 网络 | 可插拔 NetworkHandler + LimitedFixedBufferPool + GarnetTcpNetworkSender（throttle） | `net/` + `common/buffer_pool.zig` + `common/memory_budget.zig` | M1 / M4 |
| 协议与处理 | RespServerSession：TryConsumeMessages → ProcessMessages → Basic/Array/Other/Admin；FastParse + hash 查表 | `protocol/` + `session/resp_session.zig` + `cmd/` | M1 |
| 命令元数据 | RespCommand 枚举 + RespCommandsInfo.json + KeySpecs | `protocol/command_table.zig`（comptime 校验 + key_spec） | M1 |
| 存储 | Tsavorite 统一 KV：混合日志、哈希索引桶锁、LightEpoch、对象日志、ReadCache、状态机驱动的 Checkpoint | `storage/tsavorite/*`（分阶段实现） | M2 |
| 过期 | 记录元数据 + 惰性/主动清理 | 记录头 expire_at + 惰性 + 采样主动清理 | M2 |
| 事务 | TransactionManager + 键规格 2PL + WatchVersionMap + AOF 标记 | `session/transaction.zig` + `common/watch_version_map.zig` + AOF 标记 | M4 |
| Pub/Sub 与阻塞 | SubscribeBroker + CollectionItemBroker（事件循环/观察者） | `server/pubsub.zig` + `server/collection_broker.zig` | M4 |
| AOF | TsavoriteLog：16B 起头家族、EntryType、fast commit、chunked record、背压 | `aof/*` | M3 |
| Checkpoint/恢复 | 状态机 phase 图 + manager + 多 DB 目录 | `storage/tsavorite/{state_machine,checkpoint,recovery}.zig` | M2 |
| 集群 | 16384 slot、CRC16 槽哈希、gossip、MOVED/ASK、被动控制面 | `cluster/*` | M5 |
| 迁移 | MIGRATE（单键/KEYS/SLOTS/SLOTSRANGE）+ 分块记录 + 后台任务 | `cluster/migrate*.zig` | M5 |
| 复制 | AOF log shipping、全量/部分同步、FAT/ODC、磁盘化全量同步 | `cluster/replication.zig` | M5 |
| 安全 | AUTH 策略 + ACL 用户/解析器 + TLS | `security/*` + `net/tls.zig` | M6 |
| 扩展 | Lua（LuaRunner）、自定义命令/服务器端事务（C# 动态） | `scripting/*`、`extensions/*`（静态编译期注册） | M6 |
| 可观测 | Metrics、INFO、SLOWLOG、LATENCY、CONFIG | `server/metrics.zig`、`cmd/admin_commands.zig` | M1 / M6 |

## 2. Garnet 真实技术架构基线

### 2.1 工程与库拆分

| Garnet 目录/项目 | 职责 | Zarnet 对应 |
| --- | --- | --- |
| libs/storage/Tsavorite | 存储引擎：混合日志 KV、对象存储、ReadCache、Checkpoint/Recovery、TsavoriteLog | `src/storage/tsavorite/` |
| libs/common | 网络/内存/同步/解析/工具：NetworkHandler、LimitedFixedBufferPool、Resp* 工具、SequenceNumberGenerator、Crc64、HashSlotUtils | `src/common/`、`src/net/`、`src/sync/` |
| libs/server | 核心服务：RespServerSession、AOF、GarnetApi、Transaction、PubSub、ACL、Auth、Lua、Objects、Databases、Metrics、Config、Storage Session、Custom | `src/server/`、`src/session/`、`src/api/`、`src/storage/session/`、`src/objects/`、`src/aof/`、`src/cmd/` |
| libs/cluster | 集群实现：ClusterManager、ClusterConfig、ClusterProvider、HashSlot、Session 命令（Migrate/ReplicaOf/Failover/Sync） | `src/cluster/` |
| libs/host | 宿主装配：GarnetServer.cs、Options.cs、ServerSettingsManager、defaults.conf | `src/host.zig`、`src/config/` |
| libs/client | GarnetClient（轻客户端） | 非服务端必需；测试辅助可放 `tests/` |
| main/GarnetServer | 可执行入口 `Program.cs` | `src/main.zig` |
| playground/ | 样例扩展与基准（GarnetJSON、SampleModule、MigrateBench、CommandInfoUpdater） | 后续 `examples/`、`tools/` |
| test/ | Garnet.test、Garnet.test.cluster、testcerts | `tests/`（Python 集成）+ `zig build test` + 后续集群测试脚本 |

### 2.2 分层处理链路

```mermaid
flowchart TD
    C[Clients RESP2/RESP3] --> N[Network Layer: NetworkHandler / TcpHandler / TLS / LimitedFixedBufferPool / GarnetTcpNetworkSender]
    N --> AN[Abstract Network Interface]
    AN --> S[Processing Layer: RespServerSession<br/>TryConsumeMessages -> ProcessMessages -> Basic / Array / Other / Admin]
    S --> T[TransactionManager / WatchVersionMap / TxnKeyManager]
    S --> P[PubSub / CollectionItemBroker]
    S --> A[API Layer: IGarnetApi <- IGarnetReadApi + IGarnetAdvancedApi]
    A --> SS[StorageSession: MainStore / ObjectStore / UnifiedStore / Vector]
    SS --> KV[TsavoriteKV 统一存储<br/>HashIndex + HybridLog + ObjectLog + ReadCache + Ephemeral/Checkpoint]
    KV --> DEV[IDevice: Local / Native / Azure / Null]
    S --> AOF[AOF: GarnetLog / TsavoriteLog / AofProcessor / AofBackpressure]
    AOF --> DEV
    KV --> CP[Checkpoint / Recovery: StateMachineDriver + GarnetCheckpointManager]
    S --> CL[ClusterSession: ClusterManager / ClusterProvider / HashSlot]
    CL --> MIG[MIGRATE / MigrationChunkWriterAccumulator]
    CL --> REP[Replication: AOF log shipping / full-partial sync / failover]
    S --> EXT[Lua / ACL / Auth / Custom / Metrics]
    EXT --> A
```

### 2.3 各层职责与源码锚点

| 层 | Garnet 关键类型/文件 | 核心职责 |
| --- | --- | --- |
| 网络 | `libs/common/Networking/NetworkHandler.cs`、`GarnetTcpNetworkSender`、`LimitedFixedBufferPool`、`NativeReceiveBuffer`、`libs/server/Servers/GarnetServerTcp` | 监听与接入；固定大小类内存池分配接收缓冲；TLS 握手；接收完成回调；发送缓冲栈与并发发送 throttle；大消息 native 缓冲增长与归还 |
| 处理/会话 | `libs/server/Resp/RespServerSession`、`RespConnection`、`ArrayCommands`、`BasicCommands`、`AdminCommands`、`GarnetDatabaseSession`、`LocalServerSession` | 解析与分派；会话级指标；异常兜底；事务排队与执行；数据库上下文切换；命令特定 `Network[Command]` 方法（解析参数 → 调 API → 写 RESP） |
| 命令元数据 | `libs/server/Resp/Parser/RespCommand.cs`、`RespCommandFastParse`、`RespCommandHashLookup*`、`libs/resources/RespCommandsInfo.json` | 命令枚举、快速解析路径、哈希查表、arity 与 key specs；`COMMAND` 自省 |
| API | `libs/server/API/IGarnetApi`、`IGarnetReadApi`、`IGarnetAdvancedApi`、`GarnetApi`、`GarnetWatchApi` | 统一 Read/Upsert/RMW/Delete 抽象；对存储与集群的对外操作接口 |
| 存储 | `libs/server/Storage/Session/*`、`Storage/Functions/{MainStore,ObjectStore,UnifiedStore}`、`libs/storage/Tsavorite/*` | 字符串/对象/统一三类上下文操作；Tsavorite 读写与回调（初始化、就地更新、复制更新、删除、读后 CopyToTail） |
| 事务 | `libs/server/Transaction/{TransactionManager,WatchVersionMap,TxnKeyManager}`、`WatchedKeyContainer` | MULTI/EXEC 状态机、2PL 键锁、WATCH 版本校验、AOF 事务标记、与 checkpoint 阶段协调 |
| 持久化 | `libs/server/AOF/{GarnetLog,AofProcessor,AofHeader,AofEntryType,AofBackpressure,AofChunkedRecordReader}`、`libs/storage/Tsavorite/cs/src/core/TsavoriteLog/*`、`GarnetCheckpointManager.cs`、`StoreWrapper.cs` | AOF 记录编码/回放/分块/fast commit/背压；Checkpoint 文件与恢复；多 DB 管理 |
| Pub/Sub 与阻塞 | `libs/server/PubSub/SubscribeBroker`、`CollectionItemBroker`、`libs/server/Resp/*` | 频道/模式订阅广播；BLPOP 等阻塞命令的观察者事件循环 |
| 多 DB | `libs/server/Databases/{DatabaseManagerBase,SingleDatabaseManager,MultiDatabaseManager}`、`GarnetDatabase.cs` | 默认 DB 0；`SELECT` 后升级多库；每 DB 独立 Store/AOF/目录 |
| 集群 | `libs/server/Cluster/*`、`libs/cluster/Server/{ClusterManager,ClusterConfig,ClusterProvider,HashSlot}`、`libs/cluster/Session/*` | 16384 槽位、节点配置与 gossip、客户端重定向、迁移与复制会话命令、故障转移原语 |
| 安全 | `libs/server/ACL/{AccessControlList,User,ACLParser}`、`libs/server/Auth/*`、`TLS/*` | 多用户 ACL 规则与认证策略；TLS 传输 |
| 扩展 | `libs/server/Lua/*`、`libs/server/Custom/*`、`libs/server/Module/*` | Lua 脚本；自定义命令/事务；模块（Garnet 未提供 MODULE 命令） |
| 度量 | `libs/server/Metrics/*`、`libs/common/Metrics/*` | 进程内可查询指标、延迟直方图、INFO 输出 |

### 2.4 关键机制事实清单（Zarnet 对齐依据）

以下事实均来自 Garnet 官方 dev 文档或源码，作为 Zarnet 设计的对齐约束。

**(1) 网络与内存**

- 接收缓冲由 `LimitedFixedBufferPool` 提供：按 2 的幂大小类（最小分配大小以上）组织的并发队列；线程安全；`Get`/`Return` 管理段复用。
- 超出池最大尺寸类的单条大消息使用 native 内存的 `NativeReceiveBuffer`，而非托管数组；处理完归还 OS。缓冲区按待处理消息声明的 RESP 长度增长，单次最多 8 倍，直至 128 MB，此后每多到数据翻倍；消息处理期间不缩小，但也不会保留超过已接收数据增长可达的大小。
- `GarnetTcpNetworkSender` 维护发送缓冲栈（来自池），并以信号量对并发发送数做 throttle。

**(2) 处理层与命令注册**

- `TryConsumeMessages` 度量并跟踪处理延迟、消费字节数与操作数；用兜底异常处理保证会话/资源正确释放后服务继续运行。
- `ProcessMessages` 快速识别命令类别，分派到 `ProcessBasicCommands`、`ProcessArrayCommands`、`ProcessOtherCommands`（含 `ProcessAdminCommands`、自定义命令/事务）。
- 解析：`FastParseCommand` 为常用命令提供 SIMD 快速路径；未命中走 `ArrayParseCommand` + 哈希查表（`RespCommandHashLookup.PopulatePrimaryTable`）。
- 命令元数据（名称、arity、flags、key specs）集中在 `RespCommandsInfo.json` 与 `RespCommand` 枚举；事务锁键由 key-spec 驱动（`TxnKeyManager.LockKeys`）。

**(3) 存储（Tsavorite）**

- Garnet 使用**单一统一 Tsavorite store**，通过三种上下文访问，各自拥有输入/输出类型与会话回调：
  - **String 上下文**（`MainSessionFunctions`）：raw string 命令；
  - **Object 上下文**（`ObjectSessionFunctions`）：数据结构对象命令；
  - **Unified 上下文**（`UnifiedSessionFunctions`）：类型无关命令，记录中的 `ValueIsObject` 位区分内联字符串字节与堆对象引用；
  - 另有 Vector Sets 预览用的 `VectorSessionFunctions` 共用同一 store。
- 混合日志：内存原地更新 + 只读区 + 不可变（磁盘）区；支持大于内存、分层存储（本地 SSD/HDD、云设备）、自动日志压缩（compaction）。
- 哈希索引桶锁，两种模式：
  - **Transient**：单次操作期间对单键加锁；
  - **Manual 2PL**：事务通过 `TransactionalContext` 传入有序键数组，一次锁定、结束时解锁；手工加锁必须按确定性顺序、逆序释放；锁自旋有上限并在失败时重试。
- `LightEpoch` 保护并发回收；`ReadCache` 用于不可变区读取缓存；对象存于 ObjectLog（`ObjectAllocator` + `ObjectIdMap`），支持大对象分块序列化。
- **Revivification**：复用 tombstone 与 RCU 旧记录（in-chain 与 freelist 两种形式，按 2 的幂尺寸分箱）减少删除/更新型负载的日志膨胀；Retry 复用始终启用。
- **状态机驱动（StateMachineDriver）**：`SystemState` 用一个 64 位字保存 `Phase`（高 8 位）与 `Version`；driver 初始 `REST, version 1`；三层次：`IStateMachine` 定义 phase 图、`IStateMachineTask` 提供 before/after 转换工作、`StateMachineDriver` 发布状态并等待 phase 工作。
  - 基础版本变更图：`REST(v) -> PREPARE(v) -> IN_PROGRESS(v+1) -> REST(v+1)`；
  - `HybridLogCheckpointSM`：`REST -> PREPARE -> IN_PROGRESS -> WAIT_FLUSH -> PERSISTENCE_CALLBACK -> REST`；
  - `FullCheckpointSM`：`REST -> PREPARE -> IN_PROGRESS -> WAIT_INDEX_CHECKPOINT -> WAIT_FLUSH -> PERSISTENCE_CALLBACK -> REST`；
  - `IndexCheckpointSM`：`REST -> PREPARE -> WAIT_INDEX_CHECKPOINT -> WAIT_FLUSH -> PERSISTENCE_CALLBACK -> REST`；
  - `StreamingSnapshotCheckpointSM`：`REST -> PREPARE -> IN_PROGRESS -> WAIT_FLUSH -> REST`；
  - `IndexResizeSM`：`REST -> PREPARE_GROW -> IN_PROGRESS_GROW -> REST`。
- 设备抽象 `IDevice`（本地 native、托管 FileStream、Azure、Null、Sharded、Tiered 等），Checkpoint 命名由 `ICheckpointNamingScheme` 管理。

**(4) 事务与 WATCH**

- `TransactionManager` 状态：`Started`（MULTI 后排队）、`Running`（EXEC 执行）、`Aborted`。
- 排队时命令**留在网络缓冲**中，用 `TrySkip` + `RespCommandsInfo.Arity` 跳过 token 并检测语法错误；同时按 key specs 用 `TxnKeyManager.LockKeys` 记录 `TxnKeyEntry`（`PinnedSpanByte` + Shared/Exclusive 锁类型）。
- `EXEC`（`TransactionManager.Run`）顺序：获取 `TransactionalContext` → 按 `TxnKeyEntry` 锁定全部键 → `WatchedKeyContainer.ValidateWatchVersion()`（失败则 `Reset(true)` 解锁退出）→ 写 AOF 事务开始标记 → 置 `Running` 并从 MULTI 后首命令重放；到 EXEC 时 `Commit()`：解锁、重置、追加 AOF 提交标记。
- Checkpoint 一致性：`Prepare` 阶段不让事务开始；运行中的事务期间不允许版本切换（`session.IsInPreparePhase` 与两个等待循环）。
- WATCH：基于 `VersionMap`（哈希索引）与记录的 `Modified` 位。内存记录仅在**被 watch 的键**修改时递增版本；磁盘记录的 copy-update RMW/Upsert 总是递增版本（有意接受的开销）。`WATCH` 时 `ResetModified` 并记录版本；`UNWATCH`/`DISCARD`/`EXEC` 后清空 `WatchedKeyContainer`。

**(5) AOF / TsavoriteLog 记录布局**

- Garnet 的 AOF 是一个 `TsavoriteLog`；每条变更（SET、HSET、对象 Upsert/RMW、DELETE、事务标记等）追加为一个或多个 AOF entry。
- 每条 entry 以 TsavoriteLog 的 **entry-length prefix** 开头（框架字段，不属于 AOF header）；commit record 的长度前缀为负，payload 为序列化的 `TsavoriteLogRecoveryInfo`。
- **AOF Header 家族**（`AofHeader.cs`）：
  - `AofHeader`：16 B，字段：`version`(u8) + `flags`(u8) + `opType`(u8) + `proc/db id`(u8) + `storeVersion`(i64) + `sessionID`(i32)；
  - `AofShardedHeader`：24 B = AofHeader + `sequenceNumber`(i64)，多物理日志（sharded）每键条目用，支持跨子日志排序；
  - `AofSingleLogTransactionHeader`：50 B = AofHeader + `participantCount`(i16) + `replayTaskAccessVector`(32 B)，单物理日志多回放任务的协调操作（事务/checkpoint/flush）；
  - `AofShardedLogTransactionHeader`：58 B = AofShardedHeader + `participantCount`(i16) + `replayTaskAccessVector`(32 B)。
- **flags 位域**：`AofHeaderTypeMask = 0b0111`，基类型低两位：`Basic=0`、`Sharded=1`、`SingleLogTxn=2`、`ShardedLogTxn=3`；`ChunkedRecordFlag = 0b0100`（chunk 条目置位，得 `BasicChunkHeader=4`、`ShardedChunkHeader=5`）；`UnsafeTruncateLogFlag = 0b1000`（FLUSH）。
- 拓扑选择：单日志（1 物理、1 回放）→ Basic；单物理多回放 → 每键 Basic、广播协调 SingleLogTransactionHeader；多物理多回放 → 每键 ShardedHeader、广播 ShardedLogTransactionHeader。
- **AofEntryType**（u8）：`StoreUpsert=0x00`、`StoreRMW=0x01`、`StoreDelete=0x02`；`ObjectStoreUpsert=0x10`、`ObjectStoreRMW=0x11`、`ObjectStoreDelete=0x12`；`TxnStart=0x20`、`TxnCommit=0x21`、`TxnAbort=0x22`；`CheckpointStartCommit=0x30`、`CheckpointEndCommit=0x32`；流式 checkpoint 标记 `0x40–0x43`；`StoredProcedure=0x50`；`FlushAll=0x60`、`FlushDb=0x61`；统一存储 `UnifiedStoreStringUpsert=0x70`、`UnifiedStoreObjectUpsert=0x71`、`UnifiedStoreRMW=0x72`、`UnifiedStoreDelete=0x73`；`RangeIndexStreamChunk=0x80`。另有 `AofStoreType`：Main=0x0、Object=0x1、Txn=0x2、Replication=0x3、Checkpoint=0x4、FlushDb=0x5。
- **非分块 body**：header + key + value（按 op 形状可选）+ input（RMW / Upsert-with-input，原始序列化字节，无独立长度前缀）。key 与 value 使用 SpanByte 框架：**4 字节小端长度前缀 + 字节**。
- **分块记录**：当 `key.TotalSize + value.TotalSize + inputSerializedLength > TsavoriteLog.MinPartialAllocSize` 时写为 chunk entry 序列（`EnqueueSpanChunked` / `EnqueueObjectChunked`），用 continuation 标志标识；对象值经 4 MB ring（`ChunkedObjectRingBufferSize`）流式写出；回放端 `ChunkedAccumulator` 按 chunk header 预分配并重组（对象值进 `PooledChunkList` 后按 `ReadOnlySequence` 反序列化）。导入的纯字符串（RENAME、迁移、diskless sync）以单独 `StoreUpsert` 记录，值携带 `StringInput`（命令 SET，`arg1` 为绝对过期时间，`HasEtag` 位指示显式 ETag）。
- **Fast commit 模式**：commit 向日志追加一条 commit record 并 flush 到该记录即完成；commit-metadata 文件（`log-commits/commit.<CommitNum>`）按 `fastCommitThrottleFreq` 节流写入（Garnet `--fast-commit-throttle` 默认 1000），begin address 移动时强制写。Garnet AOF 始终用 fast-commit 模式。`TsavoriteLogRecoveryInfo` 字段：`BeginAddress`、`UntilAddress`、`CommitNum`、`Cookie`。
- **恢复**：加载最新可读 commit-metadata → 从 `UntilAddress` 向后扫描到日志末尾 → 跳过页尾 padding（非页首的零长度字段，余页必须为零）→ 遇到无效记录（如撕裂写）停止 → 到已写日志末尾或损坏点为止；读错误按失败处理（除非配置容忍设备故障）。

**(6) 多数据库**

- `MaxDatabases` 默认 **16**，仅集群关闭时可用；新连接在 DB 0，`SELECT` 切换。
- `StoreWrapper` 创建 `IDatabaseManager`（默认 `SingleDatabaseManager`，首次非零 `SELECT` 升级为 `MultiDatabaseManager`）；每个 DB 是 `GarnetDatabase` 实例，持有 store、AOF device 等；`RespServerSession` 为每个用到的 DB 维护 `GarnetDatabaseSession`（`StorageSession` + `GarnetApi` + `TransactionManager`）。
- 目录布局：CheckpointDir 未指定时默认 LogDir；DB 0 用 `Store/checkpoints`，DB i 用 `Store/checkpoints_i`；对象日志 `Store/hlog_objs`；AOF 对应 `AOF`、`AOF_i`。恢复时按目录名后缀识别 DB 索引。

**(7) 集群**

- 键空间分 **16384** 个 slot；slot 由唯一 primary 拥有，key 映射唯一 slot；多键命令要求所有键同槽（可用 `{...}` hashtag 强制同槽）。
- 槽哈希（`HashSlotUtils.cs`）：基于 **CRC-16-CCITT 多项式 0x1021** 的查表算法，结果 `& 16383`；支持 `{...}` hashtag（取首个 `{` 到其后首个 `}` 之间的子串参与哈希）。
- 客户端重定向：
  - slot 本节点拥有且稳定 → 正常执行；
  - slot 归其他节点 → `-MOVED <slot> <address> <port>`；
  - 本节点是副本 → 只服务其 primary 拥有槽位的读请求，写请求 `-MOVED` 到 primary；
  - 本节点拥有且处于 migrating：key 存在时读正常、写返回 `-MIGRATING`；key 不存在时读写都返回 `-ASK <slot> <address> <port>`；
  - 本节点是迁入目标（importing）：只有先发送 `ASKING` 才服务读写，且此时不保证写安全，客户端需谨慎。
- 节点配置持久化在本地（`--checkpointdir` 下），通过 `CLUSTER` 命令或 **gossip** 传播；相关参数：`--cluster`、`--cluster-timeout`、`--gossip-delay`、`--gossip-sp`（每轮 gossip 的节点百分比）。
- **被动控制面**：无 leader 选举/quorum 投票；`CLUSTER FAILOVER` 等语义由部署方控制面编排；同一复制组同一时刻只允许一个在途 failover；强制提升还需对旧 primary 做 fencing。
- 支持命令集合（`api-compatibility.md` 快照）：CLUSTER 类 27 条支持/5 条不支持。迁移编排用 `CLUSTER SETSLOT`/`SETSLOTRANGE`（IMPORTING | MIGRATING | NODE | STABLE）、`CLUSTER COUNTKEYSINSLOT`、`GETKEYSINSLOT`、`DELKEYSINSLOT`/`DELKEYSINSLOTRANGE`、`MTASKS`、`SLOTSTATE`。

**(8) 键迁移与复制记录布局**

- 迁移与复制都以“发送缓冲区中的序列化 `DiskLogRecord` 镜像”传送记录。
- 发送缓冲帧：单个 RESP bulk string，payload = `recordCount`(i32) + 若干 entry；每个 entry 首字节为 `MigrationRecordSpanType` 标签：
  - `Invalid=0`；`LogRecord=1`（整条序列化 DiskLogRecord）；`VectorSetElement=2`；`VectorSetIndex=3`；`SerializedRangeIndexStream=4`；`ChunkedLogRecord=5`（一条分块记录的一个 chunk）。
- 非分块 `LogRecord` payload：inline 部分 + 溢出 key（4 字节小端长度前缀）+ 溢出 value 或 object value；**object value 位于镜像尾部且无长度前缀**，长度按 `recordSpan.Length - objectValueStart` 推导；inline 部分 RDH 的 `KeyLength`/`ValueLength` 原始字段保持原值不改写。
- 超出 `NetworkBufferSettings.maxSendBufferContentSize` 的记录走 `ChunkedLogRecord` 分块，接收端 `ChunkedRecordReassembler` 重组（对象值经 `PooledChunkList`，可超过 2 GB）。
- 两条路径的差异：**迁移**按 key 读取（`Read_UnifiedStore`，在 epoch 内把记录片段捕获进 `MigrationChunkWriterAccumulator`，出 epoch 后组装发送）；**复制**通过快照迭代器（`StoreSnapshotIterator`）流式发送整个 store，diskless 复制在 epoch 内同步发往网络（不落累加器），disk-based 复制发送的是 checkpoint **文件字节区间**而非记录 chunk。
- 迁移是异步发送而复制可同步阻塞等待，因此迁移必须“epoch 内捕获、epoch 外发送”，复制可持 epoch 直接流式发送。

**(9) 复制**

- 异步 leader-follower（primary-replica）复制，机制是 **AOF log shipping**：primary 用 AOF 记录变更，后台任务批量发送日志页；replica 按序重放并生成自己的 AOF。
- primary 做 checkpoint 时在 AOF 插入 checkpoint 标记；replica 收到后触发自身 checkpoint。因此数据精确版本由三元组 **[replication-id, checkpoint-version, replication-offset]** 标识。
- 同步判定（primary 决定）：
  1. replication-id 不同 → 全量同步；
  2. checkpoint version 不同 → 全量同步；
  3. 否则 → 部分同步：replica 从本地 checkpoint 恢复，再从 **CCRO（Checkpoint Covered Replication Offset）** 之后重放缺失 AOF。
- 持久性/性能选项：
  - **FAT（Fast AOF Truncation）**：激进截断 AOF 避免落盘，可配合 `aof-memory` 限制内存缓冲；配合 ODC 使用以避免丢写。
  - **ODC（On Demand Checkpoint）**：副本接入时若没有可用 checkpoint 则按需触发；checkpoint 可用且 CCRO 未被截断时锁定其不被截断，直到副本恢复完成。
- 磁盘化全量同步配置：
  - `--repl-disk-based-sync-chunk-size`：默认 **16m**；接受 512 B–512 MiB，向下取整到 2 的幂，设备后端的 chunk 必须是扇区大小整数倍；支持 `CONFIG SET`；作用于 main-log、object-log、snapshot、index checkpoint 文件，不改变 diskless 复制、AOF 流、checkpoint 元数据与 RangeIndex 传输；
  - `--repl-disk-based-sync-pipeline-depth`：默认 **4**（最多 4 个未确认 chunk 在途，1 为停等）；范围 1–64，且 `depth × chunk_size ≤ 512 MiB`；支持 `CONFIG SET`，运行时变更仅影响新传输；副本在把 chunk 复制并接受进有界写队列后即 ACK（不必等落盘）；文件结束标记等待所有写完成并关闭文件；不提供混版本协商。
- 异步复制的固有边界：primary 在副本未收到最新记录前宕机可能丢写；replica 可提供只读服务并对其 primary 的槽位作写重定向。

**(10) 背压与内存**

- `AofBackpressure`：始终构造，内部 `enabled` 受 `AofSyncMaxLagBytes`（`CONFIG SET aof-sync-max-lag-bytes`）控制；按物理 sublog 将整日志预算均分；每个 sublog 维护 **已发送 watermark**（无副本时 `long.MaxValue`）；追加者在预留空间前用 `tail - watermark > perSublogBudget` 判断并**每 1 ms 轮询**等待。
- 安全性来自“追加者自行测量自身 tail 与 watermark 的差”：watermark 陈旧/冻结只会让追加更早停，不会漏判；`PublishDeltaBytes = max(1, perSublogBudget / 8)`，watermark 发布频率只影响吞吐不影响安全；每 sublog 的 watermark 按缓存行 64 B 填充避免伪共享。
- 副本侧对应 `AofReplayMaxLagBytes`。网络侧对应 `NetworkBufferBudget` / `MemoryThrottle` 思想：预算超限时阻塞或断连，而不是无界增长。

**(11) Pub/Sub 与阻塞命令**

- `CollectionItemBroker`：仅在存在等待客户端时运行主循环（专用 Task），事件队列两类：
  - `NewObserverEvent`：按 key 顺序检查集合是否有可用元素，有则立即返回；否则把观察者挂到各 key 的观察队列；
  - `CollectionUpdatedEvent`：集合被写入时尝试把元素分配给下一个等待观察者；无观察者则无操作。
- 阻塞命令处理端等待“semaphore 被主循环唤醒（找到元素）”或“客户端超时”；会话销毁时 `HandleSessionDisposed` 标记 `SessionDisposed` 并唤醒等待者，主循环不再向其分配元素。

**(12) 命令覆盖基线（快照统计）**

按 `website/docs/commands/api-compatibility.md` 现有表格行统计（含子命令拆分与预览模块）：约 **299 条支持 / 101 条不支持**。分类支持/不支持数（支持/不支持）：ACL 10/3、BITMAP 8/0、CLIENT 8/10、CLUSTER 27/5、COMMAND 6/2、CONNECTION 6/0、FUNCTIONS 0/11、GENERIC 13/5、GEO 10/0、HASH 25/0、HYPERLOGLOG 3/2、KEYS 8/2、LATENCY 3/4、LIST 22/0、MEMORY 1/5、MODULE 0/5、OBJECT 5/0、PUB/SUB 8/3、SCRIPTING 5/5、SERVER 17/10、SET 19/1、SLOWLOG 4/0、SORTED SET 44/0、STREAM 0/23、STRING 25/0、TRANSACTIONS 5/0、JSON Module 1/0、RANGE INDEX(Preview) 9/0、VECTOR SET(Preview) 7/5。
Zarnet 当前 181 条父命令（`specs.zig` 的统计口径不拆子命令），两者不是同一计数口径；对齐全景见 §5 与 M6。

## 3. Zarnet 目标架构（Zig 0.17.1）

### 3.1 设计总纲

1. **一个进程一个 Host**：`Host` 拥有所有长生命周期资源（配置、StoreWrapper、DatabaseManager、AOF、CheckpointManager、集群 Provider、指标、后台任务注册表、网络监听器）；不设全局可变单例。
2. **三层解耦照搬 Garnet**：`RespSession`（协议与会话）→ `GarnetApi`（操作语义）→ `StorageSession` + `TsavoriteKV`（存储）。命令处理器不直接触碰存储结构体，只调用 API，保证“局部”与“集群/事务/复制”可替换。
3. **值类型 + 显式所有权**：热路径尽量使用值类型（`ArgSlice`、`LogAddress(u64)`、`Status` 枚举）；堆对象由所有者显式管理；错误通过窄错误集返回，资源释放通过 `errdefer` 与 `defer`。
4. **锁纪律优先于无锁炫技**：共享状态要么受锁保护，要么只经 `std.atomic.Value` 以明确内存序访问；任何锁不跨越 socket I/O。
5. **静态元数据、编译期校验**：命令表、AOF 布局常量、错误映射、标志位定义全部 `comptime` 可校验；用 `switch` 穷尽性检查防止新增命令/类型漏处理。

### 3.2 目标模块目录

```
src/
  main.zig                      # 唯一入口：main(init: std.process.Init)
  host.zig                      # Host：装配、生命周期、后台任务、优雅退出
  config/
    config.zig                  # Config 类型（对齐 GarnetServerOptions 字段）
    parse_cli.zig               # CLI 解析（兼容 0.1.0 参数）
    parse_file.zig              # JSON 配置 + redis.conf 子集
    validate.zig                # 运行时/启动约束校验（chunk size、depth、max-databases 等）
  common/
    arg_slice.zig               # ArgSlice：零拷贝参数（ptr,len）
    buffer_pool.zig             # LimitedFixedBufferPool 等价：2 的幂大小类 + 大块直通
    memory_budget.zig           # 网络/日志/对象内存预算 + 背压等待
    resp_write.zig              # RespWriter：RESP2/RESP3 编码器（溢出行为受控）
    resp_read.zig               # RESP 辅助解析（长度、整数、行）
    crc16.zig                   # CRC-16-CCITT(0x1021) 查表 + hashtag 槽哈希
    crc64.zig                   # Crc64（记录校验/迁移校验用）
    glob.zig                    # 模式匹配（KEYS/PSUBSCRIBE）
    number.zig                  # 整数/浮点解析与格式化（Redis 兼容输出）
    time.zig                    # std.Io.Clock 封装（毫秒时间/单调时间）
    hash.zig                    # 命令哈希/键哈希辅助
  sync/
    epoch.zig                   # LightEpoch 等价：每线程 epoch 登记、drain、安全释放
    state_machine.zig           # SystemState(u64: phase|version)、StateMachineDriver、任务钩子
    striped_lock.zig            # 分片锁组（桶锁/分片锁；固定锁序辅助）
    watch_version_map.zig       # 键版本表（WATCH）
  net/
    listener.zig                # std.Io.net.IpAddress.listen / Server.accept
    handler.zig                 # NetworkHandler：接收缓冲、解析调用、生命周期
    sender.zig                  # NetworkSender：有界发送队列、批量写、throttle、慢客户端策略
    tls.zig                     # TLS 传输（M6，见 ADR-006）
  protocol/
    request.zig                 # multibulk / inline 解析，输出 ArgSlice
    command_table.zig           # CommandSpec、KeySpec、comptime 表与查找
    response.zig                # RESP3 类型构造与协议降级规则
  server/
    store_wrapper.zig           # StoreWrapper：协调 DB 管理、Checkpoint、AOF、复制
    database_manager.zig        # SingleDatabaseManager / MultiDatabaseManager
    database.zig                # GarnetDatabase：store + aof handle + 目录
    pubsub.zig                  # SubscribeBroker：频道/模式表 + 异步投递
    collection_broker.zig       # CollectionItemBroker：阻塞命令事件循环
    metrics.zig                 # 原子计数器、延迟直方图、INFO 组装
    expiry.zig                  # 主动过期采样任务
  session/
    resp_session.zig            # RespSession：连接态、协议版本、队列、订阅、DB 上下文
    database_session.zig        # 每 (session, db) 的 StorageSession + Api + TxnManager
    transaction.zig             # TransactionManager：Started/Running/Aborted
    dispatch.zig                # 校验→鉴权→订阅限制→事务→分派→统计→AOF
    auth_session.zig            # 认证状态（含多用户 ACL）
  api/
    garnet_api.zig              # GarnetApi：Read/Upsert/RMW/Delete/Watch
    read_api.zig                # IGarnetReadApi 等价（只读操作）
    advanced_api.zig            # IGarnetAdvancedApi 等价（高级/运维）
    cluster_api.zig             # 集群路由与重定向包装
  storage/
    tsavorite/
      kv.zig                    # TsavoriteKV：统一 store 门面与上下文
      hash_index.zig            # 开放寻址哈希索引 + 桶锁
      log_allocator.zig         # 混合日志页分配与区域管理
      log_record.zig            # 记录头/RecordInfo/编解码/记录操作
      record_meta.zig           # 过期/ETag/版本位
      state_machine.zig         # 版本/Checkpoint/IndexResize 状态机与任务
      checkpoint.zig            # CheckpointManager：元数据、文件命名、token
      recovery.zig              # 索引/日志/对象日志恢复
      read_cache.zig            # 只读区读缓存（可选）
      object_allocator.zig      # 对象堆分配器（尺寸类/对象 ID 映射）
      object_log.zig            # 对象日志与分块序列化
      compaction.zig            # 日志压缩/ShiftTail
      revivification.zig        # 记录复用（in-chain / freelist）
      device.zig                # Device 接口 + Local/Memory/Null/Flaky 实现
      disk_log_record.zig       # DiskLogRecord 迁移/复制记录镜像编解码
      chunked_record.zig        # 分块记录常量/编码/重组
    session/
      storage_session.zig       # StorageSession：连接 KV 与 API
      main_store_ops.zig        # String 上下文操作
      object_store_ops.zig      # Object 上下文操作
      unified_store_ops.zig     # Unified 上下文操作
      functions/
        main_store.zig          # 字符串记录回调：初始化/原地/复制/删除
        object_store.zig        # 对象记录回调
        unified_store.zig       # 统一记录回调（读 ValueIsObject 位派发）
  objects/
    value.zig                   # Value tagged union + 生命周期/deinit
    object_serializer.zig       # 版本化对象序列化（对象日志/迁移）
    list.zig  hash.zig  set.zig  zset.zig
    geo.zig   hll.zig   bitmap.zig  stream.zig   # 按 M6 计划补齐
  aof/
    aof_log.zig                 # TsavoriteLog 等价：分段追加、reserve、commit、scan
    aof_header.zig              # 4 种 header 编解码 + flags
    aof_entry_type.zig          # AofEntryType/AofStoreType 枚举
    aof_processor.zig           # 回放（含 txn/checkpoint/flush 标记）
    aof_chunk.zig               # chunk 编码/ChunkedAccumulator/池块列
    commit_manager.zig          # commit metadata 文件 + fast-commit
    backpressure.zig            # AofBackpressure：watermark/预算/轮询
    log_scan.zig                # 日志迭代器（页/记录边界、padding）
  cluster/
    config.zig                  # ClusterConfig：节点表/槽位/epoch
    provider.zig                # NoCluster / ClusterProvider
    hash_slot.zig               # 槽计算（复用 common/crc16.zig）
    session.zig                 # ClusterSession：路由、重定向、ASKING 状态
    commands.zig                # CLUSTER 子命令实现
    gossip.zig                  # gossip 协议（delay/sp/超时）
    migrate.zig                 # MIGRATE 单键/KEYS/SLOTS/SLOTSRANGE
    migrate_session.zig         # 后台迁移任务（MTASKS/SLOTSTATE）
    migration_record.zig        # 发送缓冲帧 + 标签 + DiskLogRecord 收发
    chunked_record_reassembler.zig
    replication.zig             # 复制：log shipping、全量/部分同步、FAT/ODC
    failover.zig                # CLUSTER FAILOVER 原语（外部控制面协调）
  security/
    auth.zig                    # Authenticator 抽象（Password 等）
    acl.zig                     # AccessControlList/User
    acl_parser.zig              # ACL SETUSER 语法解析
  scripting/
    script_engine.zig           # ScriptEngine 接口 + SHA1 脚本缓存
    lua_runner.zig              # Lua 5.4 沙箱运行器（M6）
    lua_commands.zig            # EVAL/EVALSHA/SCRIPT
  extensions/
    registry.zig                # 编译期自定义命令/事务注册
    custom_command.zig          # 自定义命令描述与处理器
  cmd/
    basic_commands.zig          # BasicCommands 等价：GET/SET/DEL/EXPIRE/INCR/MULTI...
    array_commands.zig          # ArrayCommands 等价：MGET/MSET/KEYS/SCAN...（多键/对象族）
    admin_commands.zig          # AUTH/CONFIG/CLIENT/INFO/COMMAND/CLUSTER...
    other_commands.zig          # 其余：自定义命令、脚本、事务控制
    objects/
      list_commands.zig  hash_commands.zig  set_commands.zig  zset_commands.zig
      geo_commands.zig   hll_commands.zig   bitmap_commands.zig  stream_commands.zig
      pubsub_commands.zig
  tests.zig                     # 单测聚合入口（各模块内 pub const tests）
```

**迁移期兼容层**：M1–M2 保留 `cmd_string.zig` 等现有文件为薄适配器（调用旧 `store.zig` 或新 API），逐命令迁入 `cmd/`；确保每次合并后 155 命令回归不退化。

### 3.3 启动与装配（Host）

```zig
// src/main.zig
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const area = init.arena.allocator();
    const args = try init.minimal.args.toSlice(area);

    const cfg = try config.load(gpa, io, args);          // CLI > 文件 > 默认值；校验并规范化
    defer cfg.deinit(gpa);                                // 字符串字段自有

    var host = try Host.init(gpa, io, cfg);               // errdefer 链在 Host.init 内
    defer host.deinit();
    try host.start();                                     // 恢复 AOF/Checkpoint → 启动后台任务 → 监听
    try host.waitForShutdown();                           // 信号/控制命令触发；join 后台线程
}
```

`Host` 生命周期职责：

1. 创建 `StoreWrapper`（拥有 `DatabaseManager`、`CheckpointManager`、`AofBackpressure`、`Metrics`）；
2. 打开/恢复各 DB 的 store 与 AOF（顺序：checkpoint → AOF tail → 启动 active expiry）；
3. 创建 `ClusterProvider`（`NoCluster` 或 `Cluster`）；
4. 启动后台任务：checkpoint/compaction 状态机驱动、主动过期采样、AOF 提交/flush、replication shipper、`CollectionItemBroker` 主循环（按需），全部登记到 `Host.tasks` 以便关闭时确定性 join；
5. 启动 `net.Listener` 接入循环；
6. `deinit` 逆序停止：先停止接入与会话 → 停止后台任务 → flush/关闭 AOF 与设备 → 释放 store。

**Zig 约束**：`init.gpa` 只用于长生命周期分配；`init.arena` 仅用于启动期（配置字符串、参数解析），避免把 arena 传入长期对象。

### 3.4 网络层

#### 3.4.1 模块与数据流

```zig
pub const NetworkHandler = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    recv: *RecvBuffer,                 // 来自 BufferPool
    sender: *Sender,                   // 有界发送队列 + 批量写
    session: ?*session.RespSession,
    tls: ?*tls.Channel,

    pub fn onReceive(self: *NetworkHandler) !usize { ... } // 读入 recv，驱动 session.tryConsumeMessages
    pub fn close(self: *NetworkHandler) void { ... }       // 注销、释放缓冲、关闭 socket
};
```

- **接入**：`listener.accept(io)` 循环建立连接，注册到连接注册表（供 `CLIENT LIST/KILL` 与指标使用），创建 `NetworkHandler` 并交给连接执行体。
- **缓冲池（对齐 LimitedFixedBufferPool）**：`common/buffer_pool.zig` 提供 2 的幂大小类（如 256 B 起，到池最大类）；每类使用分片空闲链表（`std.Io.Mutex` 保护或原子栈 + 批量回收）；`acquire(size)`/`release(buf)` 显式传递。大于最大类的单条大消息由 `MemoryBudget` 记账后直接向 `std.heap.page_allocator` 申请“大块缓冲”，处理完立即归还 OS（对齐 `NativeReceiveBuffer` 语义），不进入小类池。
- **接收缓冲增长**：完整 RESP 头声明了待收长度后按需增长，规则对齐 Garnet：单次增长不超过 8 倍、上限 128 MB，之后随已收数据翻倍；消息处理期间不缩小缓存，但任何时候都不保留超过“按已收字节增长可达”的容量；超过 `proto-max-bulk-len`（默认 512 MB，沿用 Redis）直接协议错误并断开。
- **发送路径（对齐 GarnetTcpNetworkSender，M1 已落地）**：每个连接一个 `net/sender.zig` 的 `Sender`，以 `std.Io.Mutex/Condition` 保护有界块队列并唤醒独立写者线程（队列上限与 `MemoryBudget` 记账提供背压，当前实现以单写者线程顺序批量写代替独立 Semaphore 并发发送 throttle）；命令层只追加编码后的字节并唤醒写者；写者批量 `Stream.Writer` 写入并在队列清空时 `flush`；硬上限超限、软上限持续时间超时（入队检查 + 懒启动看门狗）或分配/预算失败时丢弃队列、`stream.shutdown(.both)` 解除阻塞、断开慢客户端并累计 `network_output_bytes`/`slow_client_disconnects`。这样 **任何命令执行都不直接写 socket**，锁内不触碰阻塞 I/O。
- **内存预算与背压**：`MemoryBudget` 统计网络接收/发送缓冲、对象堆、AOF 缓冲；预算不足时请求方阻塞等待（`std.Io.Condition`/`Semaphore`）或按策略拒绝（如 `denyoom` 命令返回 `-OOM`），避免无界增长。
- **TLS（M6）**：`net/tls.zig` 在 `NetworkHandler` 之下提供同一 `read/write` 接口；Zig 0.17.1 标准库 `std.crypto.tls` 只有客户端实现，服务端 TLS 需评估自研（不现实）或引入受控 C 依赖（OpenSSL/mbedTLS），见 ADR-006。
- **并发执行体（ADR-004）**：
  - **M1（过渡）**：沿用每连接线程（`std.Thread.spawn` 后 `detach`），但消除全局存储锁；连接闲置线程阻塞在 `accept/read`；
  - **目标（M3+）**：对齐 Garnet 的可插拔网络层：`I/O workers`（固定数量线程，运行 `std.Io.Threaded` 并发操作）负责读写与解析准备，`session workers` 或会话内联执行负责命令；连接对象不绑定专属 OS 线程。切换以基准为准，不追求 C# async 模型逐点映射。

### 3.5 协议与处理层

#### 3.5.1 请求解析（零拷贝）

- `protocol/request.zig` 从 `recv` 缓冲解析 `*N\r\n$len\r\n...` 与 inline 命令；每个参数表示为 `ArgSlice{ ptr: [*]const u8, len: u32 }`，**指向接收缓冲，不复制**（与 Garnet 的 ArgSlice/PinnedSpanByte 语义一致）。
- 解析校验：数组长度上限、单个 bulk 长度上限（默认 512 MB）、`\r\n` 严格匹配、空行/空数组跳过；格式错误返回 `error.ProtocolError`，会话在回复 `-ERR Protocol error` 后关闭。整行读取使用 `std.Io.Reader.takeDelimiterInclusive('\n')` 并手动剥离 `\r\n`（0.1.0 已验证过的 0.17.1 行为）。
- 参数生命周期规则（写入模块文档注释）：
  - 仅限本命令执行期间有效；
  - 跨命令保留（MULTI 队列、WATCH 键、订阅名、ACL 规则）必须**复制**到会话/服务器所有者内存；
  - 事务队列采用“会话事务 slab”（见 §3.11）：把 MULTI 后收到的整段请求字节拷贝进会话自有缓冲区，`ArgSlice` 指向该 slab，EXEC 后整体重置；等价于 Garnet 的“命令留在缓冲 + PinnedSpanByte”，但所有权更简单、避免 pin 住网络缓冲。

#### 3.5.2 命令元数据与编译期查找表

```zig
pub const CommandFlags = packed struct(u32) {
    write: bool = false,
    readonly: bool = false,
    denyoom: bool = false,
    admin: bool = false,
    pubsub: bool = false,
    noscript: bool = false,
    blocking: bool = false,
    fast: bool = false,
    _: u24 = 0,
};

pub const KeySpec = struct {
    first_key: i16,   // 相对参数表的起始下标（1 表示命令名后的第一个参数）
    last_key: i16,    // 负数表示倒数第 |last_key| 个参数
    step: i16 = 1,
    flags: packed struct(u8) { read: bool = false, write: bool = false, _: u6 = 0 } = .{},
};

pub const AofMode = enum(u8) { none, auto, manual };

pub const CommandSpec = struct {
    name: []const u8,
    arity: i8,        // >0 精确参数数（含命令名）；<0 最少 |arity| 个
    flags: CommandFlags,
    key_spec: ?KeySpec = null,
    aof: AofMode = .none,
    handler: *const fn (*RespSession, []const ArgSlice, *RespWriter) CmdError!void,
};
```

- **编译期校验**：`buildCommandTable(comptime specs: []const CommandSpec)` 在 `comptime` 校验名称唯一、按名称排序、handler 非空、arity/keyspec 合法性，并生成按名称哈希的完美查找表（可基于 `std.StaticStringMap` 或自建开放寻址表；`FastParseCommand` 等价路径对常见命令按首字节+长度做内联比较，例如 `GET`/`SET`/`INCR`/`DEL`/`EXISTS`/`PING`）。
- **静态分派**：`CommandId` 枚举值与 `switch (id)` 分派，编译器强制穷尽；未知命令在 `MULTI` 状态下置 `multi_error` 并返回 `-ERR unknown command`。
- **元数据来源**：对齐 Garnet `RespCommandsInfo.json` 的字段（名称、arity、flags、key specs、子命令），Zarnet 以编译期表为唯一真源，`COMMAND`/`COMMAND INFO`/`COMMAND DOCS` 由该表生成（0.1.0 的 `specs.zig` 扩展而来）。
- **M1 第四批已落地（过渡实现）**：Zig 0.17.1 已移除 `@Type`，因此 `src/specs.zig` 显式声明 `CommandId` 枚举并在 `comptime` 校验字段数量与顺序逐一等于 `specs` 下标（`CommandId` 与 `specs` 同步失败即编译报错）；`Spec.flags` 保留字符串作为 `COMMAND` 输出源，同时由 `comptime` 解析为 packed `CommandFlags` 位集（`write/readonly/denyoom/admin/pubsub/noscript/blocking/fast`，未知 token 编译报错），并以测试逐项比对字符串与位集结果。查表使用 `std.StaticStringMap(CommandId).initEnum()`（按长度分桶 + 等长比较，O(1) 探测），`lookup(name)` 返回 `{id, spec, flags}`，另提供 `specOf/flagsOf/find`；`commands.zig` 的认证例外、Pub/Sub 模式限制、MULTI 排队例外、事务控制、EXEC 队列命令预锁、`flags.write` 自动 AOF 均改为枚举/位集判断。`cmd_string`、`cmd_key`、`cmd_pubsub` 已切换为 `switch(CommandId)` 静态分派；M1 第五批进一步把 `cmd_list`/`cmd_hash`/`cmd_set`/`cmd_zset`/`cmd_server` 全部切换为 `switch(CommandId)`，并由 `commands.zig` 的穷尽 `moduleOf(id)` 编译期保证每个 `CommandId` 恰好归属一个模块（见 §7）。

#### 3.5.3 处理流水线（对齐 RespServerSession）

`session/dispatch.zig` 保持与 Garnet 处理层一一对应：

```
tryConsumeMessages(session):
  loop:
    parseOneRequest(recv) -> args | NeedMore | ProtocolError
    if NeedMore: return
    try processMessages(session, args)
    if session.closing: return
processMessages(session, args):
  parse command name -> CommandId (fast path / table)
  check arity
  [auth] 未认证且命令不允许 -> -NOAUTH           (AUTH/HELLO/QUIT/RESET 例外)
  [acl]  用户权限校验（M6）
  [pubsub] RESP2 订阅态限制命令集
  [multi] 排队/语法错误置位/控制命令（MULTI/EXEC/DISCARD/WATCH/UNWATCH/RESET/QUIT）
  [cluster] 槽路由与重定向（MOVED/ASK/MIGRATING，集群模式）
  [blocking] 需要阻塞的命令交给 CollectionItemBroker
  handler(session, args, &writer) 或 子处理器
  stats: commands_processed/read/write/latency；失败错误来自 handler 的窄错误集
  AOF: 写命令成功后按 spec.aof（auto）或处理器手工调用（manual）记录
```

- **异常边界**：对齐 `TryConsumeMessages` 的职责，`dispatch` 中对 `CmdError` 返回回滚本次已写入的部分回复并追加 `-ERR`，会话保持可用；内部不可恢复错误（协议错误、设备故障）关闭连接并记录日志；不会因单命令错误造成进程退出或资源泄漏。
- **统计与延迟**：每命令记录处理耗时（`std.Io.Clock`）与输入/输出字节，供 `INFO`/`SLOWLOG`/`LATENCY` 使用；热路径仅更新每线程/每分片原子计数，周期性汇总（减少争用）。

### 3.6 会话、多数据库与数据库会话

```zig
pub const RespSession = struct {
    id: u64,
    proto: enum { resp2, resp3 } = .resp2,
    flags: packed struct { authed: bool = false, in_multi: bool = false, multi_error: bool = false, closing: bool = false } = .{},
    db_index: u16 = 0,
    db_sessions: std.AutoHashMapUnmanaged(u16, *DatabaseSession) = .empty, // 按需创建
    txn: transaction.TransactionManager,
    watched: std.ArrayListUnmanaged(WatchEntry) = .empty,
    subscriptions: pubsub.SessionSubscriptions = .empty,
    txn_slab: std.ArrayListUnmanaged(u8) = .empty,   // MULTI 队列命令字节（所有权在会话）
    out: *RespWriter,
    user: ?*security.User = null,
    name: ?[]u8 = null,
    last_cmd: ?[]u8 = null,
};
```

- **多 DB 管理**：`server/database_manager.zig` 初始为 `SingleDatabaseManager`（仅 DB 0 已创建）；首次 `SELECT idx>0`（且未启用集群）升级为 `MultiDatabaseManager`，按 `max_databases`（默认 16）惰性创建 `GarnetDatabase`；集群模式下 `SELECT` 非 0 返回错误（与 Garnet“仅在集群关闭时提供多 DB”一致）。
- **DatabaseSession**：`SELECT` 切换当前 `db_index`；每个会话每 DB 一个 `DatabaseSession{ storage: StorageSession, api: GarnetApi, txn: TransactionManager }`，对齐 Garnet `GarnetDatabaseSession`。会话销毁或 `RESET` 时释放所有 DatabaseSession 与事务资源。
- **目录布局**（对齐 §2.4(6)）：`checkpoint_dir` 默认取 `log_dir`；DB 0 为 `Store/checkpoints` 与 `AOF`，DB i 为 `Store/checkpoints_i` 与 `AOF_i`；对象日志在 `Store/hlog_objs`；commit 元数据在 `log-commits/`。

### 3.7 API 层（IGarnetApi 等价）

Zig 没有接口/虚表惯用法，采用**具体类型 + 编译期多态**（局部存储与集群路由通过泛型或函数指针表注入），避免动态分派成本：

```zig
pub const GarnetApi = struct {
    // IGarnetReadApi 等价
    pub fn read(self: *GarnetApi, sess: *StorageSession, key: ArgSlice, out: *StringOutput) ApiError!Status { ... }
    pub fn exists(self: *GarnetApi, sess: *StorageSession, key: ArgSlice) ApiError!bool { ... }
    // IGarnetApi 等价
    pub fn upsert(self: *GarnetApi, sess: *StorageSession, key: ArgSlice, value: ArgSlice, out: *StringOutput) ApiError!Status { ... }
    pub fn rmw(self: *GarnetApi, sess: *StorageSession, key: ArgSlice, input: Input, out: *StringOutput) ApiError!Status { ... }
    pub fn delete(self: *GarnetApi, sess: *StorageSession, key: ArgSlice) ApiError!Status { ... }
    // 对象操作
    pub fn object_read(self: *GarnetApi, sess: *StorageSession, key: ArgSlice, op: ObjectOp, out: *ObjectOutput) ApiError!Status { ... }
    pub fn object_rmw(self: *GarnetApi, sess: *StorageSession, key: ArgSlice, op: ObjectOp, out: *ObjectOutput) ApiError!Status { ... }
    // WatchApi（M4）
    pub fn watch(self: *GarnetApi, sess: *StorageSession, keys: []const ArgSlice) ApiError!void { ... }
};
```

- **M1 第二批已落地（过渡实现）**：`src/api/api_types.zig`（`Status`/`ApiError`/`ValueType`/`StringOutput`/`StringUpsert`）、`src/storage/session/storage_session.zig`（`StorageSession{store, db_index, now_ms}`）、`src/storage/session/store_backend.zig`（在分片内存 store 上实现 `readString/exists/valueType/upsertString/delete/incrementInt/setExpireAt/watchVersion`，要求调用方持分片锁）、`src/api/garnet_api.zig`（编译期泛型 `GarnetApi(Backend)` 与默认 `GarnetApi(StoreBackend)`）。`WATCH/EXEC` 版本校验与 `TYPE/EXISTS` 已走该接口；对象级读写与集群路由仍按原计划在 M2/M4 扩展。`StringOutput.value` 借用存储内存，仅在持有对应分片锁期间有效。
- **M1 第四批扩展**：`api_types.zig` 增加 `Status.overflow`（区分 INCR 溢出与非法整数字符串）、`StringUpsert.overwrite`（`false` 时非字符串返回 `.wrong_type`，`true` 对应 SET/SETEX 覆盖任意类型）与 `KeyInfo{value_type, expire_at_ms}`；`StoreBackend`/`GarnetApi` 增加 `keyInfo`，`incrementInt` 改用 `util.parseInt` 并对齐溢出状态。已迁移到该接口的命令：`GET/SET/SETNX/SETEX/PSETEX/GETSET/GETDEL/GETEX/MGET/MSET/MSETNX/STRLEN/GETRANGE/SUBSTR/GETBIT/INCR/DECR/INCRBY/DECRBY` 与 `DEL/UNLINK/TOUCH/TTL/PTTL/EXPIRETIME/PEXPIRETIME/PERSIST/EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT`（`EXISTS/TYPE/WATCH/EXEC` 此前已使用）；`GETDEL/GETSET/GETEX` 在读取借用切片后先复制/编码再修改存储，过期时间写入前判断 `abs <= now` 走删除路径。
- **M1 第六批扩展（非热路径命令迁移）**：`api_types.zig` 增加 `Status.already_exists`（RENAMENX / COPY 无 REPLACE 的目标冲突）与 `KeysOutput{keys}`（借用键切片；外层 slice 使用调用方 allocator 分配/释放，仅在持有全分片锁期间有效）。`StoreBackend`/`GarnetApi` 新增：`listKeys(sess, alloc, pattern, type_filter, out)`（遍历全部分片、跳过过期键、glob 匹配与大小写不敏感类型过滤、字典序排序）、`liveCount(sess)`、`renameKey(sess, src, dst, nx)`（源缺失 `.not_found`、同键 nx `.already_exists` / 非 nx `.updated` 且不 bump 版本、目标冲突 nx `.already_exists`、移动后 bump 源/目标版本）、`copyKey(src_sess, dst_sess, src, dst, replace)`（先深拷贝源值并记录 TTL，再查询目标，避免目标过期删除触发 shard rehash 使源指针悬垂；保留源 TTL、只 bump 目标版本、冲突时显式释放克隆值）、`moveKey(src_sess, dst_sess, key)`（跨 DB 移动并 bump 两端版本）。命令迁移：`APPEND/SETRANGE/SETBIT/INCRBYFLOAT/BITCOUNT` 全部改走 `readString`/`upsertString`（在独立缓冲构造新值并回写旧 `expire_at_ms` 以保留 TTL；SETBIT 零填充扩容；空 SETRANGE 不创建键且不 bump；BITCOUNT 只读），`cmd_string.zig` 不再直接访问分片 store；`KEYS/SCAN/RANDOMKEY` 改走 `listKeys`（调用方释放外层数组），`DBSIZE` 改走 `liveCount`，`RENAME/RENAMENX/COPY/MOVE` 改走 `renameKey/copyKey/moveKey`（保留原参数校验顺序与错误消息）。仍未迁移：`FLUSHDB/FLUSHALL`（库级清空）、`SELECT`（连接状态）以及列表/哈希/集合/有序集合/服务器管理命令；Pub/Sub 不走存储 API（使用独立频道/模式注册表与发送队列）。
- **M1 第七批扩展（功能对齐：Bitmap 扩展 / HyperLogLog / GEO）**：`specs.zig` 新增 17 条命令（`BITOP/BITPOS/BITFIELD/BITFIELD_RO`、`PFADD/PFCOUNT/PFMERGE`、`GEOADD/GEODIST/GEOHASH/GEOPOS/GEOSEARCH/GEOSEARCHSTORE/GEORADIUS/GEORADIUS_RO/GEORADIUSBYMEMBER/GEORADIUSBYMEMBER_RO`，命令总数 155 → 172）与 `k_arg2_all` 键元数据；`commands.zig` 新增 `HandlerModule.hll`/`.geo` 并扩展穷尽 `moduleOf` 路由（10 个处理器模块）。`cmd_string.zig` 新增四条 Bitmap 命令并全部经 `GarnetApi`：BITOP 空结果删除 dest（返回 0）、非空写入清 TTL，BITPOS 支持 start/end 负索引与 BYTE/BIT，BITFIELD/BITFIELD_RO 先解析全部子命令再在副本上执行（解析失败无部分写入；OVERFLOW WRAP/SAT/FAIL 仅影响 INCRBY；修改保留 TTL；`BITFIELD_RO` 仅允许 GET）。`cmd_hll.zig` 实现 Redis 风格 dense HLL（`HYLL` 头 + 16384×6-bit 寄存器区，12,304 字节字符串值，MurmurHash64A、`alpha_m` 估算 + 小基数线性计数），PFADD/PFCOUNT/PFMERGE 经 `GarnetApi`，PFADD 修改保留 TTL，PFMERGE 保留 dest 已有 TTL 并严格校验 dest 与 source（非法 HLL 字符串与 WRONGTYPE 报错）。`cmd_geo.zig` 以有序集合存储 52-bit geohash（26 bit×2 交错，与 Redis 分数一致）实现 10 条 GEO 命令：haversine 距离、m/km/ft/mi 单位、11 字符 geohash、FROMMEMBER/FROMLONLAT + BYRADIUS/BYBOX、ASC/DESC、COUNT [ANY]、WITHCOORD/WITHDIST/WITHHASH、STORE/STOREDIST（`_RO` 禁止 STORE、STORE 与 WITH* 冲突报错）。随后将 GEO 全部改为经 `GarnetApi` 执行：`api_types.zig` 增加 `ZSetEntry`/`ZSetOutput`（拥有成员副本，`deinit` 释放）/`ZSetUpsert`（含 `overwrite`，空 entries 删除目标），`StoreBackend`/`GarnetApi` 新增 `readZSet(sess, alloc, key, out)`（克隆存活 zset 并按成员排序，缺失/类型错误返回空输出）与 `upsertZSet(sess, key, input)`（空 entries 删除目标并 bump 版本；`overwrite=false` 拒绝非 zset，`true` 覆盖任意类型；写入复制成员、按 `expire_at_ms` 设置 TTL 并 bump 版本）；`cmd_geo.zig` 不再导入 `store.zig` 或直接访问分片 store，GEOADD 以 `readZSet` 快照 + 工作副本应用 NX/XX/CH 并保留原 TTL、仅变化时 `upsertZSet(.overwrite=false)`，GEOSEARCHSTORE/GEORADIUS STORE 以 `upsertZSet(.overwrite=true, expire_at_ms=null)` 写入（空结果删除目标），读路径统一 `defer zout.deinit()`。验证：`zig build test` 58/58；`tests/integration.py` 20/20（Debug 与 ReleaseFast）；redis-py RESP2/3 通过；三目标交叉编译通过。已知边界：HLL 仅 dense 编码（不读取 Redis sparse 编码字符串）；GEO 与 zset 共享 52-bit geohash 分值表示并经 `GarnetApi` 的 `readZSet/upsertZSet` 读写（无直接分片 store 访问；GEOADD 为读-改-写快照，大集合成本 O(n)）；GEO 半径/矩形查询为全量扫描 + haversine 计算。
- **M1 第八批扩展（功能与 API 对齐：list/set 迁移 / ZSET 组合命令 / 观测命令）**：`api_types.zig` 新增与 zset 同构的 `ListOutput`/`ListUpsert`/`SetOutput`/`SetUpsert`，`StoreBackend`/`GarnetApi` 新增 `readList/upsertList/readSet/upsertSet`（读路径克隆元素并分别按原序/成员字典序返回，调用方 `deinit`；空集合删除任意类型并忽略 `overwrite`，非空 `overwrite=false` 拒绝非目标类型、`true` 覆盖任意类型，写入复制字节、保留/清除 TTL、bump 版本），`cmd_list.zig`/`cmd_set.zig` 全部命令迁移到该接口且不再直接访问分片 store。`cmd_zset.zig` 新增 7 条命令（`ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP`，CommandId 172–178）：ZDIFF/ZDIFFSTORE 取首 key 分值并按 (score, member) 排序；ZINTER/ZUNION 支持 WEIGHTS/AGGREGATE/WITHSCORES；ZINTERCARD 支持 LIMIT；ZRANGESTORE 支持 BYSCORE/BYLEX/REV/LIMIT、空结果删除目标、覆盖清 TTL 与 `dest == source` 快照安全；ZMPOP 支持 MIN/MAX/COUNT、缺失返回 nil array、保留 TTL 并删除空 key；新命令经 `readZSet/upsertZSet`，附纯逻辑辅助单测 1 项。`specs.zig` 新增 SLOWLOG/LATENCY（CommandId 179/180）、`k_znumkeys`、无键白名单与 `Spec.extractKeys`（供 `COMMAND GETKEYS`），命令总数 172 → 181；`commands.zig` 模块计数 zset 32、server 23，并在 `commands.dispatch` 使用原子快速路径：SLOWLOG/LATENCY 双关时跳过时钟读取，`observeCommand` 仅在超过阈值时取 `slowlog_mu`/`latency_mu`。`server.zig` 增加内存 SLOWLOG 环形缓冲（默认阈值 10,000 µs、长度 128）与 LATENCY 事件样本（事件 `command`，阈值 0 关闭），阈值/长度改为 `std.atomic.Value`；`cmd_server.zig` 实现 `SLOWLOG GET/LEN/RESET/HELP`、`LATENCY LATEST/HISTORY/RESET/HELP`、`COMMAND GETKEYS`（无键命令返回 `ERR The command has no key arguments`，未知命令/arity 错误对齐 Redis）与 CONFIG GET/SET 三个新参数（CONFIG GET 支持多 pattern）。测试：`garnet_api.zig` 新增 list/set 生命周期单测、`specs.zig` 新增 `extractKeys` 单测、`cmd_zset.zig` 新增纯逻辑单测（合计 62 项）；`tests/integration.py` 扩展 LIST/SET TTL 与 STORE 覆盖/空结果断言、ZSET 新命令与 AOF 回放断言，新增 `test_observability` 组（共 21 组）。验证：`zig build test` 62/62；`tests/integration.py` 21/21（Debug 与 ReleaseFast）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准（原子快速路径后）单连接 SET 1,370,583 / GET 1,366,175 ops/sec，1/8/32 客户端 SET 1,496,041 / 2,587,415 / 2,590,647、GET 1,304,013 / 2,654,884 / 2,675,003，较每命令加全局观测锁的初版（32 客户端约 2.22M）恢复，但仍略低于历史区间，归因于默认启用的 SLOWLOG 每命令两次时钟读取与观测计数开销（见 `bench/RESULTS.md`）。已知边界：列表/集合为快照式读写（原地修改 O(n) 拷贝）；既有 25 条 zset 命令、哈希与服务器管理命令仍在迁移期直接访问分片 store；SLOWLOG/LATENCY 为内存态（不写 AOF/不持久化），LATENCY 仅记录 `command` 事件（无分桶直方图）。
- **M1 第九批扩展（API 全量收口与观测增强）**：`api_types.zig` 新增 `HashEntry/HashOutput/HashUpsert/HashSetOutcome/HashDeleteOutcome` 与 `DbStats`/`KeyInfo.memory_bytes`；`StoreBackend`/`GarnetApi` 新增 `readHash/upsertHash`、`hashField/hashLen`、`hashSetFields/hashDeleteFields`（原地增改删字段、保留 TTL、非空写 bump、空写不变更、删空删键）与 `dbCount/flushDb/flushAll/dbStats`；`cmd_hash.zig` 写路径与单字段读路径改用原地/单字段 API（修复 Debug 并发 HSET 整表快照 O(n²) 超时），`cmd_zset.zig` 既有 25 条命令全部改走 `readZSet/upsertZSet`，`cmd_key.zig` 的 `FLUSHDB/FLUSHALL/SELECT` 与 `cmd_server.zig` 的 INFO Keyspace/MEMORY/OBJECT 全部迁移，命令处理器不再直接访问分片 store；新增 `observability.zig`（21 桶微秒直方图与 SLOWLOG/LATENCY sidecar 编解码）、`LATENCY HISTOGRAM [command ...]`（条带原子计数、累计分桶、命令过滤）、`CONFIG GET/SET latency-tracking`、`CONFIG RESETSTAT` 清零直方图、`fast-command`/`command` 事件分类与独立 `slowlog.state`/`latency.state` 持久化（启动加载、RESET/裁剪重写防复活、截断/损坏安全恢复）；测试 74 单测 / 22 集成组，Debug/ReleaseFast 与 redis-py、三目标交叉编译通过。
- **M1 第十批扩展（列表/集合原地增量 API 与写路径迁移）**：`api_types.zig` 新增 `ListPushOutcome`/`ListSetStatus`/`ListRemOutcome`/`ListInsertOutcome`/`ListMoveStatus` 与 `SetAddOutcome`/`SetRemoveOutcome`/`SetMoveStatus`；`StoreBackend`/`GarnetApi` 新增 `listLen`/`listIndex`/`listPush`/`listPop`/`listSet`/`listRem`/`listTrim`/`listInsert`/`listMove` 与 `setLen`/`setIsMember`/`setAdd`/`setRemove`/`setMove`/`setPopRandom`（分片锁内原地增量、保留 TTL、按 Redis 语义 bump、弹空/删空删键；SPOP 由 `randomSeed` 驱动 SplitMix64 洗牌）；`cmd_list.zig`/`cmd_set.zig` 写路径与 O(1) 查询迁移到增量接口，`LRANGE/LPOS` 与集合运算/`*STORE` 保留只读快照；新增 2 项增量写生命周期单测（合计 76 单测），集成新增 `LMOVE`/`SMOVE` 双键 TTL 保留与 `LREM`/`LSET`/`SADD`/`SREM` WATCH 版本回归。
- **M1 第十一批扩展（列表/集合只读路径增量分页）**：`api_types.zig` 新增 `ListRangeView`（借用区间视图）、`ListPosQuery`/`ListPosOutput`、`SetMembersPage`；`StoreBackend`/`GarnetApi` 新增 `listRange`（范围归一化后零拷贝借用）、`listPos`（原地扫描仅收集命中索引，rank 用 i128 防溢出）、`setMembersPage`（哈希表槽位游标分页、超容量游标钳制、页满返回下一页游标）、`setRandomMember`（SplitMix64 选槽借用）与 `setRandomDistinct`（蓄水池采样，仅用结果指针缓冲）；`cmd_list.zig` 的 `LRANGE/LPOS` 与 `cmd_set.zig` 的 `SMEMBERS/SRANDMEMBER/SSCAN` 迁移到增量接口（`SSCAN` 按 64 项栈缓冲分页并累积 MATCH 命中直到 COUNT 或游标 0；`SRANDMEMBER` 负 count 流式、正 count 指针数组去重；集合运算/`*STORE` 保留 `readSet/upsertSet`）；新增 2 项只读增量单测（合计 78 单测），集成新增 `LPOS MAXLEN`、只读命令不 bump WATCH、`SSCAN` 超大游标与 150 成员多页 `SMEMBERS`/`MATCH COUNT` 遍历及 `SRANDMEMBER/SSCAN` WRONGTYPE 断言。
- **M1 第十二批扩展（哈希只读路径增量分页）**：`api_types.zig` 新增 `HashPage`（借用 `HashEntry` 页）；`StoreBackend`/`GarnetApi` 新增 `hashEntriesPage`（HashMap 槽位游标分页、调用方缓冲、空缓冲/空哈希/超容量钳制）、`hashRandomEntry`（SplitMix64 选槽借用字段/值对）与 `hashRandomDistinct`（蓄水池采样，仅用结果缓冲）；`cmd_hash.zig` 的 `HGETALL/HKEYS/HVALS/HSCAN` 改用 `hashLen` + 栈缓冲游标分页、`HRANDFIELD` 改用随机采样 API（正 count 钳制后去重、负 count 流式、空哈希返回 nil/空数组），命令路径不再调用 `readHash`（`readHash/upsertHash` 保留供测试/未来使用）；新增 2 项哈希分页/随机读取单测（合计 80 单测），集成新增读命令不 bump WATCH、`HSCAN` 超大游标、150 字段删 130 后多页遍历、`HRANDFIELD` 边界、过期哈希与 WRONGTYPE 断言。
- **M1 第十三批扩展（集合运算与 `*STORE` 增量读写）**：`api_types.zig` 新增 `SetOpKind{inter, union_, diff}` 与 `SetOpMembers{members, deinit}`（外层数组由调用方 allocator 释放，成员字节借用源集合）；`StoreBackend`/`GarnetApi` 新增 `setOpMembers`（`collectSetPointers` 两阶段先校验类型并触发惰性过期删除、再收集 set 指针，避免同分片过期删除导致外层 map 变动悬垂；missing 视为空集、任一非集合返回 `.wrong_type` 且优先于 missing；union 去重、inter 选最小集合作 driver、diff 遍历首集合）、`setInterCard`（最小集合 driver 计数，`limit>0` 达限提前停止，`limit==0` 不限，不分配结果列表）与 `setReplaceMembers`（空输入删除任意类型目标；已有 set 增量写回：保留命中成员字节、仅删陈旧/复制缺失成员，`ensureTotalCapacity` 后无失败提交，清 TTL 并 bump；非 set 或缺失新建 map + `putEntry`；OOM 前置失败不改目标）；`cmd_set.zig` 删除本地快照结构，命令路径不再调用 `readSet/upsertSet`（保留为测试/未来接口）；新增 2 项单测（合计 82 单测），集成新增 150 成员大集合运算、`dest == source`、WRONGTYPE 优先、STORE WATCH/TTL、过期源集合与 SINTERCARD 边界断言。
- **M1 第十四批扩展（ZSET 与 GEO 增量读写）**：`api_types.zig` 新增 `ZSetPage{entries,next_cursor}`、`ZSetAddStatus/ZSetAddOutcome{status,added,changed}`、`ZSetRemoveStatus/ZSetRemoveOutcome{status,removed}`、`ZSetOpKind{inter,union_,diff}`、`ZSetAggregate{sum,min,max}`、`ZSetOpResult{entries, deinit}`（外层数组由调用方 allocator 释放，成员字节借用源 zset）；`StoreBackend`/`GarnetApi` 新增 `zsetLen/zsetScore`（O(1) 点查）、`zsetEntriesPage`（HashMap 槽位游标分页、调用方缓冲、空缓冲/空集合/超容量钳制）、`zsetRandomEntry/zsetRandomDistinct`（SplitMix64/蓄水池采样）、`zsetAddEntries`（原地增改、按顺序 added/changed、无变化不 bump、保留 TTL/成员字节、OOM 前置失败）、`zsetRemoveMembers`（无匹配不 bump、剩余保留 TTL、删空删键）、`zsetPopMinMax`（(score,member) 排序弹出到拥有 `ZSetOutput`、保留剩余 TTL、弹空删键、OOM 前置失败）、`zsetReplaceEntries`（STORE 增量写回：复用成员字节、清 TTL、bump、空输入删除任意类型、非空覆盖任意类型、dest==source 安全、OOM 前置失败）、`zsetOpEntries`（`collectZSetPointers` 两阶段校验/收集指针避免同分片过期删除悬垂，diff/union/inter + WEIGHTS/AGGREGATE，结果借用成员按 (score,member) 排序、仅外层数组分配、只读不 bump）与 `zsetInterCard`（最小 driver、LIMIT 提前停止、只读不 bump）；`cmd_zset.zig` 与 `cmd_geo.zig` 删除整表快照 helpers，全部 32 条 ZSET 与 10 条 GEO 命令改走增量接口，`ZSCAN` 改为哈希表槽位游标（与 HSCAN/SSCAN 一致），`readZSet/upsertZSet` 保留为测试/未来快照接口（命令路径不再调用）；新增 2 项单测（合计 84 单测），集成新增 ZSCAN 多页/MATCH/超容量游标/missing/过期/WRONGTYPE、ZRANDMEMBER 正负 count/WITHSCORES RESP2+RESP3/0/溢出、ZPOPMIN/ZPOPMAX/ZMPOP count 0/同级排序/TTL/弹空、ZADD 重复成员与 NX/XX/CH、ZINCRBY 0/nan/inf、ZMSCORE 缺键全 nil、四种 STORE dest==source/清 TTL/覆盖/空删、WATCH 只读与无操作写不 bump/修改删除中止事务、过期 ZSET 读取与重建、200 成员大 ZSET 多页遍历/随机/扫描/弹出、GEOADD NX/XX/CH 与重复三元组、无操作 GEOADD WATCH 不变、GEOSEARCHSTORE dest==source 缩减成员/清 TTL/空结果自删断言。
- `Status` 对齐 Tsavorite 操作结果枚举（`Found`/`NotFound`/`InPlaceUpdated`/`CopyUpdated`/`Deleted`/`Created` 等），命令处理器据此产生 RESP 回复；只有真正的异常（OOM、设备 I/O、类型错误）走窄错误集。
- 输入/输出为 tagged union：`Input = union(enum) { set: StringInput, list: ListInput, hash: HashInput, ... }`，`StringOutput`/`ObjectOutput`/`UnifiedOutput` 复用会话输出缓冲（零分配或仅临时 arena）。
- 集群模式通过 `cluster_api.zig` 包装：命令进入前按 key specs 计算槽位、检查所有权、可能重定向；本地执行仍调用同一个 `GarnetApi`（与 Garnet ClusterSession 调本地 API 一致）。

### 3.8 存储引擎：Zig 版 Tsavorite

这是全对齐方案中工程量最大的部分，采用**分阶段替换**（ADR-002）：M1 先把现有内存 `store.zig` 改造为可替换后端并加并发保护；M2 实现目标引擎并切换默认。

#### 3.8.1 统一模型

- **单一 storespace**：每个逻辑 DB 一个 `TsavoriteKV`；键为 `[]const u8`，值为统一记录：
  - **内联字符串记录**（`ValueIsObject = false`）：值字节直接放在日志记录中（小值内联，大值走溢出/分块），支持 SET/APPEND/INCR 等原地或复制更新；
  - **对象记录**（`ValueIsObject = true`）：日志记录保存对象类型、对象 ID（u64）与可选内联小型对象；对象本体在 `ObjectLog` 中。命令按对象类型派发到 `ObjectOp`，与 Garnet `ObjectStoreUpsert/RMW/Delete` 对齐。
- **三种上下文**（对齐 Garnet 的一个 store 三个 SessionFunctions）：
  - `MainStoreOps`（字符串语义：覆盖写、原地追加/计数、删除、测试并设置）；
  - `ObjectStoreOps`（对象 RMW：读取对象 → 应用操作 → 写回/删除/保持）；
  - `UnifiedStoreOps`（类型无关命令如 `DEL/EXPIRE/TTL/TYPE/RENAME/COPY`，先看 `ValueIsObject` 再派发）。
- **记录元数据**（`RecordMeta`）：`expire_at_ms: i64`（0 表示无过期，绝对毫秒时间）、`etag` 可选、`modified: bool`（WATCH Modified 位等价）、对象标志位。过期时间放在记录元数据随记录一起复制/迁移/写 AOF，读取路径 `now >= expire_at_ms` 即视为不存在并触发删除（惰性，版本递增）。另设主动采样过期后台任务（`server/expiry.zig`）对齐 Redis/Garnet 的主动清理语义。

#### 3.8.2 哈希索引与锁

- `HashIndex`：按哈希桶数组组织、开放寻址/链式桶内查找；桶条目包含标签（tag）、日志地址（`LogAddress(u64)`，页号 + 偏移）与状态位；桶条目通过 `std.atomic.Value(u64)` CAS 发布，支持读路径无锁快照。
- **锁模型**（对齐 Tsavorite 桶锁）：
  - **Transient 锁**：单键操作由存储函数在需要写入/RMW 时获取该桶/记录的排他锁（实现为分片 `std.Io.Mutex` 数组：`stripe = hash(key) & (n_stripes-1)`，n_stripes 为 2 的幂且 ≥ CPU 数 × 4）；
  - **Manual 2PL 锁**：事务与多键命令按排序后的键列表一次性获取；排序键为 `(bucket_index, key_bytes)`，保证全局一致的加锁顺序；释放按逆序；
  - 锁只在内存操作期间持有，绝不在 I/O 与网络写期间持有（epoch 保护读取期间允许内存内自旋/CAS）。
- `LogAllocator`：混合日志按“页（page）”管理地址空间；页区分为 **mutable**（可原地更新，受桶锁保护）、**read-only**（已封存，内容不可变；可溢出磁盘）、**immutable**（在磁盘，读取经 Device；可读缓存）。`LogAddress` 为 64 位地址（页索引 + 页内偏移，编码常量集中在 `log_record.zig`）。页大小可配置，按设备扇区对齐。
- **记录格式**（内存 + 磁盘同构，`log_record.zig`）：

```text
+----------------+-------------------+------------------+-------------+------------------+
| RecordInfo u64 | RecordMeta (exp..) | keyLen u32       | valLen u32  | key | value/objref |
+----------------+-------------------+------------------+-------------+------------------+
```

  - `RecordInfo` 用 `packed struct(u64)` 表示 tombstone/invalid/version/record-type 标志（仅内存语义）；落盘与网络序列化由 `disk_log_record.zig` 显式按小端编码，禁止 `@bitCast` 整个结构体；
  - 字符串记录：`value` 为实际字节（可选溢出区）；对象记录：值区保存对象引用头（类型 u8 + object_id u64 + 可选内联长度），对象本体经 `ObjectLog` 存放。

#### 3.8.3 Epoch 保护与记录生命周期

- `sync/epoch.zig` 实现 LightEpoch 等价物：

```zig
pub const Epoch = struct {
    entries: []CacheLinePadded(std.atomic.Value(u64)), // 每线程/每 worker 槽位
    current: std.atomic.Value(u64),

    pub fn enter(self: *Epoch) Guard { ... }          // 发布当前 epoch 到本线程槽位（acquire/release）
    pub fn end(self: *Epoch, g: Guard) void { ... }
    pub fn drain(self: *Epoch) void { ... }            // 等待所有活跃槽位越过旧 epoch
};

pub fn readKey(kv: *TsavoriteKV, sess: *StorageSession, key: ArgSlice, out: *StringOutput) StoreError!Status {
    var g = kv.epoch.enter();
    defer kv.epoch.end(g);
    // 取哈希桶条目 -> 地址 -> 读取内存/只读/磁盘记录；必要时 copy-to-tail 到 mutable 区
    ...
}
```

- **保护语义**：任何可能读取共享记录/释放旧记录的操作都在 epoch 内（或持锁）完成；checkpoint/compaction 通过 `drain` + 状态机阶段等待旧 epoch 参与者退出后再回收/截断日志页（对齐 Tsavorite 的 LightEpoch 与 StateMachineDriver 协作方式）。
- **内存序**（Zig 显式）：`std.atomic.Value` 的 `.acquire`/`.release`/`.acq_rel`/`.monotonic` 明确标注；epoch 槽位发布用 release、扫描用 acquire；计数器用 relaxed；只有需跨线程建立 happens-before 的位置使用 acquire/release。缓存行填充结构体（`align(64)`）用于每线程槽位与热点计数器，防止伪共享。

#### 3.8.4 状态机、Checkpoint、恢复与压缩

- `sync/state_machine.zig` 直接对齐 Tsavorite `StateMachineDriver` 的抽象：
  - `SystemState` 为 `u64`：高 8 位 `Phase`，其余 `Version`；初始 `REST, version 1`；
  - `StateMachine` 定义 `nextState(current) -> SystemState`；
  - `Task` 提供 `globalBeforeEnteringState(next, driver)` 与 `globalAfterEnteringState(next, driver)`；
  - `Driver` 持有当前 `SystemState`（原子发布）、等待 epoch 参与者推进/挂起、执行 phase 钩子。
  - 任务表（对齐 §2.4(3) 的 phase 图）：
    - `VersionChangeSM`：`REST -> PREPARE -> IN_PROGRESS -> REST`（版本 +1）；
    - `HybridLogCheckpointSM`：`REST -> PREPARE -> IN_PROGRESS -> WAIT_FLUSH -> PERSISTENCE_CALLBACK -> REST`；
    - `FullCheckpointSM`：`REST -> PREPARE -> IN_PROGRESS -> WAIT_INDEX_CHECKPOINT -> WAIT_FLUSH -> PERSISTENCE_CALLBACK -> REST`；
    - `IndexCheckpointSM`、`StreamingSnapshotCheckpointSM`、`IndexResizeSM` 按需实现（索引扩容在 M2 可选，先固定容量/自动扩容两周期的简单版）。
- **Checkpoint 流程**（对齐 Garnet 对齐的语义）：
  1. `PREPARE`：暂停新版本变更/事务开始（事务层用 `isInPreparePhase` 等待，见 §3.11）；
  2. `IN_PROGRESS`：版本 +1，封存当前只读区并开始将 mutable 区刷到磁盘/快照；
  3. `WAIT_FLUSH`：等待所有刷盘完成，写 checkpoint 元数据（version、token、覆盖的日志地址），递增 checkpoint version；
  4. `PERSISTENCE_CALLBACK`：清理旧 checkpoint 文件，释放可回收区域；
  5. `REST`：恢复服务。
- **Checkpoint 文件与命名**：`checkpoint.zig` 封装路径与文件名（对齐 multi-db 目录规则）；每个 checkpoint 包含：索引检查点文件、混合日志快照文件、对象日志快照文件、元数据文件（版本/token/verify）；设备扇区对齐写入；写元数据作为提交点（类似 commit record 语义）。
- **恢复（`recovery.zig`）**：启动时按以下顺序：
  1. 读取最新有效 checkpoint 元数据（损坏则回退上一个）；
  2. 恢复索引检查点 → 内存索引；
  3. 恢复混合日志（内存/只读页）与对象日志；
  4. 回放 AOF 中位于 checkpoint 覆盖点 / CCRO 之后的记录（含事务原子性、chunk 记录重组）；
  5. 截断不完整尾部记录；建立新版本与日志 tail。
- **压缩（`compaction.zig`）**：后台循环合并旧日志区间，回收 tombstone 与过期记录；采用“旧区间扫描 + 存活记录复制到新 tail + 更新索引”的移位压缩（ShiftTail 语义），与 checkpoint 协调避免竞态；支持 `--log-compaction` 类型选择（对齐 Garnet 的 LogCompactionType 概念：None / Shift / ShiftRange 等按实现定义）。
- **Revivification（`revivification.zig`，M2 可选、M3 优先）**：按 2 的幂尺寸分箱的空闲记录列表（freelist）+ 链内 tombstone 复用；只对 ≥ 最小尺寸的记录启用；记录回收必须经过 epoch drain 或已确认无读者。

#### 3.8.5 ObjectAllocator 与 ObjectLog

- `object_allocator.zig`：基于页的对象堆分配器（尺寸类 + 对象 ID 映射 `ObjectIdMap`，ID 编码到 `ObjectId` 空间），支持分配/释放/按 ID 获取可变引用；所有访问需持有对象锁或 copy-on-write（对象 RMW 在对象存储回调中在锁内完成，新增对象在提交前不发布）。
- `object_log.zig`：对象序列化落盘格式（版本化 `VersionedObject` 头：格式版本、对象类型、长度、元素数、可选的 CRC64 校验）；**分块序列化**：大对象通过 chunk writer 流式写入/读取（对齐 §2.4(5)(8) 的分块规则与 ring 缓冲思想），接收/回放端用 `PooledChunkList` 等价的分段列表重组，避免整值物化。
- 对象类型编码（`objects/object_serializer.zig`）：
  - List：元素个数 + 每个元素长度前缀；目标 M2 引入分块（chunked list）以限制单条大列表的写放大；M1 沿用当前 `ArrayList([]u8)` 语义；
  - Hash：字段数 + (field, value) 对；Set：成员数 + 成员；ZSet：成员数 + (member, score as IEEE-754 f64 小端位模式)，内存结构替换为 **skiplist + member→score 哈希表**（见 §3.9）；
  - 所有编解码使用显式小端整数 + 长度上限校验，失败返回 `error.CorruptObject`。

### 3.9 对象层（逐步替换 0.1.0 的 `store.zig`）

| 对象 | 0.1.0 现状 | 目标设计 | 里程碑 |
| --- | --- | --- | --- |
| String | `[]u8` 独占切片；完整常用命令 + 位操作扩展（BITOP/BITPOS/BITFIELD(_RO) 已落地） | 统一记录内联/溢出 + `MainStoreOps` 原地/复制更新；位操作保持兼容 | M1/M2/M6 |
| List | `ArrayList([]u8)`（写路径与 O(1) 查询经 `GarnetApi` 原地增量接口，`LRANGE` 走 `listRange` 借用视图、`LPOS` 走 `listPos` 仅收集命中索引） | 支持 L/R 两端 O(1)、索引访问；目标引入分块列表（chunk list）+ 元素压缩编码；`ListOps` 注册到对象回调 | M2 |
| Hash | `StringHashMap([]u8)`（写路径与单字段查询经 `GarnetApi` 原地增量接口，`HGETALL/HKEYS/HVALS/HSCAN` 经 `hashEntriesPage` 槽位游标分页、`HRANDFIELD` 经 `hashRandomEntry/hashRandomDistinct` 原地采样；`readHash/upsertHash` 保留供测试/未来使用） | 保留哈希表实现，加 `HashOps` 与 HSCAN 游标一致性；必要时渐进 rehash（可选） | M2 |
| Set | `StringHashMap(void)`（写路径与 O(1) 查询经 `GarnetApi` 原地增量接口，`SMEMBERS/SRANDMEMBER/SSCAN` 走 `setMembersPage/setRandomMember/setRandomDistinct` 增量读取，集合运算/`*STORE` 经 `setOpMembers/setInterCard/setReplaceMembers` 增量读写，`readSet/upsertSet` 保留为测试/未来快照接口） | 保留 + 整数集合编码优化（可选）；`SetOps`、集合运算复用 | M2 |
| ZSet | `StringHashMap(f64)` + 查询时收集排序（全部 32 条命令已改用增量接口：ZADD/ZINCRBY/GEOADD 经 `zsetAddEntries`，ZREM/范围删除经 `zsetRemoveMembers`，ZPOPMIN/ZPOPMAX/ZMPOP 经 `zsetPopMinMax`，`*STORE` 经 `zsetReplaceEntries`，点查/分页/随机经 `zsetLen/zsetScore/zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct`，集合运算经 `zsetOpEntries/zsetInterCard`，`ZSCAN` 使用哈希表槽位游标；`readZSet/upsertZSet` 保留为测试/未来快照接口） | **skiplist（按 (score, member) 排序）+ 哈希表（member→score）**：O(log n) 范围/秩/ZRANK；`ZSetOps` | M2 |
| Geo | 已落地 `cmd_geo.zig`：基于 ZSet 52-bit geohash 的 10 条 GEO 命令，经 `GarnetApi` 增量接口读写（GEOADD 经 `zsetAddEntries`、点查经 `zsetScore/zsetLen`、范围查询经 `zsetEntriesPage`、STORE 经 `zsetReplaceEntries`；不再调用 `readZSet/upsertZSet`） | 迁入对象层 `objects/geo.zig`，保持 52-bit geohash 分值兼容并按查询形状优化检索 | M1（功能已落地）/M6（分层重构） |
| HyperLogLog | 已落地 `cmd_hll.zig`：`HYLL` dense 编码（12,304 B），PFADD/PFCOUNT/PFMERGE | 迁入 `objects/hll.zig`；评估 sparse 编码与 Redis 格式互通 | M1（功能已落地）/M6（分层重构） |
| Bitmap | 已补齐 SETBIT/GETBIT/BITCOUNT/BITOP/BITPOS/BITFIELD(_RO) | 迁入 `objects/bitmap.zig` 并保持编码语义 | M1（功能已落地）/M6（分层重构） |
| Stream | 未实现 | Garnet 本身 STREAM 支持 0/23，按“对齐 Garnet 支持集”**不列为目标**（预留 `stream.zig` 占位与 ADR） | — |
| JSON/RangeIndex/VectorSet | 未实现 | Garnet 侧属模块/预览特性；列为可选扩展，不作为全对齐必须项 | 可选 |

对象操作统一用 `ObjectOp` tagged union（每个命令一个变体，参数用 `ArgSlice`/数值/范围结构体表示），由 `ObjectStoreOps` 在对象锁内完成“读-改-写回”，保证原子性与类型错误一致。

### 3.10 过期语义

- 存储层在读路径统一执行惰性过期：任何 `read`/`rmw`/`exists`/`ttl` 命中记录时若 `expire_at_ms != 0 && now_ms >= expire_at_ms`，视为不存在并删除记录（递增版本/Modified）；`KEYS/SCAN/RANDOMKEY/DBSIZE/INFO keyspace` 遍历时跳过过期项并（被动地）计数。
- 主动过期：`server/expiry.zig` 后台周期采样各 DB 的过期字典/索引（可在 M2 为带过期记录维护独立索引，避免全表扫描），删除过期键；采样频率、每轮样本数可配置。
- 时间语义：`EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT` 支持 `NX/XX/GT/LT`（0.1.0 已实现）；相对时间一律用单调时钟计算差、绝对毫秒用 `std.Io.Clock.real` 与 `nowMs`；写 AOF/复制时规范化为绝对 `PEXPIREAT`（对齐现有实现与 Garnet 导入字符串的 `arg1` 绝对过期语义）。
- 过期即修改：触发 WATCH 版本失效（对齐 Redis/Garnet 语义，0.1.0 已实现版本保留策略）。

### 3.11 事务与 WATCH（对齐 TransactionManager）

#### 3.11.1 状态与排队

```zig
pub const TxnState = enum { none, started, running, aborted };

pub const QueuedCommand = struct {
    args: []const ArgSlice,      // 指向 session.txn_slab，不单独分配
    spec: *const CommandSpec,    // 排队时已解析（含 key_spec）
};

pub const TxnKeyEntry = struct {
    key_hash: u64,
    lock: enum { shared, exclusive },
};

pub const TransactionManager = struct {
    state: TxnState = .none,
    queued: std.ArrayListUnmanaged(QueuedCommand) = .empty,
    keys: std.ArrayListUnmanaged(TxnKeyEntry) = .empty,
    multi_error: bool = false,

    pub fn queue(self: *TransactionManager, sess: *RespSession, args: []const ArgSlice, spec: *const CommandSpec) CmdError!void { ... }
    pub fn run(self: *TransactionManager, sess: *RespSession) CmdError!void { ... }
    pub fn commit(self: *TransactionManager, sess: *RespSession) void { ... }
    pub fn reset(self: *TransactionManager, unlock: bool) void { ... }
};
```

- **MULTI**：进入 `started`；后续命令（除 `MULTI/EXEC/DISCARD/WATCH/RESET/QUIT` 等控制命令外）：
  1. 校验 arity 与已知命令；未知/语法错误置 `multi_error = true`，后续 `EXEC` 返回 `EXECABORT`；
  2. 把整段请求字节追加进 `sess.txn_slab`（一次复制，避免多份 argv 分配）；
  3. 记录 `QueuedCommand`（`args` 指向 slab、`spec` 指针）；
  4. 通过 `spec.key_spec` 解析键并登记 `TxnKeyEntry`（读/写锁类型，按 `(bucket_index, key)` 去重并排序）；
  5. 回复 `+QUEUED`。
- **EXEC**（`run`，对齐 Garnet `TransactionManager.Run`）：
  1. 若 `multi_error` → 清空队列与 WATCH，返回 `-EXECABORT`；
  2. 等待 checkpoint 退出 `PREPARE`（`isInPreparePhase` 等待循环，与 Garnet 的 checkpoint 一致性策略一致）；
  3. 按排序后的 `TxnKeyEntry` 获取全部键锁（2PL；与单键 Transient 锁共用分片锁数组）；
  4. 用当前版本校验 `watched`（`WatchVersionMap`）：任一被 watch 键版本变化 → `reset(true)` 解锁、清空，返回空数组 `*0`（与 Redis/Garnet 语义一致）；
  5. 写 AOF `TxnStart` 标记；
  6. 置 `running`，按顺序重放队列命令（`from_exec = true`，错误不打断其他命令，每个命令各自回包写入数组）；期间不允许版本切换（读取路径保持同一 `storeVersion`）；
  7. `commit`：解锁全部键、清空队列与 WATCH、置 `none`，写 AOF `TxnCommit` 标记。
- **DISCARD**：清空队列、释放键表、清空 WATCH，置 `none`，返回 `OK`。
- **错误语义**：排队期错误（arity/未知命令）→ `EXECABORT`；执行期错误（如 WRONGTYPE）写入结果数组但不影响其余命令；`RESET`/断连/`SHUTDOWN` 清理事务所有资源（slab、队列、锁、WATCH）。
- **并发纪律**：加锁顺序固定为：排队解析（无锁）→ EXEC 时按排序键加锁（WATCH 校验在同一临界区）→ 执行命令（仅内存操作，不写 socket）→ 解锁 → 发送回复；命令 handler 在事务中不得再次获取同层锁，避免重入死锁。

#### 3.11.2 WATCH / WatchVersionMap

- `sync/watch_version_map.zig`：每 DB 一个哈希表 `key → u64 version`，与记录 `modified` 位配合：
  - `WATCH key`：触发该键记录的 `modified` 清零（对齐 Garnet `ResetModified`）并记录当前版本快照到 `RespSession.watched`（复制键字节到会话所有内存，支持跨命令与多 DB 区分 `(db, key)`）；
  - 写路径：内存记录的原地写/删除只对**被 watch 的键**递增版本（记录 `modified` 位由写路径自动置位，提交后若发现键在 watch 表中则递增版本并清位）；磁盘 copy-update 的 upsert/RMW 总是递增版本（接受较少见的开销，对齐 Garnet 策略）；
  - `EXEC` 校验：逐项比较版本，任一不等即中止并整体放弃；`UNWATCH`/`DISCARD`/`EXEC`/`RESET` 清空 watched 集合；
  - 过期淘汰视为修改（触发版本变化）；键版本条目在键删除后保留（沿用 0.1.0 已验证语义，保证“观察不存在 → 创建后删除”仍能失效）。

### 3.12 Pub/Sub 与阻塞命令

#### 3.12.1 SubscribeBroker

- `server/pubsub.zig`：`channels: HashMap(channel → list of *SubscribeEntry)`、`patterns: HashMap(pattern → list of *SubscribeEntry)`；订阅条目保存会话指针、客户端 ID、协议版本与名称副本。
- 订阅/退订命令更新表并回复确认（`subscribe/unsubscribe/psubscribe/punsubscribe` 数组；计数规则、无参退订与重复订阅行为保持 0.1.0 已通过 redis-py 的语义）。
- `PUBLISH`：在 `pubsub_mu` 内遍历目标会话并按目标协议版本编码到复用的 `Out`（`message`/`pmessage`），**只入队到各会话的有界发送队列并唤醒写者**，不在锁内写 socket（已消除 `pubsub_mu` 内直写 socket 的过渡例外，降低慢订阅者拖累全局的风险）；队列超限/软超时按 Sender 慢客户端策略断开并计入 `slow_client_disconnects`。
- 模式匹配复用 `common/glob.zig`（`*`、`?`、字符类、取反、范围、转义）。
- `PUBSUB CHANNELS/NUMSUB/NUMPAT` 直接读取注册表快照。

#### 3.12.2 CollectionItemBroker（阻塞命令）

- `server/collection_broker.zig` 对齐 Garnet `CollectionItemBroker`：
  - 数据结构：每个被观察的 key 对应一个 FIFO 观察者队列；观察者 `Observer{ session, keys, deadline, result, state }` 通过 `std.Io.Semaphore` 或 `std.Io.Condition` 等待；
  - 事件：`NewObserverEvent`（新阻塞命令进入：按 key 顺序尝试立即分配元素；无可用则登记各 key 队列）、`CollectionUpdatedEvent`（写命令完成后若该 key 有观察者，尝试把元素分配给下一个观察者）、`SessionDisposed`；
  - 主循环：后台任务从事件队列取出事件串行处理（保证“分配”原子且公平）；找到元素时写回观察者结果并唤醒等待线程；等待方按超时（`std.Io.Clock` + `std.Io.sleep` 或条件变量定时等待）返回 `nil`；
  - 支持命令：`BLPOP/BRPOP/BLMOVE/BRPOPLPUSH/BLMPOP/BZPOPMIN/BZPOPMAX/BZMPOP`（按 Redis 语法与返回格式）；`WAIT` 由复制模块处理（等待副本 ACK），不经过集合 broker；
  - 会话销毁调用 `handleSessionDisposed`，标记并唤醒，主循环不再向其分配元素，避免悬垂指针。

### 3.13 AOF（对齐 TsavoriteLog 与 AOF 记录布局）

#### 3.13.1 模块与职责

| 模块 | 对齐对象 | 职责 |
| --- | --- | --- |
| `aof/aof_log.zig` | TsavoriteLog | 分段追加日志：`reserve(len)` 返回 `LogAddress`、`enqueue(header, key, value, input)`、`enqueueChunked(...)`、`commit()`、`truncate/clearAboveTail`、`scan(from, to)`；支持单物理日志（基础）与多物理子日志（sharded）两种拓扑 |
| `aof/aof_header.zig` | AofHeader.cs | 4 种 header 编解码（16/24/50/58 B）与 flags 位域 |
| `aof/aof_entry_type.zig` | AofEntryType.cs | `AofEntryType` 与 `AofStoreType` 枚举（数值与 Garnet 一致） |
| `aof/aof_processor.zig` | AofProcessor | 回放记录到 `GarnetApi`/存储（含事务原子回放、checkpoint/flush 标记、对象记录、类型无关记录） |
| `aof/aof_chunk.zig` | AofChunkedRecordReader / ChunkedAccumulator / PooledChunkList | 分块编码/解码、续块标志、按 header 预分配重组 |
| `aof/commit_manager.zig` | ILogCommitManager / DeviceLogCommitCheckpointManager | fast-commit 记录与 `log-commits/commit.<n>` 元数据文件；节流（默认 1000）；begin address 移动时强制写 |
| `aof/log_scan.zig` | TsavoriteLogScanIterator | 页边界、零长度 padding 识别、尾部截断 |
| `aof/backpressure.zig` | AofBackpressure | 每 sublog watermark/预算/1 ms 轮询；`aof-sync-max-lag-bytes` 运行时可变 |

#### 3.13.2 记录编码（Zig 显式序列化）

**关键 Zig 实践**：Garnet 用 C# `StructLayout(Explicit)` 固定偏移；Zig 结构体含 `i64/i32` 时 `extern struct` 会因对齐插入 padding（例如 4×u8 + i64 + i32 的 `extern struct` 不是 16 B），且直接 `@bitCast` 还依赖本机端序。因此 Zarnet 用**普通结构体 + 定长字节数组编解码函数**：

```zig
pub const AOF_HEADER_BASIC_SIZE: usize = 16;
pub const AOF_HEADER_SHARDED_SIZE: usize = 24;
pub const AOF_HEADER_SINGLE_LOG_TXN_SIZE: usize = 50;
pub const AOF_HEADER_SHARDED_LOG_TXN_SIZE: usize = 58;

pub const AofHeader = struct {
    version: u8,
    flags: u8,
    op_type: aof_entry_type.AofEntryType,
    proc_db: u8,
    store_version: i64,
    session_id: i32,
};

pub fn encodeAofHeader(dst: *[AOF_HEADER_BASIC_SIZE]u8, h: AofHeader) void {
    dst[0] = h.version;
    dst[1] = h.flags;
    dst[2] = @intFromEnum(h.op_type);
    dst[3] = h.proc_db;
    std.mem.writeInt(i64, dst[4..12], h.store_version, .little);
    std.mem.writeInt(i32, dst[12..16], h.session_id, .little);
}

pub fn decodeAofHeader(src: *const [AOF_HEADER_BASIC_SIZE]u8) AofHeader {
    return .{
        .version = src[0],
        .flags = src[1],
        .op_type = @enumFromInt(src[2]),
        .proc_db = src[3],
        .store_version = std.mem.readInt(i64, src[4..12], .little),
        .session_id = std.mem.readInt(i32, src[12..16], .little),
    };
}
```

- **flags 常量**：`AOF_HEADER_TYPE_MASK = 0b0111`、`AOF_CHUNKED_RECORD_FLAG = 0b0100`、`AOF_UNSAFE_TRUNCATE_LOG_FLAG = 0b1000`；`AofHeaderType` 枚举值：Basic=0、Sharded=1、SingleLogTxn=2、ShardedLogTxn=3、BasicChunk=4、ShardedChunk=5。
- **entry 框架**：每 entry 前置 entry-length prefix（长度字段）；commit record 长度前缀为负（payload 为序列化 `TsavoriteLogRecoveryInfo`：BeginAddress、UntilAddress、CommitNum、Cookie）；后续 entry 的扫描按页/记录长度推进。
- **body 布局**：header 后依次拼 key、value、input，其中 key/value 为 SpanByte 框架（4 字节小端长度 + 字节），input 为原始序列化输入（RMW 或 Upsert-with-input）。对象值写对象引用/序列化对象；大对象走 chunk。
- **写入拓扑**：单日志模式用 Basic header；启用分片（多物理 AOF）时每键用 Sharded header（带 `sequenceNumber` 跨子日志排序）；事务/checkpoint/flush 等协调操作用 transaction header（`participantCount` i16 + `replayTaskAccessVector` 32 B 位图）。Zarnet M3 先实现单物理日志（Basic + SingleLogTxn），分片日志作为 M5/M6 扩展（与存储分片共用配置）。
- **操作类型映射**：
  - 字符串覆盖写/新建：`StoreUpsert`（0x00）；字符串部分更新/计数：`StoreRMW`（0x01）；删除：`StoreDelete`（0x02）；
  - 对象类型：`ObjectStoreUpsert/RMW/Delete`（0x10/0x11/0x12）；统一记录：`UnifiedStoreStringUpsert/ObjectUpsert/RMW/Delete`（0x70–0x73）；
  - 事务：`TxnStart/TxnCommit/TxnAbort`（0x20–0x22）；checkpoint：`CheckpointStartCommit/EndCommit`（0x30/0x32）；flush：`FlushAll/FlushDb`（0x60/0x61）；自定义服务器端事务：`StoredProcedure`（0x50）。
- **相对时间与随机命令规范化**（沿用 0.1.0 语义）：SET 带 EX/PX → `SET key value` + `PEXPIREAT key abs_ms`；SETEX/PSETEX 同理；GETEX 仅带过期/PERSIST 时补写；EXPIRE 家族统一写 `PEXPIREAT`；SPOP 写实际弹出的 `SREM`；跨 DB 自动前置 `SELECT db` 记录（或使用 proc/db 字段表达，二者在 M3 设计文档中选定，前者兼容旧客户端语义，后者对齐 header 字段，推荐写入 `proc/db` 并保留 `SELECT` 记录用于回放辅助）。
- **分块规则**：`IsChunkable(key, value, input)` = `key.TotalSize + value.TotalSize + inputSerializedLength > MinPartialAllocSize`（常量可配置，对齐 TsavoriteLog.MinPartialAllocSize 语义）；span 值直接写出，无需 ring；对象值经 ring 缓冲（大小对齐 Garnet `ChunkedObjectRingBufferSize` = 4 MB）分块写出；每块带 chunk header（续块标志）并复用 `MigrationRecordSpanType.ChunkedLogRecord` 的 continuation 语义；回放端 `ChunkedAccumulator` 预分配并按段重组（`ReadOnlySequence` 等价：分段列表 `ChunkList`）。

#### 3.13.3 Fast commit 与恢复

- **提交策略**：默认启用 fast-commit 模式（对齐 Garnet AOF 始终 fast-commit）：写入 commit record（负长度前缀 + 序列化 `TsavoriteLogRecoveryInfo`）并 flush 到日志设备；`commit_manager.zig` 每 `fast-commit-throttle`（默认 1000）次提交写一次 `log-commits/commit.<n>` 元数据文件，begin address 前移时强制写。支持同步策略配置（always/everysec/no 的等价实现，映射为 flush/fsync 调用点；Zig 使用 `std.Io.File.sync`）。
- **恢复流程（`aof_log.recover` + `aof_processor`）**：
  1. 读取最新可读的 commit 元数据文件（损坏则跳过到更旧的一个；无元数据则从头扫描）；
  2. 元数据给出 `BeginAddress/UntilAddress/CommitNum`；从 `UntilAddress` 向前扫描日志；
  3. 跳过页尾 padding（页首之外出现零长度字段 → 跳到下一页；余页必须全零）；
  4. 遇到无效记录（撕裂写）或数据结束即停止，记录有效尾边界；读错误明确失败（除非配置容忍设备故障）；
  5. 按记录顺序回放：`StoreUpsert/RMW/Delete`、`ObjectStore*`、`UnifiedStore*`、`TxnStart` → 命令序列 → `TxnCommit`/`TxnAbort`（无提交标记的未完成事务丢弃）、checkpoint/flush 标记；对象 chunk 先重组；
  6. 截断到有效边界，设置新 `storeVersion/offset` 继续追加，写入首个新 commit（如需要）；
  7. 恢复返回 `RecoveredCookie`（与 replication-id/checkpoint-version/offset 关联，供复制使用）。
- **多 DB AOF**：每个 `GarnetDatabase` 拥有自己的 AOF 文件（`AOF` / `AOF_i`）与 `AofLog` 句柄（或共享一个 `AofDevice` 下的分区）；`StoreWrapper.aofCommit` 对每个 DB 分别提交并聚合结果；回放按 DB 分别进行，DB 索引由路径后缀确定。
- **背压（`aof/backpressure.zig`）**：
  - `aof-sync-max-lag-bytes` > 0 时启用：整日志预算均分到物理 sublog；每个 sublog 有 64 B 对齐的已发送 watermark（原子值，无副本时为 `maxInt(u64)`）；追加者在 `reserve` 前比较 `tail - watermark > perSublogBudget`，超过则每 1 ms 轮询等待（`std.Io.sleep` 1ms）；
  - shipping 端按 `max(1, perSublogBudget / 8)` 字节增量发布 watermark；安全来自追加者自测 tail 与 watermark 差，watermark 陈旧只会更保守；
  - 副本侧 `AofReplayMaxLagBytes` 限制回放滞后；网络/对象侧由 `MemoryBudget` 施加总预算。
- **与 0.1.0 的兼容**：0.1.0 的 RESP 文本 AOF（`appendonly.aof`）不作为目标格式；M3 提供一次性检测与转换（读取旧文本 AOF 回放到新 store 后生成二进制 AOF，旧文件改名备份），否则新版本拒绝加载旧格式并给出明确错误与迁移命令（ADR-001、ADR-007）。

### 3.14 集群、迁移、复制与故障转移

#### 3.14.1 ClusterProvider 与槽位

```zig
pub const HashSlot = u16; // 0..16383

pub const ClusterProvider = union(enum) {
    none: NoCluster,
    cluster: ClusterState,

    pub fn keySlot(self: ClusterProvider, key: []const u8) HashSlot { ... }
    pub fn routing(self: ClusterProvider, key: []const u8, is_write: bool, asking: bool) Routing { ... }
};

pub const Routing = union(enum) {
    local,
    moved: struct { slot: HashSlot, addr: NetAddr },
    ask: struct { slot: HashSlot, addr: NetAddr },
    migrating: struct { slot: HashSlot },
    crossslot: void,
    tryagain: void,
};
```

- **槽计算**：`common/crc16.zig` 实现 CRC-16-CCITT（多项式 0x1021 查表）并 `& 0x3FFF` 映射到 16384 槽；支持 hashtag：取键中第一个 `{` 与其后第一个 `}` 之间非空子串参与哈希，否则哈希整个键（与 `HashSlotUtils.cs` 行为一致）。
- **ClusterState**：`my_id: [40]u8`（40 位 hex 节点 ID）、`config_epoch: u64`、`nodes: []Node`（node id、ip/port、config epoch、role primary/replica、primary_id、link state、slot 位图/区间集合）、`slot_states`：每槽位记录 `owner` 与可选 `importing_from`/`migrating_to`；本地持久化于 `<checkpointdir>/cluster/`（配置版本与分片信息随写原子替换）。
- **gossip**：后台任务按 `gossip-delay` 周期向随机选取的比例（`gossip-sp`）节点发送/合并配置；`cluster-timeout` 控制节点失效判定；节点发现通过 `CLUSTER MEET` 建立连接；配置冲突按 `config_epoch` 解决。
- **路由与重定向**（在 `session/dispatch.zig` 调 `GarnetApi` 前完成）：
  - 多键命令：所有键必须同槽，否则 `-CROSSSLOT Keys in request don't hash to the same slot`；
  - `routing = local`：正常执行；
  - `moved`：`-MOVED slot addr:port`；
  - `migrating`：key 存在且写请求 → `-MIGRATING`（对齐 §2.4(7) 文档行为）；key 不存在 → `-ASK slot addr:port`；
  - importing 且会话处于 `ASKING` 状态：本地执行（一次性生效的 `asking` 标志在处理命令后清除）；未 `ASKING` 的目标节点按槽归属返回 `MOVED`/`ASK`；
  - 副本只读服务其 primary 的槽：写返回 `MOVED` 到 primary；副本滞后/失联状态按配置返回 `TRYAGAIN`/只读限制。
- **CLUSTER 命令集合**（对齐 Garnet 支持集，27 条）：`CLUSTER NODES/INFO/MYID/KEYSLOT/COUNTKEYSINSLOT/GETKEYSINSLOT/DELKEYSINSLOT/DELKEYSINSLOTRANGE/ADDSLOTS/ADDSLOTSRANGE/DELSLOTS/DELSLOTSRANGE/SETSLOT/SETSLOTRANGE/SET-CONFIG-EPOCH/GET-CONFIG-EPOCH/MEET/REPLICATE/MYSHARDID/SHARDS/SLOTS/MTASKS/SLOTSTATE/RESET/SAVE-CONFIG/FAILOVER/HELP`（具体子命令以 Garnet `commands/cluster.md` 为准，M5 逐条核对）。
- **Failover**：`cluster/failover.zig` 实现 `CLUSTER FAILOVER [FORCE|TAKEOVER|NOFAILOVER|TIMEOUT|PAUSE|AUTO]` 等原语（按 Garnet `commands/cluster.md` 语义逐项核对），但不实现自动选主/仲裁；文档明确要求外部控制面串行化同一复制组的在途 failover 并对旧 primary 做 fencing，Zarnet 只保证 epoch 传播与角色切换的数据一致性原语。

#### 3.14.2 迁移（MIGRATE）

- **命令语法**（对齐 Garnet `migrate` 文档）：
  - `MIGRATE host port key destination-db timeout [COPY] [REPLACE] [AUTH password] [AUTH2 username password] [KEYS key ...]`
  - 槽迁移扩展：`MIGRATE host port "" 0 -1 [COPY] [REPLACE] [AUTH ...] SLOTS slot [slot ...]` 或 `SLOTSRANGE start end ...`；后台任务执行；通过 `CLUSTER MTASKS` 与 `CLUSTER SLOTSTATE <slot>` 观察进度。
- **流程**（对齐 `key-migration.md`）：目标节点 `CLUSTER SETSLOT <slot> IMPORTING <source-id>` → 源节点 `CLUSTER SETSLOT <slot> MIGRATING <target-id>` → 迁移键（源节点按 key 读取、发送记录；目标节点以 `ASKING` 或迁移命令上下文接收）→ 完成后双方 `CLUSTER SETSLOT <slot> NODE <target-id>`；失败用 `STABLE`/`DELKEYSINSLOT` 恢复状态。自动模式在迁移期间禁止写（写返回 `MIGRATING`/`ASK` 由客户端处理），不保证 `ASKING` 路径下的写安全（与 Garnet 文档一致）。
- **记录发送与接收**：
  - 发送缓冲：一个 RESP bulk string，内容为 `recordCount`(i32) + entries；entry 首字节 tag：`1 = LogRecord`、`5 = ChunkedLogRecord`（Zarnet 暂不实现 `2/3/4` 的 VectorSet/RangeIndex 预览编码，遇到时按版本化标记拒绝或忽略并记录）；
  - `LogRecord` 镜像：`disk_log_record.zig` 序列化（inline 部分 + 4 字节小端长度前缀的溢出 key/value + 尾部无长度前缀的 object value）；对象值可直接从缓冲反序列化；
  - 超过发送缓冲上限的记录切分 `ChunkedLogRecord`；接收端 `ChunkedRecordReassembler`：inline 部分连续缓冲、溢出 key/value 预分配、对象值进分段列表；支持 >2 GB 对象；
  - 迁移读取在 epoch 内把记录片段捕获到 `MigrationChunkWriterAccumulator`（Zig 实现名 `MigrationCapture`，见 `cluster/migration_record.zig`），出 epoch 后组装发送（对齐 Garnet “epoch 内捕获、epoch 外发送”）；复制 diskless 路径则在 epoch 内直接流式写入网络发送缓冲。

#### 3.14.3 复制（Replication）

- **模型**：异步 leader-follower，primary 通过 AOF log shipping 传播变更；replica 重放并生成自己的 AOF。支持**全量同步**（diskless 流式 store 快照或 disk-based 传输 checkpoint 文件字节区间）与**部分同步**（本地 checkpoint + 从 CCRO 起追 AOF）。
- **状态三元组**：`replication_id`（随机 40 位 hex，启动/角色变更时生成）、`checkpoint_version`、`replication_offset`（AOF 逻辑地址/偏移）；`REPLICAOF`/`CLUSTER REPLICATE` 建立主从关系（对齐 Garnet `ReplicaOfCommand`/`Cluster REPLICATE`）。
- **同步判定（primary 侧 attach 逻辑）**：比较 replication-id / checkpoint-version / CCRO 覆盖关系；不等则全量，否则部分同步。全量同步期间快照点必须可恢复且不被截断（ODC 锁定 checkpoint 或按需触发 checkpoint）。
- **AOF shipping**：后台 shipper 迭代 AOF 日志页，成批发送到各 replica（发送缓冲/分块规则复用 `disk_log_record` 记录镜像）；replica 按序应用并追加自己的 AOF；写入 checkpoint 标记时主从各自触发 checkpoint；`replication_offset` 随确认推进。
- **FAT / ODC**：`fast-aof-truncate`（内存 AOF 激进截断）配合 `aof-memory` 限制；风险是落后副本可能丢写，故必须配合 ODC/背压（`aof-sync-max-lag-bytes`）使用；Zarnet 实现时把 FAT 明确标注为“性能模式，弱持久性”。
- **disk-based 全量同步**：primary 通过 `CheckpointManager` 读取 checkpoint 文件（main-log / object-log / snapshot / index 等类型），按 `--repl-disk-based-sync-chunk-size`（默认 16m，512 B–512 MiB，向下 2 的幂，扇区对齐）切块，按 `--repl-disk-based-sync-pipeline-depth`（默认 4，1–64，`depth × chunk ≤ 512 MiB`）流水线发送；replica 将文件落盘并恢复后回放 AOF；两参数均支持 `CONFIG SET`，运行时变更只影响新传输，并对中间组合做约束校验（先降 depth 再升 chunk size）。
- **复制与 AOF 背压**：`aof-sync-max-lag-bytes` 控制 primary 等待（`AofBackpressure`）；`aof-replay-max-lag-bytes` 控制 replica 回放滞后；确保内存 AOF 截断模式下落后副本不会静默丢写。
- **WAIT / ROLE / INFO replication**：`WAIT numreplicas timeout` 基于 `REPLCONF ACK` 偏移实现；`ROLE` 与 `INFO replication` 暴露 role/master_link_status/slave_repl_offset/replid/connected_slaves 等字段（对齐 Redis/Garnet 字段集合）。
- **复制异步性边界**：明示 primary 在副本确认前宕机可能丢写；不声称线性一致/同步复制。

### 3.15 安全：AUTH / ACL / TLS

- **Authenticator（`security/auth.zig`）**：策略对象抽象（对齐 Garnet `Auth/IAuthenticator` 多实现）：密码（`requirepass`）、无认证，后续扩展 TLS 证书/ACL 用户密码；`AUTH [username] password` 与 `HELLO ... AUTH` 接入；默认用户规则。
- **ACL（`security/acl.zig`、`acl_parser.zig`）**：
  - `User`：name、enabled、nopass/密码哈希（SHA-256）、命令权限位图/规则集合（allow/deny by command、子命令与类别 `+@category`/`-@category`）、key 模式列表（`~pattern`、`%R~`/`%W~` 读写模式可选）、channel 模式列表（`&pattern`）；
  - `AccessControlList`：用户集合、默认用户；解析 ACL SETUSER 语法（词法 + 规则应用），支持 `ACL CAT/DELUSER/GENPASS/GETUSER/LIST/LOAD/SAVE/SETUSER/USERS/WHOAMI`（对齐 Garnet 支持的 10 条；`DRYRUN/HELP/LOG` 标记为不支持，与 Garnet 一致）；
  - 执行点：会话认证后绑定 `user`；`dispatch` 在命令执行前检查命令权限、键/通道模式匹配（使用 `common/glob.zig`）；ACL 规则持久化（`aclfile`/`CONFIG REWRITE`）；`AUTH`/`RESET` 更新会话用户；认证失败计数。
- **TLS（`net/tls.zig`，M6）**：对齐 Garnet 的 TLS 传输能力（证书、私钥、可选客户端认证）；由于 Zig 0.17.1 的 `std.crypto.tls` 只提供客户端，服务端 TLS 需要引入受控 C 库（OpenSSL/mbedTLS）或自研（不推荐，ADR-006）；接口隔离在 `net/tls.zig` 的 `Channel` 中，使存储/处理层无感知。

### 3.16 扩展性：Lua 与自定义命令

- **Lua（`scripting/`，M6）**：
  - 对齐 Garnet 支持的 SCRIPTING 命令集（`EVAL/EVALSHA/SCRIPT LOAD/EXISTS/FLUSH` 等；Garnet 共 5 条支持，具体以 `commands/scripting-and-functions.md` 为准）；
  - `lua_runner.zig`：嵌入 Lua 5.4（vendor C 源码、`build.zig` 以 `addCSourceFile` 构建，通过 `@cImport` 绑定；ADR-006）并限制库（禁用 `os.execute/io/package`，提供 `redis.call/pcall/error_reply/status_reply/sha1hex/LOG` 等 Redis 兼容 API）；脚本执行在原子上下文内（脚本视为单个原子命令），通过 `GarnetApi` 操作，禁止脚本内直接访问存储；脚本缓存按 SHA1 存于内存，`SCRIPT FLUSH` 清空；超时/错误语义对齐 Redis/Garnet。
  - 备选方案（若拒绝外部 C 依赖）：暂缓实现 scripting，明确在兼容性文档标注不支持，不用不完整解释器冒充兼容。
- **自定义命令与服务器端事务（`extensions/`，可选 M6+）**：
  - Garnet 支持 C# 动态/静态自定义命令、对象操作与服务器端事务（`CustomCommandManager`、`CustomObjectFactory`、`CustomTransaction`）；Zig 尚无稳定动态 ABI，Zarnet 采用**编译期注册表**：`extensions/registry.zig` 中声明 `CustomCommand{ name, arity, key_spec, flags, handler }` 与组合多个已有命令的 `CustomTransaction`，随二进制编译；动态加载（C ABI vtable）仅作为未来扩展点，不在全对齐必须范围；元数据可被 `COMMAND` 查询。

### 3.17 可观测性

- **指标（`server/metrics.zig`）**：原子计数器（`std.atomic.Value(u64)` 或每线程局部汇总）：
  - 连接与网络：`connections_received`、`connected_clients`、`network_input_bytes`、`network_output_bytes`、`rejected_connections`、`slow_client_disconnects`；
  - 命令：`commands_processed`、`command_reads`、`command_writes`、按命令名/类别的计数（可选）；
  - 键空间：`keyspace_hits`、`keyspace_misses`、`expired_keys`、`evicted_keys`、每 DB 的 `keys`/`expires`/`avg_ttl`；
  - 持久化/复制：`aof_enabled`、`aof_rewrite_in_progress`（若实现）、`master_repl_offset`、`aof_backpressure_stalls`；
  - 延迟：`SLOWLOG` 环形缓冲（阈值/长度可配）与 `LATENCY` 事件直方图（分桶可选）。M1 第八批已落地内存版 `SLOWLOG GET/LEN/RESET/HELP`、`LATENCY LATEST/HISTORY/RESET/HELP` 与三个 CONFIG 参数（阈值/长度原子化，超过阈值才取锁；LATENCY 当前记录 `command` 事件）；分桶直方图、持久化与统一 `server/metrics.zig` 在 M6 完善。
- **INFO**：分段输出（`server`、`clients`、`memory`、`persistence`、`stats`、`replication`、`cpu`、`commandstats`、`keyspace`、`cluster` 等），字段名对齐 Redis/Garnet 既有客户端期望；采样与缓存（INFO 不应持锁扫描大表；DBSIZE/keyspace 用原子计数 + 惰性修正）。
- **日志**：`std.log.scoped(.zarnet)` 按模块作用域；日志级别可配；禁止在热路径打印日志；错误包含会话 ID、命令名（注意不泄露密码/值）。
- **配置自省**：`CONFIG GET`（含 glob）、`CONFIG SET`、`CONFIG RESETSTAT`、`CONFIG REWRITE`（写回配置文件，支持 JSON/redis.conf）；参数表的可运行时修改标记与校验约束。

### 3.18 配置体系（对齐 Garnet Options）

| 配置项（CLI 形式） | 默认值 | Zarnet 处理 | 备注/约束 |
| --- | --- | --- | --- |
| `-p/--port` | 6379 | TCP 端口 | 集群时同时用于节点通信（对齐 Garnet 同端口） |
| `-b/--bind` | 127.0.0.1 | 绑定地址 | IPv4/IPv6 字面量（0.1.0 行为） |
| `--dir` / `--logdir` | . | 日志工作目录 | 对齐 Garnet LogDir |
| `--checkpointdir` | 默认取 `--dir/logdir` | checkpoint/cluster config 目录 | 多 DB 子目录布局见 §3.6 |
| `--appendonly` | no | 开启 AOF | 等价 Garnet `--aof` |
| `--appendfilename` | appendonly.aof | AOF 文件名 | M3 后建议 `AOF`/`AOF_i` 布局（旧参数兼容映射） |
| `--requirepass` | 无 | 密码认证 | ACL 默认用户密码来源之一 |
| `--databases` | 16 | 等价 `--max-databases` | 仅集群关闭时可用；0.1.0 参数名保留兼容 |
| `--cluster` | off | 启用集群 | 启动集群 Provider 与 gossip |
| `--cluster-timeout` | 按 Garnet 默认 | 节点间通信/失效超时 | 见 Garnet 配置文档 |
| `--gossip-delay` / `--gossip-sp` | 按 Garnet 默认 | gossip 周期 / 每轮抽样比例 | 见 Garnet cluster 文档 |
| `--fast-commit-throttle` | 1000 | commit metadata 写节流 | `AofLog` 使用 |
| `--aof-memory` | 按 Garnet 默认 | 内存 AOF 缓冲上限 | FAT 使用 |
| `--aof-sync-max-lag-bytes` | 按 Garnet 默认 | AOF 背压总预算 | `CONFIG SET aof-sync-max-lag-bytes` |
| `--repl-disk-based-sync-chunk-size` | 16m | 磁盘化全量同步 chunk 上限 | 512 B–512 MiB，向下 2 的幂，扇区对齐；`CONFIG SET` |
| `--repl-disk-based-sync-pipeline-depth` | 4 | chunk 流水线深度 | 1–64，`depth × chunk ≤ 512 MiB`；`CONFIG SET` |
| `--log-compaction` | 按 Garnet 默认 | 日志压缩策略 | `None/Shift/ShiftRange` 等按实现定义 |
| `--logdir`/`--checkpointdir` 等设备选项 | | Device 工厂参数 | M2 设备层 |

- 配置解析（`config/parse_cli.zig`、`parse_file.zig`）先后顺序：命令行 > 配置文件（JSON 完整支持 + redis.conf 子集：`bind`、`port`、`dir`、`appendonly` 等键值对）> 默认值；未知键报错并提示。
- 运行时修改通过 `CONFIG SET` 更新 `ServerConfig`（`std.Io.Mutex`/原子保护），需要重建/重载的参数返回错误（如 `checkpointdir` 不可热改）；约束校验集中在 `config/validate.zig`，与启动校验共用。

## 4. Zig 0.17.1 最佳实践映射

本章给出逐条工程规则。所有规则以已核对的 Zig 0.17.1 标准库 API 为基础（见 §10 验证记录）。

| # | 规则 | 具体做法（Zig 0.17.1） | 适用模块 |
| --- | --- | --- | --- |
| 1 | 入口与依赖注入 | 唯一入口 `pub fn main(init: std.process.Init) !void`；从 `init.gpa`/`init.io`/`init.arena`/`init.minimal.args` 获取资源；禁用全局 allocator、全局 io、全局可变状态 | `main.zig`、`host.zig` |
| 2 | 显式 Allocator 分层 | (a) `init.gpa`：长生命周期（Host、Store、Config、会话对象、对象容器）；(b) `ArenaAllocator`：每连接/每请求 `defer arena.reset(.retain_capacity)` 处理解析、编码临时数据；(c) `BufferPool`/`MemoryBudget`：网络字节块与大块页；(d) `ObjectAllocator`/`LogPageAllocator`：对象与日志页；所有函数显式接收 `Allocator` 或池指针，不隐藏分配 | 全部 |
| 3 | `errdefer` 链与构造 | 每个 `init`/`open`/`create` 在分配后立刻 `errdefer` 释放，按逆序链式回滚；避免 `?T` 部分初始化泄漏；测试用 `std.heap.DebugAllocator` 检查泄漏 | `host.zig`、`tsavorite/*`、`aof/*` |
| 4 | 窄错误集与外部错误映射 | 每个模块声明自定义错误集（如 `StoreError`、`AofError`、`CmdError`），禁止在热路径使用 `anyerror`；最外层 `dispatch` 将错误映射为 RESP 错误字符串；仅内部不变量用 `unreachable`，外部输入错误一律返回错误 | 全部 |
| 5 | 显式 I/O 参数 | 所有阻塞 I/O 传 `io: std.Io`：`std.Io.net.IpAddress.listen/Server.accept/Stream`、`std.Io.Dir`（`createFile`/`openFile`/`createDirPath`/`rename`/`deleteFile`）、`std.Io.File`（`writePositionalAll`/`readPositionalAll`/`setLength`/`sync`/`length`）；严禁绕过 `io` 直接使用 OS 文件/socket API | `net/*`、`aof/*`、`tsavorite/device.zig`、`config/*` |
| 6 | 同步原语 | 使用 `std.Io.Mutex`、`std.Io.RwLock`、`std.Io.Condition`、`std.Io.Semaphore`（禁止旧式 `std.Thread.Mutex` 等）；锁获取顺序文档化：`session 状态 → epoch guard → bucket/stripe lock → 发送队列`；锁不跨 I/O；条件变量等待循环必须复检谓词 | `sync/*`、`storage/*`、`net/sender.zig`、`collection_broker.zig` |
| 7 | 时间与随机 | `std.Io.Clock`（real 用于 TTL 墙钟、monotonic 用于延迟/超时；`now(io)`）；`std.Io.sleep(io, duration, clock)`；`std.Io.random(io, buf)` 用于非安全随机（RANDOMKEY/SRANDMEMBER 采样），`std.Io.randomSecure`（错误集 `RandomSecureError`）用于集群节点 ID/复制 ID/ACL 口令 `GENPASS` | `common/time.zig`、`cluster/*`、`security/*` |
| 8 | 线程与后台任务 | `std.Thread.spawn` + `detach()`/`join()`；Host 维护任务注册表，优雅关闭时 join；后台任务使用 `std.Io.Condition`/`Semaphore` 等待唤醒，避免忙轮询；M3+ 评估 `std.Io.Group`/`std.Io.Threaded` 组织的异步 I/O workers | `host.zig`、`net/*`、`expiry.zig`、`collection_broker.zig` |
| 9 | comptime 元数据与静态分派 | 命令表/枚举/AOF 常量编译期校验；`std.StaticStringMap` 或编译期哈希表做名称查找；`switch (CommandId)` 穷尽；避免运行时字符串链比较 | `protocol/*`、`aof/aof_entry_type.zig`、`cmd/*` |
| 10 | 显式序列化与端序 | 外部格式用 `std.mem.writeInt/readInt(..., .little)` + 定长数组/显式偏移；禁止 `@bitCast` 结构体直写磁盘/网络；`packed struct` 仅用于内存标志（并通过 `@intFromBool`/位操作显式编码）；所有 `@intCast` 前有范围检查；长度上限校验在解析入口完成 | `aof/aof_header.zig`、`tsavorite/{disk_log_record,chunked_record,log_record}.zig`、`protocol/request.zig`、`cluster/migration_record.zig` |
| 11 | 零拷贝与生命周期 | `ArgSlice` 指向接收缓冲，仅在命令处理期间有效；跨命令保留必须复制到所有者内存（WATCH 键、订阅名、MULTI slab）；每个缓冲区有唯一所有者并在模块注释中声明；不得保存指向 `recv` 的字段到长期对象 | `protocol/*`、`session/*`、`pubsub.zig` |
| 12 | 值语义与不可变 | 配置、命令描述、AOF 常量用 `const`/值传递；热路径避免堆分配（输出缓冲/临时列表从池或 arena 复用）；返回错误用值类型（`Status`/`Routing`） | 全部 |
| 13 | 无隐藏分配与资源上限 | 每个请求的临时分配来自请求 arena 并显式重置；大值/大对象走预算与分块；网络/对象/AOF 内存均有预算与拒绝/阻塞路径；连接数与输出缓冲有上限 | `common/memory_budget.zig`、`net/sender.zig`、`aof/backpressure.zig` |
| 14 | 并发内存与原子 | `std.atomic.Value(T)` + 明确内存序（`.monotonic`/`.acquire`/`.release`/`.acq_rel`）；`packed struct` 标志位跨线程修改必须用原子或锁；缓存行对齐避免伪共享；不使用自旋无锁算法除非有形式化理由与压力测试 | `sync/epoch.zig`、`tsavorite/hash_index.zig`、`metrics.zig` |
| 15 | 测试与调试 | 单测放模块内用 `test "..."` 并聚合到 `src/tests.zig`；`zig build test --summary all`；Debug 构建用 `DebugAllocator` 检漏；集成/压力用 ReleaseSafe；协议与恢复路径做 fuzz/故障注入；尽量使用 `std.testing.allocator` | 全部 |
| 16 | 构建与依赖 | 单一 `build.zig` 产出可执行与测试；`build.zig.zon` 只声明必要元数据；不引入第三方 Zig 包；C 依赖（如 Lua/TLS）单独评估并隔离于一个模块；交叉编译矩阵（aarch64-macos、x86_64/aarch64-linux-gnu、x86_64-windows-gnu）每次里程碑验证 | `build.zig`、`build.zig.zon` |
| 17 | 代码组织与文档 | 每个文件头 `//!` 文档注释说明职责与所有者；公共 API 有文档注释；模块边界只通过 `pub` 接口暴露（默认私有）；大文件按 `3.2` 目录拆分，禁止回到 `server.zig` 式大杂烩 | 全部 |

**关于 `std.Io` 的补充**：Zig 0.17.1 的 `std.Io` 将同步与异步抽象统一在同一 `Io` 接口下，`std.Io.Mutex`/`Condition`/`Semaphore`/`RwLock` 是当前推荐同步原语；`std.Io.Reader`/`Writer` 已重构（例如整行读取应使用 `takeDelimiterInclusive` 并自行剥离换行，0.1.0 已验证）。所有新代码以本机工具链源码（`/Users/nx3/DevTools/zig-aarch64-macos-0.17.1/lib/std`）为准，不凭旧版本记忆写 API。

## 5. 现状 → 目标差距矩阵

> 现状基线：Zarnet 0.1.0（提交 `16e8d98`）。数据来源：`docs/ARCHITECTURE.md`、`README.md` 与现有代码核对。

| 领域 | Garnet 目标（对齐基线） | Zarnet 0.1.0 现状 | 差距 | 里程碑 |
| --- | --- | --- | --- | --- |
| 网络缓冲池 | LimitedFixedBufferPool 大小类池 + native 大缓冲 + 增长策略；发送缓冲栈 + throttle | 已落地 `BufferPool` 池化接收缓冲、`MemoryBudget` 原子记账、每连接 `net/sender.zig` 有界异步发送队列（写者线程批量写、硬/软上限 + 看门狗慢客户端策略、`shutdown(.both)` 解除阻塞） | 输出块零拷贝/池化、面向固定 I/O workers 的发送缓冲栈与并发发送 throttle | M1 |
| 网络传输/连接模型 | 可插拔 NetworkHandler，异步完成模型，可选 TLS | 每连接一线程（`std.Thread.spawn`），阻塞读写 | 目标线程模型 + 可插拔传输；TLS 缺 | M1/M3/M6 |
| RESP 解析 | SIMD 快路径 + hash 查表 + ArrayParseCommand | `resp.zig` multibulk/inline 解析、管道、RESP2/3、512MB 校验（已测试） | 增加快速分派路径与更严格的长度/边界校验、零拷贝 `ArgSlice` | M1 |
| 命令表/自省 | `RespCommandsInfo.json` 全字段 + KeySpecs；`COMMAND` 完整 | `specs.zig` 181 条（名称/arity/flags/manual_aof/KeySpec/extractKeys）+`KeySpec.addKeyLocks`；编译期解析 packed `CommandFlags`、`CommandId` 枚举与 `StaticStringMap` O(1) 查表（`lookup/specOf/flagsOf`）；全部 10 个处理器模块 `switch(CommandId)` 静态分派 + `commands.zig` 穷尽 `moduleOf(id)` 路由；`COMMAND GETKEYS` 已按 `extractKeys` 与 `KeySpec` 对齐实现；COMMAND COUNT/LIST/INFO/DOCS 部分支持 | 补子命令/DOCS 与完整 flags 输出、口径对齐 | M1 |
| 命令覆盖 | 支持集约 299 条子命令（含 GEO/HLL/Bitmap/ACL/Scripting/Cluster/Server）；STREAM/FUNCTIONS/MODULE 不支持 | 181 条父命令：字符串（含完整 Bitmap 扩展）/键/列表/哈希/集合/有序集合（含 `ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP`，全部 32 条与 GEO 10 条经增量接口（`readZSet/upsertZSet` 保留为测试/未来接口））/HyperLogLog/GEO/PubSub/事务/服务器（含 `SLOWLOG`/`LATENCY`/`LATENCY HISTOGRAM`/`COMMAND GETKEYS` 与 sidecar 持久化）；全部处理器经 `GarnetApi`（哈希、列表、集合、有序集合与 GEO 增量原地写，`LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN/HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD` 增量分页/采样读，集合运算/`*STORE` 增量读取与增量写回，有序集合/GEO 点查/分页/随机读取与集合运算增量计算）；Streams/ACL/Cluster/Lua/阻塞命令等缺 | 按 Garnet 支持集补齐（§7 M6），不实现 Garnet 不支持的类别 | M5/M6 |
| 并发模型 | 多线程存储、哈希桶锁、epoch、异步网络 | 每连接读线程 + 每连接 Sender 写者线程；64 分片键锁 + 固定锁序，全局 `Server.mutex` 已移除；命令在分片锁内执行，锁内不写 socket | epoch 回收、目标多 worker 网络与线程模型（M2/M3） | M1/M2 |
| 存储结构 | 统一 Tsavorite：混合日志、哈希索引、对象日志、ReadCache、tiered、compaction、revivification、状态机 checkpoint/恢复 | 每 DB `StringHashMap(Entry)`；值与容器独占堆内存；无日志/索引/checkpoint | 整体替换/演进为目标存储引擎（ADR-002） | M2 |
| 有序集合 | 排序集合（按 score/member 有序结构） | 哈希表 + 查询时收集排序（大集合查询 O(n log n)） | 换为 skiplist + 哈希表 | M2 |
| 过期 | 存储元数据 + 惰性/主动 | 惰性淘汰（访问时）+ 遍历跳过；主动过期任务缺 | 记录元数据 expire_at + 主动采样 | M2 |
| 事务/WATCH | TransactionManager：键规格 2PL 锁、AOF TxnStart/Commit 标记、checkpoint Prepare 协调、Modified 位 + 版本表 | 会话复制队列、键版本表 `Database.versions`、EXECABORT、执行期错误隔离、WATCH/UNWATCH | 增加 2PL 键锁（并发安全）、AOF 事务标记、checkpoint 协调、Modified 位；并发语义增强 | M4 |
| 发布订阅 | SubscribeBroker + 异步投递 | `pubsub_mu` 内按目标 proto 编码并只入队到目标 `Sender`（不写 socket）；硬/软上限断开慢订阅者并计数；功能与慢订阅者测试通过 | 独立 `server/pubsub.zig` 模块化、订阅条目与 broker、目标 worker 投递 | M4 |
| 阻塞命令 | CollectionItemBroker 事件循环 | 未实现（BLPOP 等不存在） | 新增集合 broker 与阻塞命令族 | M4 |
| AOF 格式 | TsavoriteLog：16 B 起头家族、EntryType 0x00–0x80、SpanByte 框架、chunked、fast-commit、commit metadata、padding 规则 | RESP 文本 AOF（SET/PEXPIREAT/SREM 等）、启动回放、尾部残缺截断、多 DB 前置 SELECT | 重构为二进制 AOF 与 `AofLog`，保留旧格式迁移工具；补背压 | M3 |
| Checkpoint/恢复 | 状态机驱动 checkpoints + 文件命名 + 索引/日志/对象日志恢复 + CCRO | 仅 `SAVE`/`BGSAVE`/`LASTSAVE` 返回占位结果（无真实快照）；恢复仅 AOF 回放 | 实现状态机、CheckpointManager、恢复与 compaction | M2/M3 |
| 多 DB | SingleDatabaseManager→MultiDatabaseManager、每 DB GarnetDatabase/目录/会话 | `Store.dbs` 16 个 DB + `SELECT`（已实现） | 管理器/独立目录/AOF 文件/DB 会话对齐；集群模式禁用 | M4 |
| 集群 | 16384 槽、CRC16 槽哈希、gossip、MOVED/ASK/MIGRATING/IMPORTING/ASKING、27 条 CLUSTER 子命令、被动控制面 | 未实现 | 完整新增 | M5 |
| 迁移 | MIGRATE（单键/KEYS/SLOTS/SLOTSRANGE）+ 分块记录 + 后台任务/MTASKS/SLOTSTATE | 未实现 | 完整新增 | M5 |
| 复制 | AOF log shipping、全量/部分同步、FAT/ODC、disk-based chunk/pipeline、WAIT/ROLE/INFO replication | 未实现（`ROLE` 仅占位，`WAIT` 仅返回占位） | 完整新增 | M5 |
| 安全 | AUTH 策略 + ACL 10 条命令 + TLS | 单 `requirepass` + AUTH/HELLO AUTH/RESET；CONFIG SET requirepass | 补 ACL 用户与解析器、认证策略；TLS | M6 |
| Lua/扩展 | LuaRunner（EVAL/EVALSHA/SCRIPT）；自定义命令/事务/模块（自定义 C# 扩展） | 未实现 | 按 ADR-006 引入 Lua 或明确不支持；静态扩展注册 | M6 |
| 可观测 | Metrics/INFO 分段/CONFIG/CLIENT/SLOWLOG/LATENCY | 基本 INFO/CONFIG/CLIENT/COMMAND（含 `COMMAND GETKEYS`）/MEMORY/OBJECT/DEBUG/SAVE 等；`SLOWLOG`（GET/LEN/RESET/HELP）、`LATENCY`（LATEST/HISTORY/RESET/HELP，事件 `command`）与 `slowlog-log-slower-than/slowlog-max-len/latency-monitor-threshold` 运行时配置已落地（内存态，阈值原子化、超过阈值才取锁）；已输出 `network_input_bytes/network_output_bytes/slow_client_disconnects` 与三项输出缓冲限制配置 | 补 LATENCY 分桶直方图与持久化、CONFIG REWRITE 真实落盘、统一 metrics 模块 | M1/M6 |
| 内存淘汰 | maxmemory + eviction 策略（Garnet 支持对应命令） | `maxmemory` 仅返回配置值；无淘汰 | 预算 + 淘汰策略（M6，按 Garnet 支持集） | M6 |
| 配置体系 | GarnetServerOptions + JSON + defaults.conf + CONFIG 运行时 | CLI 含端口/绑定/目录/AOF/requirepass/DB 数/输出缓冲限制等 + 部分 CONFIG GET/SET（requirepass、slowlog-log-slower-than、slowlog-max-len、latency-monitor-threshold 动态；CONFIG GET 支持多 pattern） | 完整 Config 类型/文件解析/校验/运行时约束 | M1/M6 |
| 测试 | Garnet.test + cluster 测试 + 基准 | 84 单测（含 `CommandId/CommandFlags` 查表一致性、`moduleOf` 穷尽路由覆盖全部 181 个 `CommandId`、`extractKeys` 键提取、`keyInfo/overwrite/overflow`、`listKeys/liveCount` 过滤排序与 `renameKey/copyKey/moveKey` TTL/版本/冲突、保留的 `readZSet/upsertZSet` 与 `readList/upsertList/readSet/upsertSet` 快照所有权/排序/覆盖任意类型/空写入删除/TTL/过期/版本、`listLen/listIndex/listPush/listPop/listSet/listRem/listTrim/listInsert/listMove` 与 `setLen/setIsMember/setAdd/setRemove/setMove/setPopRandom` 增量写状态/边界/重复成员/TTL/版本、`listRange/listPos/setMembersPage/setRandomMember/setRandomDistinct` 增量只读视图/分页游标/采样/TTL 不 bump、`setOpMembers/setInterCard/setReplaceMembers` 集合运算增量读取（交/并/差、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）与增量写回（保留成员字节复用、重复输入去重、dest==source 别名、覆盖任意类型/TTL 清除/空删/缺失创建/过期目标、FailingAllocator OOM 原子性）、`zsetEntriesPage/zsetRandomEntry/zsetRandomDistinct` 只读增量（点查/分页游标/空缓冲/超容量钳制/随机采样去重/大集合、WRONGTYPE、只读不 bump、借用指针有效、同分片过期两阶段安全）、`zsetAddEntries/zsetRemoveMembers/zsetPopMinMax/zsetReplaceEntries` 增量写（创建/更新/去重计数/不变不 bump/类型错误、删除各状态、弹出顺序/TTL/删空、STORE 复用成员字节/TTL 清除/空删任意类型/dest==source/过期重建、FailingAllocator OOM 原子性）、`zsetOpEntries/zsetInterCard` 集合运算增量读取（交/并/差、WEIGHTS/AGGREGATE、missing/空集合/重复键/大集合、WRONGTYPE 优先、LIMIT 提前停止、版本不 bump）、`hashEntriesPage/hashRandomEntry/hashRandomDistinct` 哈希分页/空缓冲/超容量钳制/采样去重/TTL 不 bump/删除后遍历/空哈希、`readHash/upsertHash/hashField/hashLen/hashSetFields/hashDeleteFields` 原地写与 `dbCount/flushDb/flushAll/dbStats/keyInfo.memory_bytes`、`observability` 直方图与 sidecar 编解码、`server` 直方图/事件分类/sidecar 持久化与重置、`cmd_zset` 范围/字典边界与排序 1 项、Bitmap 位域类型/偏移边界与溢出模式 2 项、HLL 寄存器/哈希/估算/合并/头部 5 项、GEO 编码/精度/距离/单位/geohash/格式化 6 项）、22 组集成（含分片锁压力、慢客户端/软上限看门狗、混合大小写静态路由与 `COMMAND INFO` flags、非热路径迁移 TTL/WRONGTYPE/冲突回归、Bitmap/HLL/GEO 功能对齐组、list/set/zset 新命令与观测命令回归、哈希/ZSET 原地写 TTL 与 WATCH 版本回归、列表/集合增量写双键 TTL 保留与 WATCH 版本回归（含单元素 `LMOVE` 同键旋转、`SPOP 0`、`SMOVE` 同键不 bump）、`LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN` 增量读取（`LPOS MAXLEN`、读命令不 bump WATCH、`SSCAN` 超大游标、150 成员多页遍历、`SRANDMEMBER/SSCAN` WRONGTYPE）、`SINTER/SUNION/SDIFF/SINTERCARD` 与 `*STORE` 增量读写（150 成员交/并/差与 LIMIT、`dest == source`、只读不 bump WATCH、STORE 相同结果仍 bump 并清 TTL、WRONGTYPE 优先、空结果删非集合目标、过期源集合、SINTERCARD 错误参数）、ZSET/GEO 增量读写（ZSCAN 槽位游标多页/超容量游标、ZRANDMEMBER 正负 count 与 RESP2/3、ZADD 重复成员/CH、STORE dest==source/清 TTL/空删、WATCH 不变性、过期 ZSET、200 成员大 ZSET 多页遍历/随机/扫描/弹出、GEOADD 选项与重复三元组、GEOADD 无操作不 bump WATCH、GEOSEARCHSTORE dest==source 缩减/清 TTL/空删）、`HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD` 增量读取（读命令不 bump WATCH、`HSCAN` 超大游标、150 字段删 130 后多页遍历、`HRANDFIELD` 正负 count/`WITHVALUES`/0、过期哈希、WRONGTYPE）、`LATENCY HISTOGRAM`/`latency-tracking`/`CONFIG RESETSTAT`、观测 sidecar 跨重启恢复与 RESET 不复活）、redis-py RESP2/3 通过、`bench/bench.py` 与 `bench/bench_concurrent.py`、`bench/RESULTS.md` 1/4/8/16/32 客户端扩展表；无失败注入/集群/模糊测试 | 增加 fuzz、故障注入、集群/复制 harness、延迟分位数与混合负载基准 | 各里程碑 |

## 6. 现有代码迁移映射

| 现有文件 | 目标归属 | 处置策略 |
| --- | --- | --- |
| `src/main.zig` | `src/main.zig` + `src/host.zig` + `src/config/parse_cli.zig` | 保留入口；参数解析抽出并按 Garnet Options 补齐；listener 循环移入 `net/listener.zig`（Host 驱动） |
| `src/server.zig`（553 行：Config/Aof/Client/Watch/Server/连接循环/发布订阅/AOF 回放） | `config/config.zig`、`server/store_wrapper.zig`、`net/handler.zig`、`session/resp_session.zig`、`server/pubsub.zig`、`aof/aof_log.zig`、`aof/aof_processor.zig` | 拆分；AOF 文本逻辑移入过渡适配器后由 `aof/*` 替换；连接循环改为 `NetworkHandler`；Client 拆为会话状态 + 网络句柄 |
| `src/commands.zig`（263 行：管线） | `session/dispatch.zig` + `cmd/*` | 保留管线语义与测试；改为读取 `CommandSpec`（补 key_spec/aof/flags）；增加 ACL/集群/阻塞钩子点 |
| `src/specs.zig`（224 行） | `protocol/command_table.zig` | 扩展为完整 `CommandSpec` 编译期表 + 查找表；`COMMAND` 由表生成 |
| `src/cmd_string.zig`、`cmd_key.zig`、`cmd_list.zig`、`cmd_hash.zig`、`cmd_set.zig`、`cmd_zset.zig`、`cmd_pubsub.zig`、`cmd_server.zig` | `cmd/basic_commands.zig`、`array_commands.zig`、`admin_commands.zig`、`other_commands.zig`、`cmd/objects/*.zig` | 合并为 Garnet 风格的 Basic/Array/Admin 分组；处理器变薄（解析参数 → 调 `GarnetApi` → `RespWriter`）；旧存储实现先保留适配，M2 后切到 `TsavoriteKV` |
| `src/resp.zig`（207 行：解析 + `Out` 编码） | `protocol/request.zig` + `protocol/response.zig` + `common/resp_write.zig` | 解析产出 `ArgSlice` 零拷贝；编码器改为可复用缓冲的 `RespWriter`（RESP2/3、map/double/nil 规则保留并抽测） |
| `src/store.zig`（417 行：DB/Entry/Value/ZSet/版本） | `objects/value.zig` + `objects/{list,hash,set,zset}.zig` + `storage/session/*` + `storage/tsavorite/*` | ZSet 换 skiplist+哈希；Value 生命周期/结构体迁移到 `objects/`；`Database` 由 `GarnetDatabase` + `TsavoriteKV` 取代；过渡期实现 `MemoryStoreBackend` 满足 `StorageSession` 接口 |
| `src/util.zig`（233 行：glob、解析、浮点格式、范围归一化、inline 分词） | `common/glob.zig`、`common/number.zig`、`common/time.zig`、`protocol/request.zig` | 按职责拆分；解析函数改为返回窄错误集；补单测迁移 |
| `src/tests.zig` | `src/tests.zig` + 各模块内 `test` 块 | 保留聚合；新模块测试按 `3.2` 目录分布 |
| `tests/integration.py`、`tests/redis_py_test.py`、`bench/bench.py` | `tests/`、`bench/` | 保留为回归与基准基线；后续增加 `tests/cluster_test.py`、`tests/crash_recovery_test.py`、`tests/fuzz_resp.py` |

**迁移方法**：先引入 `StorageSession`/`GarnetApi` 接口和 `MemoryStoreBackend`（包装现有 `store.zig` 行为），让命令处理器只面向 API；随后每个里程碑替换一个子系统（并发 → 存储 → AOF → 事务/多 DB → 集群/复制 → 安全/脚本）。任何阶段保持 `zig build test`、`tests/integration.py`、`tests/redis_py_test.py` 全绿。

## 7. 分阶段路线图与验收标准

### M0：基线（已完成，0.1.0）

- 交付：155 命令、RESP2/3、事务/WATCH、Pub/Sub、文本 AOF、过期；`zig build test` 11 项通过、`integration.py` 16 组通过、redis-py RESP2/3 通过；交叉编译三目标通过；单连接 pipeline=100 基准（SET ≈ 61 万 ops/s、GET ≈ 79 万 ops/s，见 README）。
- 退出标准：已满足，作为后续回归基线。

### M1：网络/协议/并发基础（无全局锁）

- 范围：`common/{buffer_pool,memory_budget,resp_write,arg_slice}.zig`、`net/{listener,handler,sender}.zig`、`protocol/*` 零拷贝解析与命令表重构、`sync/striped_lock.zig`、`storage/session` 与 `api/garnet_api.zig` 接口落地（后端先为内存 HashMap）；消除全局 `Server.mutex`：按 DB/分片使用分片锁 + 每键/桶锁；会话写回复走 `Sender` 队列。
- 验收：
  1. 155 命令在 RESP2/RESP3 下回归通过（`integration.py` 扩充、`redis_py_test.py` 双协议通过）；
  2. 并发正确性：8/32 线程并发 `INCR`/`HSET`/`ZADD` 混合压测最终计数精确、无死锁（固定锁序验证）；多客户端 `PUBLISH` 与读写在锁外发送下无阻塞回归；
  3. 内存：DebugAllocator 运行完整测试无泄漏；请求 arena 复用后常驻内存不随请求数增长；
  4. 基准：多客户端吞吐不低于 M0 单连接基线且并发扩展；单连接不退化超过 10%（记录数据）；
  5. 交叉编译矩阵通过；`zig build test` 新增模块单测全绿。
- 退出标准：网关基准对比表存档；`docs/ARCHITECTURE.md` 更新或由本方案接管现状描述。
- **实施进度（第一批，已完成）**：
  - `src/common/memory_budget.zig`：无锁原子预算记账、峰值、可选上限，含并发预留/释放单测；
  - `src/common/buffer_pool.zig`：2 的幂大小类（256 B–1 MiB）、每类 `std.Io.Mutex` 空闲链、缓存上限、预算记账、大块直通，含复用/预算/并发单测；
  - `src/protocol/request.zig`：两遍扫描增量零拷贝解析（multibulk 参数切片指向接收缓冲，inline 走 `util.splitInline`），返回 `need_more`（可丢弃前导空行 `consumed` + 帧长提示 `hint`）、`command`（含 `consumed`）或 `protocol_error`，覆盖逐字节分片、管线、空数组/空行、长度上限与畸形帧单测；
  - `src/net/recv_buffer.zig`：池化接收缓冲，支持数据保留、compaction、仅在写满时按已收字节倍增（单步 ≤8×，上限 `max_frame_len`=1 GiB，不在仅收到头部时预分配整帧）与空闲收缩；
  - `src/server.zig`：连接循环切换到自管接收缓冲 + 增量解析器，请求参数仅在本次命令执行期间有效；`src/specs.zig` 改为编译期排序索引 + 二分查找并编译期查重；
  - 验证：`zig build test` 27/27；`tests/integration.py` 17/17（新增协议分片/大值/协议错误组）；redis-py RESP2/3 通过；三个交叉编译目标通过；Debug 构建集成测试通过；ReleaseFast pipeline=100 基准 SET≈65.7 万、GET≈79.3 万 ops/s（对比 M0 基线约 61 万/79 万，无退化）；
- **实施进度（第二批，已完成）**：
  - `src/sync/striped_lock.zig`：跨所有 DB 共享的 64 分片 `std.Io.Mutex` 数组 `ShardLocks`、键映射 `shardForKey = Wyhash(key) & 63`、位图守卫 `ShardGuard`（升序加锁/逆序释放，支持单键/多键/`addAll`），含映射分布、guard 锁序与 4 线程同键串行化单测；
  - `src/store.zig`：`Database` 拆为 64 个 `Shard`（各自持有 `entries/versions/version_seq`），新增 `entryPtr/takeEntry/liveStats`；`getEntry/remove/putEntry/bumpVersion/watchVersion` 按分片路由；同一键在所有 DB 中共享同一把分片锁，覆盖 `MOVE/COPY` 跨 DB；
  - `src/specs.zig`：新增 `KeyMode/KeySpec/addKeyLocks`，为 155 条命令标注键位置（`range` 支持步长与区间、`numkeys` 支持目标键+可变键数、`all_shards`、`none`），并加单测强制“每条命令要么有键元数据、要么在 29 条无键白名单中”，覆盖 MSET 隔位取键、ZUNIONSTORE/SINTERCARD 截断、FLUSHDB 全分片、MEMORY/OBJECT 第 3 参数与 WATCH 全键；
  - `src/server.zig`：删除全局 `Server.mutex`，拆分为 `shard_locks`、`aof_mu`、`pubsub_mu`、`clients_mu`、`cfg_mu`、`Client.meta_mu`；统计计数与 `lastsave_ms` 改 `std.atomic.Value`；`aofLog` 内部持 `aof_mu`；`requirepass` 通过 `cfg_mu` 辅助函数读写；Pub/Sub 交付保持 `pubsub_mu`（防客户端指针 UAF）并短暂取目标 `meta_mu` 读协议版本；`CLIENT LIST` 持 `clients_mu` 并按 `pubsub_mu → meta_mu` 读取每客户端快照；固定锁序为 `shard_locks → {aof_mu, pubsub_mu, clients_mu, cfg_mu, meta_mu}`、`clients_mu → pubsub_mu → meta_mu`、`pubsub_mu → meta_mu`；
  - `src/commands.zig`：`dispatchLocked` 改为 `dispatch`；普通命令按 `KeySpec` 收集分片并加锁后调用处理器；`EXEC` 预锁 WATCH 键与队列命令键并集（遇到 `.all_shards` 则全部分片），嵌套命令通过 `prelocked` 指针复用 guard 不再重复加锁；`WATCH/EXEC` 版本校验通过 `GarnetApi/StorageSession`；队列/WATCH 状态在 `meta_mu` 下维护；`AOF` 自动记录仍发生在分片锁内；
  - 命令适配：`cmd_key`（`EXISTS/TYPE` 走 API、`RENAME/MOVE` 用 `takeEntry` + `errdefer`、`KEYS/SCAN/RANDOMKEY` 遍历分片、`SELECT` 在 `meta_mu` 下改 `db`）、`cmd_server`（INFO/CLIENT/CONFIG/AUTH/HELLO/RESET 锁域与原子统计、INFO keyspace 用 `liveStats`）、`cmd_pubsub`（加锁辅助函数与频道名副本）、`cmd_hash/list/set/zset`（`entryPtr` 替代直接访问分片 map）；
  - 验证：`zig build test` 36/36；`tests/integration.py` 18/18（新增分片锁压力组：12 线程混合 INCR/HSET/ZINCRBY/SET、8 线程逆序 MSET 防死锁、6 线程 WATCH/MULTI/EXEC CAS 最终值精确）；Debug 构建集成测试通过；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast pipeline=100 基准 SET≈64.9 万、GET≈78.3 万 ops/s（对比第一批 65.7 万/79.3 万在噪声范围内，无退化）；额外跨锁域混合压力测试（Pub/Sub、CLIENT LIST、RESET/AUTH、SELECT/MOVE、CONFIG GET、连接频繁进出）零错误、零挂起；
- **实施进度（第三批，已完成）**：
  - `src/net/sender.zig`：每连接有界异步发送队列 `Sender`（`ArrayList([]u8)` + head 游标、队列字节与写者在途字节分开记账、`soft_since_ms`）；`enqueue` 在 `Mutex` 内检查硬/软上限、复制字节入队并做 `MemoryBudget` 记账、`Condition.broadcast` 唤醒写者，绝不执行 socket I/O；溢出/预算或分配失败时丢弃队列、释放锁后 `stream.shutdown(.both)` 并返回窄错误集 `{Closed, Overflow, OutOfMemory, MemoryBudgetExceeded}`，仅硬/软上限溢出计数 `slow_client_disconnects`；写者线程摘除队头块（计入 `inflight_bytes`）后写 socket、队列空时 flush、完成后累计 `network_output_bytes`；软上限看门狗线程在首次越过软上限时懒启动，无新数据也会在 `soft_limit_seconds` 到期时触发溢出；`stop(.drain)` 有限时等待 `writer_done` 后转 abort，`stop(.abort)` 立即丢弃并 shutdown，`deinit` 释放队列；含 loopback 单测覆盖顺序写/优雅排空、硬上限溢出、abort 丢弃与软上限看门狗。
  - `src/server.zig`：`Client` 内嵌 `Sender` 取代 `out_mu + sendRaw`；`addClient` 启动写者线程并在失败路径停线程/释放（main 对 addClient 失败仅 close stream 一次）；`cleanupClient` 顺序为 `pubsub_mu` 摘订阅 → `clients_mu` 摘注册 → `sender.stop(.drain)`+`deinit` → 释放私有状态 → close stream；正常回复/协议错误/QUIT/SHUTDOWN 均走 `sender.enqueue`（SHUTDOWN 先有限排空再退出）；`pubsubPublish` 在 `pubsub_mu` 内复用 `Out` 按目标 proto 编码后只调用 `target.sender.enqueue`，不再在锁内写 socket；`Server` 新增原子 `network_input_bytes/network_output_bytes/slow_client_disconnects`。
  - 配置与可观测：`Config`/CLI 新增 `--client-output-buffer-limit-hard`（默认 64 MiB，0 不限）、`--client-output-buffer-limit-soft`（默认 8 MiB）、`--client-output-buffer-limit-soft-seconds`（默认 60）；`INFO Stats` 输出三项新指标，`CONFIG GET` 暴露三项配置，`CONFIG RESETSTAT` 归零。
  - 验证：`zig build test` 40/40（新增 `net/sender` 4 项）；`tests/integration.py` 19/19（新增异步发送/慢客户端组：硬上限断开慢订阅者且 PUBLISH 不阻塞、健康订阅者持续收消息、无新发布时软上限看门狗超时断开）；Debug/ReleaseFast 集成测试均通过；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast pipeline=100 基准 SET≈78.3 万、GET≈86.5 万 ops/s（异步批量写后较第二批 64.9 万/78.3 万提升）。
- **实施进度（第四批，已完成）**：
  - `src/specs.zig`：保持 `Spec.flags` 字符串作为 `COMMAND` 自省真源，新增 `CommandFlags` packed 位集（`u32`，8 个布尔标志 + 保留位）由 `comptime` 解析字符串生成（未知 token 编译报错）；新增显式 `CommandId` 枚举（Zig 0.17.1 无 `@Type`），`comptime` 校验字段数/顺序与 `specs` 完全一致并检查名称唯一；`std.StaticStringMap(CommandId).initEnum()` 提供 O(1) 查表，`lookup/specOf/flagsOf/find` 替代原排序索引二分查找；新增静态查表与 flags 一致性单测；
  - `src/commands.zig`：`dispatchInner` 经 `specs.lookup` 取得 `id/spec/flags`；认证例外、`isAllowedInPubSub`、`notQueued`、MULTI/DISCARD/EXEC/WATCH/UNWATCH 控制流、EXEC 队列预锁（`lookup`）与自动 AOF（`flags.write`）改用枚举/位集；`dispatchHandlers` 将 `CommandId` 传给已迁移模块；
  - `src/cmd_string.zig`/`cmd_key.zig`/`cmd_pubsub.zig`：全部命令改为 `switch(CommandId)` 静态分派；字符串/键/PubSub 行为保持回归通过；
  - `src/api/api_types.zig`、`garnet_api.zig`、`store_backend.zig`：新增 `Status.overflow`、`StringUpsert.overwrite`、`KeyInfo`/`keyInfo`；`incrementInt` 使用 `util.parseInt` 并区分非法值与溢出；新增单测覆盖 `keyInfo`、覆盖非字符串、溢出与 `1_0` 非法文本；
  - 命令迁移：`GET/SET/SETNX/SETEX/PSETEX/GETSET/GETDEL/GETEX/MGET/MSET/MSETNX/STRLEN/GETRANGE/SUBSTR/GETBIT/INCR/DECR/INCRBY/DECRBY` 与 `DEL/UNLINK/TOUCH/TTL/PTTL/EXPIRETIME/PEXPIRETIME/PERSIST/EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT` 走 `GarnetApi`（含 SET KEEPTTL 经 `keyInfo`、EXPIRE 过去时间走 `delete`、GETDEL/GETEX 避免借用悬垂）；
  - 基准：`bench/bench.py` 改为预编码管道批次以消除客户端编码瓶颈；新增 `bench/bench_concurrent.py`（每客户端独立键/连接、共享屏障、聚合吞吐）与 `bench/RESULTS.md`（Apple M5 Max 18 核、macOS 27.2.1、Zig 0.17.1、ReleaseFast：单连接 SET 1,440,471 / GET 1,575,000 ops/sec；多客户端 1/4/8/16/32 连接 SET 1.69M→2.65M→2.85M→2.84M→3.41M、GET 1.51M→2.87M→2.94M→2.84M→2.71M ops/sec，8 客户端后受 Python 基准客户端 GIL 限制）；
  - 验证：`zig build test` 41/41；`tests/integration.py` 19/19（Debug 与 ReleaseFast，新增迁移路径回归：SET KEEPTTL 覆盖非字符串并保留 TTL、SET GET 遇非字符串不覆盖、INCR 拒绝 `1_0`、GETEX 缺键、EXPIRE GT/LT 无过期键语义、PERSIST 作用于列表）；redis-py RESP2/3 通过；三目标交叉编译通过；155 条命令在分派模块中均有引用；
- **实施进度（第五批，已完成）**：
  - `src/cmd_list.zig`/`cmd_hash.zig`/`cmd_set.zig`/`cmd_zset.zig`/`cmd_server.zig`：全部命令改为 `switch(CommandId)` 静态分派；模块内复合分支（LPUSH/LPOP/LMOVE、HSET/HMSET、HKEYS/HVALS、集合运算与 `handleSetOp`、ZRANK/ZPOPMIN/ZUNIONSTORE 等）改为枚举比较或直接 prong 合并，移除命令名 `c.eqi(cmd, ...)` 比较；`cmd_server` 其余子命令解析与 `COMMAND` 自省逻辑保持不变；
  - `src/commands.zig`：新增穷尽 `moduleOf(id)`（第五批时为 8 个处理器模块 + 事务控制，第七批扩展为 10 个）把 `dispatchHandlers` 从顺序尝试改为单次路由，编译期强制每个 `CommandId` 恰好出现一次；新增单测验证枚举数量与 `specs` 一致、事务命令恰为 5 条、各模块代表命令映射正确、路由总数等于 155；
  - 测试：`tests/integration.py` 增加混合大小写命令名跨模块路由（`gEt`/`lPuSh`/`LLeN`/`hSeT`/`sAdD`/`zAdD`/`pInG`/`dEl`）与 `COMMAND INFO` flags 断言（`GET`/`GETBIT`/`SET`，验证字符串 flags 真源未变）；
  - 验证：`zig build test` 42/42；`tests/integration.py` 19/19（Debug 与 ReleaseFast）；ReleaseFast 基准复跑单连接 SET 1,392,170 / GET 1,334,290 ops/sec、32 客户端 SET 2,705,495 / GET 2,759,460，处于既有 ±10%–20% 波动范围，未观察到退化；
  - 当时待完成（非热路径迁移已由第六批覆盖）：输出块零拷贝/池化、非热路径命令 `GarnetApi` 迁移、延迟分位数与混合负载基准。
- **实施进度（第六批，已完成）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`：新增 `Status.already_exists`、`KeysOutput` 及 `listKeys/liveCount/renameKey/copyKey/moveKey`，保持借用生命周期、TTL 保留、版本 bump 与冲突状态语义；`copyKey` 先 clone 再查目标防止 rehash 悬垂，冲突路径显式释放克隆值；
  - `src/cmd_string.zig`：`APPEND/SETRANGE/SETBIT/INCRBYFLOAT/BITCOUNT` 迁移到 `GarnetApi`（独立缓冲构造新值 + 回写旧 TTL；空 SETRANGE 不创建键；BITCOUNT 只读；移除本地 `storeString/replaceString` 与对分片 store 的直接访问）；
  - `src/cmd_key.zig`：`KEYS/SCAN/RANDOMKEY` 改用 `listKeys`（排序、过滤、跳过过期、调用方释放键数组）、`DBSIZE` 改用 `liveCount`、`RENAME/RENAMENX/COPY/MOVE` 改用 `renameKey/copyKey/moveKey`（保留校验顺序与错误消息，移除本地 `collectKeys`）；
  - 测试：`garnet_api.zig` 新增 `listKeys` 过滤/排序/过期/空结果/`liveCount` 与 `renameKey/copyKey/moveKey` 冲突/TTL/版本/复合类型深拷贝单测（44/44）；`tests/integration.py` 新增 TTL 保留（`APPEND/SETRANGE/SETBIT/INCRBYFLOAT`）、`WRONGTYPE`/`BITCOUNT` 类型错误、`RENAME/RENAMENX` 同键与缺键、`COPY` 缺源与 TTL、`MOVE` 复合类型与 TTL、空库 `RANDOMKEY` 断言；
  - 验证：`zig build test` 44/44；`tests/integration.py` 19/19（Debug 与 ReleaseFast）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准复跑单连接 SET 1,454,367 / GET 1,502,393 ops/sec，8 客户端 SET 2,896,281 / GET 3,112,707，32 客户端 SET 2,941,511 / GET 3,070,064，处于既有 ±10%–20% 波动范围，未观察到退化；
  - 待完成（M1 剩余）：输出块零拷贝/池化、哈希/既有有序集合/服务器管理命令与 `FLUSHDB/FLUSHALL/SELECT` 的 `GarnetApi` 迁移、延迟分位数与混合负载基准（GEO 已在第七批迁移，列表/集合与新增 zset 命令已在第八批迁移）。
- **实施进度（第七批，已完成；功能对齐）**：
  - `src/specs.zig`/`src/commands.zig`：新增 17 条 CommandId（155–171）与 specs 表项（BITOP/BITPOS/BITFIELD/BITFIELD_RO、PFADD/PFCOUNT/PFMERGE、GEO 10 条）及 `k_arg2_all`；新增 `HandlerModule.hll`/`.geo` 并扩展 `moduleOf` 穷尽路由（string 28、key 25、list 16、hash 16、set 17、zset 25、pubsub 6、server 21、hll 3、geo 10、transaction 5，共 172），路由单测计数同步；
  - `src/cmd_string.zig`：实现 BITOP（AND/OR/XOR/NOT，大小写不敏感；NOT 多源报错；先校验全部源再按最大长度计算，缺失源按零字节补齐；空结果删除 dest 返回 0、非空 upsert 清 TTL）、BITPOS（start/end 负索引归一化与 BYTE/BIT、缺失 key 语义、非法 bit/单位报错）、BITFIELD/BITFIELD_RO（u1..u63/i1..i64、`#` 偏移、先解析全部子命令后执行、解析失败无部分写入、副本上顺序执行、OVERFLOW WRAP/SAT/FAIL、仅写时 upsert 并保留 TTL、缺键不创建、RO 仅允许 GET），全部经 `GarnetApi`；
  - `src/cmd_hll.zig`：Redis 风格 dense HLL（`HYLL` 头 16 B + 16384×6-bit 寄存器 12288 B = 12,304 B），MurmurHash64A seed `0xadc83b19`、52-bit 索引/rank、`alpha_m` 估算 + 小基数线性计数；PFADD（幂等、修改保留 TTL、缺失创建返回 1）、PFCOUNT（多键点阵 max 合并、只读）、PFMERGE（覆盖 dest、合并并校验所有 source、非法 HLL 字符串与 WRONGTYPE 报错），全部经 `GarnetApi`；
  - `src/cmd_geo.zig`：52-bit geohash（26 bit×2 交错，Palermo 分值 3479099956230698 与 Redis 一致）+ haversine（6,372,797.560856 m），实现 GEOADD（NX/XX/CH、先校验全部坐标）、GEODIST、GEOHASH（11 字符）、GEOPOS、GEOSEARCH、GEOSEARCHSTORE、GEORADIUS(_RO)、GEORADIUSBYMEMBER(_RO)，支持 FROMMEMBER/FROMLONLAT、BYRADIUS/BYBOX、ASC/DESC、COUNT [ANY]、WITHCOORD/WITHDIST/WITHHASH、STORE/STOREDIST（`_RO` 禁止 STORE、STORE 与 WITH* 冲突报错）；与 zset 共享 52-bit geohash 表示，第七批时直接操作分片 store，随后改为经 `GarnetApi` 的 `readZSet/upsertZSet` 快照读写（`cmd_geo.zig` 无直接 store 访问）；
  - 测试：`cmd_string.zig` 新增 2 个 Bitmap 位域/溢出单测、`cmd_hll.zig` 新增 5 个单测、`cmd_geo.zig` 新增 6 个单测、`garnet_api.zig` 新增 `readZSet/upsertZSet` 生命周期单测 1 项（合计 58 项，`cmd_string.zig` 已加入 `tests.zig` 导入）；`tests/integration.py` 新增 `bitmap / hyperloglog / geo` 集成组（BITOP/BITPOS/BITFIELD(_RO)/HLL/GEO 全命令、PFMERGE 目标 TTL 保留与错误路径）并更新为 20 组；
  - 验证：`zig build test` 58/58；`tests/integration.py` 20/20（Debug 与 ReleaseFast）；redis-py RESP2/3 通过；三目标交叉编译通过；未运行新的吞吐基准（新命令为功能补齐，不涉及既有热路径改动）。
  - **第七批补充（GEO 经 GarnetApi 执行，已完成）**：GEO 10 条命令全部改走 `GarnetApi`：`api_types.zig` 新增 `ZSetEntry`/`ZSetOutput`/`ZSetUpsert`，`StoreBackend` 实现 `readZSet`（克隆存活 zset 并按成员排序；成员与 slice 由调用方 allocator 分配并在 `ZSetOutput.deinit` 释放；缺失/类型错误返回空输出）与 `upsertZSet`（空 entries 删除目标并 bump 版本；`overwrite=false` 拒绝非 zset，`true` 覆盖任意类型；写入复制成员并 bump 版本）；`cmd_geo.zig` 移除 `store.zig` 导入与全部直接分片 store 访问，读路径通过 `readZSet` 快照，GEOADD 在快照工作副本上应用 NX/XX/CH 并保留 TTL、仅变化时写回，GEOSEARCHSTORE/GEORADIUS STORE 通过 `upsertZSet(.overwrite=true, expire_at_ms=null)` 覆盖写入、空结果删除目标；`tests/integration.py` 补充 GEOADD 保留 TTL、`GEOSEARCHSTORE dest == source` 快照安全、覆盖任意类型并清 TTL、空结果删除任意类型目标回归；`garnet_api.zig` 新增 zset 生命周期单测（58/58）。
- **实施进度（第八批，已完成；功能与 API 对齐）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`：新增 `ListOutput`/`ListUpsert`/`SetOutput`/`SetUpsert` 与 `readList/upsertList/readSet/upsertSet`（读快照由调用方 `deinit`，`readSet` 按成员字典序；空集合删除任意类型目标并忽略 `overwrite`，非空 `overwrite=false` 拒绝非目标类型、`true` 覆盖任意类型；写入复制字节、设置/保留 TTL 并 bump 版本），新增 list/set 生命周期单测各 1 项；
  - `src/cmd_list.zig`/`cmd_set.zig`：全部命令迁移到 `GarnetApi` 快照读写，移除对分片 store 的直接访问；
  - `src/cmd_zset.zig`/`specs.zig`/`commands.zig`：新增 `ZDIFF/ZDIFFSTORE/ZINTER/ZINTERCARD/ZUNION/ZRANGESTORE/ZMPOP` 7 条命令（CommandId 172–178），均经 `readZSet/upsertZSet`；支持 WEIGHTS/AGGREGATE/WITHSCORES/LIMIT/COUNT、BYSCORE/BYLEX/REV、空结果删除目标、TTL 保留/清除与 `dest == source` 快照安全；新增纯逻辑辅助单测 1 项；新增 `k_znumkeys`；模块计数 zset 32；
  - `specs.zig`/`server.zig`/`commands.zig`/`cmd_server.zig`：新增 `SLOWLOG`（GET/LEN/RESET/HELP，默认阈值 10,000 µs、长度 128）与 `LATENCY`（LATEST/HISTORY/RESET/HELP，事件 `command`，阈值 0 关闭），CommandId 179/180，模块计数 server 23；`Spec.extractKeys` 与 `COMMAND GETKEYS`（含无键/未知命令/arity 错误分支）；CONFIG GET/SET 支持 `slowlog-log-slower-than`/`slowlog-max-len`/`latency-monitor-threshold`（CONFIG GET 支持多 pattern）；观测阈值/长度改为 `std.atomic.Value`，`commands.dispatch` 在 SLOWLOG/LATENCY 双关时跳过时钟读取，`observeCommand` 仅在超过阈值时取 `slowlog_mu`/`latency_mu`；`specs.zig` 新增 `extractKeys` 单测 1 项；
  - 测试：`garnet_api.zig` 新增 list/set 生命周期单测、`specs.zig` 新增 `extractKeys` 单测、`cmd_zset.zig` 新增纯逻辑单测（合计 62 项）；`tests/integration.py` 扩展 LIST/SET TTL 与 STORE 覆盖/空结果断言、ZSET 新命令与 AOF 回放断言，新增 `test_observability` 组，共 21 组；
  - 验证：`zig build test` 62/62；`tests/integration.py` 21/21（Debug 与 ReleaseFast）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准（原子快速路径后）单连接 SET 1,370,583 / GET 1,366,175 ops/sec，1/8/32 客户端 SET 1,496,041 / 2,587,415 / 2,590,647、GET 1,304,013 / 2,654,884 / 2,675,003，较每命令加全局观测锁的初版（32 客户端约 2.22M）恢复，但仍略低于历史区间，归因于默认启用的 SLOWLOG 每命令两次时钟读取与观测计数开销；
  - 已知边界：列表/集合为快照式读写（原地修改 O(n) 拷贝）；既有 25 条 zset 命令、哈希与服务器管理命令仍在迁移期直接访问分片 store；SLOWLOG/LATENCY 为内存态（不写 AOF/不持久化），LATENCY 仅记录 `command` 事件（无分桶直方图）。
- **实施进度（第九批，已完成；API 全量收口与观测增强）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`/`src/cmd_common.zig`：新增 `HashEntry`/`HashOutput`/`HashUpsert`/`HashSetOutcome`/`HashDeleteOutcome` 与 `DbStats`、`KeyInfo.memory_bytes`；实现 `readHash`（按字段排序的拥有快照）、`upsertHash`、`hashField`（O(1) 借用查询）、`hashLen`、`hashSetFields`（原地增改字段：仅复制变化字段、顺序应用重复字段、分配失败不悬垂、保留 TTL、非空写 bump 版本对齐 Redis HSET、空 entries 不变更且不建键）、`hashDeleteFields`（原地删除并释放、删空删键并 bump、重复字段计一次）、`dbCount/flushDb/flushAll/dbStats` 与 `keyInfo.memory_bytes`（string/list/set/hash/zset 确定性估算）；`cmd_common.zig` 移除 `dbOf` 与 `store.zig` 导入；新增 hash 生命周期/原地写与 keyspace 控制统计单测 2 项；
  - `src/cmd_hash.zig`：`HSET/HMSET/HSETNX/HDEL/HINCRBY/HINCRBYFLOAT` 与 `HGET/HMGET/HEXISTS/HSTRLEN/HLEN` 改用 `hashSetFields/hashDeleteFields/hashField/hashLen`（HINCRBY/HINCRBYFLOAT 先完成校验再单字段写回，错误不创建/修改键），`HGETALL/HKEYS/HVALS/HRANDFIELD/HSCAN` 保留 `readHash` 整表快照（HSCAN 依赖快照已排序）；修复整表快照在 Debug 并发 HSET 下 O(n²) 分配超时；
  - `src/cmd_zset.zig`：既有 25 条命令全部迁移到 `readZSet/upsertZSet`（新增 `snapshotByScore/findEntryIndex/findScore/mapToEntries/writeZSetEntries/handleZSetStoreCombine` 辅助；无变化不写回/不 bump、修改保留 TTL、空结果删键、错误不修改键、`ZUNIONSTORE/ZINTERSTORE` 经快照写回）；删除直接 store 访问与 `lexLess/createZSet/maybeDeleteEmptyZSet`；
  - `src/cmd_key.zig`/`src/cmd_server.zig`：`SELECT/COPY/MOVE` DB 边界改经 `dbCount`、`FLUSHDB/FLUSHALL` 经 `flushDb/flushAll`（保留 ASYNC/SYNC 与全分片锁）；INFO Keyspace 经 `dbCount/dbStats`，MEMORY USAGE 经 `keyInfo.memory_bytes`，OBJECT ENCODING/REFCOUNT/IDLETIME/FREQ 经 `keyInfo`（缺失返回 `ERR no such key`）；
  - `src/observability.zig`/`src/server.zig`/`src/commands.zig`/`src/main.zig`：新增 Redis 7 风格 21 桶微秒直方图（16 条带原子计数、累计前缀和、空桶省略）与 SLOWLOG/LATENCY sidecar 编解码（`ZNSLOW01`/`ZNLAT001`，逐字节截断/损坏恢复单测）；Server 增加 `Config.latency_tracking`（默认 true）、原子直方图计数数组、`getLatencyTracking/setLatencyTracking/clearLatencyHistogram/writeLatencyHistogram`、`fast-command`/`command` 事件分类、`slowlogClear/setSlowlogMaxLen` 与 `latencyClear/latencyClearNames` 持久化、`loadObservabilityState`；顶层 dispatch 传入解析后的 `CommandId`（EXEC 仅按顶层记录一次、未知命令不计直方图、回放期间跳过）；启动在 AOF 回放后加载 sidecar；新增 Server 直方图/事件/持久化单测 5 项与 observability 编解码/桶边界单测；
  - `src/cmd_server.zig` 接线：`LATENCY HISTOGRAM [command ...]`（RESP2/RESP3 map，命令名大小写不敏感、未知忽略、去重）、`CONFIG GET/SET latency-tracking`（yes/no/1/0/true/false，非法值报错）、`CONFIG RESETSTAT` 调用 `clearLatencyHistogram`、`LATENCY RESET` 改用持久化 helper、HELP 增加 HISTOGRAM 行；
  - 测试：`tests/integration.py` 新增哈希/ZSET 原地写 TTL 保留、重复 HSET 仍 bump 与无操作 ZADD 不 bump WATCH 版本断言、`LATENCY HISTOGRAM` 累计分桶/过滤/去重/`CONFIG RESETSTAT` 清零/`latency-tracking` 开关断言，新增 `test_observability_persistence`（独立 sidecar 跨重启恢复与 RESET 不复活），共 22 组；合计 74 单测；
  - 验证：`zig build test` 74/74；`tests/integration.py` 22/22（Debug 与 ReleaseFast，Debug 全量约 5.3s）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准单连接 SET 1,400,750 / GET 1,231,022 ops/sec，1/4/8/16/32 客户端 SET 1,472,347 / 2,792,198 / 3,069,065 / 3,002,674 / 2,920,731、GET 1,219,293 / 3,235,105 / 3,190,041 / 3,274,546 / 2,806,487；
  - 已知边界：列表/集合与既有有序集合仍为整表快照读写（原地修改 O(n) 拷贝）；哈希单字段读写与增量写已原地 O(1)，但 `HGETALL/HKEYS/HVALS/HRANDFIELD/HSCAN` 仍取整表快照；延迟直方图为内存态（不持久化，`CONFIG RESETSTAT` 清零）；SLOWLOG/LATENCY sidecar 为截断重写（非原子 rename）；更大路线缺口保持：Lua/Streams/ACL/TLS/集群与复制、AOF 重写/快照、内存淘汰策略等。

- **实施进度（第十批，已完成；列表/集合原地增量 API 与写路径迁移）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`/`src/cmd_common.zig`：新增 `ListPushOutcome`/`ListSetStatus`/`ListRemOutcome`/`ListInsertOutcome`/`ListMoveStatus` 与 `SetAddOutcome`/`SetRemoveOutcome`/`SetMoveStatus`；实现 `listLen`/`listIndex`（O(1) 借用查询，越界 `.found` + null）、`listPush`（LPUSH 反序前插、仅创建/更新/不变时 bump）、`listPop`（弹出顺序拥有副本、count==0 不变、弹空删键）、`listSet`（无条件 bump 对齐 Redis LSET）、`listRem`（原地压缩、count<0 用 i128 防溢出、无匹配不 bump、删空删键）、`listTrim`（整段范围也 bump、空范围删键）、`listInsert`（pivot 缺失不改）、`listMove`（同键同侧/单元素 `.no_op` 不 bump、跨键先校验目标类型并在缺目标建键后重取源、`.moved/.no_op` 返回拥有副本）、`setLen`/`setIsMember`（O(1)）、`setAdd`（两阶段去重+预留容量后提交、全重复不 bump）、`setRemove`（无匹配不 bump、删空删键）、`setMove`（src==dst 存在 `.no_op`、目标已含成员时仅删源并仅 bump 源、OOM 前不改源）、`setPopRandom`（调用方 seed 的 SplitMix64 洗牌、count>=n 删键、count==0 不变）；所有增量写保留 TTL；`cmd_common.zig` 新增 `randomSeed`；`garnet_api.zig` 新增 list/set 增量写生命周期单测 2 项（合计 76 单测）；
  - `src/cmd_list.zig`/`src/cmd_set.zig`：写路径与 O(1) 查询迁移到增量接口（`LRANGE/LPOS` 与 `SMEMBERS/SRANDMEMBER/SSCAN/SINTER/SUNION/SDIFF/SINTERCARD` 及 `*STORE` 保留 `readList/readSet/upsertSet` 快照；SPOP 保留手动 AOF `SREM` 记录），删除旧快照写辅助（`writeList/snapshotWork/listsEqual`、`seedWork/writeSet`）；
  - 测试：`tests/integration.py` 新增 `LMOVE`/`SMOVE` 跨键 TTL 保留断言与 `LREM` 无匹配不 bump、`LSET` 同值仍 bump、`SADD` 重复/`SREM` 无匹配不 bump、真实 `SADD`/`SREM` 变更 bump 的 WATCH 版本回归，以及单元素 `LMOVE` 同键旋转、`SPOP 0`、`SMOVE` 同键不 bump 断言；合计 76 单测 / 22 集成组；
  - 验证：`zig build test` 76/76；`tests/integration.py` 22/22（Debug 与 ReleaseFast）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准单连接 SET 1,472,418 / GET 1,381,698 ops/sec，1/4/8/16/32 客户端 SET 1,523,192 / 2,421,697 / 2,318,918 / 2,300,813 / 2,427,161、GET 1,331,285 / 2,662,899 / 2,770,077 / 2,841,924 / 2,998,229；
  - 已知边界：列表/集合写路径与 O(1) 查询已原地增量，但 `LRANGE/LPOS`、`SMEMBERS/SRANDMEMBER/SSCAN`、集合运算/`*STORE` 仍取整表快照；既有有序集合仍为哈希表+查询时排序与整表快照（待换跳表）；哈希整表读取仍取快照；延迟直方图为内存态（不持久化）；SLOWLOG/LATENCY sidecar 为截断重写（非原子 rename）；更大路线缺口保持：Lua/Streams/ACL/TLS/集群与复制、AOF 重写/快照、内存淘汰策略等。

- **实施进度（第十一批，已完成；列表/集合只读路径增量分页）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`/`src/cmd_common.zig`：新增 `ListRangeView{items}`（借用区间视图，无拷贝）、`ListPosQuery{rank,count,maxlen}`/`ListPosOutput{indices, deinit}`、`SetMembersPage{members, next_cursor}`；实现 `listRange`（`util.normalizeRange` 后切片借用，无整表快照）、`listPos`（原地扫描收集命中索引，rank 用 i128 防 minInt 溢出）、`setMembersPage`（`StringHashMap` 迭代器槽位游标 `it.index` 分页，`@min(cursor, capacity)` 钳制，页满返回下一起点、结束返回 0，O(page) 内存）、`setRandomMember`（SplitMix64 选槽借用）、`setRandomDistinct`（蓄水池采样，仅用结果指针缓冲，k=min(count,n,buf.len)）；`garnet_api.zig` 新增 2 项只读增量单测（合计 78 单测）；
  - `src/cmd_list.zig`：删除 `readList`/`ReadOutcome` 与未用 `std` 导入；`LRANGE` 改用 `listRange` 直接输出借用切片，`LPOS` 改用 `listPos` 并保留全部 RANK/COUNT/MAXLEN 解析与错误顺序；
  - `src/cmd_set.zig`：`SMEMBERS` 先 `setLen` 再以 128 项栈缓冲循环 `setMembersPage`；`SRANDMEMBER` 正 count 用结果指针数组 + `setRandomDistinct`，负 count 流式 `setRandomMember`（`@abs(@as(i128,n))` 防溢出，seed `+%= 0x9e3779b97f4a7c15`），无 count 用 `setRandomMember`；`SSCAN` 先 `setLen`，64 项栈缓冲按游标分页并累积 MATCH 命中直到 COUNT 或游标 0；`readSet/upsertSet` 保留供集合运算/`*STORE`；
  - 测试：`tests/integration.py` 新增 `LPOS MAXLEN 2` 断言、`LRANGE/LPOS/SMEMBERS/SRANDMEMBER/SSCAN` 只读命令 WATCH 版本不 bump、`SSCAN r 999999` 返回 `[0, []]`、150 成员 `bigset` 多页 `SMEMBERS` 与 `SSCAN MATCH m1* COUNT 7` 完整遍历、`SRANDMEMBER/SSCAN` WRONGTYPE 断言；合计 78 单测 / 22 集成组；
  - 验证：`zig build test` 78/78；`tests/integration.py` 22/22（Debug 与 ReleaseFast，ReleaseFast 额外重复 2 次均 22/22）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准单连接 SET 1,425,609 / GET 1,327,677 ops/sec，1/4/8/16/32 客户端 SET 1,521,530 / 2,474,583 / 2,415,974 / 2,399,693 / 2,580,224、GET 1,319,293 / 2,908,973 / 2,900,444 / 3,056,917 / 3,101,398；
  - 已知边界：集合运算 `SINTER/SUNION/SDIFF/SINTERCARD` 与 `*STORE` 仍经 `readSet/upsertSet` 整表快照；既有有序集合仍为哈希表+查询时排序与整表快照（待换跳表）；哈希整表读取仍取快照；延迟直方图为内存态（不持久化）；SLOWLOG/LATENCY sidecar 为截断重写（非原子 rename）；更大路线缺口保持：Lua/Streams/ACL/TLS/集群与复制、AOF 重写/快照、内存淘汰策略等。

- **实施进度（第十二批，已完成；哈希只读路径增量分页）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`/`src/cmd_common.zig`：新增 `HashPage{entries, next_cursor}`（借用 `HashEntry` 页）；实现 `hashEntriesPage`（`StringHashMap` 迭代器槽位游标 `it.index` 分页，`@min(cursor, capacity)` 钳制，调用方 `HashEntry` 缓冲，页满返回下一起点、结束返回 0，空缓冲/空哈希返回空页 + next 0，O(page) 内存）、`hashRandomEntry`（SplitMix64 选槽借用字段/值对，空哈希返回 null）、`hashRandomDistinct`（蓄水池采样，仅用结果缓冲，k=min(count,n,buf.len)，保持字段/值配对）；`garnet_api.zig` 新增 2 项哈希分页/随机读取单测（合计 80 单测）；
  - `src/cmd_hash.zig`：删除本地 `readHash`/`ReadOutcome` 与 `HashOutput` 使用；`HGETALL` 先 `hashLen` 发出 `mapLen(total)` 再以 128 项栈缓冲循环 `hashEntriesPage`；`HKEYS/HVALS` 同样先 `hashLen` 后 128 项栈缓冲分页输出字段或值；`HSCAN` 先 `hashLen`，64 项栈缓冲按游标分页并累积 MATCH 命中直到 COUNT 或游标 0（超大游标返回 `["0", []]`）；`HRANDFIELD` 正 count 按 `hashLen` 钳制后分配 `HashEntry` 结果缓冲 + `hashRandomDistinct`，负 count 流式 `hashRandomEntry`（i128 防 minInt 溢出、`WITHVALUES` 数组长度防溢出、seed `+%= 0x9e3779b97f4a7c15`），无 count 用 `hashRandomEntry`，空哈希返回 nil/空数组；`readHash/upsertHash` 保留供测试/未来使用（命令路径不再调用）；
  - 测试：`tests/integration.py` 新增 HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD 只读命令 WATCH 版本不 bump、`HSCAN hr 999999` 返回 `[0, []]`、150 字段删除 130 后的多页 HGETALL/HKEYS/HVALS 与 `HSCAN MATCH f01* COUNT 7` 完整遍历、`HRANDFIELD` 正/负 count 与 `WITHVALUES`/`0` 边界、过期哈希读取返回空、`HKEYS/HVALS/HRANDFIELD/HSCAN` WRONGTYPE 断言；合计 80 单测 / 22 集成组；
  - 验证：`zig build test` 80/80；`tests/integration.py` 22/22（Debug 与 ReleaseFast，ReleaseFast 共运行 2 次均 22/22）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准（复跑）单连接 SET 1,332,233 / GET 1,293,252 ops/sec，1/4/8/16/32 客户端 SET 1,428,534 / 2,004,410 / 2,192,230 / 2,207,932 / 2,329,370、GET 1,113,668 / 2,414,096 / 2,188,781 / 2,193,659 / 2,477,227；
  - 已知边界：集合运算 `SINTER/SUNION/SDIFF/SINTERCARD` 与 `*STORE` 仍经 `readSet/upsertSet` 整表快照；既有有序集合仍为哈希表+查询时排序与整表快照（待换跳表）；`readHash/upsertHash` 保留为整表快照接口供测试/未来使用（命令路径不再调用）；延迟直方图为内存态（不持久化）；SLOWLOG/LATENCY sidecar 为截断重写（非原子 rename）；更大路线缺口保持：Lua/Streams/ACL/TLS/集群与复制、AOF 重写/快照、内存淘汰策略等。

- **实施进度（第十三批，已完成；集合运算与 `*STORE` 增量读写）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`/`src/cmd_common.zig`：新增 `SetOpKind{inter, union_, diff}` 与 `SetOpMembers{members, deinit}`（外层数组由调用方 allocator 释放，成员字节借用源集合）；实现 `setOpMembers`（`collectSetPointers` 两阶段：先全量 `getEntry` 校验类型并触发惰性过期删除，再收集 set 指针，避免同分片过期删除导致外层 map 变动悬垂；missing 视为空集、任一非集合返回 `.wrong_type` 且优先于 missing；union 用临时 map 去重、inter 选最小集合作 driver、diff 遍历首集合并查 present 集合；结果外层数组由调用方释放、成员借用源集合，OOM 清理完整）、`setInterCard`（同法收集后选最小集合作 driver 计数，`limit>0` 达限提前停止、`limit==0` 不限，不分配结果列表）与 `setReplaceMembers`（空输入删除任意类型目标并返回 `.deleted`/`.not_found`；已有 set 增量写回：`wanted` 借用 map 去重、收集陈旧成员、预复制缺失成员、`ensureTotalCapacity` 预留容量后无失败提交（删陈旧释放、`getOrPutAssumeCapacity` 加拷贝、清 TTL、bump、`.updated`），OOM 前置失败不改目标；非 set 或缺失新建 map + `putEntry` 清 TTL 并 bump，返回 `.updated`/`.created`）；`readSet/upsertSet` 保留为测试/未来快照接口（命令路径不再调用）；`garnet_api.zig` 新增 2 项集合运算与增量写回单测（合计 82 单测，含 FailingAllocator OOM 原子性、dest==source 保留成员字节复用与过期同分片指针安全）；
  - `src/cmd_set.zig`：删除 `ReadOutcome`/`readSet`/`containsSorted`/`SetOp`/`SetSnapshot`/`SetOpResult`/`computeSetOp`；`handleSetOp` 改用 `SetOpKind` + `setOpMembers`，非 STORE 直接输出成员、STORE 经 `setReplaceMembers` 增量写回后输出结果长度；`handleInterCard` 改用 `setInterCard` 并保持参数解析/错误消息/错误顺序不变；
  - 测试：`tests/integration.py` 新增 150 成员大集合交/并/差与 `SINTERCARD` LIMIT、`SUNIONSTORE/SINTERSTORE/SDIFFSTORE` 的 `dest == source`、只读运算不 bump WATCH、STORE 相同结果仍 bump WATCH 并清 TTL、WRONGTYPE 优先于 missing 且不改 STORE 目标、空结果删除非集合目标、过期源集合按空集合处理、`SINTERCARD` 非法参数断言；合计 82 单测 / 22 集成组；
  - 验证：`zig build test` 82/82；`tests/integration.py` 22/22（Debug 与 ReleaseFast，ReleaseFast 共运行 2 次均 22/22）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准（复跑）单连接 SET 1,391,575 / GET 1,315,066 ops/sec，1/4/8/16/32 客户端 SET 1,481,443 / 2,367,671 / 2,335,435 / 2,359,056 / 2,378,730、GET 1,321,659 / 2,771,743 / 2,879,871 / 2,865,960 / 2,671,845；
  - 已知边界：集合运算与 `*STORE` 已改为增量读写（结果成员借用源集合仅外层数组分配；`readSet/upsertSet` 保留为测试/未来快照接口，命令路径不再调用）；既有有序集合仍为哈希表+查询时排序与整表快照（待换跳表）；延迟直方图为内存态（不持久化）；SLOWLOG/LATENCY sidecar 为截断重写（非原子 rename）；更大路线缺口保持：Lua/Streams/ACL/TLS/集群与复制、AOF 重写/快照、内存淘汰策略等。

- **实施进度（第十四批，已完成；ZSET 与 GEO 增量读写）**：
  - `src/api/api_types.zig`/`src/storage/session/store_backend.zig`/`src/api/garnet_api.zig`/`src/cmd_common.zig`：新增 `ZSetPage{entries,next_cursor}`、`ZSetAddStatus/ZSetAddOutcome{status,added,changed}`、`ZSetRemoveStatus/ZSetRemoveOutcome{status,removed}`、`ZSetOpKind{inter,union_,diff}`、`ZSetAggregate{sum,min,max}`、`ZSetOpResult{entries, deinit}`（外层数组由调用方 allocator 释放，成员字节借用源 zset）；实现 `zsetLen/zsetScore`（O(1) 计数/分值点查）、`zsetEntriesPage`（`StringHashMap` 迭代器槽位游标 `it.index` 分页，调用方 `ZSetEntry` 缓冲，超容量钳制为空页 + next 0，空缓冲/空 zset 返回空页，O(page) 内存）、`zsetRandomEntry/zsetRandomDistinct`（SplitMix64 选槽借用/蓄水池采样，k=min(count,n,buf.len)，仅用结果缓冲）、`zsetAddEntries`（已有 zset 预复制唯一缺失成员并 `ensureTotalCapacity` 后无失败提交：按输入顺序更新分值/插入拷贝、`added/changed` 顺序计数、保留已有成员字节与 TTL、无变化返回 `.unchanged` 不 bump、缺失键新建无 TTL、OOM 前置失败不改目标）、`zsetRemoveMembers`（原地 `fetchRemove` 释放 key；无匹配 `.unchanged` 不 bump；剩余保留 TTL 并 bump `.updated`；删空 `db.remove` + bump `.deleted`）、`zsetPopMinMax`（借用条目按 `(score, member)` 排序，先分配 scratch/popped 再 `fetchRemove` 转移成员所有权到 `ZSetOutput`，min 升序/max 降序、保留剩余 TTL、删空删键、count==0 不变、OOM 前置失败）、`zsetReplaceEntries`（STORE 语义：空输入删除任意类型目标并 bump/`.not_found`；已有 zset 原地复用成员字节、更新分值、删陈旧/复制缺失、清 TTL、bump、`.updated`；非 zset 或缺失新建 map + `putEntry` 清 TTL；`dest == source` 安全；OOM 前置失败不改目标）、`zsetOpEntries`（`collectZSetPointers` 两阶段先校验类型与惰性过期删除再收集活 zset 指针，避免同分片过期删除悬垂；wrong_type 优先于 missing；diff 遍历首 zset、union 临时 map 聚合、inter 选最小 driver，权重按源索引并支持 sum/min/max，结果借用成员按 `(score, member)` 排序并仅分配外层数组、只读不 bump）与 `zsetInterCard`（最小 driver 计数，`limit>0` 达限提前停止，只读不 bump）；`readZSet/upsertZSet` 保留为测试/未来快照接口（命令路径不再调用）；`garnet_api.zig` 新增 2 项单测（合计 84 单测，含 FailingAllocator OOM 原子性、借用指针有效、dest==source 成员字节复用、同分片过期两阶段安全）；
  - `src/cmd_zset.zig`：整体重写删除旧快照 helpers（`readZSetKey/snapshotByScore/mapToEntries/writeZSetEntries/loadSnaps/freeSnaps/findEntryIndex/findScore/diffEntries/combineEntries/interCard/selectFromSnapshot/storeResult(ZSetOutput)`）；全部 32 条命令迁移：ZADD 以 `zsetLen` 判类型 + 逐对 `zsetScore` 预状态决策 + `zsetAddEntries` 应用并取 added/changed（保留重复成员预状态语义与 INCR 输出）、ZREM/范围删除经 `zsetRemoveMembers`、ZSCORE/ZMSCORE 经 `zsetScore`（ZMSCORE 先 `zsetLen` 判类型/缺失）、ZCARD 经 `zsetLen`、ZCOUNT/ZLEXCOUNT/ZRANK/ZREVRANK 经 `zsetEntriesPage` 扫描/计数、ZRANGE 族收集借用条目原地排序、ZINCRBY 经 `zsetScore` + `zsetAddEntries`、ZPOPMIN/ZPOPMAX 经 `zsetPopMinMax`、ZREMRANGEBYRANK/SCORE/LEX 经 `zsetRemoveMembers`、ZUNIONSTORE/ZINTERSTORE/ZUNION/ZINTER/ZDIFF/ZDIFFSTORE/ZINTERCARD 经 `zsetOpEntries`/`zsetInterCard`、ZRANGESTORE 经 `zsetReplaceEntries`、ZMPOP 逐 key `zsetPopMinMax`、ZRANDMEMBER 经 `zsetRandomEntry`/`zsetRandomDistinct`（正/负 count、WITHSCORES RESP2/3 布局、溢出保护）、ZSCAN 经 `zsetEntriesPage` 哈希表槽位游标分页（MATCH/COUNT，超容量/缺失返回 `["0", []]`）；文件尾单测替换为范围/字典边界与排序辅助 1 项；
  - `src/cmd_geo.zig`：新增 `collectGeoEntries` 借用分页收集、`writeStoreDestination` 改走 `zsetReplaceEntries`；GEOADD 以 `zsetLen` 判类型 + 全部坐标校验 + `pending` map 跟踪同命令前序三元组（保留旧工作副本顺序语义、NX/XX/CH、TTL 保留与无变化不 bump）→ `zsetAddEntries`；GEODIST/GEOHASH/GEOPOS 经 `zsetScore/zsetLen` 点查；GEOSEARCH/GEOSEARCHSTORE/GEORADIUS(_RO)/GEORADIUSBYMEMBER(_RO) 经 `collectGeoEntries` + `zsetScore` 成员中心解析，保留原错误顺序、缺失/空结果与 STORE 删除/覆盖/清 TTL 语义；文件不再引用 `readZSet/upsertZSet/ZSetOutput`；
  - 测试：`tests/integration.py` 新增 ZSCAN 槽位游标多页/COUNT/MATCH/超容量/missing/过期/WRONGTYPE、ZRANDMEMBER 正负 count/WITHSCORES RESP2+RESP3/0/缺键/溢出、ZPOPMIN/ZPOPMAX/ZMPOP count 0/TTL/同级排序/弹空删键、ZADD 重复成员与 NX/XX/CH 预状态计数、ZINCRBY 0/nan/inf、ZMSCORE 缺键全 nil、四种 STORE dest==source/清 TTL/覆盖非 zset/空结果删任意类型、WATCH 下只读与无操作写不 bump 且修改性删除中止事务、过期 ZSET 读取与重建、200 成员大 ZSET 多页 ZRANGE/ZRANK/ZCOUNT/ZRANDMEMBER/ZSCAN/ZPOPMIN/ZPOPMAX、GEOADD NX/XX/CH 与重复三元组、无操作 GEOADD 不 bump WATCH、GEOSEARCHSTORE dest==source 缩减成员/清 TTL/空结果自删断言，并更新旧快照注释措辞；合计 84 单测 / 22 集成组；
  - 验证：`zig build test` 84/84（含未缓存最终确认）；`tests/integration.py` 22/22（Debug 与 ReleaseFast，ReleaseFast 共运行 2 次均 22/22）；redis-py RESP2/3 通过；三目标交叉编译通过；ReleaseFast 基准（复跑）单连接 SET 1,365,920 / GET 1,223,210 ops/sec，1/4/8/16/32 客户端 SET 1,536,659 / 2,219,988 / 2,472,779 / 2,459,869 / 2,431,686、GET 1,238,021 / 2,803,249 / 3,165,065 / 3,128,139 / 3,140,171；
  - 已知边界：`readZSet/upsertZSet` 保留为测试/未来整表快照接口（命令路径不再调用）；有序集合仍为哈希表+查询时排序（范围/排名/集合运算收集借用条目在内存排序，未换跳表）；延迟直方图为内存态（不持久化）；SLOWLOG/LATENCY sidecar 为截断重写（非原子 rename）；更大路线缺口保持：Lua/Streams/ACL/TLS/集群与复制、AOF 重写/快照、内存淘汰策略等。

### M2：存储引擎 v1（Tsavorite 风格）

- 范围：`storage/tsavorite/{kv,hash_index,log_allocator,log_record,device,state_machine,checkpoint,recovery,object_allocator,object_log,compaction}.zig`、`sync/epoch.zig`；统一记录 + 三种上下文 + String/Object/Unified 存储函数；ZSet 换 skiplist+哈希；主动过期；基础 checkpoint/recovery（内存+本地文件设备）。
- 验收：
  1. 存储语义测试：所有数据结构的命令行为不变（回归全绿）；WATCH 版本语义在并发写/过期/删除下正确；
  2. Epoch 与回收：并发读写 + compaction/checkpoint 压测下无 use-after-free/数据竞争（DebugAllocator 检漏 + 压力用例）；
  3. Checkpoint/恢复：写入 → checkpoint → 继续写 → kill -9 → 重启恢复后数据等于 checkpoint + 尾部；损坏尾部/缺失元数据回退用例通过；
  4. 性能：单连接 pipeline=100 基线不退化超过 10%，多线程扩展优于 M1（记录对比）；
  5. 设备抽象：`MemoryDevice`/`NullDevice`/`LocalDevice` 单测；Windows/Linux/macOS 交叉编译通过。
- 退出标准：默认后端切换为 `TsavoriteKV`，旧 `store.zig` 仅保留为测试/对照后端或移除。

### M3：AOF v2 与持久化对齐

- 范围：`aof/{aof_log,aof_header,aof_entry_type,aof_processor,aof_chunk,commit_manager,log_scan,backpressure}.zig`；二进制 AOF（16 B Basic header、flags、EntryType、SpanByte 框架、chunked records、负长度 commit record、commit metadata 文件、fast-commit 模式、事务/checkpoint/flush 标记）；`--fast-commit-throttle`（默认 1000）；旧 RESP AOF 转换器；多 DB AOF 路径（`AOF`/`AOF_i`）。
- 验收：
  1. 格式单测：header 编解码字节级断言（16/24/50/58 B 布局、flags 掩码、EntryType 数值）；SpanByte 框架/大值 chunk 往返测试（含 >2 GB 逻辑长度用分段测试或模拟上限）；
  2. 恢复：随机截断（撕裂写）与页尾 padding 用例、commit metadata 损坏回退、缺失 metadata 从零扫描、`TxnStart` 无 `TxnCommit` 丢弃；kill -9 注入循环 100 次恢复一致；
  3. 兼容：旧版文本 AOF 可被转换器升级并验证等价数据；新版本对旧格式给出明确错误/迁移提示；
  4. 背压：`aof-sync-max-lag-bytes` 启用后滞后存储/慢消费者触发 stall（1 ms 轮询），恢复后继续；关闭时零开销路径；
  5. 基准：AOF on 写入吞吐对比文本 AOF 不显著退化（记录对比）。
- 退出标准：二进制 AOF 为默认格式；恢复/故障注入测试纳入回归。

### M4：多 DB 管理、事务 2PL、Pub/Sub 异步化与阻塞命令

- 范围：`server/{database_manager,database}.zig`、`session/{database_session,transaction}.zig`、`sync/watch_version_map.zig`、`server/{pubsub,collection_broker}.zig`；对齐 Garnet：单/多 DB 管理器与目录、每 DB 会话；事务按 key specs 2PL 加锁 + WATCH Modified/版本表 + AOF `TxnStart/TxnCommit/TxnAbort` + checkpoint Prepare 协调；订阅广播走发送队列；阻塞命令族（BLPOP/BRPOP/BLMOVE/BRPOPLPUSH/BLMPOP/BZPOPMIN/BZPOPMAX/BZMPOP）与 `CollectionItemBroker`。
- 验收：
  1. 事务：MULTI/EXEC/DISCARD/WATCH/UNWATCH/EXECABORT 语义回归；多客户端并发 WATCH 冲突（CAS 语义正确、无丢失更新/未授权提交）；事务内 AOF 原子回放（中途崩溃不产生半事务）；checkpoint Prepare 与长事务并发不破坏版本一致性；
  2. 多 DB：`SELECT 0..n-1`、`MOVE/COPY DB`、`FLUSHDB`、每 DB AOF 重启恢复、集群模式禁止非 0 SELECT；
  3. Pub/Sub：RESP2 订阅态限制、RESP3 推送、模式匹配、慢订阅者不阻塞全局（基准显示写命令延迟不受慢订阅影响）；`PUBSUB` 查询正确；
  4. 阻塞命令：立即返回、超时、多等待者 FIFO、写者唤醒、会话断连清理（无泄漏/无悬垂）用例通过；
  5. redis-py 双协议回归全绿。
- 退出标准：M4 用例纳入 CI/回归脚本；性能对比 M3 无回退。

### M5：集群、迁移与复制

- 范围：`cluster/{config,provider,hash_slot,session,commands,gossip,migrate,migrate_session,migration_record,chunked_record_reassembler,replication,failover}.zig`；`common/crc16.zig`；CLUSTER 子命令集（对齐 Garnet 27 条支持）；gossip；MOVED/ASK/MIGRATING/IMPORTING/ASKING；MIGRATE 单键/KEYS/SLOTS/SLOTSRANGE + 分块记录；复制（`REPLICAOF`/`CLUSTER REPLICATE`、AOF log shipping、全量 diskless/disk-based、部分同步、FAT/ODC、`repl-disk-based-sync-*` 配置、`WAIT`/`ROLE`/`INFO replication`）。
- 验收：
  1. 集群拓扑：3+ 节点集群初始化（`CLUSTER MEET/ADDSLOTS/SETSLOT/REPLICATE` 或手工流程），`CLUSTER NODES`/`KEYSLOT`/`INFO` 输出正确；`redis-cli --cluster` 或自研客户端可完成建群与读写；
  2. 重定向：单键/多键同槽/`CROSSSLOT`；MIGRATING/IMPORTING/ASKING/MOVED/ASK 语义用例（对齐 §2.4(7) 文档行为）；副本只读与写重定向；
  3. 迁移：单槽 SLOTS 自动迁移（后台任务、MTASKS/SLOTSTATE）、大对象分块记录迁移（>2 GB 逻辑或大尺寸模拟）、迁移中读写安全、失败回滚 `STABLE`/`DELKEYSINSLOT`；
  4. 复制：全量同步（diskless 与 disk-based 各一）；部分同步从 CCRO 追上；kill primary 前副本滞后时数据边界符合异步复制说明；副本触发 checkpoint；`WAIT` 偏移确认；`repl-disk-based-sync-chunk-size/pipeline-depth` 约束校验与 CONFIG SET 生效；
  5. 无自动 failover 的边界文档与测试：外部手动/控制面触发 `CLUSTER FAILOVER` 原语的 happy path 与 epoch 传播；
  6. 3 节点压测期间 resharding 不丢数据、不崩溃、无死锁。
- 退出标准：集群/复制集成测试脚本纳入 `tests/`；兼容性矩阵更新。

### M6：安全、扩展、命令补齐与运维完善

- 范围：`security/{auth,acl,acl_parser}.zig`、`net/tls.zig`、`scripting/*`、`extensions/*`、`objects/{geo,hll,bitmap}.zig`（功能已在第七批通过 `cmd_geo.zig`/`cmd_hll.zig`/`cmd_string.zig` 落地，M6 做对象层重构与编码优化）、`server/metrics.zig`、SLOWLOG/LATENCY 完善（基础命令已在 M1 第八批以内存态落地，M6 补分桶直方图/持久化）、CONFIG REWRITE、内存淘汰（`maxmemory` 策略）、命令覆盖补齐（按 Garnet 支持集：ACL 10、Scripting 5、CLIENT/SERVER 差异项、阻塞命令等）。
- 验收：
  1. ACL：`ACL SETUSER/GETUSER/LIST/USERS/WHOAMI/CAT/DELUSER/GENPASS/LOAD/SAVE` 用例；命令/键/通道权限拒绝与放行；`AUTH user pass`；默认用户配置；权限配置持久化；
  2. TLS：启动启用 TLS（证书/私钥）与 redis-py/`redis-cli` TLS 客户端握手、读写、Pub/Sub 用例（取决于 ADR-006 采纳的依赖）；
  3. Lua：EVAL/EVALSHA/SCRIPT LOAD/EXISTS/FLUSH；原子性/错误传播/超时/沙箱禁用危险库测试；
  4. 新增数据类型：GEO/HLL/Bitmap 命令与边界测试（基础功能与回归已在第七批落地；M6 复核稀疏 HLL 兼容、GEO 检索优化与对象层重构）；对拍 Garnet 支持集清单，缺口清零或有 ADR 记录（如 Streams/Functions/Modules 明确不支持）；
  5. 运维：INFO 各段字段、CLIENT LIST/KILL、SLOWLOG/LATENCY（基础命令已落地，补分桶直方图与配置落盘）、CONFIG REWRITE 落盘并在重启后生效；maxmemory 淘汰策略触发与指标；
  6. 性能与内存回归门禁：全里程碑基准汇总，无 >10% 回退。
- 退出标准：与 Garnet `api-compatibility.md` 支持集对齐报告归档；本方案文档标注各子系统最终状态。

## 8. 测试、性能与验收策略

- **测试金字塔**：
  1. 单元测试（`zig build test`）：每个模块覆盖解析/编码/边界/错误路径；AOF header 字节断言、epoch/state machine、skiplist、事务状态机、hash slot、chunk 重组；使用 `std.testing.allocator`/`DebugAllocator` 检漏；
  2. 模块集成：内存设备 + 故障注入设备（`SimulatedFlakyDevice` 等价：短写、EIO、掉电截断）驱动 AOF/checkpoint/recovery；
  3. 协议/端到端：保留并扩展 `tests/integration.py`（16 组 → 覆盖新特性）、`tests/redis_py_test.py`（RESP2/3）；新增 `tests/cluster_test.py`、`tests/replication_test.py`、`tests/crash_test.py`；
  4. 模糊测试：RESP 解析器（随机字节流不 panic、不越界、协议错误正确关闭）、AOF 恢复（随机字节截断/篡改尾部）。
- **故障注入场景**：`kill -9` 随机时刻（写入中、checkpoint 中、迁移中、复制中）；AOF 文件尾部撕裂（半条 record、半条 chunk、半条 commit）；checkpoint 元数据损坏/缺失；设备写入失败；慢客户端/订阅者；内存预算耗尽（`-OOM` 或阻塞路径）。
- **并发验证**：所有共享状态设计先经过锁序审查；压测使用多线程客户端（Python 线程或后续 Zig 压测工具）验证最终一致性计数、事务 CAS 正确性、无死锁；`ReleaseSafe` 构建下运行检测未定义行为（Zig 的运行时安全检查）。
- **性能基准（`bench/bench.py` 扩展）**：
  - 记录基线：单连接 pipeline=100（SET/GET）、多连接（1/8/32 连接）吞吐与 p50/p99 延迟、内存常驻峰值；
  - 门禁：每个里程碑相对上一里程碑吞吐回退 ≤10%（除非有明确权衡记录）；并发扩展指标 M1 后 ≥ M0；
  - 负载类型：读写混合、大值（1 MB）、多键命令、事务、Pub/Sub 广播、AOF on/off、集群 resharding；
  - 指标采集：`INFO` 计数器 + 外部脚本统计；基准结果记录在 `docs/` 或 `bench/RESULTS.md`。
- **交叉编译与平台**：每次里程碑验证 `aarch64-macos`（本机）、`x86_64-linux-gnu`、`aarch64-linux-gnu`、`x86_64-windows-gnu`；设备层注意 Windows 文件语义与扇区对齐；macOS 本机无法运行 Linux/Windows 产物时明确记录“仅编译通过”。
- **兼容性验证**：真实客户端 `redis-py` RESP2/RESP3 脚本；后续可引入 `redis-cli --cluster`/`memtier`（若环境允许）作为外部验证；Garnet `api-compatibility.md` 支持集逐项映射表（命令 × 状态 × 测试用例）。

## 9. 风险与架构决策记录（ADR）

### 9.1 风险清单

| 风险 | 影响 | 缓解 |
| --- | --- | --- |
| Zig 0.17.1 标准库 API 仍在演进（`std.Io`/Reader/Writer 等） | 升级工具链时编译失败/行为差异 | 固定 0.17.1 工具链并记录；所有新 API 以本机 std 源码核对；里程碑级升级评审 |
| 自研 Tsavorite 级存储引擎复杂度过高 | 开发周期长、并发 bug/恢复 bug | 分阶段（M1 内存分片 → M2 混合日志），复用已有测试；epoch/状态机先写单测与压力测试；保持接口可替换后端 |
| Zig 无借用检查器，数据竞争靠纪律 | 并发缺陷难发现 | 严格锁序 + 锁不跨 I/O + 少量原子；压力测试 + ReleaseSafe；关键结构只通过少量 API 修改；代码评审清单 |
| 二进制 AOF/checkpoint 新格式引入恢复风险 | 数据损坏/丢写 | 写前 CRC/长度校验 + 故障注入 + 旧格式转换工具 + 版本字段；默认配置安全优先（flush 策略明确） |
| 迁移/复制大对象分块与背压边界复杂 | OOM、截断、数据不一致 | 对齐 Garnet 的 chunk/accumulator 设计与背压 watermark 语义；分块/重组单测 + 大值故障注入；预算上限 |
| 集群控制面外部依赖 | 用户误以为有自动 failover | 文档、命令提示与 `INFO` 明确“被动控制面”；测试覆盖手动 failover 原语与 fencing 说明 |
| Lua/TLS 需要 C 依赖（0.17.1 标准库 `std.crypto.tls` 仅客户端） | 破坏“零第三方依赖”目标、交叉编译复杂 | ADR-006：隔离为可选模块；M6 前评估；若不可接受则明确标注不支持而不假装兼容 |
| 命令覆盖口径差异（父命令 vs 子命令/预览模块） | 兼容性沟通偏差 | 以 Garnet `api-compatibility.md` 支持集为唯一验收清单，记录排除项（Streams/Functions/Modules/预览特性） |
| Windows 文件与对齐差异 | 设备/checkpoint 行为不一致 | 设备层抽象、扇区对齐、交叉编译 + 平台 CI/人工验证；文档标注 |
| 性能回退 | 用户感知差 | 每里程碑基准门禁；M1 后保持数据对比表 |

### 9.2 架构决策记录

| ID | 决策 | 理由 | 影响/权衡 |
| --- | --- | --- | --- |
| ADR-001 | AOF/checkpoint/迁移记录采用“布局语义与 Garnet 对齐 + 自有版本字段”，不承诺与 Garnet 文件/文档二进制互通；v1 旧文本 AOF 提供转换器 | 独立 Zig 实现与长期可演进性；直接兼容 Garnet 二进制会绑定未知实现细节且无官方规范保证 | 无法直接读取 Garnet 文件；升级路径需转换工具；版本字段支持未来不兼容变更 |
| ADR-002 | 存储引擎分两阶段：M1 内存 HashMap 分片 + 接口化，M2 引入混合日志 Tsavorite 风格引擎并切换默认 | 降低一次性重写风险，保证每步可回归 | M2 前无大于内存/tiered/checkpoint 能力；需要过渡后端与适配层 |
| ADR-003 | 并发以锁为主（分片锁/桶锁/2PL），原子仅用于标志/epoch/计数；锁不跨 I/O，固定锁序 | Zig 无借用检查与数据竞争静态验证，正确性优先 | 极端吞吐上限低于精细无锁，但可通过分片与 epoch 扩展；后续可局部优化 |
| ADR-004 | M1 保留每连接线程以快速消除全局锁；目标采用可插拔网络层 + I/O worker 池（对齐 Garnet 网络层思想） | 每连接线程实现快但线程数受限；目标需支持大量连接 | 需要 M3+ 的线程模型迁移与测量驱动切换 |
| ADR-005 | 集群控制面保持被动（无 leader 选举/仲裁），failover 由外部控制面串行化并需 fencing；不宣传自动故障转移 | 与 Garnet 官方设计一致；避免并发提升造成丢写 | 运维需外部控制面（Kubernetes operator 等）；Zarnet 只提供原语 |
| ADR-006 | 依赖策略：Lua 采用 vendor Lua 5.4 C 源码 + `build.zig` 编译，隔离于 `scripting/`；TLS 服务端因 `std.crypto.tls` 仅有客户端而采用受控 C 依赖（OpenSSL/mbedTLS），隔离于 `net/tls.zig`；若无法接受则 M6 明确标注不支持 | 保持核心零第三方 Zig 包；扩展能力不被冒充实现 | 引入 C 构建/交叉编译复杂度；需安全更新与许可证合规（Lua MIT、OpenSSL/mbedTLS 许可） |
| ADR-007 | AOF 默认 fast-commit（commit record + throttle metadata 文件），支持分级 flush/fsync 策略；预留持久性配置 | 对齐 Garnet AOF 行为并兼顾延迟/持久性 | 负长度 commit record 与元数据文件需版本兼容；持久性语义写入文档 |
| ADR-008 | 二进制格式（AOF header、checkpoint 元数据、迁移记录、对象序列化）都带版本号；不兼容变更递增版本并显式拒绝混合版本 | 可演进性与故障诊断 | 需要格式版本测试矩阵 |
| ADR-009 | 内存预算与背压优先于 OOM 崩溃：`MemoryBudget` + `AofBackpressure` + `NetworkBufferBudget` 等价机制，超限阻塞/拒绝/断开 | 稳定性与可预测性；对齐 Garnet `AofBackpressure` 思想 | 需要仔细处理阻塞与锁序（预算等待不持锁）；slow client 策略需可配置 |
| ADR-010 | 命令覆盖以 Garnet `api-compatibility.md` 支持集为准；Garnet 不支持的类别（STREAM/FUNCTIONS/MODULE/CLIENT TRACKING 等）不列为必须目标；预览特性（RangeIndex/VectorSet/JSON Module）为可选 | “全对齐”即与 Garnet 对齐，而非与完整 Redis 对齐；避免范围失控 | 兼容性文档需明确列出排除项；用户若需 Redis Streams 需另行决策 |
| ADR-011 | Zarnet 特有参数名兼容（`--databases`/`--appendonly`）保留，同时映射到 Garnet 选项语义（`--max-databases`/`--aof`） | 不破坏 0.1.0 用户脚本 | 需要配置别名与 `CONFIG GET` 统一输出 |

## 10. 参考资料与核对记录

### 10.1 Garnet 资料（通过 GitHub API 读取 main 分支快照）

- 文档：
  - `website/docs/dev/code-structure.md`、`processing.md`、`network.md`、`transactions.md`、`aof-record-layout.md`、`cluster.md`、`migration-replication-record-layout.md`、`multi-db.md`、`garnet-api.md`、`collection-broker.md`
  - `website/docs/dev/tsavorite/{intro,locking,reviv,state-machine,tsavoritelog-commits,epochprotection,logrecord,object-allocator,readcache}.md`
  - `website/docs/cluster/{overview,key-migration,replication}.md`
  - `website/docs/commands/api-compatibility.md`、`website/docs/welcome/features.md`
- 源码：
  - `libs/server/AOF/{AofHeader.cs,AofEntryType.cs,AofBackpressure.cs}`
  - `libs/common/HashSlotUtils.cs`
  - `libs/storage/Tsavorite/cs/src/core/*`（目录树与文档引用）
- 关键事实核对：AOF header 大小/字段/枚举值、flags 掩码、EntryType/AofStoreType 数值、HashSlotUtils CRC-16-CCITT(0x1021) + `& 16383` + hashtag、AofBackpressure 语义、复制三元组与同步判定、disk-based sync 参数默认值与约束、多 DB 目录布局、CollectionItemBroker 事件流程、命令兼容性统计（约 299 支持 / 101 不支持）。

### 10.2 Zig 0.17.1 标准库核对（本机工具链源码 `/Users/nx3/DevTools/zig-aarch64-macos-0.17.1/lib/std`）

| API | 核对结论 | 位置 |
| --- | --- | --- |
| `std.process.Init` | 提供 `gpa`、`io`、`arena`、`minimal.args` 等入口资源 | `std/process.zig:31` |
| `std.Io.Mutex`、`Condition`、`RwLock`、`Semaphore` | 存在于 `std.Io` | `std/Io.zig` |
| `std.Io.sleep`、`random`、`randomSecure`、`Clock` | 存在；`randomSecure` 返回 `RandomSecureError` | `std/Io.zig:836,2603,2674,2691` |
| `std.Io.net` | `IpAddress.listen`、`Server`、`Socket`、`Stream`、`IpAddress.parse` 存在 | `std/Io/net.zig` |
| `std.Io.Dir` / `std.Io.File` | `createFile`、`openFile`、`createDirPath`、`rename`、`deleteFile`；`File.writePositionalAll`、`readPositionalAll`、`setLength`、`sync`、`length` 存在 | `std/Io/Dir.zig`、`std/Io/File.zig` |
| `std.Thread` | `spawn`、`detach`、`join` 存在 | `std/Thread.zig:344,364,370` |
| `std.heap` | `DebugAllocator`、`SmpAllocator`、`ArenaAllocator`、`PageAllocator`、`page_allocator` 等存在 | `std/heap.zig` |
| `std.StaticStringMap` | 存在（编译期字符串映射） | `std/std.zig:7` |
| `std.atomic.Value` | 存在（泛型原子值） | `std/atomic.zig:9` |
| `std.mem.writeInt/readInt` | 存在（泛型定长整数读写，需固定数组指针与端序参数） | `std/mem.zig:2081` |
| `std.crypto.tls` | 仅导出 `Client`（服务端 TLS 不在标准库内 → ADR-006） | `std/crypto/tls.zig:39` |

### 10.3 项目内参考

- `docs/ARCHITECTURE.md`：Zarnet 0.1.0 现状实现说明（模块、请求生命周期、存储所有权、并发、RESP、事务、Pub/Sub、AOF、测试）。
- `README.md`：用户视角功能、构建、命令列表、性能与当前范围限制。
- `NOTICE`：Garnet MIT 许可归属声明。

> 本文档为架构基线；各里程碑完成后应回填 §5 差距矩阵与 §7 验收记录，并保持与 `docs/ARCHITECTURE.md`（现状）分离：前者回答“目标与路线”，后者回答“当前代码如何工作”。
