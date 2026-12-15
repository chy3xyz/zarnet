# Zarnet 架构说明

本文档描述 Zarnet 0.1.0 的模块边界、数据所有权、并发模型、协议处理与持久化流程。

> 与 Garnet 全面对齐的目标架构、Zig 0.17.1 最佳实践映射、差距矩阵与分阶段路线图见 [ALIGNED_ARCHITECTURE.md](ALIGNED_ARCHITECTURE.md)。

## 1. 设计目标

1. **协议兼容**：任何标准 Redis 客户端应能直接连接并工作（RESP2/RESP3、内联、管道、二进制安全）。
2. **单机正确性优先**：数据操作在全局互斥锁下原子执行；过期、多类型、事务和 AOF 语义可预测。
3. **显式内存所有权**：不使用 GC；所有键、值、容器元素在 `Value.deinit` / `Database.deinit` / `Client` 清理路径中有唯一所有者；请求级解析使用 Arena 并逐请求复用。
4. **Zig 0.17.1 惯用法**：入口为 `main(init: std.process.Init)`；网络使用 `std.Io.net.IpAddress.listen / Server.accept / Stream`；同步使用 `std.Io.Mutex`；随机数使用 `std.Io.random`；时间使用 `std.Io.Clock.real`；文件使用 `std.Io.Dir / File` 的 positional IO。

## 2. 模块图

| 文件 | 职责 |
| --- | --- |
| `src/main.zig` | 解析 CLI、创建 Server、打开 AOF、监听 TCP、accept 后为每个连接创建 Client 并启动线程 |
| `src/server.zig` | `Server`、`Client`、`Config`、`Aof` 定义；连接循环；客户端注册与销毁；Pub/Sub 注册表与发布投递；AOF 追加、解析与回放 |
| `src/commands.zig` | 命令调度管线：命令名大写化与查表、arity 校验、认证、订阅模式限制、MULTI 排队、EXEC/WATCH、统计与自动 AOF |
| `src/specs.zig` | 155 条命令元数据（名称、arity、flags、是否手工写 AOF）；同时服务于 `COMMAND` 自省 |
| `src/cmd_common.zig` | 错误消息常量、TTL 解析、排序集合收集与排序、随机与洗牌辅助函数 |
| `src/cmd_string.zig` | 字符串命令与位操作、数值增减 |
| `src/cmd_key.zig` | 通用键命令、过期、KEYS/SCAN、RENAME/COPY/MOVE、SELECT/FLUSH |
| `src/cmd_list.zig` | 列表命令 |
| `src/cmd_hash.zig` | 哈希命令、HRANDFIELD/HSCAN |
| `src/cmd_set.zig` | 集合命令、集合运算与 STORE 变体 |
| `src/cmd_zset.zig` | 有序集合命令、范围/字典/分值查询、ZUNIONSTORE/ZINTERSTORE |
| `src/cmd_pubsub.zig` | SUBSCRIBE/UNSUBSCRIBE/PSUBSCRIBE/PUNSUBSCRIBE/PUBLISH/PUBSUB |
| `src/cmd_server.zig` | PING/ECHO/QUIT、AUTH/HELLO/RESET、CLIENT、CONFIG、INFO、COMMAND、TIME、SAVE 等 |
| `src/resp.zig` | RESP 请求解析（multibulk 与 inline）与 `Out` 回复编码器（RESP2/RESP3） |
| `src/store.zig` | `Store`、`Database`、`Entry`、`Value`（string/list/set/hash/zset）、`ZSet`、版本号与集合操作辅助 |
| `src/util.zig` | glob 匹配、整数/浮点解析、浮点格式化、范围归一化、inline 分词 |
| `src/tests.zig` | 单元测试聚合入口 |

## 3. 请求生命周期

```
Client thread:
  reader = stream.reader(io, &read_buf)
  loop:
    arena.reset(.retain_capacity)
    args = resp.readRequest(&reader.interface, arena)   // bulk 拷贝进 arena；inline 分词
    lock(server.mutex)
      out.clear(); out.proto = client.proto
      commands.dispatchLocked(server, client, args, &out)
    unlock(server.mutex)
    server.sendRaw(client, out.bytes())                 // 加 client.out_mu，写 socket
    if client.shutdown -> std.process.exit(0)
```

关键点：

- **读阶段不持锁**：socket 阻塞读取发生在全局锁之外。
- **写回复在锁外**：命令层只把 RESP 字节追加到内存缓冲区，解锁后再写 socket；慢客户端不会阻塞其它客户端执行命令。
- **Pub/Sub 推送例外**：`PUBLISH` 在持锁期间直接向每个订阅者的 socket 写消息（获取目标 `out_mu`）。加锁顺序始终是 `server.mutex → client.out_mu`；客户端线程正常回复时只拿自己的 `out_mu` 且不持有全局锁，因此无死锁。
- **错误隔离**：`dispatchLocked` 捕获处理函数返回的内部错误（如 OOM），回滚本次追加的部分回复并返回 `-ERR internal error: ...`，连接保持可用。

## 4. 命令管线（commands.zig）

1. 命令名：不超过 64 字节时复制为大写到栈缓冲，查 `specs.find`；未知命令在 MULTI 中会把 `multi_error` 置位。
2. arity 校验：表中正数表示精确参数个数（含命令名），负数表示最少个数。
3. 认证：`requirepass` 存在且客户端未认证时，除 `AUTH/HELLO/QUIT/RESET` 外返回 `NOAUTH`。
4. 订阅模式：RESP2 客户端处于订阅状态时，只允许订阅族命令 + `PING/QUIT/RESET`；RESP3 客户端不受限制。
5. 事务排队：`in_multi && !from_exec` 且命令不在 `MULTI/EXEC/DISCARD/WATCH/RESET/QUIT` 时，把参数深拷贝入队并返回 `+QUEUED`。
6. 事务控制命令单独处理：
   - `MULTI`：嵌套报错。
   - `DISCARD`：清空队列、清理 WATCH。
   - `EXEC`：有排队错误 → `EXECABORT`；WATCH 版本不匹配 → 空数组；否则先写数组头，再以 `from_exec=true` 递归执行队列中每条命令并汇入同一回复缓冲。
   - `WATCH`：记录当前 DB 和键版本；`UNWATCH` 清空。
7. 普通命令：依次尝试 `cmd_string → cmd_key → cmd_list → cmd_hash → cmd_set → cmd_zset → cmd_pubsub → cmd_server` 的 `dispatch`，返回 `true` 表示已处理。
8. 统计与 AOF：回复首字节不是 `-`（即未返回错误）时，若命令带 `write` 标志且非 `manual_aof`，自动调用 `server.aofLog(client.db, args)`。

### 手工 AOF 命令

相对时间命令与随机命令必须写规范化记录：

- `SET` 带 `EX/PX/EXAT/PXAT`：写 `SET key value`，再写 `PEXPIREAT key abs_ms`；无过期则写原命令。
- `SETEX/PSETEX`：同上。
- `GETEX`：只有带过期/PERSIST 选项时才写 `PEXPIREAT/PERSIST`。
- `EXPIRE/PEXPIRE/EXPIREAT/PEXPIREAT`：写 `PEXPIREAT key abs_ms`（即使条件是 `NX` 等，执行成功后的最终状态一致）。
- `SPOP`：把实际弹出的成员记录为 `SREM key member...`。

`aofLog` 会跟踪 `Aof.last_db`，跨 DB 时自动前置 `SELECT db` 记录。AOF 写入失败时关闭文件并禁用 AOF，避免继续在损坏日志上追加。

## 5. 存储模型与所有权

```
Server
 └── Store
      └── dbs: []Database                  // 默认 16 个
           ├── entries: StringHashMap(Entry)   // key 由 map 拥有（dupe）
           │    └── Entry { value: Value, expire_at: ?i64 }
           │         └── Value = string | list | set | hash | zset
           └── versions: StringHashMap(u64)    // WATCH 版本号
```

- `Value.string: []u8` —— 独占字节切片。
- `Value.list: ArrayList([]u8)` —— 非托管列表，元素独占；左/右插入、弹出、删除均正确释放。
- `Value.set: StringHashMap(void)` —— 键独占，`fetchRemove` 后释放键。
- `Value.hash: StringHashMap([]u8)` —— 字段名与值均独占。
- `Value.zset: ZSet { scores: StringHashMap(f64) }` —— 成员名独占；范围查询通过 `collectSorted` 临时收集 `{member, score}` 并按 `(score, member)` 排序。
- **过期**：`Database.getEntry(key, now)` 在访问时发现 `expire_at <= now` 即删除该键并递增版本号；`liveCount / KEYS / SCAN / RANDOMKEY / INFO Keyspace` 遍历时跳过已过期项。
- **集合类型为空时删除键**：`maybeDeleteEmpty*` 在列表/集合/哈希/有序集合变空后删除 key 并递增版本号，与 Redis 行为一致。
- **版本号**：`bumpVersion` 递增 `version_seq` 并写入 `versions[key]`；删除键后版本条目保留，因此「观察到不存在 → 先创建后删除」仍会与 WATCH 记录的快照不匹配。

## 6. 并发模型

- **每连接一线程**：`std.Thread.spawn(.{}, Server.clientThread, .{client})` 后 `detach()`；线程结束时 `cleanupClient` 负责注销客户端、移除订阅、释放所有私有状态并关闭 socket。
- **全局锁**：`Server.mutex: std.Io.Mutex` 保护整个 Store、Pub/Sub 注册表、客户端注册表、统计计数与 AOF 写入。所有命令语义原子化，`INCR`、`MULTI/EXEC`、`WATCH` 无需额外细粒度锁。
- **客户端输出锁**：`Client.out_mu` 保护对单个 socket 的并发写（正常回复与其它线程的 Pub/Sub 推送）。
- **分配器**：主进程使用 `std.process.Init.gpa`（线程安全、Debug 下带泄漏检查）；每个连接线程使用独立 `ArenaAllocator` 处理请求临时数据，`.retain_capacity` 复用。

## 7. RESP 协议实现（resp.zig）

- **请求解析**：`readRequest` 只接受 multibulk（`*N` + N 个 `$len` 块）与 inline 命令；使用 `std.Io.Reader.takeDelimiterInclusive('\n')` 读取整行并手动剥离 `\n/\r`，严格校验每个 bulk 末尾的 `\r\n` 与长度上限（512 MB）。空行、空数组被跳过；格式错误返回 `error.ProtocolError`，连接回复 `-ERR Protocol error` 后关闭。
- **回复编码器 `Out`**：`proto=2` 或 `3`。RESP3 下 `nil`/`nilArray` 输出 `_`，`mapLen(n)` 输出 `%n`（RESP2 退化为 `*2n`），`double` 输出 `,` 类型。`HELLO 3` 与 `RESET` 会同步切换 `Out.proto`。
- **内联分词**：`util.splitInline` 支持单/双引号、`\n \r \t \b \a \xHH` 转义。

## 8. 事务与 WATCH

- WATCH 保存在 `Client.watched: ArrayList(Watch{db, key, version})`。
- `EXEC` 校验时对每个 watch 项调用 `Database.watchVersion(key, now)`（同时触发过期淘汰），与快照版本比较。
- WATCH 是对「键版本」的乐观检查：任意写命令只要修改/删除了该键都会触发中止；未修改该键的其它写入不影响事务（同 Redis 语义）。
- 事务队列命令参数由 client 深拷贝拥有，EXEC 后统一释放；`DISCARD`/`RESET`/连接断开同样释放。

## 9. 发布订阅

- `Server.pubsub_channels` / `pubsub_patterns`：`StringHashMap(ArrayList(*Client))`；map 键由 map 拥有（首个子订阅者时 dupe），列表存放客户端裸指针。
- 客户端自身保存已订阅名称副本（用于计数、去重、`UNSUBSCRIBE` 无参枚举）。
- 模式匹配使用 `util.globMatch`（`*`、`?`、字符类、取反、范围、转义）。
- 计数规则：`subCount = 频道数 + 模式数`；重复订阅不增加计数但仍回复确认；取消不存在的频道回复当前计数；无参取消且无订阅时回复 `[unsubscribe, nil, 0]`。
- 消息格式：频道订阅推送 `["message", channel, payload]`；模式订阅推送 `["pmessage", pattern, channel, payload]`；按目标客户端的 RESP 版本编码。
- `PUBSUB CHANNELS [pattern]`、`NUMSUB [channels...]`、`NUMPAT` 直接读取注册表。

## 10. 持久化（AOF）

写入流程（持全局锁）：

1. 每个命令成功后，由调度层自动或命令手工调用 `Server.aofLog(db, args)`。
2. 需要时前置 `SELECT` 记录；将命令编码为 RESP 数组（`*N\r\n$len\r\n...`）。
3. `File.writePositionalAll(io, bytes, aof.offset)` 追加，更新 offset。

启动流程（`openAndLoadAof`）：

1. `createFile(io, path, .{ .read = true, .truncate = false })` 打开/创建文件；`file.length(io)` 得到长度。
2. 读取全部内容 → `parseAofCommand` 逐条解析（纯内存解析，解析出参数数组）→ 以临时 `replay_client` 调用 `commands.dispatchLocked` 回放；`Server.replaying = true` 期间 `aofLog` 为空操作，避免重复追加。
3. 若尾部存在不完整记录（崩溃残留），`file.setLength(io, valid_len)` 截断到最后一个完整命令边界。
4. 设置 `aof.offset = valid_len` 继续追加。

## 11. 测试策略

- **单元测试**（`zig build test`）：`util`（glob、解析、浮点格式化）、`resp`（编码/parse 辅助）、`store`（过期、版本、深拷贝）、`specs`（名称唯一）。
- **集成测试**（`tests/integration.py`）：启动真实二进制，使用自实现 RESP2/RESP3 客户端通过 TCP 验证 16 组场景，包括：
  - 内联命令、管道、二进制值
  - 所有数据类型的主要命令与边界（负索引、空容器删键、错误类型、arity）
  - 过期（相对/绝对/条件选项/真实等待淘汰）
  - 发布订阅（RESP2 限制、RESP3 推送、模式匹配、取消订阅、PUBSUB 查询）
  - 事务（排队错误、执行期错误、WATCH 正常/被其它客户端修改/UNWATCH）
  - 认证、HELLO AUTH、运行时 CONFIG SET requirepass、RESET 去认证
  - AOF 跨重启恢复（多 DB、TTL、各类数据结构、SPOP 规范化、崩溃 kill -9 后回放、残缺尾部记录截断后继续追加）
  - 8 线程并发 INCR 与 6 线程并发 HSET
- **真实客户端测试**（`tests/redis_py_test.py`，可选依赖 `redis` 包）：使用 redis-py 分别以 RESP2/RESP3 验证管道、事务与 WATCH、Pub/Sub、SCAN、各数据类型及错误返回。

## 12. 后续路线

1. **性能**：读写锁/分片存储、无锁连接队列、零拷贝 RESP 写出、有序集合改为跳表。
2. **持久化**：AOF 重写（BGREWRITEAOF）、RDB/快照、可配置 fsync 策略、复制与主从同步。
3. **Garnet 高级特性**：集群分片与键迁移、Checkpoint、共享内存日志（Tsavorite 风格混合日志）、多线程存储引擎。
4. **生态完整度**：Lua EVAL、Streams、ACL 多用户、TLS、内存淘汰策略、命令键位置元数据（COMMAND GETKEYS）。
