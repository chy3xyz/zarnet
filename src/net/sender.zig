//! Per-connection bounded asynchronous send queue.
//!
//! Producers (the connection loop, protocol error replies, and pub/sub
//! fan-out) only append encoded reply bytes to the queue; a dedicated writer
//! thread drains chunks to the socket in order and flushes whenever the queue
//! becomes empty. Enqueue never performs socket I/O, so locks such as
//! pub/sub registries are never held across blocking writes.
//!
//! Slow-client policy:
//!   * hard_limit_bytes: an enqueue that would exceed the hard limit marks the
//!     connection aborted, drops queued chunks, shuts the socket down and
//!     counts a slow-client disconnect.
//!   * soft_limit_bytes / soft_limit_seconds: once queued bytes stay above the
//!     soft limit for the configured duration (checked on enqueue and by a
//!     lazily started watchdog thread), the same overflow path runs. When the
//!     queue drains back to or below the soft limit the timer resets.
//!
//! Chunks are owned by the queue. A chunk is detached from the queue before
//! the writer writes it, so an overflow or abort can never free bytes the
//! writer is currently sending.

const std = @import("std");
const Allocator = std.mem.Allocator;
const MemoryBudget = @import("../common/memory_budget.zig").MemoryBudget;

pub const EnqueueError = error{
    Closed,
    Overflow,
    OutOfMemory,
    MemoryBudgetExceeded,
};

pub const StopMode = enum { drain, abort };

pub const Limits = struct {
    /// Maximum queued + in-flight bytes before a client is disconnected.
    /// 0 disables the hard limit.
    hard_limit_bytes: usize = 64 * 1024 * 1024,
    /// Soft limit; combined with soft_limit_seconds. 0 disables it.
    soft_limit_bytes: usize = 8 * 1024 * 1024,
    soft_limit_seconds: u32 = 60,
    /// How long a graceful stop waits for queued chunks to flush.
    drain_timeout_ms: u64 = 1000,
};

pub const Sender = struct {
    gpa: Allocator = undefined,
    io: std.Io = undefined,
    stream: std.Io.net.Stream = undefined,
    limits: Limits = .{},
    budget: ?*MemoryBudget = null,
    output_bytes: ?*std.atomic.Value(u64) = null,
    slow_disconnects: ?*std.atomic.Value(u64) = null,

    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,

    /// Chunks waiting for the writer, with items[0..head] already detached.
    queue: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    queued_bytes: usize = 0,
    /// Bytes detached by the writer and currently being written. Kept
    /// separate so abort/overflow can drop queued chunks without touching
    /// the in-flight chunk.
    inflight_bytes: usize = 0,
    soft_since_ms: i64 = 0,

    state: State = .open,
    writer_done: bool = false,
    watch_started: bool = false,
    writer_thread: ?std.Thread = null,
    watch_thread: ?std.Thread = null,

    const State = enum { open, draining, aborted };

    pub fn init(
        gpa: Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
        limits: Limits,
        budget: ?*MemoryBudget,
        output_bytes: ?*std.atomic.Value(u64),
        slow_disconnects: ?*std.atomic.Value(u64),
    ) Sender {
        return .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .limits = limits,
            .budget = budget,
            .output_bytes = output_bytes,
            .slow_disconnects = slow_disconnects,
        };
    }

    pub fn start(self: *Sender) !void {
        std.debug.assert(self.writer_thread == null);
        self.writer_thread = try std.Thread.spawn(.{}, writerMain, .{self});
    }

    fn nowMs(self: *Sender) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    fn totalBytesLocked(self: *const Sender) usize {
        return self.queued_bytes +| self.inflight_bytes;
    }

    fn softEnabled(self: *const Sender) bool {
        return self.limits.soft_limit_bytes > 0 and self.limits.soft_limit_seconds > 0;
    }

    fn softTimeoutMs(self: *const Sender) i64 {
        return @as(i64, @intCast(self.limits.soft_limit_seconds)) *| 1000;
    }

    fn softActiveLocked(self: *const Sender) bool {
        return self.softEnabled() and self.soft_since_ms != 0 and
            self.totalBytesLocked() > self.limits.soft_limit_bytes;
    }

    fn freeChunk(self: *Sender, chunk: []u8) void {
        const len = chunk.len;
        self.gpa.free(chunk);
        if (self.budget) |b| b.release(len);
    }

    fn dropQueueLocked(self: *Sender) void {
        var i = self.head;
        while (i < self.queue.items.len) : (i += 1) {
            self.freeChunk(self.queue.items[i]);
        }
        self.queue.clearRetainingCapacity();
        self.head = 0;
        self.queued_bytes = 0;
        self.soft_since_ms = 0;
    }

    fn abortWithOverflowLocked(self: *Sender) void {
        if (self.state == .open) {
            if (self.slow_disconnects) |p| _ = p.fetchAdd(1, .monotonic);
        }
        self.state = .aborted;
        self.dropQueueLocked();
        self.cond.broadcast(self.io);
    }

    fn abortLocked(self: *Sender) void {
        self.state = .aborted;
        self.dropQueueLocked();
        self.cond.broadcast(self.io);
    }

    fn maybeStartWatchLocked(self: *Sender) void {
        if (self.watch_started or !self.softActiveLocked()) return;
        self.watch_started = true;
        self.watch_thread = std.Thread.spawn(.{}, watchMain, .{self}) catch {
            self.watch_started = false;
            return;
        };
    }

    /// Queue encoded bytes for delivery. Never blocks on socket I/O.
    pub fn enqueue(self: *Sender, bytes: []const u8) EnqueueError!void {
        if (bytes.len == 0) return;
        self.mu.lockUncancelable(self.io);
        if (self.state != .open) {
            self.mu.unlock(self.io);
            return error.Closed;
        }

        const now = self.nowMs();
        const projected = self.totalBytesLocked() +| bytes.len;
        const hard_exceeded = self.limits.hard_limit_bytes > 0 and
            projected > self.limits.hard_limit_bytes;
        var soft_exceeded = false;
        if (self.softEnabled() and projected > self.limits.soft_limit_bytes) {
            if (self.soft_since_ms == 0) {
                self.soft_since_ms = now;
            } else if (now -| self.soft_since_ms >= self.softTimeoutMs()) {
                soft_exceeded = true;
            }
        }
        if (hard_exceeded or soft_exceeded) {
            self.abortWithOverflowLocked();
            self.mu.unlock(self.io);
            self.stream.shutdown(self.io, .both) catch {};
            return error.Overflow;
        }

        if (self.budget) |b| {
            b.reserve(bytes.len) catch {
                self.abortLocked();
                self.mu.unlock(self.io);
                self.stream.shutdown(self.io, .both) catch {};
                return error.MemoryBudgetExceeded;
            };
        }
        const copy = self.gpa.dupe(u8, bytes) catch |err| switch (err) {
            error.OutOfMemory => {
                if (self.budget) |b| b.release(bytes.len);
                self.abortLocked();
                self.mu.unlock(self.io);
                self.stream.shutdown(self.io, .both) catch {};
                return error.OutOfMemory;
            },
        };
        self.queue.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            if (self.budget) |b| b.release(bytes.len);
            self.abortLocked();
            self.mu.unlock(self.io);
            self.stream.shutdown(self.io, .both) catch {};
            return error.OutOfMemory;
        };
        self.queued_bytes += bytes.len;
        self.maybeStartWatchLocked();
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    fn writerExitLocked(self: *Sender) void {
        self.writer_done = true;
        self.cond.broadcast(self.io);
    }

    fn failWriter(self: *Sender) void {
        self.stream.shutdown(self.io, .both) catch {};
        self.mu.lockUncancelable(self.io);
        self.abortLocked();
        self.writerExitLocked();
        self.mu.unlock(self.io);
    }

    fn writerMain(self: *Sender) void {
        var wbuf: [16 * 1024]u8 = undefined;
        var w = self.stream.writer(self.io, &wbuf);
        while (true) {
            self.mu.lockUncancelable(self.io);
            while (true) {
                if (self.state == .aborted) {
                    self.writerExitLocked();
                    self.mu.unlock(self.io);
                    return;
                }
                if (self.head < self.queue.items.len) break;
                if (self.state == .draining) {
                    self.writerExitLocked();
                    self.mu.unlock(self.io);
                    return;
                }
                self.cond.waitUncancelable(self.io, &self.mu);
            }
            // Detach the next chunk so abort/overflow can drop the rest of the
            // queue without racing with the write below.
            const chunk = self.queue.items[self.head];
            self.head += 1;
            self.queued_bytes -= chunk.len;
            self.inflight_bytes += chunk.len;
            if (self.head == self.queue.items.len) {
                self.queue.clearRetainingCapacity();
                self.head = 0;
            }
            self.mu.unlock(self.io);

            var write_ok = true;
            w.interface.writeAll(chunk) catch {
                write_ok = false;
            };
            const chunk_len = chunk.len;
            self.freeChunk(chunk);

            self.mu.lockUncancelable(self.io);
            self.inflight_bytes -= chunk_len;
            if (write_ok and self.softEnabled() and
                self.totalBytesLocked() <= self.limits.soft_limit_bytes)
            {
                self.soft_since_ms = 0;
            }
            const more_queued = self.head < self.queue.items.len;
            const aborted = self.state == .aborted;
            self.mu.unlock(self.io);

            if (!write_ok) {
                self.failWriter();
                return;
            }
            if (self.output_bytes) |p| _ = p.fetchAdd(chunk_len, .monotonic);
            if (aborted) continue;
            if (!more_queued) {
                w.interface.flush() catch {
                    self.failWriter();
                    return;
                };
            }
        }
    }

    fn waitTimeout(ms: i64) std.Io.Timeout {
        return .{ .duration = .{
            .raw = .fromMilliseconds(ms),
            .clock = .awake,
        } };
    }

    fn watchMain(self: *Sender) void {
        self.mu.lockUncancelable(self.io);
        while (true) {
            if (self.state != .open) {
                self.mu.unlock(self.io);
                return;
            }
            if (!self.softActiveLocked()) {
                self.cond.waitUncancelable(self.io, &self.mu);
                continue;
            }
            const now = self.nowMs();
            const elapsed = now -| self.soft_since_ms;
            const timeout_ms = self.softTimeoutMs();
            if (elapsed >= timeout_ms) {
                self.abortWithOverflowLocked();
                self.mu.unlock(self.io);
                self.stream.shutdown(self.io, .both) catch {};
                return;
            }
            const remaining = timeout_ms - elapsed;
            self.cond.waitTimeout(self.io, &self.mu, waitTimeout(remaining)) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {},
            };
        }
    }

    fn joinThreads(self: *Sender) void {
        if (self.watch_thread) |t| {
            t.join();
            self.watch_thread = null;
        }
        if (self.writer_thread) |t| {
            t.join();
            self.writer_thread = null;
        }
    }

    /// Stop the writer. `.drain` flushes queued chunks until empty or until
    /// drain_timeout_ms elapses, then falls back to aborting. `.abort` drops
    /// queued chunks and shuts the socket down to unblock pending I/O.
    pub fn stop(self: *Sender, mode: StopMode) void {
        self.mu.lockUncancelable(self.io);
        if (self.writer_thread == null) {
            if (mode == .abort and self.state != .aborted) {
                self.abortLocked();
            }
            self.mu.unlock(self.io);
            return;
        }
        var need_shutdown = false;
        if (mode == .abort) {
            if (self.state != .aborted) self.state = .aborted;
            self.dropQueueLocked();
            self.cond.broadcast(self.io);
            need_shutdown = true;
            self.mu.unlock(self.io);
        } else if (self.state == .aborted) {
            self.mu.unlock(self.io);
        } else {
            self.state = .draining;
            self.cond.broadcast(self.io);
            const timeout_ms: i64 = @intCast(self.limits.drain_timeout_ms);
            const started_at = self.nowMs();
            var timed_out = false;
            while (!self.writer_done) {
                const elapsed = self.nowMs() -| started_at;
                if (elapsed >= timeout_ms) {
                    timed_out = true;
                    break;
                }
                const remaining = timeout_ms - elapsed;
                self.cond.waitTimeout(self.io, &self.mu, waitTimeout(remaining)) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => {},
                };
            }
            if (timed_out and !self.writer_done) {
                self.abortLocked();
                need_shutdown = true;
            }
            self.mu.unlock(self.io);
        }
        if (need_shutdown) {
            self.stream.shutdown(self.io, .both) catch {};
        }
        self.joinThreads();
    }

    /// Release queue storage. The writer and watchdog must already be joined.
    pub fn deinit(self: *Sender) void {
        self.mu.lockUncancelable(self.io);
        self.dropQueueLocked();
        self.queue.deinit(self.gpa);
        self.queue = .empty;
        self.mu.unlock(self.io);
    }

    pub fn pendingBytes(self: *Sender) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.totalBytesLocked();
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestPair = struct {
    listener: std.Io.net.Server,
    server_stream: std.Io.net.Stream,
    client_stream: std.Io.net.Stream,
    io: std.Io,

    fn init(io: std.Io) !TestPair {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try addr.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        const port = listener.socket.address.getPort();
        const connect_addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const client_stream = try connect_addr.connect(io, .{ .mode = .stream });
        errdefer client_stream.close(io);
        const server_stream = try listener.accept(io);
        return .{
            .listener = listener,
            .server_stream = server_stream,
            .client_stream = client_stream,
            .io = io,
        };
    }

    fn deinit(self: *TestPair) void {
        self.server_stream.close(self.io);
        self.client_stream.close(self.io);
        self.listener.deinit(self.io);
    }

    fn readExact(self: *TestPair, buf: []u8) !usize {
        var got: usize = 0;
        while (got < buf.len) {
            var iov = [_][]u8{buf[got..]};
            const n = try self.client_stream.read(self.io, &iov);
            if (n == 0) break;
            got += n;
        }
        return got;
    }
};

test "sender writes queued bytes in order and drains on graceful stop" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var pair = try TestPair.init(io);
    defer pair.deinit();

    var out_bytes = std.atomic.Value(u64).init(0);
    var slow = std.atomic.Value(u64).init(0);
    var budget = MemoryBudget.init(0);
    var sender = Sender.init(alloc, io, pair.server_stream, .{
        .hard_limit_bytes = 1024 * 1024,
        .soft_limit_bytes = 0,
    }, &budget, &out_bytes, &slow);
    try sender.start();
    defer sender.deinit();

    try sender.enqueue("hello ");
    try sender.enqueue("world");
    try std.testing.expectEqual(@as(usize, 11), sender.pendingBytes());
    sender.stop(.drain);

    var buf: [32]u8 = undefined;
    const n = try pair.readExact(buf[0..11]);
    try std.testing.expectEqual(@as(usize, 11), n);
    try std.testing.expectEqualStrings("hello world", buf[0..11]);
    try std.testing.expectEqual(@as(u64, 11), out_bytes.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), slow.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), budget.current());
    try std.testing.expect(budget.peakUsed() >= 11);
}

test "sender hard limit aborts slow client and reports overflow" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var pair = try TestPair.init(io);
    defer pair.deinit();

    var out_bytes = std.atomic.Value(u64).init(0);
    var slow = std.atomic.Value(u64).init(0);
    var sender = Sender.init(alloc, io, pair.server_stream, .{
        .hard_limit_bytes = 4,
        .soft_limit_bytes = 0,
    }, null, &out_bytes, &slow);
    try sender.start();
    defer sender.deinit();

    try sender.enqueue("1234");
    try std.testing.expectError(error.Overflow, sender.enqueue("56789"));
    try std.testing.expectEqual(@as(u64, 1), slow.load(.monotonic));
    try std.testing.expectError(error.Closed, sender.enqueue("x"));
    try std.testing.expectEqual(@as(usize, 0), sender.pendingBytes());
    sender.stop(.drain);
}

test "sender abort discards queued bytes and deinit is leak-free" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var pair = try TestPair.init(io);
    defer pair.deinit();

    var sender = Sender.init(alloc, io, pair.server_stream, .{
        .hard_limit_bytes = 1024 * 1024,
        .soft_limit_bytes = 0,
    }, null, null, null);
    try sender.start();
    defer sender.deinit();

    try sender.enqueue("queued-before-abort");
    sender.stop(.abort);
    try std.testing.expectEqual(@as(usize, 0), sender.pendingBytes());
}

test "sender soft limit watchdog disconnects a stalled client" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var pair = try TestPair.init(io);
    defer pair.deinit();

    var out_bytes = std.atomic.Value(u64).init(0);
    var slow = std.atomic.Value(u64).init(0);
    var sender = Sender.init(alloc, io, pair.server_stream, .{
        .hard_limit_bytes = 0,
        .soft_limit_bytes = 64 * 1024,
        .soft_limit_seconds = 1,
        .drain_timeout_ms = 100,
    }, null, &out_bytes, &slow);
    try sender.start();
    defer sender.deinit();

    // Fill the kernel send buffer and queue beyond the soft limit while the
    // peer never reads; the watchdog must fire after ~1s without new data.
    const chunk = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(chunk);
    @memset(chunk, 'x');
    try sender.enqueue(chunk);
    try sender.enqueue(chunk);
    // Repeatedly enqueue until the sender is aborted (queue over soft limit).
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        sender.enqueue(chunk) catch |err| switch (err) {
            error.Overflow => break,
            else => return err,
        };
    }
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 3000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        if (slow.load(.monotonic) > 0) break;
        const nap = std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } };
        nap.sleep(io) catch {};
    }
    try std.testing.expect(slow.load(.monotonic) >= 1);
    sender.stop(.drain);
}
