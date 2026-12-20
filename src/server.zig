//! Server runtime: configuration, client lifecycle, locking, pub/sub fan-out,
//! AOF append/replay, and the per-connection read/execute/write loop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const resp = @import("resp.zig");
const commands = @import("commands.zig");
const util = @import("util.zig");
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

pub const LatencySample = struct {
    timestamp_s: i64,
    latency_ms: i64,
};

pub const LatencyEvent = struct {
    name: []u8,
    samples: std.ArrayList(LatencySample) = .empty,
    last_ts: i64 = 0,
    last_latency_ms: i64 = 0,
    max_latency_ms: i64 = 0,
};

/// Maximum samples retained per latency event (matches Redis LATENCY_TS_LEN).
pub const latency_samples_max: usize = 160;
/// Placeholder client address reported in SLOWLOG entries; consistent with
/// the address printed by CLIENT INFO/LIST.
pub const slowlog_client_addr_default = "127.0.0.1:0";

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
    }

    pub fn setLatencyMonitorThreshold(self: *Server, value: i64) void {
        self.latency_monitor_threshold.store(value, .monotonic);
    }

    /// True when at least one observability sink is enabled, so the dispatch
    /// hot path can skip clock reads when both SLOWLOG and LATENCY are off.
    pub fn observabilityEnabled(self: *Server) bool {
        if (self.replaying) return false;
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
    }

    /// Record observability data for a completed top-level command. Called
    /// after the handler returns and shard locks are released. Thresholds are
    /// loaded atomically so the common fast path takes no mutex at all; only a
    /// command that actually exceeds a threshold acquires slowlog_mu or
    /// latency_mu (meta_mu -> slowlog_mu; latency_mu standalone).
    pub fn observeCommand(self: *Server, cl: *Client, args: []const []const u8, duration_us: i64) void {
        if (self.replaying) return;
        if (duration_us < 0) return;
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
        self.latencyRecord("command", latency_ms);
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
