//! Command metadata table: arity, flags, AOF logging mode and key positions.
//! Used for validation, MULTI queuing, COMMAND introspection, AOF auto-logging
//! and striped key locking.

const std = @import("std");
const striped = @import("sync/striped_lock.zig");
const util = @import("util.zig");

/// Packed bit set parsed at compile time from Spec.flags strings.
pub const CommandFlags = packed struct(u32) {
    write: bool = false,
    readonly: bool = false,
    denyoom: bool = false,
    admin: bool = false,
    pubsub: bool = false,
    noscript: bool = false,
    blocking: bool = false,
    fast: bool = false,
    _reserved: u24 = 0,
};

/// Dense command identifier. Field order and values match specs indices;
/// the comptime block after specs verifies both stay in lockstep.
pub const CommandId = enum(u8) {
    GET = 0,
    SET = 1,
    SETNX = 2,
    SETEX = 3,
    PSETEX = 4,
    GETSET = 5,
    GETDEL = 6,
    GETEX = 7,
    MGET = 8,
    MSET = 9,
    MSETNX = 10,
    APPEND = 11,
    STRLEN = 12,
    GETRANGE = 13,
    SUBSTR = 14,
    SETRANGE = 15,
    INCR = 16,
    DECR = 17,
    INCRBY = 18,
    DECRBY = 19,
    INCRBYFLOAT = 20,
    SETBIT = 21,
    GETBIT = 22,
    BITCOUNT = 23,
    DEL = 24,
    UNLINK = 25,
    EXISTS = 26,
    TOUCH = 27,
    TYPE = 28,
    KEYS = 29,
    SCAN = 30,
    RANDOMKEY = 31,
    RENAME = 32,
    RENAMENX = 33,
    COPY = 34,
    MOVE = 35,
    EXPIRE = 36,
    PEXPIRE = 37,
    EXPIREAT = 38,
    PEXPIREAT = 39,
    TTL = 40,
    PTTL = 41,
    EXPIRETIME = 42,
    PEXPIRETIME = 43,
    PERSIST = 44,
    DBSIZE = 45,
    FLUSHDB = 46,
    FLUSHALL = 47,
    SELECT = 48,
    LPUSH = 49,
    RPUSH = 50,
    LPUSHX = 51,
    RPUSHX = 52,
    LPOP = 53,
    RPOP = 54,
    LLEN = 55,
    LRANGE = 56,
    LINDEX = 57,
    LSET = 58,
    LREM = 59,
    LTRIM = 60,
    LPOS = 61,
    LMOVE = 62,
    RPOPLPUSH = 63,
    LINSERT = 64,
    HSET = 65,
    HMSET = 66,
    HSETNX = 67,
    HGET = 68,
    HMGET = 69,
    HGETALL = 70,
    HDEL = 71,
    HKEYS = 72,
    HVALS = 73,
    HLEN = 74,
    HEXISTS = 75,
    HSTRLEN = 76,
    HINCRBY = 77,
    HINCRBYFLOAT = 78,
    HRANDFIELD = 79,
    HSCAN = 80,
    SADD = 81,
    SREM = 82,
    SMEMBERS = 83,
    SISMEMBER = 84,
    SMISMEMBER = 85,
    SCARD = 86,
    SPOP = 87,
    SRANDMEMBER = 88,
    SMOVE = 89,
    SINTER = 90,
    SUNION = 91,
    SDIFF = 92,
    SINTERSTORE = 93,
    SUNIONSTORE = 94,
    SDIFFSTORE = 95,
    SINTERCARD = 96,
    SSCAN = 97,
    ZADD = 98,
    ZREM = 99,
    ZSCORE = 100,
    ZMSCORE = 101,
    ZCARD = 102,
    ZCOUNT = 103,
    ZRANK = 104,
    ZREVRANK = 105,
    ZRANGE = 106,
    ZREVRANGE = 107,
    ZRANGEBYSCORE = 108,
    ZREVRANGEBYSCORE = 109,
    ZRANGEBYLEX = 110,
    ZREVRANGEBYLEX = 111,
    ZLEXCOUNT = 112,
    ZINCRBY = 113,
    ZPOPMIN = 114,
    ZPOPMAX = 115,
    ZREMRANGEBYRANK = 116,
    ZREMRANGEBYSCORE = 117,
    ZREMRANGEBYLEX = 118,
    ZUNIONSTORE = 119,
    ZINTERSTORE = 120,
    ZRANDMEMBER = 121,
    ZSCAN = 122,
    SUBSCRIBE = 123,
    UNSUBSCRIBE = 124,
    PSUBSCRIBE = 125,
    PUNSUBSCRIBE = 126,
    PUBLISH = 127,
    PUBSUB = 128,
    MULTI = 129,
    EXEC = 130,
    DISCARD = 131,
    WATCH = 132,
    UNWATCH = 133,
    PING = 134,
    ECHO = 135,
    QUIT = 136,
    AUTH = 137,
    HELLO = 138,
    RESET = 139,
    CLIENT = 140,
    CONFIG = 141,
    INFO = 142,
    COMMAND = 143,
    TIME = 144,
    SAVE = 145,
    BGSAVE = 146,
    LASTSAVE = 147,
    SHUTDOWN = 148,
    DEBUG = 149,
    MEMORY = 150,
    OBJECT = 151,
    ROLE = 152,
    WAIT = 153,
    LOLWUT = 154,
    BITOP = 155,
    BITPOS = 156,
    BITFIELD = 157,
    BITFIELD_RO = 158,
    PFADD = 159,
    PFCOUNT = 160,
    PFMERGE = 161,
    GEOADD = 162,
    GEODIST = 163,
    GEOHASH = 164,
    GEOPOS = 165,
    GEOSEARCH = 166,
    GEOSEARCHSTORE = 167,
    GEORADIUS = 168,
    GEORADIUS_RO = 169,
    GEORADIUSBYMEMBER = 170,
    GEORADIUSBYMEMBER_RO = 171,
    ZDIFF = 172,
    ZDIFFSTORE = 173,
    ZINTER = 174,
    ZINTERCARD = 175,
    ZUNION = 176,
    ZRANGESTORE = 177,
    ZMPOP = 178,
    SLOWLOG = 179,
    LATENCY = 180,
};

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
const k_arg2_all = KeySpec{ .mode = .range, .first = 2, .last = std.math.maxInt(usize) };
const k_all_shards = KeySpec{ .mode = .all_shards };
const k_zstore = KeySpec{ .mode = .numkeys, .numkeys_at = 2, .keys_start = 3, .dest = 1 };
const k_sintercard = KeySpec{ .mode = .numkeys, .numkeys_at = 1, .keys_start = 2 };
const k_znumkeys = KeySpec{ .mode = .numkeys, .numkeys_at = 1, .keys_start = 2 };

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

    /// Extract key arguments for COMMAND GETKEYS. `args` is a full command
    /// invocation including the command name at index 0. Returned slices
    /// borrow from `args`; the caller owns and frees the outer slice with
    /// `alloc`. Duplicate keys are preserved in appearance order. Commands
    /// with KeyMode.none or KeyMode.all_shards have no explicit key arguments
    /// and return error.NoKeyArguments.
    pub fn extractKeys(self: *const Spec, alloc: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        errdefer keys.deinit(alloc);
        switch (self.key.mode) {
            .none, .all_shards => return error.NoKeyArguments,
            .range => {
                std.debug.assert(self.key.step > 0);
                if (self.key.first >= args.len) return try keys.toOwnedSlice(alloc);
                const last = @min(self.key.last, args.len - 1);
                var idx: usize = self.key.first;
                while (idx <= last) : (idx += self.key.step) {
                    try keys.append(alloc, args[idx]);
                }
            },
            .numkeys => {
                if (self.key.dest) |d| {
                    if (d < args.len) try keys.append(alloc, args[d]);
                }
                if (self.key.numkeys_at >= args.len) return try keys.toOwnedSlice(alloc);
                // Match addKeyLocks / handler parsing of numkeys.
                const n = util.parseInt(args[self.key.numkeys_at]) catch return try keys.toOwnedSlice(alloc);
                if (n <= 0) return try keys.toOwnedSlice(alloc);
                if (self.key.keys_start >= args.len) return try keys.toOwnedSlice(alloc);
                const avail = args.len - self.key.keys_start;
                const key_count: usize = if (n >= @as(i64, @intCast(avail))) avail else @intCast(n);
                var i: usize = 0;
                while (i < key_count) : (i += 1) {
                    try keys.append(alloc, args[self.key.keys_start + i]);
                }
            },
        }
        return try keys.toOwnedSlice(alloc);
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

    // ---- bitmap extensions ----
    .{ .name = "BITOP", .arity = -4, .flags = w(-4, "denyoom"), .key = k_arg2_all },
    .{ .name = "BITPOS", .arity = -3, .flags = "readonly fast", .key = k1 },
    .{ .name = "BITFIELD", .arity = -2, .flags = w(-2, "denyoom"), .key = k1 },
    .{ .name = "BITFIELD_RO", .arity = -2, .flags = "readonly fast", .key = k1 },

    // ---- hyperloglog ----
    .{ .name = "PFADD", .arity = -2, .flags = w(-2, "denyoom fast"), .key = k1 },
    .{ .name = "PFCOUNT", .arity = -2, .flags = "readonly", .key = k_all_args },
    .{ .name = "PFMERGE", .arity = -2, .flags = w(-2, "denyoom"), .key = k_all_args },

    // ---- geo ----
    .{ .name = "GEOADD", .arity = -5, .flags = w(-5, "denyoom"), .key = k1 },
    .{ .name = "GEODIST", .arity = -4, .flags = "readonly", .key = k1 },
    .{ .name = "GEOHASH", .arity = -3, .flags = "readonly", .key = k1 },
    .{ .name = "GEOPOS", .arity = -3, .flags = "readonly", .key = k1 },
    .{ .name = "GEOSEARCH", .arity = -7, .flags = "readonly", .key = k1 },
    .{ .name = "GEOSEARCHSTORE", .arity = -8, .flags = w(-8, "denyoom"), .key = k2 },
    .{ .name = "GEORADIUS", .arity = -6, .flags = w(-6, "denyoom"), .key = k_all_args },
    .{ .name = "GEORADIUS_RO", .arity = -6, .flags = "readonly", .key = k1 },
    .{ .name = "GEORADIUSBYMEMBER", .arity = -5, .flags = w(-5, "denyoom"), .key = k_all_args },
    .{ .name = "GEORADIUSBYMEMBER_RO", .arity = -5, .flags = "readonly", .key = k1 },

    // ---- sorted set combinatorial extensions ----
    .{ .name = "ZDIFF", .arity = -3, .flags = "readonly", .key = k_znumkeys },
    .{ .name = "ZDIFFSTORE", .arity = -4, .flags = w(-4, "denyoom"), .key = k_zstore },
    .{ .name = "ZINTER", .arity = -3, .flags = "readonly", .key = k_znumkeys },
    .{ .name = "ZINTERCARD", .arity = -3, .flags = "readonly", .key = k_znumkeys },
    .{ .name = "ZUNION", .arity = -3, .flags = "readonly", .key = k_znumkeys },
    .{ .name = "ZRANGESTORE", .arity = -5, .flags = w(-5, "denyoom"), .key = k2 },
    .{ .name = "ZMPOP", .arity = -4, .flags = w(-4, "denyoom fast"), .key = k_znumkeys },

    // ---- observability ----
    .{ .name = "SLOWLOG", .arity = -2, .flags = "admin noscript", .key = k_none },
    .{ .name = "LATENCY", .arity = -2, .flags = "admin noscript", .key = k_none },
};

/// Compile-time parse of Spec.flags strings into packed flags. Unknown flag
/// tokens or duplicate command names fail compilation.
const spec_flags: [specs.len]CommandFlags = blk: {
    @setEvalBranchQuota(200000);
    var parsed: [specs.len]CommandFlags = undefined;
    for (specs, 0..) |s, i| {
        var f: CommandFlags = .{};
        var tokens = std.mem.tokenizeScalar(u8, s.flags, ' ');
        while (tokens.next()) |tok| {
            if (std.mem.eql(u8, tok, "write")) {
                f.write = true;
            } else if (std.mem.eql(u8, tok, "readonly")) {
                f.readonly = true;
            } else if (std.mem.eql(u8, tok, "denyoom")) {
                f.denyoom = true;
            } else if (std.mem.eql(u8, tok, "admin")) {
                f.admin = true;
            } else if (std.mem.eql(u8, tok, "pubsub")) {
                f.pubsub = true;
            } else if (std.mem.eql(u8, tok, "noscript")) {
                f.noscript = true;
            } else if (std.mem.eql(u8, tok, "blocking")) {
                f.blocking = true;
            } else if (std.mem.eql(u8, tok, "fast")) {
                f.fast = true;
            } else {
                @compileError("unknown command flag in specs: " ++ tok);
            }
        }
        parsed[i] = f;
        var j: usize = i + 1;
        while (j < specs.len) : (j += 1) {
            if (std.mem.eql(u8, s.name, specs[j].name)) {
                @compileError("duplicate command name in specs: " ++ s.name);
            }
        }
    }
    break :blk parsed;
};

comptime {
    if (specs.len != @typeInfo(CommandId).@"enum".field_names.len) {
        @compileError("CommandId field count does not match specs");
    }
    for (specs, 0..) |s, i| {
        const id: CommandId = @fromBackingInt(@intCast(@as(u8, @intCast(i))));
        if (!std.mem.eql(u8, s.name, @tagName(id))) {
            @compileError("CommandId/specs mismatch: " ++ s.name);
        }
    }
}

/// Static string map from uppercase command name to CommandId (O(1) probe
/// within equal-length buckets). Callers must uppercase the raw input first.
const command_map = std.StaticStringMap(CommandId).initEnum();

pub const Resolved = struct {
    id: CommandId,
    spec: *const Spec,
    flags: CommandFlags,
};

/// Resolve an already uppercased command name to its id, spec and flags.
pub fn lookup(name: []const u8) ?Resolved {
    const id = command_map.get(name) orelse return null;
    const idx: usize = @backingInt(id);
    return .{ .id = id, .spec = &specs[idx], .flags = spec_flags[idx] };
}

pub fn specOf(id: CommandId) *const Spec {
    return &specs[@backingInt(id)];
}

pub fn flagsOf(id: CommandId) CommandFlags {
    return spec_flags[@backingInt(id)];
}

/// Compatibility helper for callers that only need the spec.
pub fn find(name: []const u8) ?*const Spec {
    const resolved = lookup(name) orelse return null;
    return resolved.spec;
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
    "SLOWLOG",
    "LATENCY",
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

test "static lookup agrees with specs order and string flags" {
    for (specs, 0..) |s, i| {
        const resolved = lookup(s.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(CommandId, @fromBackingInt(@intCast(@as(u8, @intCast(i))))), resolved.id);
        try std.testing.expect(resolved.spec == &specs[i]);
        try std.testing.expectEqual(s.isWrite(), resolved.flags.write);
        try std.testing.expectEqual(s.isPubSub(), resolved.flags.pubsub);
        try std.testing.expectEqual(std.mem.indexOf(u8, s.flags, "readonly") != null, resolved.flags.readonly);
        try std.testing.expectEqual(std.mem.indexOf(u8, s.flags, "denyoom") != null, resolved.flags.denyoom);
        try std.testing.expectEqual(std.mem.indexOf(u8, s.flags, "admin") != null, resolved.flags.admin);
        try std.testing.expectEqual(std.mem.indexOf(u8, s.flags, "noscript") != null, resolved.flags.noscript);
        try std.testing.expectEqual(std.mem.indexOf(u8, s.flags, "fast") != null, resolved.flags.fast);
        try std.testing.expect(!resolved.flags.blocking);
        try std.testing.expect(specOf(resolved.id) == resolved.spec);
        try std.testing.expectEqual(resolved.flags, flagsOf(resolved.id));
    }
    try std.testing.expect(lookup("get") == null);
    try std.testing.expect(lookup("NOTACOMMAND") == null);
    try std.testing.expect(lookup("GET").?.flags.readonly);
    try std.testing.expect(!lookup("GET").?.flags.write);
    try std.testing.expect(lookup("SET").?.flags.write);
    try std.testing.expect(lookup("SET").?.flags.denyoom);
    try std.testing.expect(!lookup("SET").?.flags.fast);
    try std.testing.expect(lookup("SUBSCRIBE").?.flags.pubsub);
    try std.testing.expect(lookup("CLIENT").?.flags.admin);
    // Flag spelling is substring based for isWrite/isPubSub; ensure no command
    // relies on a substring that is not a real flag token.
    var set_count: usize = 0;
    for (specs) |s| {
        var toks = std.mem.tokenizeScalar(u8, s.flags, ' ');
        while (toks.next()) |tok| {
            if (lookup(s.name).?.flags.write and std.mem.eql(u8, tok, "write")) set_count += 1;
            try std.testing.expect(tok.len > 0);
        }
    }
    try std.testing.expect(set_count > 50);
}

test "extractKeys mirrors key metadata for COMMAND GETKEYS" {
    const alloc = std.testing.allocator;

    {
        // GET key
        const s = find("GET").?;
        const keys = try s.extractKeys(alloc, &.{ "GET", "k1" });
        defer alloc.free(keys);
        try std.testing.expectEqual(@as(usize, 1), keys.len);
        try std.testing.expectEqualStrings("k1", keys[0]);
    }
    {
        // MSET key value key value: only keys, duplicates preserved.
        const s = find("MSET").?;
        const keys = try s.extractKeys(alloc, &.{ "MSET", "a", "1", "b", "2", "a", "3" });
        defer alloc.free(keys);
        try std.testing.expectEqual(@as(usize, 3), keys.len);
        try std.testing.expectEqualStrings("a", keys[0]);
        try std.testing.expectEqualStrings("b", keys[1]);
        try std.testing.expectEqualStrings("a", keys[2]);
    }
    {
        // ZUNIONSTORE dest numkeys k1 k2 ...: dest first then source keys.
        const s = find("ZUNIONSTORE").?;
        const keys = try s.extractKeys(alloc, &.{ "ZUNIONSTORE", "dst", "2", "k1", "k2", "WEIGHTS", "1", "2" });
        defer alloc.free(keys);
        try std.testing.expectEqual(@as(usize, 3), keys.len);
        try std.testing.expectEqualStrings("dst", keys[0]);
        try std.testing.expectEqualStrings("k1", keys[1]);
        try std.testing.expectEqualStrings("k2", keys[2]);
    }
    {
        // SINTERCARD numkeys k1 k2 LIMIT 5: no destination key.
        const s = find("SINTERCARD").?;
        const keys = try s.extractKeys(alloc, &.{ "SINTERCARD", "2", "k1", "k2", "LIMIT", "5" });
        defer alloc.free(keys);
        try std.testing.expectEqual(@as(usize, 2), keys.len);
        try std.testing.expectEqualStrings("k1", keys[0]);
        try std.testing.expectEqualStrings("k2", keys[1]);
    }
    {
        // RENAME src dst range keys.
        const s = find("RENAME").?;
        const keys = try s.extractKeys(alloc, &.{ "RENAME", "old", "new" });
        defer alloc.free(keys);
        try std.testing.expectEqual(@as(usize, 2), keys.len);
        try std.testing.expectEqualStrings("old", keys[0]);
        try std.testing.expectEqualStrings("new", keys[1]);
    }
    {
        // Keyless commands (none or all_shards) report NoKeyArguments.
        try std.testing.expectError(error.NoKeyArguments, find("PING").?.extractKeys(alloc, &.{"PING"}));
        try std.testing.expectError(error.NoKeyArguments, find("KEYS").?.extractKeys(alloc, &.{ "KEYS", "*" }));
        try std.testing.expectError(error.NoKeyArguments, find("SLOWLOG").?.extractKeys(alloc, &.{ "SLOWLOG", "LEN" }));
        try std.testing.expectError(error.NoKeyArguments, find("LATENCY").?.extractKeys(alloc, &.{ "LATENCY", "LATEST" }));
    }
}
