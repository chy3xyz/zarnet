//! Command metadata table: arity, flags, AOF logging mode and key positions.
//! Used for validation, MULTI queuing, COMMAND introspection, AOF auto-logging
//! and striped key locking.

const std = @import("std");
const striped = @import("sync/striped_lock.zig");
const util = @import("util.zig");

/// How a command locates the keys it reads or writes.
pub const KeyMode = enum {
    /// Command never touches the keyspace.
    none,
    /// Fixed positions args[first..last] with stride step (last clamped).
    range,
    /// numkeys at args[numkeys_at], keys at args[keys_start..+n], optional dest key.
    numkeys,
    /// Every key in every database (scan/flush/info style commands).
    all_shards,
};

pub const KeySpec = struct {
    mode: KeyMode = .none,
    first: usize = 0,
    last: usize = 0,
    step: usize = 1,
    numkeys_at: usize = 0,
    keys_start: usize = 0,
    dest: ?usize = null,
};

const k_none = KeySpec{};
const k1 = KeySpec{ .mode = .range, .first = 1, .last = 1 };
const k2 = KeySpec{ .mode = .range, .first = 1, .last = 2 };
const k_all_args = KeySpec{ .mode = .range, .first = 1, .last = std.math.maxInt(usize) };
const k_alt2 = KeySpec{ .mode = .range, .first = 1, .last = std.math.maxInt(usize), .step = 2 };
const k_arg2 = KeySpec{ .mode = .range, .first = 2, .last = 2 };
const k_all_shards = KeySpec{ .mode = .all_shards };
const k_zstore = KeySpec{ .mode = .numkeys, .numkeys_at = 2, .keys_start = 3, .dest = 1 };
const k_sintercard = KeySpec{ .mode = .numkeys, .numkeys_at = 1, .keys_start = 2 };

pub const Spec = struct {
    name: []const u8,
    /// Positive: exact argument count including command name.
    /// Negative: minimum argument count (abs value).
    arity: i32,
    flags: []const u8 = "readonly",
    /// When true the command handler writes canonical AOF entries itself.
    manual_aof: bool = false,
    /// Key positions for striped locking and EXEC pre-locking.
    key: KeySpec = k_none,

    pub fn isWrite(self: *const Spec) bool {
        return std.mem.indexOf(u8, self.flags, "write") != null;
    }

    pub fn isPubSub(self: *const Spec) bool {
        return std.mem.indexOf(u8, self.flags, "pubsub") != null;
    }

    /// Add every shard this invocation can touch to `guard`. Out-of-range
    /// optional arguments (e.g. missing key on a malformed invocation) are
    /// ignored; the handler rejects the command before mutating anything.
    pub fn addKeyLocks(self: *const Spec, guard: *striped.ShardGuard, args: []const []const u8) void {
        switch (self.key.mode) {
            .none => {},
            .all_shards => guard.addAll(),
            .range => {
                std.debug.assert(self.key.step > 0);
                if (self.key.first >= args.len) return;
                const last = @min(self.key.last, args.len - 1);
                var idx: usize = self.key.first;
                while (idx <= last) : (idx += self.key.step) {
                    guard.addKey(args[idx]);
                }
            },
            .numkeys => {
                if (self.key.dest) |d| {
                    if (d < args.len) guard.addKey(args[d]);
                }
                if (self.key.numkeys_at >= args.len) return;
                // Match the command handlers' integer parsing (util.parseInt)
                // so every accepted numkeys spelling is locked. Invalid or
                // non-positive values make the handler error before touching
                // the store, so locking nothing there is safe.
                const n = util.parseInt(args[self.key.numkeys_at]) catch return;
                if (n <= 0) return;
                if (self.key.keys_start >= args.len) return;
                const avail = args.len - self.key.keys_start;
                const key_count: usize = if (n >= @as(i64, @intCast(avail))) avail else @intCast(n);
                var i: usize = 0;
                while (i < key_count) : (i += 1) {
                    guard.addKey(args[self.key.keys_start + i]);
                }
            },
        }
    }
};

fn w(comptime arity: i32, comptime extra: []const u8) []const u8 {
    _ = arity;
    return "write " ++ extra;
}

pub const specs = [_]Spec{
    // ---- strings ----
    .{ .name = "GET", .arity = 2, .key = k1 },
    .{ .name = "SET", .arity = -3, .flags = w(-3, "denyoom"), .manual_aof = true, .key = k1 },
    .{ .name = "SETNX", .arity = 3, .flags = w(3, "fast denyoom"), .key = k1 },
    .{ .name = "SETEX", .arity = 4, .flags = w(4, "denyoom"), .manual_aof = true, .key = k1 },
    .{ .name = "PSETEX", .arity = 4, .flags = w(4, "denyoom"), .manual_aof = true, .key = k1 },
    .{ .name = "GETSET", .arity = 3, .flags = w(3, "fast"), .key = k1 },
    .{ .name = "GETDEL", .arity = 2, .flags = w(2, "fast"), .key = k1 },
    .{ .name = "GETEX", .arity = -2, .flags = w(-2, "fast"), .manual_aof = true, .key = k1 },
    .{ .name = "MGET", .arity = -2, .key = k_all_args },
    .{ .name = "MSET", .arity = -3, .flags = w(-3, "denyoom"), .key = k_alt2 },
    .{ .name = "MSETNX", .arity = -3, .flags = w(-3, "denyoom"), .key = k_alt2 },
    .{ .name = "APPEND", .arity = 3, .flags = w(3, "denyoom fast"), .key = k1 },
    .{ .name = "STRLEN", .arity = 2, .key = k1 },
    .{ .name = "GETRANGE", .arity = 4, .key = k1 },
    .{ .name = "SUBSTR", .arity = 4, .key = k1 },
    .{ .name = "SETRANGE", .arity = 4, .flags = w(4, "denyoom"), .key = k1 },
    .{ .name = "INCR", .arity = 2, .flags = w(2, "denyoom fast"), .key = k1 },
    .{ .name = "DECR", .arity = 2, .flags = w(2, "denyoom fast"), .key = k1 },
    .{ .name = "INCRBY", .arity = 3, .flags = w(3, "denyoom fast"), .key = k1 },
    .{ .name = "DECRBY", .arity = 3, .flags = w(3, "denyoom fast"), .key = k1 },
    .{ .name = "INCRBYFLOAT", .arity = 3, .flags = w(3, "denyoom fast"), .key = k1 },
    .{ .name = "SETBIT", .arity = 4, .flags = w(4, "denyoom"), .key = k1 },
    .{ .name = "GETBIT", .arity = 3, .flags = "readonly fast", .key = k1 },
    .{ .name = "BITCOUNT", .arity = -2, .key = k1 },

    // ---- generic keys ----
    .{ .name = "DEL", .arity = -2, .flags = w(-2, "fast"), .key = k_all_args },
    .{ .name = "UNLINK", .arity = -2, .flags = w(-2, "fast"), .key = k_all_args },
    .{ .name = "EXISTS", .arity = -2, .flags = "readonly fast", .key = k_all_args },
    .{ .name = "TOUCH", .arity = -2, .flags = "readonly fast", .key = k_all_args },
    .{ .name = "TYPE", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "KEYS", .arity = 2, .key = k_all_shards },
    .{ .name = "SCAN", .arity = -2, .key = k_all_shards },
    .{ .name = "RANDOMKEY", .arity = 1, .key = k_all_shards },
    .{ .name = "RENAME", .arity = 3, .flags = w(3, "denyoom"), .key = k2 },
    .{ .name = "RENAMENX", .arity = 3, .flags = w(3, "denyoom fast"), .key = k2 },
    .{ .name = "COPY", .arity = -3, .flags = w(-3, "denyoom"), .key = k2 },
    .{ .name = "MOVE", .arity = 3, .flags = w(3, "fast"), .key = k1 },
    .{ .name = "EXPIRE", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true, .key = k1 },
    .{ .name = "PEXPIRE", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true, .key = k1 },
    .{ .name = "EXPIREAT", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true, .key = k1 },
    .{ .name = "PEXPIREAT", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true, .key = k1 },
    .{ .name = "TTL", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "PTTL", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "EXPIRETIME", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "PEXPIRETIME", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "PERSIST", .arity = 2, .flags = w(2, "fast"), .key = k1 },
    .{ .name = "DBSIZE", .arity = 1, .flags = "readonly fast", .key = k_all_shards },
    .{ .name = "FLUSHDB", .arity = -1, .flags = w(-1, ""), .key = k_all_shards },
    .{ .name = "FLUSHALL", .arity = -1, .flags = w(-1, ""), .key = k_all_shards },
    .{ .name = "SELECT", .arity = 2, .flags = "fast", .key = k_none },

    // ---- lists ----
    .{ .name = "LPUSH", .arity = -3, .flags = w(-3, "denyoom fast"), .key = k1 },
    .{ .name = "RPUSH", .arity = -3, .flags = w(-3, "denyoom fast"), .key = k1 },
    .{ .name = "LPUSHX", .arity = -3, .flags = w(-3, "denyoom fast"), .key = k1 },
    .{ .name = "RPUSHX", .arity = -3, .flags = w(-3, "denyoom fast"), .key = k1 },
    .{ .name = "LPOP", .arity = -2, .flags = w(-2, "fast"), .key = k1 },
    .{ .name = "RPOP", .arity = -2, .flags = w(-2, "fast"), .key = k1 },
    .{ .name = "LLEN", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "LRANGE", .arity = 4, .key = k1 },
    .{ .name = "LINDEX", .arity = 3, .key = k1 },
    .{ .name = "LSET", .arity = 4, .flags = w(4, "denyoom"), .key = k1 },
    .{ .name = "LREM", .arity = 4, .flags = w(4, ""), .key = k1 },
    .{ .name = "LTRIM", .arity = 4, .flags = w(4, ""), .key = k1 },
    .{ .name = "LPOS", .arity = -3, .key = k1 },
    .{ .name = "LMOVE", .arity = 5, .flags = w(5, "denyoom"), .key = k2 },
    .{ .name = "RPOPLPUSH", .arity = 3, .flags = w(3, "denyoom"), .key = k2 },
    .{ .name = "LINSERT", .arity = 5, .flags = w(5, "denyoom"), .key = k1 },

    // ---- hashes ----
    .{ .name = "HSET", .arity = -4, .flags = w(-4, "denyoom fast"), .key = k1 },
    .{ .name = "HMSET", .arity = -4, .flags = w(-4, "denyoom fast"), .key = k1 },
    .{ .name = "HSETNX", .arity = 4, .flags = w(4, "denyoom fast"), .key = k1 },
    .{ .name = "HGET", .arity = 3, .flags = "readonly fast", .key = k1 },
    .{ .name = "HMGET", .arity = -3, .flags = "readonly fast", .key = k1 },
    .{ .name = "HGETALL", .arity = 2, .key = k1 },
    .{ .name = "HDEL", .arity = -3, .flags = w(-3, "fast"), .key = k1 },
    .{ .name = "HKEYS", .arity = 2, .key = k1 },
    .{ .name = "HVALS", .arity = 2, .key = k1 },
    .{ .name = "HLEN", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "HEXISTS", .arity = 3, .flags = "readonly fast", .key = k1 },
    .{ .name = "HSTRLEN", .arity = 3, .flags = "readonly fast", .key = k1 },
    .{ .name = "HINCRBY", .arity = 4, .flags = w(4, "denyoom fast"), .key = k1 },
    .{ .name = "HINCRBYFLOAT", .arity = 4, .flags = w(4, "denyoom fast"), .key = k1 },
    .{ .name = "HRANDFIELD", .arity = -2, .key = k1 },
    .{ .name = "HSCAN", .arity = -3, .key = k1 },

    // ---- sets ----
    .{ .name = "SADD", .arity = -3, .flags = w(-3, "denyoom fast"), .key = k1 },
    .{ .name = "SREM", .arity = -3, .flags = w(-3, "fast"), .key = k1 },
    .{ .name = "SMEMBERS", .arity = 2, .key = k1 },
    .{ .name = "SISMEMBER", .arity = 3, .flags = "readonly fast", .key = k1 },
    .{ .name = "SMISMEMBER", .arity = -3, .flags = "readonly fast", .key = k1 },
    .{ .name = "SCARD", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "SPOP", .arity = -2, .flags = w(-2, "fast"), .manual_aof = true, .key = k1 },
    .{ .name = "SRANDMEMBER", .arity = -2, .key = k1 },
    .{ .name = "SMOVE", .arity = 4, .flags = w(4, "fast"), .key = k2 },
    .{ .name = "SINTER", .arity = -2, .key = k_all_args },
    .{ .name = "SUNION", .arity = -2, .key = k_all_args },
    .{ .name = "SDIFF", .arity = -2, .key = k_all_args },
    .{ .name = "SINTERSTORE", .arity = -3, .flags = w(-3, "denyoom"), .key = k_all_args },
    .{ .name = "SUNIONSTORE", .arity = -3, .flags = w(-3, "denyoom"), .key = k_all_args },
    .{ .name = "SDIFFSTORE", .arity = -3, .flags = w(-3, "denyoom"), .key = k_all_args },
    .{ .name = "SINTERCARD", .arity = -3, .key = k_sintercard },
    .{ .name = "SSCAN", .arity = -3, .key = k1 },

    // ---- sorted sets ----
    .{ .name = "ZADD", .arity = -4, .flags = w(-4, "denyoom fast"), .key = k1 },
    .{ .name = "ZREM", .arity = -3, .flags = w(-3, "fast"), .key = k1 },
    .{ .name = "ZSCORE", .arity = 3, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZMSCORE", .arity = -3, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZCARD", .arity = 2, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZCOUNT", .arity = 4, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZRANK", .arity = -3, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZREVRANK", .arity = -3, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZRANGE", .arity = -4, .key = k1 },
    .{ .name = "ZREVRANGE", .arity = -4, .key = k1 },
    .{ .name = "ZRANGEBYSCORE", .arity = -4, .key = k1 },
    .{ .name = "ZREVRANGEBYSCORE", .arity = -4, .key = k1 },
    .{ .name = "ZRANGEBYLEX", .arity = -4, .key = k1 },
    .{ .name = "ZREVRANGEBYLEX", .arity = -4, .key = k1 },
    .{ .name = "ZLEXCOUNT", .arity = 4, .flags = "readonly fast", .key = k1 },
    .{ .name = "ZINCRBY", .arity = 4, .flags = w(4, "denyoom fast"), .key = k1 },
    .{ .name = "ZPOPMIN", .arity = -2, .flags = w(-2, "fast"), .key = k1 },
    .{ .name = "ZPOPMAX", .arity = -2, .flags = w(-2, "fast"), .key = k1 },
    .{ .name = "ZREMRANGEBYRANK", .arity = 4, .flags = w(4, ""), .key = k1 },
    .{ .name = "ZREMRANGEBYSCORE", .arity = 4, .flags = w(4, ""), .key = k1 },
    .{ .name = "ZREMRANGEBYLEX", .arity = 4, .flags = w(4, ""), .key = k1 },
    .{ .name = "ZUNIONSTORE", .arity = -4, .flags = w(-4, "denyoom"), .key = k_zstore },
    .{ .name = "ZINTERSTORE", .arity = -4, .flags = w(-4, "denyoom"), .key = k_zstore },
    .{ .name = "ZRANDMEMBER", .arity = -2, .key = k1 },
    .{ .name = "ZSCAN", .arity = -3, .key = k1 },

    // ---- pub/sub ----
    .{ .name = "SUBSCRIBE", .arity = -2, .flags = "pubsub noscript", .key = k_none },
    .{ .name = "UNSUBSCRIBE", .arity = -1, .flags = "pubsub noscript", .key = k_none },
    .{ .name = "PSUBSCRIBE", .arity = -2, .flags = "pubsub noscript", .key = k_none },
    .{ .name = "PUNSUBSCRIBE", .arity = -1, .flags = "pubsub noscript", .key = k_none },
    .{ .name = "PUBLISH", .arity = 3, .flags = "pubsub fast", .key = k_none },
    .{ .name = "PUBSUB", .arity = -2, .flags = "pubsub", .key = k_none },

    // ---- transactions ----
    .{ .name = "MULTI", .arity = 1, .flags = "noscript fast", .key = k_none },
    .{ .name = "EXEC", .arity = 1, .flags = "noscript", .key = k_none },
    .{ .name = "DISCARD", .arity = 1, .flags = "noscript fast", .key = k_none },
    .{ .name = "WATCH", .arity = -2, .flags = "noscript fast", .key = k_all_args },
    .{ .name = "UNWATCH", .arity = 1, .flags = "noscript fast", .key = k_none },

    // ---- connection / server ----
    .{ .name = "PING", .arity = -1, .flags = "fast", .key = k_none },
    .{ .name = "ECHO", .arity = 2, .flags = "fast", .key = k_none },
    .{ .name = "QUIT", .arity = -1, .flags = "fast", .key = k_none },
    .{ .name = "AUTH", .arity = -2, .flags = "noscript fast", .key = k_none },
    .{ .name = "HELLO", .arity = -1, .flags = "noscript fast", .key = k_none },
    .{ .name = "RESET", .arity = 1, .flags = "noscript fast", .key = k_none },
    .{ .name = "CLIENT", .arity = -2, .flags = "admin noscript", .key = k_none },
    .{ .name = "CONFIG", .arity = -2, .flags = "admin noscript", .key = k_none },
    .{ .name = "INFO", .arity = -1, .key = k_all_shards },
    .{ .name = "COMMAND", .arity = -1, .key = k_none },
    .{ .name = "TIME", .arity = 1, .flags = "fast", .key = k_none },
    .{ .name = "SAVE", .arity = 1, .flags = "admin noscript", .key = k_none },
    .{ .name = "BGSAVE", .arity = -1, .flags = "admin noscript", .key = k_none },
    .{ .name = "LASTSAVE", .arity = 1, .flags = "fast", .key = k_none },
    .{ .name = "SHUTDOWN", .arity = -1, .flags = "admin noscript", .key = k_none },
    .{ .name = "DEBUG", .arity = -2, .flags = "admin noscript", .key = k_none },
    .{ .name = "MEMORY", .arity = -2, .key = k_arg2 },
    .{ .name = "OBJECT", .arity = -2, .key = k_arg2 },
    .{ .name = "ROLE", .arity = 1, .flags = "fast", .key = k_none },
    .{ .name = "WAIT", .arity = 3, .key = k_none },
    .{ .name = "LOLWUT", .arity = -1, .key = k_none },
};

/// Indices into specs sorted by command name, computed at compile time.
/// The compile-time check below rejects duplicate names.
const sorted_indices: [specs.len]usize = blk: {
    @setEvalBranchQuota(100000);
    var idx: [specs.len]usize = undefined;
    for (&idx, 0..) |*slot, i| slot.* = i;
    var i: usize = 1;
    while (i < idx.len) : (i += 1) {
        const v = idx[i];
        var j = i;
        while (j > 0 and std.mem.order(u8, specs[idx[j - 1]].name, specs[v].name) == .gt) : (j -= 1) {
            idx[j] = idx[j - 1];
        }
        idx[j] = v;
    }
    i = 1;
    while (i < idx.len) : (i += 1) {
        if (std.mem.eql(u8, specs[idx[i - 1]].name, specs[idx[i]].name)) {
            @compileError("duplicate command name in specs: " ++ specs[idx[i]].name);
        }
    }
    break :blk idx;
};

// Note: callers pass an already uppercased command name.
pub fn find(name: []const u8) ?*const Spec {
    var lo: usize = 0;
    var hi: usize = specs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const s = &specs[sorted_indices[mid]];
        switch (std.mem.order(u8, name, s.name)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return s,
        }
    }
    return null;
}

pub fn count() usize {
    return specs.len;
}

/// Commands documented as never touching the keyspace. Any command with
/// KeyMode.none must appear here, and entries here must exist in specs.
const no_key_commands = [_][]const u8{
    "SELECT",
    "SUBSCRIBE",
    "UNSUBSCRIBE",
    "PSUBSCRIBE",
    "PUNSUBSCRIBE",
    "PUBLISH",
    "PUBSUB",
    "MULTI",
    "EXEC",
    "DISCARD",
    "UNWATCH",
    "PING",
    "ECHO",
    "QUIT",
    "AUTH",
    "HELLO",
    "RESET",
    "CLIENT",
    "CONFIG",
    "COMMAND",
    "TIME",
    "SAVE",
    "BGSAVE",
    "LASTSAVE",
    "SHUTDOWN",
    "DEBUG",
    "ROLE",
    "WAIT",
    "LOLWUT",
};

test "spec table has unique names and valid arities" {
    for (specs, 0..) |s, i| {
        if (s.arity == 0) return error.TestUnexpectedResult;
        if (s.key.mode == .range and s.key.step == 0) return error.TestUnexpectedResult;
        if (s.key.mode == .range and s.key.last < s.key.first) return error.TestUnexpectedResult;
        if (s.key.mode == .numkeys and s.key.keys_start == 0) return error.TestUnexpectedResult;
        var j: usize = i + 1;
        while (j < specs.len) : (j += 1) {
            if (std.mem.eql(u8, s.name, specs[j].name)) return error.TestUnexpectedResult;
        }
    }
}

test "every command has key metadata or is in the no-key whitelist" {
    for (specs) |s| {
        var whitelisted = false;
        for (no_key_commands) |n| {
            if (std.mem.eql(u8, n, s.name)) {
                whitelisted = true;
                break;
            }
        }
        if (s.key.mode == .none) {
            if (!whitelisted) return error.TestUnexpectedResult;
        } else {
            if (whitelisted) return error.TestUnexpectedResult;
        }
    }
    for (no_key_commands) |n| {
        const s = find(n) orelse return error.TestUnexpectedResult;
        if (s.key.mode != .none) return error.TestUnexpectedResult;
    }
}

test "key specs extract only real key arguments" {
    const io = std.testing.io;
    var locks = striped.ShardLocks.init(io);

    // Pick 6 tokens that map to distinct shards so collisions cannot mask
    // over-locking of non-key arguments.
    var tok_storage: [16][16]u8 = undefined;
    var picked: [6][]const u8 = undefined;
    var picked_count: usize = 0;
    var picked_mask: u64 = 0;
    var ti: usize = 0;
    while (ti < 16 and picked_count < picked.len) : (ti += 1) {
        const s = std.fmt.bufPrint(&tok_storage[ti], "tok{d}", .{ti}) catch unreachable;
        const bit = @as(u64, 1) << @intCast(striped.shardForKey(s));
        if ((picked_mask & bit) != 0) continue;
        picked_mask |= bit;
        picked[picked_count] = tok_storage[ti][0..s.len];
        picked_count += 1;
    }
    try std.testing.expectEqual(picked.len, picked_count);
    const p0 = picked[0];
    const p1 = picked[1];
    const p2 = picked[2];
    const p3 = picked[3];
    const p4 = picked[4];
    const p5 = picked[5];

    {
        // MSET key value key value: locks args 1 and 3, not the values.
        const s = find("MSET").?;
        var g = locks.guard();
        s.addKeyLocks(&g, &.{ "MSET", p0, p1, p2, p3 });
        var expected = locks.guard();
        expected.addKey(p0);
        expected.addKey(p2);
        try std.testing.expectEqual(expected.want, g.want);
    }
    {
        // ZUNIONSTORE dest numkeys k1 k2 WEIGHTS 1 2: only dest, k1, k2.
        const s = find("ZUNIONSTORE").?;
        var g = locks.guard();
        s.addKeyLocks(&g, &.{ "ZUNIONSTORE", p0, "2", p1, p2, "WEIGHTS", p3, p4 });
        var expected = locks.guard();
        expected.addKey(p0);
        expected.addKey(p1);
        expected.addKey(p2);
        try std.testing.expectEqual(expected.want, g.want);
    }
    {
        // SINTERCARD numkeys k1 k2 LIMIT 5: no destination, only k1 and k2.
        const s = find("SINTERCARD").?;
        var g = locks.guard();
        s.addKeyLocks(&g, &.{ "SINTERCARD", "2", p0, p1, "LIMIT", p2 });
        var expected = locks.guard();
        expected.addKey(p0);
        expected.addKey(p1);
        try std.testing.expectEqual(expected.want, g.want);
        // Leading plus is accepted by the handler's parser and must lock too.
        var g3 = locks.guard();
        s.addKeyLocks(&g3, &.{ "SINTERCARD", "+2", p0, p1, "LIMIT", p2 });
        try std.testing.expectEqual(expected.want, g3.want);
        // Non-positive numkeys is rejected by the handler before store access.
        var g4 = locks.guard();
        s.addKeyLocks(&g4, &.{ "SINTERCARD", "-1", p0, p1 });
        try std.testing.expectEqual(@as(usize, 0), g4.wantedCount());
    }
    {
        // FLUSHDB locks all shards.
        const s = find("FLUSHDB").?;
        var g = locks.guard();
        s.addKeyLocks(&g, &.{"FLUSHDB"});
        try std.testing.expectEqual(@as(usize, striped.shard_count), g.wantedCount());
    }
    {
        // MEMORY USAGE k locks k; MEMORY STATS locks nothing.
        const s = find("MEMORY").?;
        var g = locks.guard();
        s.addKeyLocks(&g, &.{ "MEMORY", "USAGE", p5 });
        var expected = locks.guard();
        expected.addKey(p5);
        try std.testing.expectEqual(expected.want, g.want);
        var g2 = locks.guard();
        s.addKeyLocks(&g2, &.{ "MEMORY", "STATS" });
        try std.testing.expectEqual(@as(usize, 0), g2.wantedCount());
    }
    {
        // WATCH locks every watched key.
        const s = find("WATCH").?;
        var g = locks.guard();
        s.addKeyLocks(&g, &.{ "WATCH", p0, p1, p2 });
        var expected = locks.guard();
        expected.addKey(p0);
        expected.addKey(p1);
        expected.addKey(p2);
        try std.testing.expectEqual(expected.want, g.want);
    }
}

test "spec lookup finds every command and rejects unknown names" {
    for (specs) |s| {
        const found = find(s.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(s.name, found.name);
        try std.testing.expectEqual(s.arity, found.arity);
    }
    try std.testing.expect(find("NOTACOMMAND") == null);
    try std.testing.expect(find("get") == null); // callers uppercase first
}
