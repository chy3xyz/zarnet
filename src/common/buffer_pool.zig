//! Size-class buffer pool with memory-budget accounting. Small buffers
//! (powers of two between min_class and max_class) are recycled per class;
//! larger buffers bypass the pool, are charged to the budget while checked
//! out, and are returned to the backing allocator on release.

const std = @import("std");
const Allocator = std.mem.Allocator;
const MemoryBudget = @import("memory_budget.zig").MemoryBudget;

pub const AcquireError = error{ OutOfMemory, MemoryBudgetExceeded };

pub const Options = struct {
    min_class: usize = 256,
    max_class: usize = 1 << 20,
    max_cached_per_class: usize = 64,
    budget: ?*MemoryBudget = null,
};

const Class = struct {
    mu: std.Io.Mutex = .init,
    free: std.ArrayList([]u8) = .empty,
};

pub const BufferPool = struct {
    gpa: Allocator,
    io: std.Io,
    min_class: usize,
    max_class: usize,
    max_cached_per_class: usize,
    budget: ?*MemoryBudget,
    classes: []Class,

    pub fn init(gpa: Allocator, io: std.Io, options: Options) !BufferPool {
        if (!isPow2(options.min_class) or !isPow2(options.max_class) or
            options.max_class < options.min_class)
        {
            return error.InvalidConfig;
        }
        const count = classCount(options.min_class, options.max_class);
        const classes = try gpa.alloc(Class, count);
        errdefer gpa.free(classes);
        for (classes) |*c| c.* = .{};
        return .{
            .gpa = gpa,
            .io = io,
            .min_class = options.min_class,
            .max_class = options.max_class,
            .max_cached_per_class = options.max_cached_per_class,
            .budget = options.budget,
            .classes = classes,
        };
    }

    pub fn deinit(self: *BufferPool) void {
        const gpa = self.gpa;
        const budget = self.budget;
        for (self.classes) |*cls| {
            cls.mu.lockUncancelable(self.io);
            for (cls.free.items) |buf| {
                const size = buf.len;
                gpa.free(buf);
                if (budget) |b| b.release(size);
            }
            cls.free.deinit(gpa);
            cls.free = .empty;
            cls.mu.unlock(self.io);
        }
        gpa.free(self.classes);
        self.* = undefined;
    }

    /// Acquire a buffer with at least min_len writable bytes. The returned
    /// slice must be handed back to release() on the same pool.
    pub fn acquire(self: *BufferPool, min_len: usize) AcquireError![]u8 {
        const wanted = if (min_len == 0) self.min_class else min_len;
        if (wanted <= self.max_class) {
            const size = self.classSize(wanted);
            const idx = self.indexFor(size);
            const cls = &self.classes[idx];
            cls.mu.lockUncancelable(self.io);
            defer cls.mu.unlock(self.io);
            if (cls.free.pop()) |buf| {
                std.debug.assert(buf.len == size);
                return buf;
            }
            return self.allocBuffer(size);
        }
        return self.allocBuffer(wanted);
    }

    /// Return a buffer obtained from acquire(). Cached buffers keep their
    /// budget charge until deinit; evicted/large buffers refund immediately.
    pub fn release(self: *BufferPool, buf: []u8) void {
        const size = buf.len;
        if (size == 0) return;
        if (size >= self.min_class and size <= self.max_class and isPow2(size)) {
            const idx = self.indexFor(size);
            const cls = &self.classes[idx];
            cls.mu.lockUncancelable(self.io);
            if (cls.free.items.len < self.max_cached_per_class) {
                cls.free.append(self.gpa, buf) catch {
                    cls.mu.unlock(self.io);
                    self.freeBuffer(buf);
                    return;
                };
                cls.mu.unlock(self.io);
                return;
            }
            cls.mu.unlock(self.io);
        }
        self.freeBuffer(buf);
    }

    fn allocBuffer(self: *BufferPool, size: usize) AcquireError![]u8 {
        if (self.budget) |b| b.reserve(size) catch return error.MemoryBudgetExceeded;
        errdefer if (self.budget) |b| b.release(size);
        return self.gpa.alloc(u8, size) catch return error.OutOfMemory;
    }

    fn freeBuffer(self: *BufferPool, buf: []u8) void {
        const size = buf.len;
        self.gpa.free(buf);
        if (self.budget) |b| b.release(size);
    }

    fn classSize(self: *const BufferPool, min_len: usize) usize {
        var size = self.min_class;
        while (size < min_len) size <<= 1;
        return size;
    }

    fn indexFor(self: *const BufferPool, size: usize) usize {
        var idx: usize = 0;
        var s = self.min_class;
        while (s < size) : (s <<= 1) idx += 1;
        return idx;
    }
};

fn isPow2(x: usize) bool {
    return x != 0 and (x & (x - 1)) == 0;
}

fn classCount(min: usize, max: usize) usize {
    var count: usize = 1;
    var size = min;
    while (size < max) : (size <<= 1) count += 1;
    return count;
}

test "buffer pool rounds sizes and reuses buffers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var pool = try BufferPool.init(alloc, io, .{ .max_class = 1024, .max_cached_per_class = 4 });
    defer pool.deinit();

    const a = try pool.acquire(100);
    try std.testing.expectEqual(@as(usize, 256), a.len);
    const a_ptr = @intFromPtr(a.ptr);
    pool.release(a);

    const b = try pool.acquire(200);
    try std.testing.expectEqual(@as(usize, 256), b.len);
    try std.testing.expectEqual(a_ptr, @intFromPtr(b.ptr));
    pool.release(b);

    const c = try pool.acquire(700);
    try std.testing.expectEqual(@as(usize, 1024), c.len);
    pool.release(c);
}

test "buffer pool honors memory budget and caches" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var budget = MemoryBudget.init(512);
    {
        var pool = try BufferPool.init(alloc, io, .{
            .max_class = 256,
            .max_cached_per_class = 4,
            .budget = &budget,
        });
        defer pool.deinit();

        const a = try pool.acquire(10);
        const b = try pool.acquire(200);
        try std.testing.expectEqual(@as(usize, 512), budget.current());
        try std.testing.expectError(error.MemoryBudgetExceeded, pool.acquire(10));

        pool.release(a);
        const c = try pool.acquire(10);
        try std.testing.expectEqual(@as(usize, 512), budget.current());
        try std.testing.expectEqual(@intFromPtr(a.ptr), @intFromPtr(c.ptr));
        pool.release(c);
        pool.release(b);

        // Cached buffers keep their charge until the pool is destroyed.
        try std.testing.expectEqual(@as(usize, 512), budget.current());
    }
    try std.testing.expectEqual(@as(usize, 0), budget.current());
}

test "buffer pool large buffers bypass cache and refund budget" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var budget = MemoryBudget.init(4096);
    var pool = try BufferPool.init(alloc, io, .{
        .max_class = 256,
        .max_cached_per_class = 4,
        .budget = &budget,
    });
    defer pool.deinit();

    const big = try pool.acquire(2000);
    try std.testing.expectEqual(@as(usize, 2000), big.len);
    try std.testing.expectEqual(@as(usize, 2000), budget.current());
    pool.release(big);
    try std.testing.expectEqual(@as(usize, 0), budget.current());
    try std.testing.expectEqual(@as(usize, 2000), budget.peakUsed());
}

const PoolWorker = struct {
    pool: *BufferPool,
    failures: *std.atomic.Value(usize),

    fn run(self: PoolWorker) void {
        var i: usize = 0;
        while (i < 300) : (i += 1) {
            const size = 64 + (i % 5) * 700;
            const buf = self.pool.acquire(size) catch {
                _ = self.failures.fetchAdd(1, .monotonic);
                continue;
            };
            @memset(buf[0..@min(buf.len, 16)], @truncate(i));
            self.pool.release(buf);
        }
    }
};

test "buffer pool concurrent acquire and release" {
    const io = std.testing.io;
    var budget = MemoryBudget.init(2 * 1024 * 1024);
    var failures = std.atomic.Value(usize).init(0);
    {
        var pool = try BufferPool.init(std.heap.page_allocator, io, .{
            .max_class = 4096,
            .max_cached_per_class = 8,
            .budget = &budget,
        });
        defer pool.deinit();

        var threads: [4]std.Thread = undefined;
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, PoolWorker.run, .{PoolWorker{
                .pool = &pool,
                .failures = &failures,
            }});
        }
        for (threads) |t| t.join();
        try std.testing.expectEqual(@as(usize, 0), failures.load(.monotonic));
        try std.testing.expect(budget.current() <= budget.limit);
    }
    try std.testing.expectEqual(@as(usize, 0), budget.current());
}
