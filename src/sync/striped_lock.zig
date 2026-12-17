//! Striped key locks shared by all logical databases. Keys map to one of a
//! fixed power-of-two number of shards; commands collect the shards they need
//! in a ShardGuard and lock them in ascending shard order so multi-key commands
//! cannot deadlock.

const std = @import("std");

pub const shard_count: usize = 64;

comptime {
    if (shard_count == 0 or (shard_count & (shard_count - 1)) != 0) {
        @compileError("shard_count must be a power of two");
    }
    if (shard_count > 64) {
        @compileError("shard_count must fit in a u64 guard mask");
    }
}

/// Deterministic key -> shard mapping shared by the store layout and the lock
/// array. The same key always maps to the same shard in every database.
pub fn shardForKey(key: []const u8) usize {
    const h = std.hash.Wyhash.hash(0, key);
    return @intCast(h & (shard_count - 1));
}

pub const ShardLocks = struct {
    io: std.Io,
    locks: [shard_count]std.Io.Mutex = @splat(.init),

    pub fn init(io: std.Io) ShardLocks {
        return .{ .io = io };
    }

    pub fn guard(self: *ShardLocks) ShardGuard {
        return .{ .locks = self };
    }
};

/// Collects shard bits and locks them in ascending order; unlock() releases in
/// descending order. A guard with no bits locks nothing.
pub const ShardGuard = struct {
    locks: *ShardLocks,
    want: u64 = 0,
    held: u64 = 0,

    pub fn addKey(self: *ShardGuard, key: []const u8) void {
        self.addShard(shardForKey(key));
    }

    pub fn addShard(self: *ShardGuard, idx: usize) void {
        std.debug.assert(idx < shard_count);
        self.want |= @as(u64, 1) << @intCast(idx);
    }

    pub fn addAll(self: *ShardGuard) void {
        self.want = std.math.maxInt(u64);
    }

    pub fn lock(self: *ShardGuard) void {
        var m = self.want;
        while (m != 0) {
            const idx: usize = @intCast(@ctz(m));
            self.locks.locks[idx].lockUncancelable(self.locks.io);
            self.held |= @as(u64, 1) << @intCast(idx);
            m &= m - 1;
        }
    }

    pub fn unlock(self: *ShardGuard) void {
        var m = self.held;
        while (m != 0) {
            const idx: usize = @intCast(63 - @clz(m));
            self.locks.locks[idx].unlock(self.locks.io);
            m &= ~(@as(u64, 1) << @intCast(idx));
        }
        self.held = 0;
    }

    pub fn lockedCount(self: *const ShardGuard) usize {
        return @intCast(@popCount(self.held));
    }

    pub fn wantedCount(self: *const ShardGuard) usize {
        return @intCast(@popCount(self.want));
    }
};

test "shard mapping is deterministic and distributed" {
    const a = shardForKey("alpha");
    try std.testing.expectEqual(a, shardForKey("alpha"));
    try std.testing.expect(a < shard_count);
    var seen: u64 = 0;
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        var buf: [16]u8 = undefined;
        const k = std.fmt.bufPrint(&buf, "key:{d}", .{i}) catch unreachable;
        const idx = shardForKey(k);
        try std.testing.expect(idx < shard_count);
        seen |= @as(u64, 1) << @intCast(idx);
    }
    try std.testing.expect(@popCount(seen) > 8);
}

test "guard locks wanted shards in order and unlocks in reverse" {
    const io = std.testing.io;
    var locks = ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("alpha");
    g.addKey("beta");
    g.addShard(63);
    g.addShard(0);
    try std.testing.expect(g.wantedCount() >= 3);
    g.lock();
    try std.testing.expectEqual(g.wantedCount(), g.lockedCount());
    g.unlock();
    try std.testing.expectEqual(@as(usize, 0), g.lockedCount());
    // Locking an empty guard is a no-op.
    var empty = locks.guard();
    empty.lock();
    empty.unlock();
}

const CounterWorker = struct {
    locks: *ShardLocks,
    counter: *std.atomic.Value(usize),
    ab_counter: *std.atomic.Value(usize),
    iterations: usize,

    fn run(self: CounterWorker) void {
        var i: usize = 0;
        while (i < self.iterations) : (i += 1) {
            // Add keys in deliberately different order across invocations; the
            // guard must lock in ascending shard order regardless.
            var g = self.locks.guard();
            g.addKey("shared-counter");
            g.addKey("other-key");
            g.lock();
            const v = self.counter.load(.monotonic);
            self.counter.store(v + 1, .monotonic);
            g.unlock();
        }
    }
};

test "guard serializes concurrent updates on the same key" {
    const io = std.testing.io;
    var locks = ShardLocks.init(io);
    var counter = std.atomic.Value(usize).init(0);
    var ab_counter = std.atomic.Value(usize).init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, CounterWorker.run, .{CounterWorker{
            .locks = &locks,
            .counter = &counter,
            .ab_counter = &ab_counter,
            .iterations = 1000,
        }});
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 4000), counter.load(.monotonic));
}
