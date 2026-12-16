//! Per-connection receive buffer backed by the shared BufferPool. Growth is
//! bounded (at most 8x per step and never beyond max_len). Compaction happens
//! only between command batches, never while parsed arguments are in use.

const std = @import("std");
const buffer_pool = @import("../common/buffer_pool.zig");
const BufferPool = buffer_pool.BufferPool;

pub const Error = buffer_pool.AcquireError || error{FrameTooLarge};

pub const RecvBuffer = struct {
    pool: *BufferPool,
    buf: []u8,
    start: usize = 0,
    end: usize = 0,
    initial_len: usize,
    max_len: usize,

    pub fn init(pool: *BufferPool, initial_len: usize, max_len: usize) Error!RecvBuffer {
        const want = if (initial_len == 0) 1 else initial_len;
        if (max_len < want) return error.FrameTooLarge;
        const buf = try pool.acquire(want);
        return .{
            .pool = pool,
            .buf = buf,
            .initial_len = buf.len,
            .max_len = @max(max_len, buf.len),
        };
    }

    pub fn deinit(self: *RecvBuffer) void {
        self.pool.release(self.buf);
        self.* = undefined;
    }

    pub fn data(self: *const RecvBuffer) []const u8 {
        return self.buf[self.start..self.end];
    }

    pub fn len(self: *const RecvBuffer) usize {
        return self.end - self.start;
    }

    pub fn capacity(self: *const RecvBuffer) usize {
        return self.buf.len;
    }

    pub fn writable(self: *RecvBuffer) []u8 {
        return self.buf[self.end..];
    }

    /// Record n bytes read into writable().
    pub fn didRead(self: *RecvBuffer, n: usize) void {
        std.debug.assert(n <= self.buf.len - self.end);
        self.end += n;
    }

    /// Drop n consumed bytes from the front of the buffered data.
    pub fn consume(self: *RecvBuffer, n: usize) void {
        std.debug.assert(n <= self.end - self.start);
        self.start += n;
    }

    /// Move unconsumed bytes to the front so writable() can be filled.
    pub fn compact(self: *RecvBuffer) void {
        if (self.start == 0) return;
        const n = self.end - self.start;
        if (n > 0) std.mem.copyForwards(u8, self.buf[0..n], self.buf[self.start..self.end]);
        self.start = 0;
        self.end = n;
    }

    /// Grow the buffer until it can hold at least needed_total bytes of data.
    /// Each acquisition step is at most 8x the current capacity and never
    /// exceeds max_len. Existing buffered data is preserved; on failure the
    /// buffer is left unchanged.
    pub fn growTo(self: *RecvBuffer, needed_total: usize) Error!void {
        if (needed_total > self.max_len) return error.FrameTooLarge;
        while (self.buf.len < needed_total) {
            const cur = self.buf.len;
            var target = cur *| 2;
            if (target < needed_total) target = needed_total;
            const step_max = cur *| 8;
            if (target > step_max) target = step_max;
            if (target > self.max_len) target = self.max_len;
            if (target <= cur) return error.FrameTooLarge;
            const fresh = try self.pool.acquire(target);
            const n = self.end - self.start;
            if (n > 0) @memcpy(fresh[0..n], self.buf[self.start..self.end]);
            self.pool.release(self.buf);
            self.buf = fresh;
            self.start = 0;
            self.end = n;
        }
    }

    /// When no data is buffered, return oversized buffers to the pool and
    /// reacquire the initial size. Failure to reacquire keeps the old buffer.
    pub fn shrinkIfIdle(self: *RecvBuffer) void {
        if (self.start != self.end) return;
        self.start = 0;
        self.end = 0;
        if (self.buf.len <= self.initial_len) return;
        const fresh = self.pool.acquire(self.initial_len) catch return;
        self.pool.release(self.buf);
        self.buf = fresh;
    }
};

test "recv buffer preserves data across consume compact grow and shrink" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var pool = try BufferPool.init(alloc, io, .{ .max_class = 4096, .max_cached_per_class = 4 });
    defer pool.deinit();
    var recv = try RecvBuffer.init(&pool, 128, 2048);
    defer recv.deinit();

    try std.testing.expectEqual(@as(usize, 256), recv.capacity());
    const msg = "*2\r\n$3\r\nGET\r\n$1\r\nx\r\n";
    @memcpy(recv.writable()[0..msg.len], msg);
    recv.didRead(msg.len);
    try std.testing.expectEqualStrings(msg, recv.data());

    recv.consume(2);
    try std.testing.expectEqualStrings(msg[2..], recv.data());
    recv.compact();
    try std.testing.expectEqualStrings(msg[2..], recv.data());

    try recv.growTo(1024);
    try std.testing.expect(recv.capacity() >= 1024);
    try std.testing.expectEqualStrings(msg[2..], recv.data());

    const buffered = recv.len();
    recv.consume(buffered);
    try std.testing.expectEqual(@as(usize, 0), recv.len());
    recv.shrinkIfIdle();
    try std.testing.expectEqual(@as(usize, 256), recv.capacity());
}

test "recv buffer rejects growth beyond max_len" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var pool = try BufferPool.init(alloc, io, .{ .max_class = 512, .max_cached_per_class = 4 });
    defer pool.deinit();
    var recv = try RecvBuffer.init(&pool, 128, 512);
    defer recv.deinit();

    const msg = "hello";
    @memcpy(recv.writable()[0..msg.len], msg);
    recv.didRead(msg.len);

    try std.testing.expectError(error.FrameTooLarge, recv.growTo(513));
    try std.testing.expectEqual(@as(usize, 256), recv.capacity());
    try std.testing.expectEqualStrings(msg, recv.data());

    try recv.growTo(512);
    try std.testing.expect(recv.capacity() >= 512);
    try std.testing.expectEqualStrings(msg, recv.data());
}
