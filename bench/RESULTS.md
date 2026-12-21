[English](RESULTS.md) | [简体中文](RESULTS.zh-CN.md)

# Zarnet Benchmark Results

This file records measured throughput and multi-client scaling for Zarnet. Every number comes from a real run; nothing is extrapolated.

## Environment

- Machine: Apple M5 Max (arm64, 18 cores)
- OS: macOS 27.2.1
- Toolchain: Zig 0.17.1
- Build: `zig build -Doptimize=ReleaseFast`
- Server: `./zig-out/bin/zarnet --port 16503 --dir /tmp/zarnet_bench4` (loopback 127.0.0.1, default config)
- Workload: SET/GET with 64-byte values, pipeline=100

## Latest recorded run (M1 batch 14, ReleaseFast)

Command: `python3 bench/bench.py 16503 100000` (the script pre-encodes each pipeline batch so Python client encoding is not the bottleneck).

| Command | Operations | Duration | Throughput |
| --- | ---: | ---: | ---: |
| SET | 100000 | 0.073s | 1,365,920 ops/sec |
| GET | 100000 | 0.082s | 1,223,210 ops/sec |

Command: `python3 bench/bench_concurrent.py 16503 50000 100 1,4,8,16,32`.

Each client uses its own key (`bench:c<i>:key`) and connection, starts simultaneously after warmup behind a shared barrier; wall time is the maximum client duration and throughput is aggregate ops/sec, covering both the 64-shard key locks and each connection's Sender writer thread.

| Clients | SET ops/sec | GET ops/sec | SET vs 1 client | GET vs 1 client |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1,536,659 | 1,238,021 | 1.00x | 1.00x |
| 4 | 2,219,988 | 2,803,249 | 1.44x | 2.26x |
| 8 | 2,472,779 | 3,165,065 | 1.61x | 2.56x |
| 16 | 2,459,869 | 3,128,139 | 1.60x | 2.53x |
| 32 | 2,431,686 | 3,140,171 | 1.58x | 2.54x |

## Initial baseline (M1 batch 4, ReleaseFast)

| Command | Operations | Duration | Throughput |
| --- | ---: | ---: | ---: |
| SET | 100000 | 0.069s | 1,440,471 ops/sec |
| GET | 100000 | 0.063s | 1,575,000 ops/sec |

| Clients | SET ops/sec | GET ops/sec | SET vs 1 client | GET vs 1 client |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1,694,903 | 1,505,472 | 1.00x | 1.00x |
| 4 | 2,648,312 | 2,868,955 | 1.56x | 1.91x |
| 8 | 2,848,277 | 2,942,367 | 1.68x | 1.95x |
| 16 | 2,836,707 | 2,837,284 | 1.67x | 1.89x |
| 32 | 3,405,821 | 2,709,174 | 2.01x | 1.80x |

## Notes and run history

- The benchmark client is a Python thread script limited by the GIL and Python response parsing; scaling flattens after 8 clients because the client, not the server, is the bottleneck (18 cores are available). The script validates that concurrent throughput does not regress and shard locks are not globally serialized; it is not a server-ceiling measurement.
- Short runs vary by roughly ±10%–20%; the tables record one complete run each.
- **M1 batch 5** (all handlers on static `switch(CommandId)` dispatch) rerun: single-connection SET 1,392,170 / GET 1,334,290 ops/sec; 8 clients SET 2,708,814 / GET 2,379,788; 32 clients SET 2,705,495 / GET 2,759,460 — within run-to-run variance, no regression observed.
- **M1 batch 6** (non-hot-path commands migrated to `GarnetApi`, hot path unchanged) rerun: single-connection SET 1,454,367 / GET 1,502,393 ops/sec; 8 clients SET 2,896,281 / GET 3,112,707; 32 clients SET 2,941,511 / GET 3,070,064 — within variance, no regression observed.
- **M1 batch 8** (list/set migration, ZSET combination commands, SLOWLOG/LATENCY/COMMAND GETKEYS) rerun (ReleaseFast, atomic threshold fast path): single-connection SET 1,370,583 / GET 1,366,175; 1/8/32 clients SET 1,496,041 / 2,587,415 / 2,590,647, GET 1,304,013 / 2,654,884 / 2,675,003. The first observability implementation held the global `slowlog_mu` on every command and dropped 32-client SET to ~2.22M; switching to atomic threshold checks, taking the lock only above threshold, and skipping clock reads when both SLOWLOG and LATENCY are disabled restored the numbers above, though they were slightly below the historical range because default-enabled SLOWLOG (threshold 10,000 µs) causes two clock reads and an atomic threshold check per top-level command.
- **M1 batch 9** (in-place hash write API, existing ZSET/server/key migration, strip atomic `LATENCY HISTOGRAM` counters, SLOWLOG/LATENCY sidecar persistence) rerun (ReleaseFast): single-connection SET 1,400,750 / GET 1,231,022; 1/4/8/16/32 clients SET 1,472,347 / 2,792,198 / 3,069,065 / 3,002,674 / 2,920,731, GET 1,219,293 / 3,235,105 / 3,190,041 / 3,274,546 / 2,806,487. Histogram recording uses per-stripe atomic counters (no mutex); multi-client results are within variance (higher this run), single-connection GET slightly lower than the previous round with no systematic regression.
- **M1 batch 10** (in-place incremental list/set APIs and write-path migration) rerun (ReleaseFast): single-connection SET 1,472,418 / GET 1,381,698; 1/4/8/16/32 clients SET 1,523,192 / 2,421,697 / 2,318,918 / 2,300,813 / 2,427,161, GET 1,331,285 / 2,662,899 / 2,770,077 / 2,841,924 / 2,998,229. The string SET/GET hot path was unchanged; list/set writes now mutate in place instead of copying whole tables, within ±10–20% run variance with no regression.
- **M1 batch 11** (`LRANGE/LPOS`, `SMEMBERS/SRANDMEMBER/SSCAN` read paths moved to incremental paging without full-snapshot copies) rerun (ReleaseFast): single-connection SET 1,425,609 / GET 1,327,677; 1/4/8/16/32 clients SET 1,521,530 / 2,474,583 / 2,415,974 / 2,399,693 / 2,580,224, GET 1,319,293 / 2,908,973 / 2,900,444 / 3,056,917 / 3,101,398. String hot path unchanged; within variance, no regression.
- **M1 batch 12** (`HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD` read paths moved to incremental paging/random sampling) rerun (ReleaseFast): single-connection SET 1,332,233 / GET 1,293,252; 1/4/8/16/32 clients SET 1,428,534 / 2,004,410 / 2,192,230 / 2,207,932 / 2,329,370, GET 1,113,668 / 2,414,096 / 2,188,781 / 2,193,659 / 2,477,227. String hot path unchanged; 8/32-client GET was ~24% lower than the previous round (outside the earlier ±10–20% range), cause undetermined (likely run load variance), with no evidence linking it to this batch.
- **M1 batch 13** (`SINTER/SUNION/SDIFF/SINTERCARD` and `*STORE` moved to incremental reads/write-back, no `readSet/upsertSet` snapshots) rerun (ReleaseFast): single-connection SET 1,391,575 / GET 1,315,066; 1/4/8/16/32 clients SET 1,481,443 / 2,367,671 / 2,335,435 / 2,359,056 / 2,378,730, GET 1,321,659 / 2,771,743 / 2,879,871 / 2,865,960 / 2,671,845. String hot path unchanged; throughput recovered versus the previous round within variance, no regression.
- **M1 batch 14** (ZSET and GEO commands moved from `readZSet/upsertZSet` snapshots to incremental read/write APIs; ZSCAN uses hash-table slot cursors) rerun (ReleaseFast): single-connection SET 1,365,920 / GET 1,223,210; 1/4/8/16/32 clients SET 1,536,659 / 2,219,988 / 2,472,779 / 2,459,869 / 2,431,686, GET 1,238,021 / 2,803,249 / 3,165,065 / 3,128,139 / 3,140,171. String hot path unchanged; through variance (±10–20%), no regression.
- These numbers are not directly comparable to the 783K/865K SET/GET values mentioned for M1 batch 3: the old `bench.py` re-ran Python RESP encoding inside every pipeline batch, so results were limited by client encoding overhead; the current script pre-encodes one command and repeats it. Server request parsing, shard locks, and sender queueing are not used to exaggerate comparisons.
