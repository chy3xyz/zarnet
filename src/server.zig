//! Server runtime: configuration, client lifecycle, locking, pub/sub fan-out,
//! AOF append/replay, and the per-connection read/execute/write loop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const resp = @import("resp.zig");
const commands = @import("commands.zig");
const util = @import("util.zig");
const specs = @import("specs.zig");
const observability = @import("observability.zig");
const memory_budget_mod = @import("common/memory_budget.zig");
const buffer_pool_mod = @import("common/buffer_pool.zig");
const request = @import("protocol/request.zig");
const recv_buffer_mod = @import("net/recv_buffer.zig");
const sender_mod = @import("net/sender.zig");
const striped = @import("sync/striped_lock.zig");

const log = std.log.scoped(.zarnet);

pub const Config = struct {
    bind: []const u8 = "127.0.0.1",
    port: u16 = 6379,
    dir: []const u8 = ".",
    appendonly: bool = false,
    appendfilename: []const u8 = "appendonly.aof",
    requirepass: ?[]const u8 = null,
    databases: usize = store.default_databases,
    /// Per-client output buffer limits (see net/sender.zig). A hard limit of
    /// 0 disables it; soft limits are disabled when soft bytes or seconds is 0.
    client_output_buffer_hard_limit: usize = 64 * 1024 * 1024,
    client_output_buffer_soft_limit: usize = 8 * 1024 * 1024,
    client_output_buffer_soft_seconds: u32 = 60,
    /// Commands slower than this many microseconds are recorded in SLOWLOG;
    /// negative disables slow logging (default 10 ms).
    slowlog_log_slower_than: i64 = 10000,
    /// Maximum number of SLOWLOG entries retained; 0 disables logging.
    slowlog_max_len: usize = 128,
    /// LATENCY monitor threshold in milliseconds; 0 disables monitoring.
    latency_monitor_threshold: i64 = 0,
    /// Accumulate per-command latency histogram buckets when true (default).
    latency_tracking: bool = true,
};

pub const Aof = struct {
    file: std.Io.File,
    offset: u64 = 0,
    last_db: u16 = 0,
};

pub const Watch = struct {
    db: u16,
    key: []u8,
    version: u64,
};

pub const QueuedCommand = struct {
    args: [][]u8,
};

/// One SLOWLOG entry. All slices are owned copies; `args` holds the full
/// invocation (command name included) at record time.
pub const SlowlogEntry = struct {
    id: u64,
    unix_sec: i64,
    duration_us: i64,
    args: [][]u8,
    client_addr: []u8,
    client_name: []u8,
};

pub const LatencySample = observability.LatencySample;

pub const LatencyEvent = struct {
    name: []u8,
    samples: std.ArrayList(LatencySample) = .empty,
    last_ts: i64 = 0,
    last_latency_ms: i64 = 0,
    max_latency_ms: i64 = 0,
};

/// Maximum samples retained per latency event (matches Redis LATENCY_TS_LEN).
pub const latency_samples_max: usize = observability.latency_samples_max;
/// Placeholder client address reported in SLOWLOG entries; consistent with
/// the address printed by CLIENT INFO/LIST.
pub const slowlog_client_addr_default = "127.0.0.1:0";

/// Fixed sidecar file names under Config.dir. They are independent of the AOF
/// and never participate in AOF replay.
pub const slowlog_state_filename = "slowlog.state";
pub const latency_state_filename = "latency.state";
const state_file_max_bytes: usize = 64 * 1024 * 1024;

pub const Client = struct {
    srv: *Server,
    stream: std.Io.net.Stream,
    id: u64,
    /// Bounded asynchronous send queue + writer thread. Unstarted for the
    /// stack-allocated replay client (which never produces output).
    sender: sender_mod.Sender = .{},
    /// Guards mutable per-client metadata read by other connections
    /// (CLIENT LIST) and by pub/sub delivery (proto). Short critical sections
    /// only; never held while calling into pub/sub or acquiring shard locks.
    meta_mu: std.Io.Mutex = .init,
    proto: u8 = 2,
    db: u16 = 0,
    name: ?[]u8 = null,
    authed: bool = true,
    closing: bool = false,
    shutdown: bool = false,
    connected_at_ms: i64 = 0,
    last_cmd: ?[]u8 = null,

    in_multi: bool = false,
    multi_error: bool = false,
    multi_queue: std.ArrayList(QueuedCommand) = .empty,
    watched: std.ArrayList(Watch) = .empty,

    sub_channels: std.ArrayList([]u8) = .empty,
    sub_patterns: std.ArrayList([]u8) = .empty,

    pub fn subCount(self: *const Client) usize {
        return self.sub_channels.items.len + self.sub_patterns.items.len;
    }

    pub fn isInPubSub(self: *const Client) bool {
        return self.subCount() > 0;
    }
};

pub const Server = struct {
    gpa: Allocator,
    io: std.Io,
    cfg: Config,
    requirepass: ?[]u8 = null,
    /// Guards requirepass read/write (CONFIG SET vs AUTH/HELLO/RESET).
    cfg_mu: std.Io.Mutex = .init,
    /// Striped key locks: the primary concurrency domain for the keyspace.
    shard_locks: striped.ShardLocks,
    /// Serializes append-only file offset updates and writes.
    aof_mu: std.Io.Mutex = .init,
    /// Guards pubsub_channels/pubsub_patterns and each client's subscription
    /// lists. Publish delivery keeps it held so client pointers stay valid.
    pubsub_mu: std.Io.Mutex = .init,
    /// Guards the client registry (clients list + next_client_id).
    clients_mu: std.Io.Mutex = .init,
    memory_budget: *memory_budget_mod.MemoryBudget,
    buffer_pool: buffer_pool_mod.BufferPool,
    store: store.Store,
    clients: std.ArrayList(*Client) = .empty,
    next_client_id: u64 = 1,
    start_ms: i64,
    connections_received: std.atomic.Value(u64) = .init(0),
    commands_processed: std.atomic.Value(u64) = .init(0),
    keyspace_hits: std.atomic.Value(u64) = .init(0),
    keyspace_misses: std.atomic.Value(u64) = .init(0),
    expired_keys: std.atomic.Value(u64) = .init(0),
    network_input_bytes: std.atomic.Value(u64) = .init(0),
    network_output_bytes: std.atomic.Value(u64) = .init(0),
    slow_client_disconnects: std.atomic.Value(u64) = .init(0),
    lastsave_ms: std.atomic.Value(i64) = .init(0),
    replaying: bool = false,

    /// Guards slowlog entries and the id counter; thresholds are atomics so
    /// the per-command fast path never takes this lock unless recording.
    /// Lock order: only acquired after cl.meta_mu or with no other lock held;
    /// never held while taking shard locks or meta_mu.
    slowlog_mu: std.Io.Mutex = .init,
    slowlog: std.ArrayList(SlowlogEntry) = .empty,
    slowlog_next_id: u64 = 0,
    slowlog_log_slower_than: std.atomic.Value(i64) = .init(10000),
    slowlog_max_len: std.atomic.Value(usize) = .init(128),
    /// Guards latency events; the threshold is atomic for the lock-free fast
    /// path. Independent of slowlog_mu; recording happens after command
    /// execution with shard locks already released.
    latency_mu: std.Io.Mutex = .init,
    latency_events: std.StringHashMap(*LatencyEvent),
    latency_monitor_threshold: std.atomic.Value(i64) = .init(0),
    /// Per-command latency histogram: [command][stripe][bucket] atomics.
    /// Indexed by CommandId backing value, client id modulo latency_stripes,
    /// and observability bucket index. Lock-free on the recording path.
    latency_tracking: std.atomic.Value(bool) = .init(true),
    latency_histogram: []std.atomic.Value(u64),

    pubsub_channels: std.StringHashMap(std.ArrayList(*Client)),
    pubsub_patterns: std.StringHashMap(std.ArrayList(*Client)),
    aof: ?Aof = null,

    pub fn create(gpa: Allocator, io: std.Io, cfg_in: Config) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const cfg = cfg_in;
        var pass: ?[]u8 = null;
        if (cfg.requirepass) |p| {
            pass = try gpa.dupe(u8, p);
        }
        errdefer if (pass) |p| gpa.free(p);
        var st = try store.Store.init(gpa, cfg.databases);
        errdefer st.deinit();
        const budget = try gpa.create(memory_budget_mod.MemoryBudget);
        budget.* = .{};
        errdefer gpa.destroy(budget);
        var pool = try buffer_pool_mod.BufferPool.init(gpa, io, .{ .budget = budget });
        errdefer pool.deinit();
        const hist_cells = specs.count() * observability.latency_stripes * observability.bucket_count;
        const hist = try gpa.alloc(std.atomic.Value(u64), hist_cells);
        errdefer gpa.free(hist);
        for (hist) |*cell| cell.* = .init(0);
        const now = nowMs(io);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .cfg = cfg,
            .requirepass = pass,
            .shard_locks = striped.ShardLocks.init(io),
            .memory_budget = budget,
            .buffer_pool = pool,
            .store = st,
            .start_ms = now,
            .lastsave_ms = .init(now),
            .slowlog_log_slower_than = .init(cfg.slowlog_log_slower_than),
            .slowlog_max_len = .init(cfg.slowlog_max_len),
            .latency_monitor_threshold = .init(cfg.latency_monitor_threshold),
            .latency_tracking = .init(cfg.latency_tracking),
            .latency_histogram = hist,
            .latency_events = std.StringHashMap(*LatencyEvent).init(gpa),
            .pubsub_channels = std.StringHashMap(std.ArrayList(*Client)).init(gpa),
            .pubsub_patterns = std.StringHashMap(std.ArrayList(*Client)).init(gpa),
        };
        return self;
    }

    pub fn destroy(self: *Server) void {
        const gpa = self.gpa;
        if (self.aof) |*a| a.file.close(self.io);
        self.pubsub_channels.deinit();
        self.pubsub_patterns.deinit();
        if (self.requirepass) |p| gpa.free(p);
        for (self.slowlog.items) |e| self.freeSlowlogEntry(e);
        self.slowlog.deinit(gpa);
        var lat_it = self.latency_events.iterator();
        while (lat_it.next()) |e| self.freeLatencyEvent(e.value_ptr.*);
        self.latency_events.deinit();
        gpa.free(self.latency_histogram);
        self.clients.deinit(gpa);
        self.store.deinit();
        self.buffer_pool.deinit();
        gpa.destroy(self.memory_budget);
        gpa.destroy(self);
    }

    pub fn nowMs(io: std.Io) i64 {
        return std.Io.Clock.real.now(io).toMilliseconds();
    }

    // ------------------------------------------------------------------
    // AOF persistence
    // ------------------------------------------------------------------

    pub fn aofPath(self: *Server, alloc: Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.cfg.dir, self.cfg.appendfilename });
    }

    /// Open (creating if needed) the append-only file and replay its contents.
    pub fn openAndLoadAof(self: *Server) !void {
        if (!self.cfg.appendonly) return;
        const path = try self.aofPath(self.gpa);
        defer self.gpa.free(path);
        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{ .read = true, .truncate = false });
        errdefer file.close(self.io);
        const len = try file.length(self.io);
        var valid_len: u64 = len;
        if (len > 0) {
            const data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 30));
            defer self.gpa.free(data);
            self.replaying = true;
            defer self.replaying = false;
            const rr = self.replayAof(data);
            valid_len = rr.valid_len;
            log.info("AOF replayed {d} commands from {s}", .{ rr.count, path });
            if (rr.valid_len < len) {
                // A crash may leave a partially written trailing command; cut
                // it off so subsequent appends stay parseable.
                log.warn("AOF had {d} trailing bytes from an incomplete command; truncating", .{len - rr.valid_len});
                file.setLength(self.io, rr.valid_len) catch |err| {
                    log.warn("failed to truncate AOF: {s}", .{@errorName(err)});
                };
            }
        }
        self.aof = .{ .file = file, .offset = valid_len, .last_db = 0 };
    }

    const ReplayResult = struct { count: usize, valid_len: u64 };

    fn replayAof(self: *Server, data: []const u8) ReplayResult {
        var pos: usize = 0;
        var count: usize = 0;
        var out = resp.Out.init(self.gpa, 2);
        defer out.deinit();
        var replay_client: Client = .{
            .srv = self,
            .stream = undefined,
            .id = 0,
            .proto = 2,
            .authed = true,
        };
        defer {
            replay_client.multi_queue.deinit(self.gpa);
            replay_client.watched.deinit(self.gpa);
            replay_client.sub_channels.deinit(self.gpa);
            replay_client.sub_patterns.deinit(self.gpa);
        }
        while (pos < data.len) {
            const parsed = parseAofCommand(self.gpa, data[pos..]) orelse break;
            defer {
                for (parsed.args) |a| self.gpa.free(a);
                self.gpa.free(parsed.args);
            }
            pos += parsed.consumed;
            if (parsed.args.len == 0) continue;
            out.clear();
            out.proto = replay_client.proto;
            commands.dispatch(self, &replay_client, parsed.args, &out);
            count += 1;
        }
        return .{ .count = count, .valid_len = @intCast(pos) };
    }

    const ParsedAof = struct { args: [][]u8, consumed: usize };

    fn parseAofCommand(alloc: Allocator, data: []const u8) ?ParsedAof {
        var pos: usize = 0;
        if (data.len == 0 or data[0] != '*') return null;
        const nl = std.mem.indexOfScalar(u8, data, '\n') orelse return null;
        var cnt_s = data[1..nl];
        if (cnt_s.len > 0 and cnt_s[cnt_s.len - 1] == '\r') cnt_s = cnt_s[0 .. cnt_s.len - 1];
        const count = std.fmt.parseInt(usize, cnt_s, 10) catch return null;
        pos = nl + 1;
        var args: std.ArrayList([]u8) = .empty;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (pos >= data.len or data[pos] != '$') {
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
                return null;
            }
            const nl2 = std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse {
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
                return null;
            };
            var len_s = data[pos + 1 .. nl2];
            if (len_s.len > 0 and len_s[len_s.len - 1] == '\r') len_s = len_s[0 .. len_s.len - 1];
            const blen = std.fmt.parseInt(usize, len_s, 10) catch {
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
                return null;
            };
            pos = nl2 + 1;
            if (pos + blen + 2 > data.len) {
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
                return null;
            }
            const arg = alloc.dupe(u8, data[pos .. pos + blen]) catch {
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
                return null;
            };
            args.append(alloc, arg) catch {
                alloc.free(arg);
                for (args.items) |a| alloc.free(a);
                args.deinit(alloc);
                return null;
            };
            pos += blen + 2;
        }
        const owned = args.toOwnedSlice(alloc) catch {
            for (args.items) |a| alloc.free(a);
            args.deinit(alloc);
            return null;
        };
        return .{ .args = owned, .consumed = pos };
    }

    /// Append one command to the AOF (no-op when persistence is disabled).
    /// Called while holding the relevant shard lock(s); aof_mu only serializes
    /// the file offset update and write across unrelated commands.
    pub fn aofLog(self: *Server, db: u16, args: []const []const u8) void {
        if (self.replaying) return;
        self.aof_mu.lockUncancelable(self.io);
        defer self.aof_mu.unlock(self.io);
        const a = if (self.aof) |*aa| aa else return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);
        const emit = struct {
            fn one(alloc: Allocator, out: *std.ArrayList(u8), cmd: []const []const u8) !void {
                try out.print(alloc, "*{d}\r\n", .{cmd.len});
                for (cmd) |c| {
                    try out.print(alloc, "${d}\r\n", .{c.len});
                    try out.appendSlice(alloc, c);
                    try out.appendSlice(alloc, "\r\n");
                }
            }
        };
        if (a.last_db != db) {
            var db_buf: [8]u8 = undefined;
            const db_s = std.fmt.bufPrint(&db_buf, "{d}", .{db}) catch return;
            emit.one(self.gpa, &buf, &.{ "SELECT", db_s }) catch return;
        }
        emit.one(self.gpa, &buf, args) catch return;
        a.file.writePositionalAll(self.io, buf.items, a.offset) catch |err| {
            log.warn("AOF write failed: {s}", .{@errorName(err)});
            a.file.close(self.io);
            self.aof = null;
            return;
        };
        a.offset += buf.items.len;
        a.last_db = db;
    }

    // ------------------------------------------------------------------
    // Configuration helpers (requirepass guarded by cfg_mu)
    // ------------------------------------------------------------------

    pub fn requiresAuth(self: *Server) bool {
        self.cfg_mu.lockUncancelable(self.io);
        defer self.cfg_mu.unlock(self.io);
        return self.requirepass != null;
    }

    pub const AuthResult = enum { ok, wrong, not_configured };

    pub fn checkPassword(self: *Server, pass: []const u8) AuthResult {
        self.cfg_mu.lockUncancelable(self.io);
        defer self.cfg_mu.unlock(self.io);
        const req = self.requirepass orelse return .not_configured;
        if (std.mem.eql(u8, pass, req)) return .ok;
        return .wrong;
    }

    /// Returns an owned string (empty when no password is configured).
    pub fn requirepassValue(self: *Server, alloc: Allocator) ![]u8 {
        self.cfg_mu.lockUncancelable(self.io);
        defer self.cfg_mu.unlock(self.io);
        if (self.requirepass) |p| return try alloc.dupe(u8, p);
        return try alloc.dupe(u8, "");
    }

    pub fn setRequirepass(self: *Server, value: []const u8) !void {
        const new_pass: ?[]u8 = if (value.len > 0) try self.gpa.dupe(u8, value) else null;
        self.cfg_mu.lockUncancelable(self.io);
        defer self.cfg_mu.unlock(self.io);
        if (self.requirepass) |old| self.gpa.free(old);
        self.requirepass = new_pass;
    }

    // ------------------------------------------------------------------
    // Observability: SLOWLOG and LATENCY
    // ------------------------------------------------------------------

    fn freeSlowlogEntry(self: *Server, e: SlowlogEntry) void {
        for (e.args) |a| self.gpa.free(a);
        self.gpa.free(e.args);
        self.gpa.free(e.client_addr);
        self.gpa.free(e.client_name);
    }

    pub fn freeLatencyEvent(self: *Server, ev: *LatencyEvent) void {
        self.gpa.free(ev.name);
        ev.samples.deinit(self.gpa);
        self.gpa.destroy(ev);
    }

    pub fn getSlowlogLogSlowerThan(self: *Server) i64 {
        return self.slowlog_log_slower_than.load(.monotonic);
    }

    pub fn getSlowlogMaxLen(self: *Server) usize {
        return self.slowlog_max_len.load(.monotonic);
    }

    pub fn getLatencyMonitorThreshold(self: *Server) i64 {
        return self.latency_monitor_threshold.load(.monotonic);
    }

    pub fn setSlowlogLogSlowerThan(self: *Server, value: i64) void {
        self.slowlog_log_slower_than.store(value, .monotonic);
    }

    pub fn setSlowlogMaxLen(self: *Server, value: usize) void {
        self.slowlog_max_len.store(value, .monotonic);
        self.slowlog_mu.lockUncancelable(self.io);
        defer self.slowlog_mu.unlock(self.io);
        while (self.slowlog.items.len > value) {
            const old = self.slowlog.orderedRemove(0);
            self.freeSlowlogEntry(old);
        }
        self.persistSlowlogStateLocked();
    }

    pub fn setLatencyMonitorThreshold(self: *Server, value: i64) void {
        self.latency_monitor_threshold.store(value, .monotonic);
    }

    pub fn getLatencyTracking(self: *Server) bool {
        return self.latency_tracking.load(.monotonic);
    }

    pub fn setLatencyTracking(self: *Server, value: bool) void {
        self.latency_tracking.store(value, .monotonic);
    }

    /// Zero every per-command latency histogram counter. Safe to call
    /// concurrently with recorders; concurrent increments may be lost.
    pub fn clearLatencyHistogram(self: *Server) void {
        for (self.latency_histogram) |*cell| cell.store(0, .monotonic);
    }

    /// True when at least one observability sink is enabled, so the dispatch
    /// hot path can skip clock reads when histogram tracking, SLOWLOG and
    /// LATENCY are all off.
    pub fn observabilityEnabled(self: *Server) bool {
        if (self.replaying) return false;
        if (self.latency_tracking.load(.monotonic)) return true;
        const slow = self.slowlog_log_slower_than.load(.monotonic);
        const max_len = self.slowlog_max_len.load(.monotonic);
        return (slow >= 0 and max_len > 0) or self.latency_monitor_threshold.load(.monotonic) > 0;
    }

    /// Drop every slowlog entry. The id counter keeps advancing so ids stay
    /// unique across resets (matching Redis).
    pub fn slowlogClear(self: *Server) void {
        self.slowlog_mu.lockUncancelable(self.io);
        defer self.slowlog_mu.unlock(self.io);
        for (self.slowlog.items) |e| self.freeSlowlogEntry(e);
        self.slowlog.clearRetainingCapacity();
        self.persistSlowlogStateLocked();
    }

    fn slowlogRecord(self: *Server, cl: *Client, args: []const []const u8, duration_us: i64) void {
        if (self.replaying) return;
        const fast_threshold = self.slowlog_log_slower_than.load(.monotonic);
        const fast_max_len = self.slowlog_max_len.load(.monotonic);
        if (fast_threshold < 0 or fast_max_len == 0 or duration_us < fast_threshold) return;

        // Copy the client name under meta_mu, then release it before taking
        // slowlog_mu or doing any further allocation-heavy work.
        const name_copy: []u8 = blk: {
            cl.meta_mu.lockUncancelable(self.io);
            defer cl.meta_mu.unlock(self.io);
            break :blk self.gpa.dupe(u8, cl.name orelse "") catch return;
        };
        const owned_args = self.gpa.alloc([]u8, args.len) catch {
            self.gpa.free(name_copy);
            return;
        };
        var n: usize = 0;
        while (n < args.len) : (n += 1) {
            owned_args[n] = self.gpa.dupe(u8, args[n]) catch {
                for (owned_args[0..n]) |a| self.gpa.free(a);
                self.gpa.free(owned_args);
                self.gpa.free(name_copy);
                return;
            };
        }
        const addr_copy = self.gpa.dupe(u8, slowlog_client_addr_default) catch {
            for (owned_args) |a| self.gpa.free(a);
            self.gpa.free(owned_args);
            self.gpa.free(name_copy);
            return;
        };
        var entry: SlowlogEntry = .{
            .id = 0,
            .unix_sec = @divFloor(nowMs(self.io), 1000),
            .duration_us = duration_us,
            .args = owned_args,
            .client_addr = addr_copy,
            .client_name = name_copy,
        };

        self.slowlog_mu.lockUncancelable(self.io);
        defer self.slowlog_mu.unlock(self.io);
        // Config may have changed while copies were being made.
        const threshold = self.slowlog_log_slower_than.load(.monotonic);
        const max_len = self.slowlog_max_len.load(.monotonic);
        if (threshold < 0 or max_len == 0 or duration_us < threshold) {
            self.freeSlowlogEntry(entry);
            return;
        }
        entry.id = self.slowlog_next_id;
        self.slowlog.append(self.gpa, entry) catch {
            self.freeSlowlogEntry(entry);
            return;
        };
        self.slowlog_next_id += 1;
        while (self.slowlog.items.len > max_len) {
            const old = self.slowlog.orderedRemove(0);
            self.freeSlowlogEntry(old);
        }
        self.persistSlowlogStateLocked();
    }

    fn latencyRecordLocked(self: *Server, event_name: []const u8, latency_ms: i64, timestamp_s: i64) void {
        const gop = self.latency_events.getOrPut(event_name) catch return;
        if (!gop.found_existing) {
            const ev = self.gpa.create(LatencyEvent) catch {
                _ = self.latency_events.remove(event_name);
                return;
            };
            const name_copy = self.gpa.dupe(u8, event_name) catch {
                self.gpa.destroy(ev);
                _ = self.latency_events.remove(event_name);
                return;
            };
            ev.* = .{ .name = name_copy };
            gop.key_ptr.* = name_copy;
            gop.value_ptr.* = ev;
        }
        const ev = gop.value_ptr.*;
        ev.last_ts = timestamp_s;
        ev.last_latency_ms = latency_ms;
        if (latency_ms > ev.max_latency_ms) ev.max_latency_ms = latency_ms;
        if (ev.samples.items.len >= latency_samples_max) {
            _ = ev.samples.orderedRemove(0);
        }
        ev.samples.append(self.gpa, .{ .timestamp_s = timestamp_s, .latency_ms = latency_ms }) catch {};
    }

    fn latencyRecord(self: *Server, event_name: []const u8, latency_ms: i64) void {
        if (self.replaying) return;
        if (self.latency_monitor_threshold.load(.monotonic) <= 0) return;
        self.latency_mu.lockUncancelable(self.io);
        defer self.latency_mu.unlock(self.io);
        if (self.latency_monitor_threshold.load(.monotonic) <= 0) return;
        self.latencyRecordLocked(event_name, latency_ms, @divFloor(nowMs(self.io), 1000));
        self.persistLatencyStateLocked();
    }

    /// Record observability data for a completed top-level command. Called
    /// after the handler returns and shard locks are released. The latency
    /// histogram is lock-free; thresholds are loaded atomically so the common
    /// fast path takes no mutex at all. Only a command that exceeds a
    /// threshold acquires slowlog_mu or latency_mu.
    pub fn observeCommand(self: *Server, cl: *Client, cmd_id: ?specs.CommandId, args: []const []const u8, duration_us: i64) void {
        if (self.replaying) return;
        if (duration_us < 0) return;
        if (cmd_id) |id| self.recordLatencyHistogram(id, cl.id, duration_us);
        const slow_threshold = self.slowlog_log_slower_than.load(.monotonic);
        const max_len = self.slowlog_max_len.load(.monotonic);
        if (slow_threshold >= 0 and max_len > 0 and duration_us >= slow_threshold) {
            self.slowlogRecord(cl, args, duration_us);
        }
        const threshold_ms = self.latency_monitor_threshold.load(.monotonic);
        if (threshold_ms <= 0) return;
        const threshold_us = std.math.mul(i64, threshold_ms, 1000) catch return;
        if (duration_us < threshold_us) return;
        const latency_ms = @max(@as(i64, 1), @divTrunc(duration_us, 1000));
        // Match Redis: latency events below the slowlog threshold are
        // reported as fast-command, everything else as command.
        const event_name: []const u8 = if (slow_threshold >= 0 and duration_us < slow_threshold) "fast-command" else "command";
        self.latencyRecord(event_name, latency_ms);
    }

    // ------------------------------------------------------------------
    // Observability: latency histogram and sidecar persistence
    // ------------------------------------------------------------------

    fn latencyHistogramIndex(id: specs.CommandId, stripe: usize, bucket: usize) usize {
        const cmd_idx: usize = @backingInt(id);
        return (cmd_idx * observability.latency_stripes + stripe) * observability.bucket_count + bucket;
    }

    fn recordLatencyHistogram(self: *Server, id: specs.CommandId, client_id: u64, duration_us: i64) void {
        if (self.replaying) return;
        if (!self.latency_tracking.load(.monotonic)) return;
        const us: u64 = if (duration_us <= 0) 0 else @intCast(duration_us);
        const bucket = observability.bucketIndexFor(us);
        const stripe: usize = @intCast(client_id % observability.latency_stripes);
        const idx = latencyHistogramIndex(id, stripe, bucket);
        _ = self.latency_histogram[idx].fetchAdd(1, .monotonic);
    }

    const HistogramSnapshot = struct {
        id: specs.CommandId,
        counts: [observability.bucket_count]u64,
        cumulative: [observability.bucket_count]u64,
        calls: u64 = 0,
        nonempty: usize = 0,
    };

    fn snapshotCommandHistogram(self: *Server, id: specs.CommandId) HistogramSnapshot {
        var snap: HistogramSnapshot = .{
            .id = id,
            .counts = undefined,
            .cumulative = undefined,
        };
        var calls: u64 = 0;
        var b: usize = 0;
        while (b < observability.bucket_count) : (b += 1) {
            var total: u64 = 0;
            var s: usize = 0;
            while (s < observability.latency_stripes) : (s += 1) {
                const idx = latencyHistogramIndex(id, s, b);
                total += self.latency_histogram[idx].load(.monotonic);
            }
            snap.counts[b] = total;
            calls += total;
        }
        snap.calls = calls;
        observability.cumulativeCounts(&snap.counts, &snap.cumulative);
        snap.nonempty = observability.nonEmptyBucketCount(&snap.counts);
        return snap;
    }

    fn matchesRequestedName(spec_name: []const u8, requested_names: []const []const u8) bool {
        if (requested_names.len == 0) return true;
        for (requested_names) |name| {
            if (std.ascii.eqlIgnoreCase(name, spec_name)) return true;
        }
        return false;
    }

    /// Write a Redis 7 compatible LATENCY HISTOGRAM reply. The outer map maps
    /// lowercase command names to a map with "calls" and "histogram_usec";
    /// histogram_usec maps bucket upper bounds (microseconds) to cumulative
    /// call counts, omitting empty buckets. With requested_names empty every
    /// command with recorded calls is returned; otherwise names are matched
    /// case-insensitively, unknown names are ignored and duplicates collapse.
    pub fn writeLatencyHistogram(self: *Server, out: *resp.Out, requested_names: []const []const u8) !void {
        var matches: std.ArrayList(HistogramSnapshot) = .empty;
        defer matches.deinit(self.gpa);
        var i: usize = 0;
        while (i < specs.count()) : (i += 1) {
            const id: specs.CommandId = @fromBackingInt(@intCast(@as(u8, @intCast(i))));
            const spec = specs.specOf(id);
            if (!matchesRequestedName(spec.name, requested_names)) continue;
            const snap = self.snapshotCommandHistogram(id);
            if (snap.calls == 0) continue;
            try matches.append(self.gpa, snap);
        }
        try out.mapLen(matches.items.len);
        for (matches.items) |snap| {
            const spec = specs.specOf(snap.id);
            var name_buf: [64]u8 = undefined;
            std.debug.assert(spec.name.len <= name_buf.len);
            var lname = name_buf[0..spec.name.len];
            for (spec.name, 0..) |ch, j| lname[j] = std.ascii.toLower(ch);
            try out.bulk(lname);
            try out.mapLen(2);
            try out.bulk("calls");
            try out.int(@intCast(snap.calls));
            try out.bulk("histogram_usec");
            try out.mapLen(snap.nonempty);
            var b: usize = 0;
            while (b < observability.bucket_count) : (b += 1) {
                if (snap.counts[b] == 0) continue;
                try out.int(@intCast(observability.bucketUpperUs(b)));
                try out.int(@intCast(snap.cumulative[b]));
            }
        }
    }

    fn sidecarPath(self: *Server, alloc: Allocator, filename: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.cfg.dir, filename });
    }

    fn writeStateFile(self: *Server, filename: []const u8, data: []const u8) void {
        const path = self.sidecarPath(self.gpa, filename) catch |err| {
            log.warn("failed to allocate observability state path for {s}: {s}", .{ filename, @errorName(err) });
            return;
        };
        defer self.gpa.free(path);
        const file = std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true }) catch |err| {
            log.warn("failed to create observability state file {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        defer file.close(self.io);
        file.writeStreamingAll(self.io, data) catch |err| {
            log.warn("failed to write observability state file {s}: {s}", .{ path, @errorName(err) });
            return;
        };
    }

    fn readStateFile(self: *Server, filename: []const u8) ?[]u8 {
        const path = self.sidecarPath(self.gpa, filename) catch |err| {
            log.warn("failed to allocate observability state path for {s}: {s}", .{ filename, @errorName(err) });
            return null;
        };
        defer self.gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(state_file_max_bytes)) catch |err| {
            if (err != error.FileNotFound) {
                log.warn("failed to read observability state file {s}: {s}", .{ path, @errorName(err) });
            }
            return null;
        };
    }

    /// Persist SLOWLOG entries and the next id counter. Caller must hold
    /// slowlog_mu. Failures are logged and never bubble up to the command.
    pub fn persistSlowlogStateLocked(self: *Server) void {
        var arg_total: usize = 0;
        for (self.slowlog.items) |entry| arg_total += entry.args.len;
        const arg_views = self.gpa.alloc([]const u8, arg_total) catch |err| {
            log.warn("failed to persist slowlog state: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(arg_views);
        const entry_views = self.gpa.alloc(observability.SlowlogEntryView, self.slowlog.items.len) catch |err| {
            log.warn("failed to persist slowlog state: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(entry_views);
        var off: usize = 0;
        for (self.slowlog.items, 0..) |entry, i| {
            const start = off;
            for (entry.args) |arg| {
                arg_views[off] = arg;
                off += 1;
            }
            entry_views[i] = .{
                .id = entry.id,
                .unix_sec = entry.unix_sec,
                .duration_us = entry.duration_us,
                .args = arg_views[start..off],
                .client_addr = entry.client_addr,
                .client_name = entry.client_name,
            };
        }
        const data = observability.encodeSlowlog(self.gpa, self.slowlog_next_id, entry_views) catch |err| {
            log.warn("failed to encode slowlog state: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(data);
        self.writeStateFile(slowlog_state_filename, data);
    }

    pub fn persistSlowlogState(self: *Server) void {
        self.slowlog_mu.lockUncancelable(self.io);
        defer self.slowlog_mu.unlock(self.io);
        self.persistSlowlogStateLocked();
    }

    /// Persist LATENCY events. Caller must hold latency_mu.
    pub fn persistLatencyStateLocked(self: *Server) void {
        const views = self.gpa.alloc(observability.LatencyEventView, self.latency_events.count()) catch |err| {
            log.warn("failed to persist latency state: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(views);
        var it = self.latency_events.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            const ev = entry.value_ptr.*;
            views[i] = .{
                .name = ev.name,
                .samples = ev.samples.items,
                .last_ts = ev.last_ts,
                .last_latency_ms = ev.last_latency_ms,
                .max_latency_ms = ev.max_latency_ms,
            };
        }
        const data = observability.encodeLatency(self.gpa, views[0..i]) catch |err| {
            log.warn("failed to encode latency state: {s}", .{@errorName(err)});
            return;
        };
        defer self.gpa.free(data);
        self.writeStateFile(latency_state_filename, data);
    }

    pub fn persistLatencyState(self: *Server) void {
        self.latency_mu.lockUncancelable(self.io);
        defer self.latency_mu.unlock(self.io);
        self.persistLatencyStateLocked();
    }

    /// Remove every latency event and persist the empty state. Returns the
    /// number of removed events.
    pub fn latencyClear(self: *Server) i64 {
        self.latency_mu.lockUncancelable(self.io);
        defer self.latency_mu.unlock(self.io);
        var removed: i64 = 0;
        var it = self.latency_events.iterator();
        while (it.next()) |entry| {
            self.freeLatencyEvent(entry.value_ptr.*);
            removed += 1;
        }
        self.latency_events.clearRetainingCapacity();
        self.persistLatencyStateLocked();
        return removed;
    }

    /// Remove named latency events and persist; missing names are ignored.
    pub fn latencyClearNames(self: *Server, names: []const []const u8) i64 {
        self.latency_mu.lockUncancelable(self.io);
        defer self.latency_mu.unlock(self.io);
        var removed: i64 = 0;
        for (names) |name| {
            if (self.latency_events.fetchRemove(name)) |kv| {
                self.freeLatencyEvent(kv.value);
                removed += 1;
            }
        }
        if (removed > 0) self.persistLatencyStateLocked();
        return removed;
    }

    /// Load SLOWLOG and LATENCY sidecars from Config.dir. Missing files are
    /// normal; corrupt or truncated tails are ignored safely. Called once at
    /// startup after AOF replay.
    pub fn loadObservabilityState(self: *Server) void {
        self.loadSlowlogState();
        self.loadLatencyState();
    }

    fn copySlowlogEntry(self: *Server, rec: *const observability.SlowlogEntryOwned) Allocator.Error!SlowlogEntry {
        const args = try self.gpa.alloc([]u8, rec.args.len);
        var initialized: usize = 0;
        errdefer {
            for (args[0..initialized]) |arg| self.gpa.free(arg);
            self.gpa.free(args);
        }
        for (rec.args) |arg| {
            args[initialized] = try self.gpa.dupe(u8, arg);
            initialized += 1;
        }
        const addr = try self.gpa.dupe(u8, rec.client_addr);
        errdefer self.gpa.free(addr);
        const cname = try self.gpa.dupe(u8, rec.client_name);
        errdefer self.gpa.free(cname);
        return .{
            .id = rec.id,
            .unix_sec = rec.unix_sec,
            .duration_us = rec.duration_us,
            .args = args,
            .client_addr = addr,
            .client_name = cname,
        };
    }

    fn loadSlowlogState(self: *Server) void {
        const data = self.readStateFile(slowlog_state_filename) orelse return;
        defer self.gpa.free(data);
        var state = observability.decodeSlowlog(self.gpa, data) catch |err| {
            log.warn("failed to decode slowlog state: {s}", .{@errorName(err)});
            return;
        };
        defer state.deinit(self.gpa);

        self.slowlog_mu.lockUncancelable(self.io);
        defer self.slowlog_mu.unlock(self.io);

        var next_id = state.next_id;
        for (state.entries) |entry| {
            if (entry.id < std.math.maxInt(u64)) {
                next_id = @max(next_id, entry.id + 1);
            } else {
                next_id = @max(next_id, entry.id);
            }
        }
        if (next_id > self.slowlog_next_id) self.slowlog_next_id = next_id;

        const max_len = self.slowlog_max_len.load(.monotonic);
        const total = state.entries.len;
        const start = if (total > max_len) total - max_len else 0;
        var trimmed = start > 0;
        for (state.entries[start..]) |*rec| {
            const entry = self.copySlowlogEntry(rec) catch |err| {
                log.warn("failed to restore slowlog entry: {s}", .{@errorName(err)});
                continue;
            };
            self.slowlog.append(self.gpa, entry) catch {
                self.freeSlowlogEntry(entry);
                continue;
            };
        }
        while (self.slowlog.items.len > max_len) {
            const old = self.slowlog.orderedRemove(0);
            self.freeSlowlogEntry(old);
            trimmed = true;
        }
        if (trimmed) self.persistSlowlogStateLocked();
    }

    fn insertDecodedLatencyEvent(self: *Server, rec: *const observability.LatencyEventOwned) void {
        if (self.latency_events.contains(rec.name)) return;
        const ev = self.gpa.create(LatencyEvent) catch return;
        const name_copy = self.gpa.dupe(u8, rec.name) catch {
            self.gpa.destroy(ev);
            return;
        };
        var samples: std.ArrayList(LatencySample) = .empty;
        samples.ensureTotalCapacity(self.gpa, rec.samples.len) catch {
            self.gpa.free(name_copy);
            self.gpa.destroy(ev);
            return;
        };
        for (rec.samples) |sample| samples.appendAssumeCapacity(sample);
        ev.* = .{
            .name = name_copy,
            .samples = samples,
            .last_ts = rec.last_ts,
            .last_latency_ms = rec.last_latency_ms,
            .max_latency_ms = rec.max_latency_ms,
        };
        const gop = self.latency_events.getOrPut(name_copy) catch {
            self.freeLatencyEvent(ev);
            return;
        };
        if (gop.found_existing) {
            self.freeLatencyEvent(ev);
            return;
        }
        gop.key_ptr.* = name_copy;
        gop.value_ptr.* = ev;
    }

    fn loadLatencyState(self: *Server) void {
        const data = self.readStateFile(latency_state_filename) orelse return;
        defer self.gpa.free(data);
        var state = observability.decodeLatency(self.gpa, data) catch |err| {
            log.warn("failed to decode latency state: {s}", .{@errorName(err)});
            return;
        };
        defer state.deinit(self.gpa);

        self.latency_mu.lockUncancelable(self.io);
        defer self.latency_mu.unlock(self.io);
        for (state.events) |*rec| {
            self.insertDecodedLatencyEvent(rec);
        }
    }

    // ------------------------------------------------------------------
    // Client registry
    // ------------------------------------------------------------------

    pub fn clientCount(self: *Server) usize {
        self.clients_mu.lockUncancelable(self.io);
        defer self.clients_mu.unlock(self.io);
        return self.clients.items.len;
    }

    pub fn addClient(self: *Server, stream: std.Io.net.Stream) !*Client {
        const authed = !self.requiresAuth();
        const c = try self.gpa.create(Client);
        errdefer self.gpa.destroy(c);
        c.* = .{
            .srv = self,
            .stream = stream,
            .id = 0,
            .connected_at_ms = nowMs(self.io),
            .authed = authed,
        };
        c.sender = sender_mod.Sender.init(self.gpa, self.io, stream, .{
            .hard_limit_bytes = self.cfg.client_output_buffer_hard_limit,
            .soft_limit_bytes = self.cfg.client_output_buffer_soft_limit,
            .soft_limit_seconds = self.cfg.client_output_buffer_soft_seconds,
        }, self.memory_budget, &self.network_output_bytes, &self.slow_client_disconnects);
        try c.sender.start();
        errdefer {
            c.sender.stop(.abort);
            c.sender.deinit();
        }
        self.clients_mu.lockUncancelable(self.io);
        const id = self.next_client_id;
        c.id = id;
        self.clients.append(self.gpa, c) catch |err| {
            self.clients_mu.unlock(self.io);
            return err;
        };
        self.next_client_id = id + 1;
        self.clients_mu.unlock(self.io);
        _ = self.connections_received.fetchAdd(1, .monotonic);
        return c;
    }

    pub fn cleanupClient(self: *Server, c: *Client) void {
        // Detach pub/sub registrations first under pubsub_mu so a concurrent
        // publisher can no longer observe c once we release the lock.
        self.pubsub_mu.lockUncancelable(self.io);
        self.removeClientSubscriptionsLocked(c);
        self.pubsub_mu.unlock(self.io);

        // Remove from the registry; CLIENT LIST holds clients_mu for its whole
        // iteration, so after this point no other thread can reach c.
        self.clients_mu.lockUncancelable(self.io);
        for (self.clients.items, 0..) |cl, idx| {
            if (cl == c) {
                _ = self.clients.orderedRemove(idx);
                break;
            }
        }
        self.clients_mu.unlock(self.io);

        // Client-private state is no longer reachable by other threads.
        // Flush any queued replies (bounded), then join the writer before the
        // stream is closed and the Client is freed.
        c.sender.stop(.drain);
        c.sender.deinit();
        for (c.multi_queue.items) |q| {
            for (q.args) |a| self.gpa.free(a);
            self.gpa.free(q.args);
        }
        c.multi_queue.deinit(self.gpa);
        for (c.watched.items) |w| self.gpa.free(w.key);
        c.watched.deinit(self.gpa);
        if (c.name) |n| self.gpa.free(n);
        if (c.last_cmd) |l| self.gpa.free(l);
        c.sub_channels.deinit(self.gpa);
        c.sub_patterns.deinit(self.gpa);
        c.stream.close(self.io);
        self.gpa.destroy(c);
    }

    // ------------------------------------------------------------------
    // Pub/Sub
    // ------------------------------------------------------------------

    fn listContainsClient(list: []const *Client, c: *Client) bool {
        for (list) |x| if (x == c) return true;
        return false;
    }

    fn removeClientFromChannelMap(self: *Server, map: *std.StringHashMap(std.ArrayList(*Client)), name: []const u8, c: *Client) void {
        if (map.getPtr(name)) |list| {
            var j: usize = 0;
            while (j < list.items.len) {
                if (list.items[j] == c) {
                    _ = list.orderedRemove(j);
                } else j += 1;
            }
            if (list.items.len == 0) {
                if (map.fetchRemove(name)) |kv| {
                    var l = kv.value;
                    l.deinit(self.gpa);
                    self.gpa.free(kv.key);
                }
            }
        }
    }

    fn addToChannelMap(self: *Server, map: *std.StringHashMap(std.ArrayList(*Client)), name: []const u8, c: *Client) !void {
        const gop = try map.getOrPut(name);
        if (!gop.found_existing) {
            const key_copy = self.gpa.dupe(u8, name) catch |err| {
                _ = map.remove(name);
                return err;
            };
            gop.key_ptr.* = key_copy;
            gop.value_ptr.* = .empty;
        }
        if (!listContainsClient(gop.value_ptr.items, c)) {
            gop.value_ptr.append(self.gpa, c) catch |err| {
                if (gop.value_ptr.items.len == 0) {
                    if (map.fetchRemove(name)) |kv| {
                        var l = kv.value;
                        l.deinit(self.gpa);
                        self.gpa.free(kv.key);
                    }
                }
                return err;
            };
        }
    }

    /// Remove every subscription of c. Caller must hold pubsub_mu.
    fn removeClientSubscriptionsLocked(self: *Server, c: *Client) void {
        while (c.sub_channels.items.len > 0) {
            const name = c.sub_channels.items[0];
            self.removeClientFromChannelMap(&self.pubsub_channels, name, c);
            self.gpa.free(name);
            _ = c.sub_channels.orderedRemove(0);
        }
        while (c.sub_patterns.items.len > 0) {
            const pat = c.sub_patterns.items[0];
            self.removeClientFromChannelMap(&self.pubsub_patterns, pat, c);
            self.gpa.free(pat);
            _ = c.sub_patterns.orderedRemove(0);
        }
    }

    /// Drop all subscriptions of c under pubsub_mu (RESET / cleanup).
    pub fn pubsubClearClient(self: *Server, c: *Client) void {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        self.removeClientSubscriptionsLocked(c);
    }

    pub fn pubsubSubscribe(self: *Server, c: *Client, channel: []const u8) !bool {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        for (c.sub_channels.items) |existing| {
            if (std.mem.eql(u8, existing, channel)) return false;
        }
        try self.addToChannelMap(&self.pubsub_channels, channel, c);
        errdefer {
            self.removeClientFromChannelMap(&self.pubsub_channels, channel, c);
        }
        const copy = try self.gpa.dupe(u8, channel);
        errdefer self.gpa.free(copy);
        try c.sub_channels.append(self.gpa, copy);
        return true;
    }

    pub fn pubsubUnsubscribe(self: *Server, c: *Client, channel: []const u8) bool {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        var found = false;
        var i: usize = 0;
        while (i < c.sub_channels.items.len) {
            if (std.mem.eql(u8, c.sub_channels.items[i], channel)) {
                self.gpa.free(c.sub_channels.items[i]);
                _ = c.sub_channels.orderedRemove(i);
                found = true;
                break;
            } else i += 1;
        }
        self.removeClientFromChannelMap(&self.pubsub_channels, channel, c);
        return found;
    }

    pub fn pubsubPsubscribe(self: *Server, c: *Client, pattern: []const u8) !bool {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        for (c.sub_patterns.items) |existing| {
            if (std.mem.eql(u8, existing, pattern)) return false;
        }
        try self.addToChannelMap(&self.pubsub_patterns, pattern, c);
        errdefer {
            self.removeClientFromChannelMap(&self.pubsub_patterns, pattern, c);
        }
        const copy = try self.gpa.dupe(u8, pattern);
        errdefer self.gpa.free(copy);
        try c.sub_patterns.append(self.gpa, copy);
        return true;
    }

    pub fn pubsubPunsubscribe(self: *Server, c: *Client, pattern: []const u8) bool {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        var found = false;
        var i: usize = 0;
        while (i < c.sub_patterns.items.len) {
            if (std.mem.eql(u8, c.sub_patterns.items[i], pattern)) {
                self.gpa.free(c.sub_patterns.items[i]);
                _ = c.sub_patterns.orderedRemove(i);
                found = true;
                break;
            } else i += 1;
        }
        self.removeClientFromChannelMap(&self.pubsub_patterns, pattern, c);
        return found;
    }

    pub fn pubsubChannelCount(self: *Server) usize {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        return self.pubsub_channels.count();
    }

    pub fn pubsubPatternCount(self: *Server) usize {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        return self.pubsub_patterns.count();
    }

    pub fn pubsubNumSub(self: *Server, channel: []const u8) usize {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        if (self.pubsub_channels.getPtr(channel)) |list| return list.items.len;
        return 0;
    }

    /// Returns owned copies of channel names matching pattern; caller frees
    /// every element and the slice with `alloc`.
    pub fn pubsubChannelNames(self: *Server, alloc: Allocator, pattern: []const u8) ![][]u8 {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |n| alloc.free(n);
            list.deinit(alloc);
        }
        var it = self.pubsub_channels.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.items.len == 0) continue;
            if (pattern.len != 1 or pattern[0] != '*') {
                if (!util.globMatch(pattern, e.key_ptr.*)) continue;
            }
            const copy = try alloc.dupe(u8, e.key_ptr.*);
            errdefer alloc.free(copy);
            try list.append(alloc, copy);
        }
        return try list.toOwnedSlice(alloc);
    }

    fn deliver(self: *Server, target: *Client, parts: []const []const u8, out: *resp.Out) bool {
        target.meta_mu.lockUncancelable(self.io);
        const proto = target.proto;
        target.meta_mu.unlock(self.io);
        out.clear();
        out.proto = proto;
        out.arrayLen(parts.len) catch return false;
        for (parts) |p| out.bulk(p) catch return false;
        // Queue only: the target's writer thread performs socket I/O, so
        // pubsub_mu is never held across a blocking write.
        target.sender.enqueue(out.bytes()) catch return false;
        return true;
    }

    /// Deliver a published message. Holds pubsub_mu for the whole fan-out so
    /// no client can be cleaned up while its pointer is being delivered to;
    /// delivery only appends encoded frames to bounded per-client queues.
    /// Returns the number of clients that were enqueued the message.
    pub fn pubsubPublish(self: *Server, channel: []const u8, message: []const u8) usize {
        self.pubsub_mu.lockUncancelable(self.io);
        defer self.pubsub_mu.unlock(self.io);
        var out = resp.Out.init(self.gpa, 2);
        defer out.deinit();
        var receivers: usize = 0;
        if (self.pubsub_channels.getPtr(channel)) |list| {
            for (list.items) |target| {
                if (self.deliver(target, &.{ "message", channel, message }, &out)) receivers += 1;
            }
        }
        var it = self.pubsub_patterns.iterator();
        while (it.next()) |e| {
            if (!util.globMatch(e.key_ptr.*, channel)) continue;
            for (e.value_ptr.items) |target| {
                if (self.deliver(target, &.{ "pmessage", e.key_ptr.*, channel, message }, &out)) receivers += 1;
            }
        }
        return receivers;
    }

    // ------------------------------------------------------------------
    // Connection loop
    // ------------------------------------------------------------------

    pub fn clientThread(c: *Client) void {
        c.srv.handleConnection(c);
    }

    fn replyProtocolError(self: *Server, c: *Client, out: *resp.Out) void {
        _ = self;
        out.clear();
        out.proto = c.proto;
        out.err("ERR Protocol error") catch {};
        c.sender.enqueue(out.bytes()) catch {};
    }

    pub fn handleConnection(self: *Server, c: *Client) void {
        defer self.cleanupClient(c);
        var recv = recv_buffer_mod.RecvBuffer.init(
            &self.buffer_pool,
            64 * 1024,
            request.max_frame_len,
        ) catch |err| {
            log.warn("failed to allocate connection buffer: {s}", .{@errorName(err)});
            return;
        };
        defer recv.deinit();
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var out = resp.Out.init(self.gpa, 2);
        defer out.deinit();

        while (true) {
            // Drain all complete requests already buffered before reading more.
            while (recv.len() > 0) {
                _ = arena_state.reset(.retain_capacity);
                const arena = arena_state.allocator();
                const parsed = request.parse(arena, recv.data()) catch {
                    log.warn("failed to parse request: out of memory", .{});
                    return;
                };
                switch (parsed) {
                    .need_more => |nm| {
                        // Drop complete leading blank lines so they cannot
                        // accumulate; grow only from received bytes below.
                        if (nm.consumed > 0) recv.consume(nm.consumed);
                        break;
                    },
                    .protocol_error => {
                        self.replyProtocolError(c, &out);
                        return;
                    },
                    .command => |cmd| {
                        recv.consume(cmd.consumed);
                        if (cmd.args.len == 0) continue;
                        out.clear();
                        out.proto = c.proto;
                        commands.dispatch(self, c, cmd.args, &out);
                        if (out.bytes().len > 0) c.sender.enqueue(out.bytes()) catch return;
                        if (c.closing) return;
                        if (c.shutdown) {
                            c.sender.stop(.drain);
                            std.process.exit(0);
                        }
                    },
                }
            }

            if (recv.len() == 0) {
                recv.shrinkIfIdle();
            } else {
                recv.compact();
            }
            if (recv.writable().len == 0) {
                recv.growTo(recv.len() + 1) catch {
                    self.replyProtocolError(c, &out);
                    return;
                };
            }
            var iov = [_][]u8{recv.writable()};
            const n = (&c.stream).read(self.io, &iov) catch break;
            if (n == 0) break;
            _ = self.network_input_bytes.fetchAdd(n, .monotonic);
            recv.didRead(n);
        }
    }
};

const TestHarness = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    srv: *Server,

    fn init(alloc: Allocator, cfg_in: Config) !TestHarness {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        errdefer alloc.free(dir_path);
        var cfg = cfg_in;
        cfg.dir = dir_path;
        const srv = try Server.create(alloc, std.testing.io, cfg);
        return .{ .tmp = tmp, .dir_path = dir_path, .srv = srv };
    }

    fn deinit(self: *TestHarness, alloc: Allocator) void {
        self.srv.destroy();
        alloc.free(self.dir_path);
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn restart(self: *TestHarness, alloc: Allocator, cfg_in: Config) !void {
        self.srv.destroy();
        var cfg = cfg_in;
        cfg.dir = self.dir_path;
        self.srv = try Server.create(alloc, std.testing.io, cfg);
        self.srv.loadObservabilityState();
    }
};

fn newTestClient(srv: *Server, id: u64) Client {
    return .{
        .srv = srv,
        .stream = undefined,
        .id = id,
        .proto = 2,
        .authed = true,
    };
}

fn freeTestClient(cl: *Client) void {
    const gpa = cl.srv.gpa;
    for (cl.multi_queue.items) |q| {
        for (q.args) |a| gpa.free(a);
        gpa.free(q.args);
    }
    cl.multi_queue.deinit(gpa);
    for (cl.watched.items) |w| gpa.free(w.key);
    cl.watched.deinit(gpa);
    cl.sub_channels.deinit(gpa);
    cl.sub_patterns.deinit(gpa);
    if (cl.name) |n| gpa.free(n);
    if (cl.last_cmd) |l| gpa.free(l);
}

test "latency histogram write, filtering, tracking toggle and clear" {
    const alloc = std.testing.allocator;
    var h = try TestHarness.init(alloc, .{
        .slowlog_log_slower_than = -1,
        .latency_monitor_threshold = 0,
    });
    defer h.deinit(alloc);
    const srv = h.srv;

    var cl = newTestClient(srv, 1);
    defer freeTestClient(&cl);
    var cl2 = newTestClient(srv, 17);
    defer freeTestClient(&cl2);

    srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 5);
    srv.observeCommand(&cl2, .GET, &.{ "GET", "k" }, 5);
    srv.observeCommand(&cl, .SET, &.{ "SET", "k", "v" }, 0);
    srv.observeCommand(&cl, null, &.{"BOGUS"}, 5);

    var out = resp.Out.init(alloc, 2);
    defer out.deinit();
    try srv.writeLatencyHistogram(&out, &.{});
    const expected_resp2 = "*4\r\n" ++
        "$3\r\nget\r\n" ++
        "*4\r\n$5\r\ncalls\r\n:2\r\n$14\r\nhistogram_usec\r\n*2\r\n:8\r\n:2\r\n" ++
        "$3\r\nset\r\n" ++
        "*4\r\n$5\r\ncalls\r\n:1\r\n$14\r\nhistogram_usec\r\n*2\r\n:1\r\n:1\r\n";
    try std.testing.expectEqualStrings(expected_resp2, out.bytes());

    var out3 = resp.Out.init(alloc, 3);
    defer out3.deinit();
    try srv.writeLatencyHistogram(&out3, &.{ "GeT", "unknown", "get" });
    const expected_resp3 = "%1\r\n" ++
        "$3\r\nget\r\n" ++
        "%2\r\n$5\r\ncalls\r\n:2\r\n$14\r\nhistogram_usec\r\n%1\r\n:8\r\n:2\r\n";
    try std.testing.expectEqualStrings(expected_resp3, out3.bytes());

    var out_unknown = resp.Out.init(alloc, 2);
    defer out_unknown.deinit();
    try srv.writeLatencyHistogram(&out_unknown, &.{"NOPE"});
    try std.testing.expectEqualStrings("*0\r\n", out_unknown.bytes());

    try std.testing.expect(srv.observabilityEnabled());
    srv.setLatencyTracking(false);
    try std.testing.expect(!srv.getLatencyTracking());
    try std.testing.expect(!srv.observabilityEnabled());
    srv.observeCommand(&cl, .PING, &.{"PING"}, 7);

    var out_ping = resp.Out.init(alloc, 2);
    defer out_ping.deinit();
    try srv.writeLatencyHistogram(&out_ping, &.{"ping"});
    try std.testing.expectEqualStrings("*0\r\n", out_ping.bytes());

    srv.setLatencyTracking(true);
    srv.replaying = true;
    try std.testing.expect(!srv.observabilityEnabled());
    srv.observeCommand(&cl, .PING, &.{"PING"}, 7);
    srv.replaying = false;
    try std.testing.expect(srv.observabilityEnabled());
    out_ping.clear();
    try srv.writeLatencyHistogram(&out_ping, &.{"ping"});
    try std.testing.expectEqualStrings("*0\r\n", out_ping.bytes());

    srv.observeCommand(&cl, .PING, &.{"PING"}, 7);
    out_ping.clear();
    try srv.writeLatencyHistogram(&out_ping, &.{"ping"});
    const expected_ping = "*2\r\n" ++
        "$4\r\nping\r\n" ++
        "*4\r\n$5\r\ncalls\r\n:1\r\n$14\r\nhistogram_usec\r\n*2\r\n:8\r\n:1\r\n";
    try std.testing.expectEqualStrings(expected_ping, out_ping.bytes());

    srv.clearLatencyHistogram();
    out_ping.clear();
    try srv.writeLatencyHistogram(&out_ping, &.{"ping"});
    try std.testing.expectEqualStrings("*0\r\n", out_ping.bytes());
}

test "dispatch records command id once per top-level command" {
    const alloc = std.testing.allocator;
    var h = try TestHarness.init(alloc, .{
        .slowlog_log_slower_than = -1,
        .latency_monitor_threshold = 0,
    });
    defer h.deinit(alloc);
    var cl = newTestClient(h.srv, 3);
    defer freeTestClient(&cl);
    var out = resp.Out.init(alloc, 2);
    defer out.deinit();

    commands.dispatch(h.srv, &cl, &.{"PING"}, &out);
    out.clear();
    commands.dispatch(h.srv, &cl, &.{"NOPE"}, &out);
    out.clear();
    commands.dispatch(h.srv, &cl, &.{"GET"}, &out);
    out.clear();
    commands.dispatch(h.srv, &cl, &.{"MULTI"}, &out);
    out.clear();
    commands.dispatch(h.srv, &cl, &.{ "SET", "k", "v" }, &out);
    out.clear();
    commands.dispatch(h.srv, &cl, &.{"EXEC"}, &out);

    var hist = resp.Out.init(alloc, 3);
    defer hist.deinit();
    try h.srv.writeLatencyHistogram(&hist, &.{ "ping", "get", "set", "exec" });
    const bytes = hist.bytes();
    try std.testing.expect(std.mem.startsWith(u8, bytes, "%4\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "$4\r\nping\r\n%2\r\n$5\r\ncalls\r\n:1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "$3\r\nget\r\n%2\r\n$5\r\ncalls\r\n:1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "$3\r\nset\r\n%2\r\n$5\r\ncalls\r\n:1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "$4\r\nexec\r\n%2\r\n$5\r\ncalls\r\n:1\r\n") != null);
}

test "latency events classify fast-command vs command" {
    const alloc = std.testing.allocator;
    var h = try TestHarness.init(alloc, .{
        .slowlog_log_slower_than = 10_000,
        .slowlog_max_len = 8,
        .latency_monitor_threshold = 1,
    });
    defer h.deinit(alloc);
    var cl = newTestClient(h.srv, 1);
    defer freeTestClient(&cl);

    h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 5_000);
    {
        h.srv.latency_mu.lockUncancelable(h.srv.io);
        defer h.srv.latency_mu.unlock(h.srv.io);
        try std.testing.expect(h.srv.latency_events.get("fast-command") != null);
        try std.testing.expect(h.srv.latency_events.get("command") == null);
        const ev = h.srv.latency_events.get("fast-command").?;
        try std.testing.expectEqual(@as(i64, 5), ev.last_latency_ms);
        try std.testing.expectEqual(@as(i64, 5), ev.max_latency_ms);
        try std.testing.expectEqual(@as(usize, 1), ev.samples.items.len);
    }

    h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 20_000);
    {
        h.srv.latency_mu.lockUncancelable(h.srv.io);
        defer h.srv.latency_mu.unlock(h.srv.io);
        try std.testing.expect(h.srv.latency_events.get("fast-command") != null);
        const ev = h.srv.latency_events.get("command").?;
        try std.testing.expectEqual(@as(i64, 20), ev.last_latency_ms);
        try std.testing.expectEqual(@as(i64, 20), ev.max_latency_ms);
    }
    try std.testing.expectEqual(@as(usize, 1), h.srv.slowlog.items.len);

    h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 2_000);
    {
        h.srv.latency_mu.lockUncancelable(h.srv.io);
        defer h.srv.latency_mu.unlock(h.srv.io);
        const ev = h.srv.latency_events.get("fast-command").?;
        try std.testing.expectEqual(@as(usize, 2), ev.samples.items.len);
        try std.testing.expectEqual(@as(i64, 2), ev.last_latency_ms);
        try std.testing.expectEqual(@as(i64, 5), ev.max_latency_ms);
    }

    // Disabling slowlog makes every event "command".
    var h2 = try TestHarness.init(alloc, .{
        .slowlog_log_slower_than = -1,
        .latency_monitor_threshold = 1,
    });
    defer h2.deinit(alloc);
    var cl2 = newTestClient(h2.srv, 1);
    defer freeTestClient(&cl2);
    h2.srv.observeCommand(&cl2, .GET, &.{ "GET", "k" }, 5_000);
    {
        h2.srv.latency_mu.lockUncancelable(h2.srv.io);
        defer h2.srv.latency_mu.unlock(h2.srv.io);
        try std.testing.expect(h2.srv.latency_events.get("command") != null);
        try std.testing.expect(h2.srv.latency_events.get("fast-command") == null);
    }

    // A non-positive latency threshold produces no latency events.
    var h3 = try TestHarness.init(alloc, .{
        .slowlog_log_slower_than = 10_000,
        .latency_monitor_threshold = 0,
    });
    defer h3.deinit(alloc);
    var cl3 = newTestClient(h3.srv, 1);
    defer freeTestClient(&cl3);
    h3.srv.observeCommand(&cl3, .GET, &.{ "GET", "k" }, 50_000);
    try std.testing.expectEqual(@as(usize, 0), h3.srv.latency_events.count());
    try std.testing.expectEqual(@as(usize, 1), h3.srv.slowlog.items.len);
}

test "slowlog sidecar persists entries, trimming and reset" {
    const alloc = std.testing.allocator;
    var h = try TestHarness.init(alloc, .{
        .slowlog_log_slower_than = 0,
        .slowlog_max_len = 2,
        .latency_monitor_threshold = 0,
    });
    defer h.deinit(alloc);
    // Missing sidecars are a normal first start.
    h.srv.loadObservabilityState();
    try std.testing.expectEqual(@as(usize, 0), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.srv.latency_events.count());
    {
        var cl = newTestClient(h.srv, 1);
        defer freeTestClient(&cl);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "a" }, 100);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "b" }, 200);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "c" }, 300);
    }
    try std.testing.expectEqual(@as(usize, 2), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 1), h.srv.slowlog.items[0].id);
    try std.testing.expectEqual(@as(i64, 300), h.srv.slowlog.items[1].duration_us);
    try std.testing.expectEqualStrings("c", h.srv.slowlog.items[1].args[1]);
    try std.testing.expectEqual(@as(u64, 3), h.srv.slowlog_next_id);

    try h.restart(alloc, .{
        .slowlog_log_slower_than = 0,
        .slowlog_max_len = 2,
        .latency_monitor_threshold = 0,
    });
    try std.testing.expectEqual(@as(usize, 2), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 1), h.srv.slowlog.items[0].id);
    try std.testing.expectEqual(@as(i64, 200), h.srv.slowlog.items[0].duration_us);
    try std.testing.expectEqual(@as(u64, 2), h.srv.slowlog.items[1].id);
    try std.testing.expectEqual(@as(i64, 300), h.srv.slowlog.items[1].duration_us);
    try std.testing.expectEqualStrings("b", h.srv.slowlog.items[0].args[1]);
    try std.testing.expectEqualStrings("c", h.srv.slowlog.items[1].args[1]);
    try std.testing.expectEqualStrings(slowlog_client_addr_default, h.srv.slowlog.items[0].client_addr);
    try std.testing.expectEqualStrings("", h.srv.slowlog.items[0].client_name);
    try std.testing.expectEqual(@as(u64, 3), h.srv.slowlog_next_id);

    h.srv.setSlowlogMaxLen(1);
    try std.testing.expectEqual(@as(usize, 1), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 2), h.srv.slowlog.items[0].id);
    try h.restart(alloc, .{
        .slowlog_log_slower_than = 0,
        .slowlog_max_len = 1,
        .latency_monitor_threshold = 0,
    });
    try std.testing.expectEqual(@as(usize, 1), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 2), h.srv.slowlog.items[0].id);

    h.srv.slowlogClear();
    try std.testing.expectEqual(@as(usize, 0), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 3), h.srv.slowlog_next_id);
    try h.restart(alloc, .{
        .slowlog_log_slower_than = 0,
        .slowlog_max_len = 1,
        .latency_monitor_threshold = 0,
    });
    try std.testing.expectEqual(@as(usize, 0), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 3), h.srv.slowlog_next_id);

    {
        var cl = newTestClient(h.srv, 1);
        defer freeTestClient(&cl);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "d" }, 400);
    }
    try std.testing.expectEqual(@as(usize, 1), h.srv.slowlog.items.len);
    try std.testing.expectEqual(@as(u64, 3), h.srv.slowlog.items[0].id);
}

test "latency sidecar persists events and resets" {
    const alloc = std.testing.allocator;
    const cfg: Config = .{
        .slowlog_log_slower_than = 10_000,
        .slowlog_max_len = 8,
        .latency_monitor_threshold = 1,
    };
    var h = try TestHarness.init(alloc, cfg);
    defer h.deinit(alloc);
    {
        var cl = newTestClient(h.srv, 1);
        defer freeTestClient(&cl);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 5_000);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 7_000);
    }
    try h.restart(alloc, cfg);
    {
        h.srv.latency_mu.lockUncancelable(h.srv.io);
        defer h.srv.latency_mu.unlock(h.srv.io);
        try std.testing.expectEqual(@as(usize, 1), h.srv.latency_events.count());
        const ev = h.srv.latency_events.get("fast-command").?;
        try std.testing.expectEqual(@as(usize, 2), ev.samples.items.len);
        try std.testing.expectEqual(@as(i64, 5), ev.samples.items[0].latency_ms);
        try std.testing.expectEqual(@as(i64, 7), ev.samples.items[1].latency_ms);
        try std.testing.expectEqual(@as(i64, 7), ev.last_latency_ms);
        try std.testing.expectEqual(@as(i64, 7), ev.max_latency_ms);
    }

    try std.testing.expectEqual(@as(i64, 1), h.srv.latencyClear());
    try std.testing.expectEqual(@as(usize, 0), h.srv.latency_events.count());
    try h.restart(alloc, cfg);
    try std.testing.expectEqual(@as(usize, 0), h.srv.latency_events.count());

    {
        var cl = newTestClient(h.srv, 1);
        defer freeTestClient(&cl);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 2_000);
        h.srv.observeCommand(&cl, .GET, &.{ "GET", "k" }, 30_000);
    }
    try std.testing.expectEqual(@as(i64, 1), h.srv.latencyClearNames(&.{"fast-command"}));
    try h.restart(alloc, cfg);
    {
        h.srv.latency_mu.lockUncancelable(h.srv.io);
        defer h.srv.latency_mu.unlock(h.srv.io);
        try std.testing.expectEqual(@as(usize, 1), h.srv.latency_events.count());
        try std.testing.expect(h.srv.latency_events.get("command") != null);
        try std.testing.expect(h.srv.latency_events.get("fast-command") == null);
    }
}
