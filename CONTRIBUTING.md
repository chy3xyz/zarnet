[English](CONTRIBUTING.md) | [简体中文](CONTRIBUTING.zh-CN.md)

# Contributing to Zarnet

Thanks for your interest in Zarnet! Bug reports, compatibility cases, performance fixes, documentation improvements, and tests are all welcome.

## Before you start

- Search existing issues and pull requests first.
- For large changes (storage engine, protocol, concurrency model, new command families), open an issue to discuss the design before writing code.
- For security vulnerabilities, follow [SECURITY.md](SECURITY.md) instead of opening a public issue.

## Development setup

Requirements:

- **Zig 0.17.1**
- Python 3 (standard library only for the integration suite)
- Optional: `pip install redis` for the real-client compatibility test

```bash
git clone https://github.com/chy3xyz/zarnet.git
cd zarnet

zig build                       # debug build
zig build -Doptimize=ReleaseFast
zig build test --summary all    # 84 unit tests
python3 tests/integration.py    # 22 end-to-end groups
```

Before submitting a pull request, run:

```bash
zig fmt src build.zig
zig fmt --check src build.zig
zig build test --summary all
python3 tests/integration.py
# Optional, requires redis-py:
python3 tests/redis_py_test.py [port]
```

Cross-compilation check (ReleaseSafe):

```bash
for t in x86_64-linux-gnu aarch64-linux-gnu x86_64-windows-gnu; do
  zig build -Dtarget=$t -Doptimize=ReleaseSafe --prefix /tmp/zarnet-cross-$t
done
```

## Code guidelines

- Follow Zig 0.17.1 idioms and the existing repository conventions:
  - pass allocators explicitly; no hidden global allocators;
  - use `errdefer` chains and pre-allocation so OOM does not partially mutate state;
  - keep error sets narrow and prefer explicit status enums in the API layer;
  - document ownership and borrow lifetimes in `api_types.zig`;
  - keep `deinit` paths symmetrical and leak-free under DebugAllocator.
- Command handlers must access storage through `GarnetApi` — do not touch shard stores directly.
- Add incremental APIs rather than whole-table snapshots for new command paths; snapshot helpers remain for tests/future use.
- Preserve Redis/Garnet-compatible behavior: TTL handling, WRONGTYPE precedence, WATCH version bump semantics, no-op writes, OOM atomicity, and `dest == source` store behavior.
- Keep locks ordered and never perform blocking socket I/O while holding a lock.
- For new commands: add metadata in `specs.zig`, update command-module routing/counts, implement static dispatch, add unit tests and integration coverage, and update both English and Chinese docs where behavior is user-visible.
- Performance changes must include before/after benchmark data measured with `bench/bench.py` / `bench/bench_concurrent.py` and recorded in `bench/RESULTS.md` (中文：`bench/RESULTS.zh-CN.md`).

## Documentation

- Documentation defaults to English, with Chinese mirrors linked through the language switcher.
- Keep README, `docs/ARCHITECTURE.md`, command lists, test counts, and benchmark claims synchronized when behavior changes.
- Do not invent benchmarks or compatibility claims; state limitations honestly.

## Pull request process

1. Fork the repository and create a focused branch.
2. Keep changes scoped; avoid unrelated formatting or refactoring.
3. Include tests for behavior changes and update docs.
4. Make sure CI-style local checks pass (format, unit, integration).
5. Describe the problem, the change, verification commands/results, and any follow-ups in the PR description.

## Reporting bugs

Please include:

- Zarnet version/commit and build mode (Debug / ReleaseFast / ReleaseSafe);
- OS and architecture;
- minimal reproduction commands or script;
- expected vs actual behavior, including error replies;
- relevant logs or crash traces.

## License

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
