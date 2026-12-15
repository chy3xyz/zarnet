//! Command metadata table: arity, flags and AOF logging mode. Used for
//! validation, MULTI queuing, COMMAND introspection and AOF auto-logging.

const std = @import("std");

pub const Spec = struct {
    name: []const u8,
    /// Positive: exact argument count including command name.
    /// Negative: minimum argument count (abs value).
    arity: i32,
    flags: []const u8 = "readonly",
    /// When true the command handler writes canonical AOF entries itself.
    manual_aof: bool = false,

    pub fn isWrite(self: *const Spec) bool {
        return std.mem.indexOf(u8, self.flags, "write") != null;
    }

    pub fn isPubSub(self: *const Spec) bool {
        return std.mem.indexOf(u8, self.flags, "pubsub") != null;
    }
};

fn w(comptime arity: i32, comptime extra: []const u8) []const u8 {
    _ = arity;
    return "write " ++ extra;
}

pub const specs = [_]Spec{
    // ---- strings ----
    .{ .name = "GET", .arity = 2 },
    .{ .name = "SET", .arity = -3, .flags = w(-3, "denyoom"), .manual_aof = true },
    .{ .name = "SETNX", .arity = 3, .flags = w(3, "fast denyoom") },
    .{ .name = "SETEX", .arity = 4, .flags = w(4, "denyoom"), .manual_aof = true },
    .{ .name = "PSETEX", .arity = 4, .flags = w(4, "denyoom"), .manual_aof = true },
    .{ .name = "GETSET", .arity = 3, .flags = w(3, "fast") },
    .{ .name = "GETDEL", .arity = 2, .flags = w(2, "fast") },
    .{ .name = "GETEX", .arity = -2, .flags = w(-2, "fast"), .manual_aof = true },
    .{ .name = "MGET", .arity = -2 },
    .{ .name = "MSET", .arity = -3, .flags = w(-3, "denyoom") },
    .{ .name = "MSETNX", .arity = -3, .flags = w(-3, "denyoom") },
    .{ .name = "APPEND", .arity = 3, .flags = w(3, "denyoom fast") },
    .{ .name = "STRLEN", .arity = 2 },
    .{ .name = "GETRANGE", .arity = 4 },
    .{ .name = "SUBSTR", .arity = 4 },
    .{ .name = "SETRANGE", .arity = 4, .flags = w(4, "denyoom") },
    .{ .name = "INCR", .arity = 2, .flags = w(2, "denyoom fast") },
    .{ .name = "DECR", .arity = 2, .flags = w(2, "denyoom fast") },
    .{ .name = "INCRBY", .arity = 3, .flags = w(3, "denyoom fast") },
    .{ .name = "DECRBY", .arity = 3, .flags = w(3, "denyoom fast") },
    .{ .name = "INCRBYFLOAT", .arity = 3, .flags = w(3, "denyoom fast") },
    .{ .name = "SETBIT", .arity = 4, .flags = w(4, "denyoom") },
    .{ .name = "GETBIT", .arity = 3, .flags = "readonly fast" },
    .{ .name = "BITCOUNT", .arity = -2 },

    // ---- generic keys ----
    .{ .name = "DEL", .arity = -2, .flags = w(-2, "fast") },
    .{ .name = "UNLINK", .arity = -2, .flags = w(-2, "fast") },
    .{ .name = "EXISTS", .arity = -2, .flags = "readonly fast" },
    .{ .name = "TOUCH", .arity = -2, .flags = "readonly fast" },
    .{ .name = "TYPE", .arity = 2, .flags = "readonly fast" },
    .{ .name = "KEYS", .arity = 2 },
    .{ .name = "SCAN", .arity = -2 },
    .{ .name = "RANDOMKEY", .arity = 1 },
    .{ .name = "RENAME", .arity = 3, .flags = w(3, "denyoom") },
    .{ .name = "RENAMENX", .arity = 3, .flags = w(3, "denyoom fast") },
    .{ .name = "COPY", .arity = -3, .flags = w(-3, "denyoom") },
    .{ .name = "MOVE", .arity = 3, .flags = w(3, "fast") },
    .{ .name = "EXPIRE", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true },
    .{ .name = "PEXPIRE", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true },
    .{ .name = "EXPIREAT", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true },
    .{ .name = "PEXPIREAT", .arity = -3, .flags = w(-3, "fast"), .manual_aof = true },
    .{ .name = "TTL", .arity = 2, .flags = "readonly fast" },
    .{ .name = "PTTL", .arity = 2, .flags = "readonly fast" },
    .{ .name = "EXPIRETIME", .arity = 2, .flags = "readonly fast" },
    .{ .name = "PEXPIRETIME", .arity = 2, .flags = "readonly fast" },
    .{ .name = "PERSIST", .arity = 2, .flags = w(2, "fast") },
    .{ .name = "DBSIZE", .arity = 1, .flags = "readonly fast" },
    .{ .name = "FLUSHDB", .arity = -1, .flags = w(-1, "") },
    .{ .name = "FLUSHALL", .arity = -1, .flags = w(-1, "") },
    .{ .name = "SELECT", .arity = 2, .flags = "fast" },

    // ---- lists ----
    .{ .name = "LPUSH", .arity = -3, .flags = w(-3, "denyoom fast") },
    .{ .name = "RPUSH", .arity = -3, .flags = w(-3, "denyoom fast") },
    .{ .name = "LPUSHX", .arity = -3, .flags = w(-3, "denyoom fast") },
    .{ .name = "RPUSHX", .arity = -3, .flags = w(-3, "denyoom fast") },
    .{ .name = "LPOP", .arity = -2, .flags = w(-2, "fast") },
    .{ .name = "RPOP", .arity = -2, .flags = w(-2, "fast") },
    .{ .name = "LLEN", .arity = 2, .flags = "readonly fast" },
    .{ .name = "LRANGE", .arity = 4 },
    .{ .name = "LINDEX", .arity = 3 },
    .{ .name = "LSET", .arity = 4, .flags = w(4, "denyoom") },
    .{ .name = "LREM", .arity = 4, .flags = w(4, "") },
    .{ .name = "LTRIM", .arity = 4, .flags = w(4, "") },
    .{ .name = "LPOS", .arity = -3 },
    .{ .name = "LMOVE", .arity = 5, .flags = w(5, "denyoom") },
    .{ .name = "RPOPLPUSH", .arity = 3, .flags = w(3, "denyoom") },
    .{ .name = "LINSERT", .arity = 5, .flags = w(5, "denyoom") },

    // ---- hashes ----
    .{ .name = "HSET", .arity = -4, .flags = w(-4, "denyoom fast") },
    .{ .name = "HMSET", .arity = -4, .flags = w(-4, "denyoom fast") },
    .{ .name = "HSETNX", .arity = 4, .flags = w(4, "denyoom fast") },
    .{ .name = "HGET", .arity = 3, .flags = "readonly fast" },
    .{ .name = "HMGET", .arity = -3, .flags = "readonly fast" },
    .{ .name = "HGETALL", .arity = 2 },
    .{ .name = "HDEL", .arity = -3, .flags = w(-3, "fast") },
    .{ .name = "HKEYS", .arity = 2 },
    .{ .name = "HVALS", .arity = 2 },
    .{ .name = "HLEN", .arity = 2, .flags = "readonly fast" },
    .{ .name = "HEXISTS", .arity = 3, .flags = "readonly fast" },
    .{ .name = "HSTRLEN", .arity = 3, .flags = "readonly fast" },
    .{ .name = "HINCRBY", .arity = 4, .flags = w(4, "denyoom fast") },
    .{ .name = "HINCRBYFLOAT", .arity = 4, .flags = w(4, "denyoom fast") },
    .{ .name = "HRANDFIELD", .arity = -2 },
    .{ .name = "HSCAN", .arity = -3 },

    // ---- sets ----
    .{ .name = "SADD", .arity = -3, .flags = w(-3, "denyoom fast") },
    .{ .name = "SREM", .arity = -3, .flags = w(-3, "fast") },
    .{ .name = "SMEMBERS", .arity = 2 },
    .{ .name = "SISMEMBER", .arity = 3, .flags = "readonly fast" },
    .{ .name = "SMISMEMBER", .arity = -3, .flags = "readonly fast" },
    .{ .name = "SCARD", .arity = 2, .flags = "readonly fast" },
    .{ .name = "SPOP", .arity = -2, .flags = w(-2, "fast"), .manual_aof = true },
    .{ .name = "SRANDMEMBER", .arity = -2 },
    .{ .name = "SMOVE", .arity = 4, .flags = w(4, "fast") },
    .{ .name = "SINTER", .arity = -2 },
    .{ .name = "SUNION", .arity = -2 },
    .{ .name = "SDIFF", .arity = -2 },
    .{ .name = "SINTERSTORE", .arity = -3, .flags = w(-3, "denyoom") },
    .{ .name = "SUNIONSTORE", .arity = -3, .flags = w(-3, "denyoom") },
    .{ .name = "SDIFFSTORE", .arity = -3, .flags = w(-3, "denyoom") },
    .{ .name = "SINTERCARD", .arity = -3 },
    .{ .name = "SSCAN", .arity = -3 },

    // ---- sorted sets ----
    .{ .name = "ZADD", .arity = -4, .flags = w(-4, "denyoom fast") },
    .{ .name = "ZREM", .arity = -3, .flags = w(-3, "fast") },
    .{ .name = "ZSCORE", .arity = 3, .flags = "readonly fast" },
    .{ .name = "ZMSCORE", .arity = -3, .flags = "readonly fast" },
    .{ .name = "ZCARD", .arity = 2, .flags = "readonly fast" },
    .{ .name = "ZCOUNT", .arity = 4, .flags = "readonly fast" },
    .{ .name = "ZRANK", .arity = -3, .flags = "readonly fast" },
    .{ .name = "ZREVRANK", .arity = -3, .flags = "readonly fast" },
    .{ .name = "ZRANGE", .arity = -4 },
    .{ .name = "ZREVRANGE", .arity = -4 },
    .{ .name = "ZRANGEBYSCORE", .arity = -4 },
    .{ .name = "ZREVRANGEBYSCORE", .arity = -4 },
    .{ .name = "ZRANGEBYLEX", .arity = -4 },
    .{ .name = "ZREVRANGEBYLEX", .arity = -4 },
    .{ .name = "ZLEXCOUNT", .arity = 4, .flags = "readonly fast" },
    .{ .name = "ZINCRBY", .arity = 4, .flags = w(4, "denyoom fast") },
    .{ .name = "ZPOPMIN", .arity = -2, .flags = w(-2, "fast") },
    .{ .name = "ZPOPMAX", .arity = -2, .flags = w(-2, "fast") },
    .{ .name = "ZREMRANGEBYRANK", .arity = 4, .flags = w(4, "") },
    .{ .name = "ZREMRANGEBYSCORE", .arity = 4, .flags = w(4, "") },
    .{ .name = "ZREMRANGEBYLEX", .arity = 4, .flags = w(4, "") },
    .{ .name = "ZUNIONSTORE", .arity = -4, .flags = w(-4, "denyoom") },
    .{ .name = "ZINTERSTORE", .arity = -4, .flags = w(-4, "denyoom") },
    .{ .name = "ZRANDMEMBER", .arity = -2 },
    .{ .name = "ZSCAN", .arity = -3 },

    // ---- pub/sub ----
    .{ .name = "SUBSCRIBE", .arity = -2, .flags = "pubsub noscript" },
    .{ .name = "UNSUBSCRIBE", .arity = -1, .flags = "pubsub noscript" },
    .{ .name = "PSUBSCRIBE", .arity = -2, .flags = "pubsub noscript" },
    .{ .name = "PUNSUBSCRIBE", .arity = -1, .flags = "pubsub noscript" },
    .{ .name = "PUBLISH", .arity = 3, .flags = "pubsub fast" },
    .{ .name = "PUBSUB", .arity = -2, .flags = "pubsub" },

    // ---- transactions ----
    .{ .name = "MULTI", .arity = 1, .flags = "noscript fast" },
    .{ .name = "EXEC", .arity = 1, .flags = "noscript" },
    .{ .name = "DISCARD", .arity = 1, .flags = "noscript fast" },
    .{ .name = "WATCH", .arity = -2, .flags = "noscript fast" },
    .{ .name = "UNWATCH", .arity = 1, .flags = "noscript fast" },

    // ---- connection / server ----
    .{ .name = "PING", .arity = -1, .flags = "fast" },
    .{ .name = "ECHO", .arity = 2, .flags = "fast" },
    .{ .name = "QUIT", .arity = -1, .flags = "fast" },
    .{ .name = "AUTH", .arity = -2, .flags = "noscript fast" },
    .{ .name = "HELLO", .arity = -1, .flags = "noscript fast" },
    .{ .name = "RESET", .arity = 1, .flags = "noscript fast" },
    .{ .name = "CLIENT", .arity = -2, .flags = "admin noscript" },
    .{ .name = "CONFIG", .arity = -2, .flags = "admin noscript" },
    .{ .name = "INFO", .arity = -1 },
    .{ .name = "COMMAND", .arity = -1 },
    .{ .name = "TIME", .arity = 1, .flags = "fast" },
    .{ .name = "SAVE", .arity = 1, .flags = "admin noscript" },
    .{ .name = "BGSAVE", .arity = -1, .flags = "admin noscript" },
    .{ .name = "LASTSAVE", .arity = 1, .flags = "fast" },
    .{ .name = "SHUTDOWN", .arity = -1, .flags = "admin noscript" },
    .{ .name = "DEBUG", .arity = -2, .flags = "admin noscript" },
    .{ .name = "MEMORY", .arity = -2 },
    .{ .name = "OBJECT", .arity = -2 },
    .{ .name = "ROLE", .arity = 1, .flags = "fast" },
    .{ .name = "WAIT", .arity = 3 },
    .{ .name = "LOLWUT", .arity = -1 },
};

pub fn find(name: []const u8) ?*const Spec {
    // Callers pass an already uppercased command name.
    for (&specs) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

pub fn count() usize {
    return specs.len;
}

test "spec table has unique names and valid arities" {
    for (specs, 0..) |s, i| {
        if (s.arity == 0) return error.TestUnexpectedResult;
        var j: usize = i + 1;
        while (j < specs.len) : (j += 1) {
            if (std.mem.eql(u8, s.name, specs[j].name)) return error.TestUnexpectedResult;
        }
    }
}
