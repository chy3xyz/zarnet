[English](CONTRIBUTING.md) | [简体中文](CONTRIBUTING.zh-CN.md)

# 为 Zarnet 做贡献

感谢关注 Zarnet！欢迎提交缺陷报告、协议兼容用例、性能修复、文档改进与测试。

## 开始之前

- 请先搜索已有 issue 与 pull request。
- 较大的改动（存储引擎、协议、并发模型、新命令族）请先开 issue 讨论设计再写代码。
- 安全问题请按 [SECURITY.zh-CN.md](SECURITY.zh-CN.md) 私下报告，不要公开开 issue。

## 开发环境

环境要求：

- **Zig 0.17.1**
- Python 3（集成测试仅需标准库）
- 可选：`pip install redis` 用于真实客户端兼容性测试

```bash
git clone https://github.com/chy3xyz/zarnet.git
cd zarnet

zig build                       # 调试构建
zig build -Doptimize=ReleaseFast
zig build test --summary all    # 84 项单元测试
python3 tests/integration.py    # 22 组端到端集成测试
```

提交 pull request 前请运行：

```bash
zig fmt src build.zig
zig fmt --check src build.zig
zig build test --summary all
python3 tests/integration.py
# 可选，需要 redis-py：
python3 tests/redis_py_test.py [port]
```

交叉编译检查（ReleaseSafe）：

```bash
for t in x86_64-linux-gnu aarch64-linux-gnu x86_64-windows-gnu; do
  zig build -Dtarget=$t -Doptimize=ReleaseSafe --prefix /tmp/zarnet-cross-$t
done
```

## 代码规范

- 遵循 Zig 0.17.1 惯用法与仓库既有约定：
  - 显式传递 allocator，不使用隐藏的全局 allocator；
  - 使用 `errdefer` 链与预分配，确保 OOM 不会部分修改状态；
  - 保持窄错误集，API 层优先使用显式状态枚举；
  - 在 `api_types.zig` 中写清所有权与借用生命周期；
  - 保持 `deinit` 路径对称，在 DebugAllocator 下零泄漏。
- 命令处理器必须经 `GarnetApi` 访问存储，不得直接操作分片 store。
- 新命令路径优先新增增量 API，而不是整表快照；快照接口保留给测试/未来使用。
- 保持 Redis/Garnet 兼容语义：TTL 处理、WRONGTYPE 优先级、WATCH 版本 bump 语义、无操作写、OOM 原子性以及 `dest == source` 的 STORE 行为。
- 保持锁序，持锁期间不得执行阻塞 socket I/O。
- 新增命令：更新 `specs.zig` 元数据、模块路由/计数，使用静态分派，补单测与集成覆盖，并在涉及用户可见行为时同步更新中英文文档。
- 性能改动需提供 `bench/bench.py` / `bench/bench_concurrent.py` 的前后对比数据，并记录到 `bench/RESULTS.zh-CN.md`（English: `bench/RESULTS.md`）。

## 文档

- 文档默认英文，通过语言切换链接到中文镜像。
- 行为变更时同步更新 README、`docs/ARCHITECTURE.zh-CN.md`、命令列表、测试数量与基准声明。
- 不编造基准或兼容性声明，诚实说明限制。

## Pull request 流程

1. Fork 仓库并创建聚焦的分支。
2. 控制改动范围，避免无关格式化或重构。
3. 行为变更附带测试并更新文档。
4. 确保本地检查通过（格式、单测、集成测试）。
5. 在 PR 描述中说明问题、改动、验证命令/结果与后续事项。

## 报告缺陷

请尽量包含：

- Zarnet 版本/提交与构建模式（Debug / ReleaseFast / ReleaseSafe）；
- 操作系统与架构；
- 最小复现命令或脚本；
- 期望行为与实际行为（包含错误回复）；
- 相关日志或崩溃堆栈。

## 许可证

贡献即表示你同意你的贡献按 [MIT 许可证](LICENSE) 授权。
