//! Command dispatch pipeline: validation, authentication, pub/sub mode gates,
//! striped key locking, MULTI/EXEC transactions, WATCH checks, handler
//! chaining, statistics and AOF logging.

const std = @import("std");
const server = @import("server.zig");
const resp = @import("resp.zig");
const specs = @import("specs.zig");
const striped = @import("sync/striped_lock.zig");
const session_mod = @import("storage/session/storage_session.zig");
const api_mod = @import("api/garnet_api.zig");
const util = @import("util.zig");
const cmd_string = @import("cmd_string.zig");
const cmd_key = @import("cmd_key.zig");
const cmd_list = @import("cmd_list.zig");
const cmd_hash = @import("cmd_hash.zig");
const cmd_set = @import("cmd_set.zig");
const cmd_zset = @import("cmd_zset.zig");
const cmd_pubsub = @import("cmd_pubsub.zig");
const cmd_server = @import("cmd_server.zig");
const cmd_hll = @import("cmd_hll.zig");
const cmd_geo = @import("cmd_geo.zig");

const Server = server.Server;
const Client = server.Client;
const Out = resp.Out;
const Allocator = std.mem.Allocator;
const StorageSession = session_mod.StorageSession;
const GarnetApi = api_mod.Default;

/// Entry point used by the connection loop and AOF replay. Acquires whatever
/// striped shard locks the command needs, unless invoked from EXEC which has
/// already pre-locked the union of watched and queued keys.
pub fn dispatch(srv: *Server, cl: *Client, args: []const []const u8, out: *Out) void {
    const start_len = out.buf.items.len;
    const observe = args.len > 0 and srv.observabilityEnabled();
    const started_us = if (observe) std.Io.Clock.awake.now(srv.io).toMicroseconds() else 0;
    var cmd_id: ?specs.CommandId = null;
    dispatchInner(srv, cl, args, out, false, null, &cmd_id) catch |err| {
        out.buf.shrinkRetainingCapacity(start_len);
        out.errFmt("ERR internal error: {s}", .{@errorName(err)}) catch {};
    };
    // Observability is measured per top-level dispatch only. EXEC recurses
    // through dispatchInner for queued commands, so a transaction is logged
    // once under EXEC rather than once per nested command. Shard locks are
    // already released here; the fast path only loads atomics.
    if (observe) {
        const duration_us = std.Io.Clock.awake.now(srv.io).toMicroseconds() - started_us;
        srv.observeCommand(cl, cmd_id, args, duration_us);
    }
}

fn dupArgs(alloc: Allocator, args: []const []const u8) ![][]u8 {
    const owned = try alloc.alloc([]u8, args.len);
    var initialized: usize = 0;
    errdefer {
        for (owned[0..initialized]) |a| alloc.free(a);
        alloc.free(owned);
    }
    for (args, 0..) |a, i| {
        owned[i] = try alloc.dupe(u8, a);
        initialized += 1;
    }
    return owned;
}

fn freeArgs(alloc: Allocator, args: [][]u8) void {
    for (args) |a| alloc.free(a);
    alloc.free(args);
}

/// Caller must hold cl.meta_mu.
fn clearMultiQueueLocked(srv: *Server, cl: *Client) void {
    for (cl.multi_queue.items) |q| freeArgs(srv.gpa, q.args);
    cl.multi_queue.clearRetainingCapacity();
}

/// Caller must hold cl.meta_mu.
fn clearWatchedLocked(srv: *Server, cl: *Client) void {
    for (cl.watched.items) |w| srv.gpa.free(w.key);
    cl.watched.clearRetainingCapacity();
}

fn upperName(buf: []u8, raw: []const u8) ?[]const u8 {
    if (raw.len > buf.len) return null;
    for (raw, 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    return buf[0..raw.len];
}

fn isAllowedInPubSub(id: specs.CommandId) bool {
    return switch (id) {
        .SUBSCRIBE, .UNSUBSCRIBE, .PSUBSCRIBE, .PUNSUBSCRIBE, .PING, .QUIT, .RESET => true,
        else => false,
    };
}

fn notQueued(id: specs.CommandId) bool {
    return switch (id) {
        .MULTI, .EXEC, .DISCARD, .WATCH, .RESET, .QUIT => true,
        else => false,
    };
}

const HandlerModule = enum {
    string,
    key,
    list,
    hash,
    set,
    zset,
    pubsub,
    server,
    hll,
    geo,
    /// MULTI/EXEC/DISCARD/WATCH/UNWATCH are handled by transaction control
    /// before regular handler dispatch.
    transaction,
};

/// Exhaustive static routing from CommandId to the module that owns it.
/// The compiler rejects any CommandId missing from this switch, and a unit
/// test below verifies the mapping stays in sync with specs.
fn moduleOf(id: specs.CommandId) HandlerModule {
    return switch (id) {
        // string
        .GET, .SET, .SETNX, .SETEX, .PSETEX, .GETSET, .GETDEL, .GETEX, .MGET, .MSET, .MSETNX, .APPEND, .STRLEN, .GETRANGE, .SUBSTR, .SETRANGE, .INCR, .DECR, .INCRBY, .DECRBY, .INCRBYFLOAT, .SETBIT, .GETBIT, .BITCOUNT, .BITOP, .BITPOS, .BITFIELD, .BITFIELD_RO => .string,
        // key
        .DEL, .UNLINK, .EXISTS, .TOUCH, .TYPE, .KEYS, .SCAN, .RANDOMKEY, .RENAME, .RENAMENX, .COPY, .MOVE, .EXPIRE, .PEXPIRE, .EXPIREAT, .PEXPIREAT, .TTL, .PTTL, .EXPIRETIME, .PEXPIRETIME, .PERSIST, .DBSIZE, .FLUSHDB, .FLUSHALL, .SELECT => .key,
        // list
        .LPUSH, .RPUSH, .LPUSHX, .RPUSHX, .LPOP, .RPOP, .LLEN, .LRANGE, .LINDEX, .LSET, .LREM, .LTRIM, .LPOS, .LMOVE, .RPOPLPUSH, .LINSERT => .list,
        // hash
        .HSET, .HMSET, .HSETNX, .HGET, .HMGET, .HGETALL, .HDEL, .HKEYS, .HVALS, .HLEN, .HEXISTS, .HSTRLEN, .HINCRBY, .HINCRBYFLOAT, .HRANDFIELD, .HSCAN => .hash,
        // set
        .SINTER, .SUNION, .SDIFF, .SINTERSTORE, .SUNIONSTORE, .SDIFFSTORE, .SADD, .SREM, .SMEMBERS, .SISMEMBER, .SMISMEMBER, .SCARD, .SPOP, .SRANDMEMBER, .SMOVE, .SINTERCARD, .SSCAN => .set,
        // zset
        .ZADD, .ZREM, .ZSCORE, .ZMSCORE, .ZCARD, .ZCOUNT, .ZRANK, .ZREVRANK, .ZRANGE, .ZREVRANGE, .ZRANGEBYSCORE, .ZREVRANGEBYSCORE, .ZRANGEBYLEX, .ZREVRANGEBYLEX, .ZLEXCOUNT, .ZINCRBY, .ZPOPMIN, .ZPOPMAX, .ZREMRANGEBYRANK, .ZREMRANGEBYSCORE, .ZREMRANGEBYLEX, .ZUNIONSTORE, .ZINTERSTORE, .ZRANDMEMBER, .ZSCAN, .ZDIFF, .ZDIFFSTORE, .ZINTER, .ZINTERCARD, .ZUNION, .ZRANGESTORE, .ZMPOP => .zset,
        // pubsub
        .SUBSCRIBE, .PSUBSCRIBE, .UNSUBSCRIBE, .PUNSUBSCRIBE, .PUBLISH, .PUBSUB => .pubsub,
        // server
        .PING, .ECHO, .QUIT, .AUTH, .HELLO, .RESET, .CLIENT, .CONFIG, .INFO, .COMMAND, .TIME, .SAVE, .BGSAVE, .LASTSAVE, .SHUTDOWN, .DEBUG, .MEMORY, .OBJECT, .ROLE, .WAIT, .LOLWUT, .SLOWLOG, .LATENCY => .server,
        // hyperloglog
        .PFADD, .PFCOUNT, .PFMERGE => .hll,
        // geo
        .GEOADD, .GEODIST, .GEOHASH, .GEOPOS, .GEOSEARCH, .GEOSEARCHSTORE, .GEORADIUS, .GEORADIUS_RO, .GEORADIUSBYMEMBER, .GEORADIUSBYMEMBER_RO => .geo,
        .MULTI, .EXEC, .DISCARD, .WATCH, .UNWATCH => .transaction,
    };
}

fn dispatchHandlers(
    srv: *Server,
    cl: *Client,
    id: specs.CommandId,
    args: []const []const u8,
    out: *Out,
) !bool {
    return switch (moduleOf(id)) {
        .string => try cmd_string.dispatch(srv, cl, id, args, out),
        .key => try cmd_key.dispatch(srv, cl, id, args, out),
        .list => try cmd_list.dispatch(srv, cl, id, args, out),
        .hash => try cmd_hash.dispatch(srv, cl, id, args, out),
        .set => try cmd_set.dispatch(srv, cl, id, args, out),
        .zset => try cmd_zset.dispatch(srv, cl, id, args, out),
        .pubsub => try cmd_pubsub.dispatch(srv, cl, id, args, out),
        .server => try cmd_server.dispatch(srv, cl, id, args, out),
        .hll => try cmd_hll.dispatch(srv, cl, id, args, out),
        .geo => try cmd_geo.dispatch(srv, cl, id, args, out),
        .transaction => false,
    };
}

/// Caller must hold cl.meta_mu.
fn setLastCmdLocked(srv: *Server, cl: *Client, raw: []const u8) void {
    const copy = srv.gpa.dupe(u8, raw) catch return;
    if (cl.last_cmd) |old| srv.gpa.free(old);
    cl.last_cmd = copy;
}

fn setLastCmd(srv: *Server, cl: *Client, raw: []const u8) void {
    cl.meta_mu.lockUncancelable(srv.io);
    defer cl.meta_mu.unlock(srv.io);
    setLastCmdLocked(srv, cl, raw);
}

fn bumpProcessed(srv: *Server) void {
    _ = srv.commands_processed.fetchAdd(1, .monotonic);
}

fn dispatchInner(
    srv: *Server,
    cl: *Client,
    args: []const []const u8,
    out: *Out,
    from_exec: bool,
    prelocked: ?*striped.ShardGuard,
    cmd_out: ?*?specs.CommandId,
) !void {
    if (args.len == 0) return;
    const raw_cmd = args[0];
    var name_buf: [64]u8 = undefined;
    const maybe_cmd = upperName(&name_buf, raw_cmd);
    const cmd: []const u8 = maybe_cmd orelse raw_cmd;

    const resolved = (if (maybe_cmd != null) specs.lookup(cmd) else null) orelse {
        if (cl.in_multi and !from_exec) cl.multi_error = true;
        try out.errFmt("ERR unknown command '{s}', with args beginning with: ", .{raw_cmd});
        return;
    };
    const spec = resolved.spec;
    const id = resolved.id;
    const flags = resolved.flags;
    if (cmd_out) |slot| slot.* = id;

    const argc: i32 = @intCast(args.len);
    const arity_ok = if (spec.arity > 0) argc == spec.arity else argc >= -spec.arity;
    if (!arity_ok) {
        if (cl.in_multi and !from_exec) cl.multi_error = true;
        try out.errFmt("ERR wrong number of arguments for '{s}' command", .{raw_cmd});
        return;
    }

    if (!cl.authed) {
        switch (id) {
            .AUTH, .HELLO, .QUIT, .RESET => {},
            else => {
                try out.err("NOAUTH Authentication required.");
                return;
            },
        }
    }

    if (cl.isInPubSub() and cl.proto < 3 and !isAllowedInPubSub(id)) {
        try out.errFmt("ERR Can't execute '{s}': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context", .{raw_cmd});
        return;
    }

    if (cl.in_multi and !from_exec and !notQueued(id)) {
        const owned = try dupArgs(srv.gpa, args);
        cl.meta_mu.lockUncancelable(srv.io);
        defer cl.meta_mu.unlock(srv.io);
        cl.multi_queue.append(srv.gpa, .{ .args = owned }) catch |err| {
            freeArgs(srv.gpa, owned);
            return err;
        };
        setLastCmdLocked(srv, cl, raw_cmd);
        try out.simple("QUEUED");
        return;
    }

    // ---- transaction control ----
    if (id == .MULTI) {
        setLastCmd(srv, cl, raw_cmd);
        if (cl.in_multi) {
            try out.err("ERR MULTI calls can not be nested");
            return;
        }
        cl.meta_mu.lockUncancelable(srv.io);
        cl.in_multi = true;
        cl.multi_error = false;
        cl.meta_mu.unlock(srv.io);
        try out.ok();
        bumpProcessed(srv);
        return;
    }

    if (id == .DISCARD) {
        setLastCmd(srv, cl, raw_cmd);
        if (!cl.in_multi) {
            try out.err("ERR DISCARD without MULTI");
            return;
        }
        cl.meta_mu.lockUncancelable(srv.io);
        clearMultiQueueLocked(srv, cl);
        clearWatchedLocked(srv, cl);
        cl.in_multi = false;
        cl.multi_error = false;
        cl.meta_mu.unlock(srv.io);
        try out.ok();
        bumpProcessed(srv);
        return;
    }

    if (id == .EXEC) {
        setLastCmd(srv, cl, raw_cmd);
        if (!cl.in_multi) {
            try out.err("ERR EXEC without MULTI");
            return;
        }
        if (cl.multi_error) {
            cl.meta_mu.lockUncancelable(srv.io);
            clearMultiQueueLocked(srv, cl);
            clearWatchedLocked(srv, cl);
            cl.in_multi = false;
            cl.multi_error = false;
            cl.meta_mu.unlock(srv.io);
            try out.err("EXECABORT Transaction discarded because of previous errors.");
            return;
        }

        // Pre-lock the union of watched keys and every key touched by queued
        // commands. Nested commands run with this guard and never lock again.
        var guard = srv.shard_locks.guard();
        for (cl.watched.items) |w| {
            // Shard locks are global across databases, so w.db needs no extra
            // lock selection here.
            guard.addKey(w.key);
        }
        for (cl.multi_queue.items) |q| {
            if (q.args.len == 0) continue;
            var qbuf: [64]u8 = undefined;
            const qname = upperName(&qbuf, q.args[0]) orelse continue;
            const qresolved = specs.lookup(qname) orelse continue;
            qresolved.spec.addKeyLocks(&guard, q.args);
        }
        guard.lock();
        defer guard.unlock();

        // Check WATCHed keys through the storage API while locks are held.
        const now = Server.nowMs(srv.io);
        var aborted = false;
        for (cl.watched.items) |w| {
            var wsess = StorageSession.init(&srv.store, w.db, now);
            if (GarnetApi.watchVersion(&wsess, w.key) != w.version) {
                aborted = true;
                break;
            }
        }
        if (aborted) {
            cl.meta_mu.lockUncancelable(srv.io);
            clearMultiQueueLocked(srv, cl);
            clearWatchedLocked(srv, cl);
            cl.in_multi = false;
            cl.multi_error = false;
            cl.meta_mu.unlock(srv.io);
            try out.nilArray();
            bumpProcessed(srv);
            return;
        }

        cl.meta_mu.lockUncancelable(srv.io);
        clearWatchedLocked(srv, cl);
        cl.in_multi = false;
        cl.multi_error = false;
        var queue = cl.multi_queue;
        cl.multi_queue = .empty;
        cl.meta_mu.unlock(srv.io);
        defer {
            for (queue.items) |q| freeArgs(srv.gpa, q.args);
            queue.deinit(srv.gpa);
        }
        try out.arrayLen(queue.items.len);
        for (queue.items) |q| {
            const nested_start = out.buf.items.len;
            dispatchInner(srv, cl, q.args, out, true, &guard, null) catch |err| {
                out.buf.shrinkRetainingCapacity(nested_start);
                out.errFmt("ERR internal error: {s}", .{@errorName(err)}) catch {};
            };
        }
        return;
    }

    if (id == .WATCH) {
        setLastCmd(srv, cl, raw_cmd);
        if (cl.in_multi) {
            try out.err("ERR WATCH inside MULTI is not allowed");
            return;
        }
        var guard = srv.shard_locks.guard();
        spec.addKeyLocks(&guard, args);
        guard.lock();
        defer guard.unlock();
        const now = Server.nowMs(srv.io);
        var sess = StorageSession.init(&srv.store, cl.db, now);
        cl.meta_mu.lockUncancelable(srv.io);
        defer cl.meta_mu.unlock(srv.io);
        for (args[1..]) |key| {
            const key_copy = try srv.gpa.dupe(u8, key);
            errdefer srv.gpa.free(key_copy);
            try cl.watched.append(srv.gpa, .{
                .db = cl.db,
                .key = key_copy,
                .version = GarnetApi.watchVersion(&sess, key),
            });
        }
        try out.ok();
        bumpProcessed(srv);
        return;
    }

    if (id == .UNWATCH) {
        setLastCmd(srv, cl, raw_cmd);
        cl.meta_mu.lockUncancelable(srv.io);
        clearWatchedLocked(srv, cl);
        cl.meta_mu.unlock(srv.io);
        try out.ok();
        bumpProcessed(srv);
        return;
    }

    // ---- regular command execution ----
    // Acquire the striped locks dictated by the command key spec. When called
    // from EXEC the outer guard already covers every queued key.
    var local_guard = srv.shard_locks.guard();
    const active_guard: *striped.ShardGuard = if (prelocked) |pg| pg else blk: {
        spec.addKeyLocks(&local_guard, args);
        local_guard.lock();
        break :blk &local_guard;
    };
    defer if (prelocked == null) local_guard.unlock();
    _ = active_guard;

    const started = out.buf.items.len;
    const handled = try dispatchHandlers(srv, cl, id, args, out);
    if (!handled) {
        try out.errFmt("ERR unknown command '{s}'", .{raw_cmd});
        return;
    }
    setLastCmd(srv, cl, raw_cmd);
    bumpProcessed(srv);

    if (flags.write and !spec.manual_aof) {
        const produced = out.buf.items[started..];
        if (produced.len == 0 or produced[0] != '-') {
            srv.aofLog(cl.db, args);
        }
    }
}

test "static module routing covers every command id exactly once" {
    const enum_fields = @typeInfo(specs.CommandId).@"enum".field_names;
    try std.testing.expectEqual(specs.count(), enum_fields.len);

    var counts = [_]usize{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    inline for (enum_fields, 0..) |name, i| {
        const id: specs.CommandId = @fromBackingInt(@intCast(@as(u8, @intCast(i))));
        const mod = moduleOf(id);
        counts[@backingInt(mod)] += 1;
        // Routing and CommandId order must match specs names.
        try std.testing.expectEqualStrings(name, specs.specOf(id).name);
        if (mod == .transaction) {
            try std.testing.expect(id == .MULTI or id == .EXEC or id == .DISCARD or id == .WATCH or id == .UNWATCH);
        }
    }
    // Per-module counts must match the switch prongs in each handler module.
    try std.testing.expectEqual(@as(usize, 28), counts[@backingInt(HandlerModule.string)]);
    try std.testing.expectEqual(@as(usize, 25), counts[@backingInt(HandlerModule.key)]);
    try std.testing.expectEqual(@as(usize, 16), counts[@backingInt(HandlerModule.list)]);
    try std.testing.expectEqual(@as(usize, 16), counts[@backingInt(HandlerModule.hash)]);
    try std.testing.expectEqual(@as(usize, 17), counts[@backingInt(HandlerModule.set)]);
    try std.testing.expectEqual(@as(usize, 32), counts[@backingInt(HandlerModule.zset)]);
    try std.testing.expectEqual(@as(usize, 6), counts[@backingInt(HandlerModule.pubsub)]);
    try std.testing.expectEqual(@as(usize, 23), counts[@backingInt(HandlerModule.server)]);
    try std.testing.expectEqual(@as(usize, 3), counts[@backingInt(HandlerModule.hll)]);
    try std.testing.expectEqual(@as(usize, 10), counts[@backingInt(HandlerModule.geo)]);
    try std.testing.expectEqual(@as(usize, 5), counts[@backingInt(HandlerModule.transaction)]);
    // Representative checks per module.
    try std.testing.expectEqual(HandlerModule.string, moduleOf(.GET));
    try std.testing.expectEqual(HandlerModule.key, moduleOf(.EXPIRE));
    try std.testing.expectEqual(HandlerModule.list, moduleOf(.LPUSH));
    try std.testing.expectEqual(HandlerModule.hash, moduleOf(.HSET));
    try std.testing.expectEqual(HandlerModule.set, moduleOf(.SINTERCARD));
    try std.testing.expectEqual(HandlerModule.zset, moduleOf(.ZUNIONSTORE));
    try std.testing.expectEqual(HandlerModule.pubsub, moduleOf(.PUBLISH));
    try std.testing.expectEqual(HandlerModule.server, moduleOf(.COMMAND));
    try std.testing.expectEqual(HandlerModule.string, moduleOf(.BITFIELD));
    try std.testing.expectEqual(HandlerModule.hll, moduleOf(.PFADD));
    try std.testing.expectEqual(HandlerModule.geo, moduleOf(.GEOADD));
    try std.testing.expectEqual(HandlerModule.transaction, moduleOf(.EXEC));
    // Every non-transaction command is routed to one of the 10 handler modules.
    var total: usize = 0;
    for (counts) |n| total += n;
    try std.testing.expectEqual(specs.count(), total);
}
