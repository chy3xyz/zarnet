//! Atomic accounting for bounded memory budgets (network buffers, AOF,
//! objects). A zero limit means unlimited: usage and peak are still tracked.

const std = @import("std");

pub const ReserveError = error{MemoryBudgetExceeded};

pub const MemoryBudget = struct {
    /// Maximum reservable bytes; 0 disables the limit.
    limit: usize = 0,
    used: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    pub fn init(limit: usize) MemoryBudget {
        return .{ .limit = limit };
    }

    /// Reserve bytes if the budget allows. Lock-free; safe to call from any
    /// thread. On failure nothing is charged.
    pub fn tryReserve(self: *MemoryBudget, bytes: usize) bool {
        if (bytes == 0) return true;
        var cur = self.used.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, cur, bytes) catch return false;
            if (self.limit != 0 and next > self.limit) return false;
            if (self.used.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |observed| {
                cur = observed;
                continue;
            }
            self.recordPeak(next);
            return true;
        }
    }

    pub fn reserve(self: *MemoryBudget, bytes: usize) ReserveError!void {
        if (!self.tryReserve(bytes)) return error.MemoryBudgetExceeded;
    }

    pub fn release(self: *MemoryBudget, bytes: usize) void {
        if (bytes == 0) return;
        const prev = self.used.fetchSub(bytes, .monotonic);
        std.debug.assert(prev >= bytes);
    }

    pub fn current(self: *const MemoryBudget) usize {
        return self.used.load(.monotonic);
    }

    pub fn peakUsed(self: *const MemoryBudget) usize {
        return self.peak.load(.monotonic);
    }

    /// Remaining capacity, or null when the budget is unlimited.
    pub fn available(self: *const MemoryBudget) ?usize {
        if (self.limit == 0) return null;
        const cur = self.current();
        return if (cur >= self.limit) 0 else self.limit - cur;
    }

    fn recordPeak(self: *MemoryBudget, value: usize) void {
        var cur = self.peak.load(.monotonic);
        while (value > cur) {
            if (self.peak.cmpxchgWeak(cur, value, .monotonic, .monotonic)) |observed| {
                cur = observed;
                continue;
            }
            return;
        }
    }
};

test "memory budget accounting and limits" {
    var budget = MemoryBudget.init(128);
    try std.testing.expectEqual(@as(?usize, 128), budget.available());
    try budget.reserve(64);
    try std.testing.expectEqual(@as(usize, 64), budget.current());
    try std.testing.expectEqual(@as(usize, 64), budget.peakUsed());
    try std.testing.expectEqual(@as(?usize, 64), budget.available());
    try std.testing.expect(!budget.tryReserve(65));
    try std.testing.expectError(error.MemoryBudgetExceeded, budget.reserve(129));
    try budget.reserve(64);
    try std.testing.expectEqual(@as(usize, 128), budget.current());
    try std.testing.expectEqual(@as(?usize, 0), budget.available());
    budget.release(64);
    try std.testing.expectEqual(@as(usize, 64), budget.current());
    budget.release(64);
    try std.testing.expectEqual(@as(usize, 0), budget.current());
    try std.testing.expectEqual(@as(usize, 128), budget.peakUsed());

    var unlimited = MemoryBudget.init(0);
    try std.testing.expectEqual(@as(?usize, null), unlimited.available());
    try unlimited.reserve(1 << 30);
    try std.testing.expectEqual(@as(usize, 1 << 30), unlimited.current());
    unlimited.release(1 << 30);
}

const Worker = struct {
    budget: *MemoryBudget,

    fn run(self: Worker) void {
        var i: usize = 0;
        while (i < 4000) : (i += 1) {
            if (self.budget.tryReserve(64)) self.budget.release(64);
        }
    }
};

test "memory budget concurrent reserve and release" {
    var budget = MemoryBudget.init(128);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{Worker{ .budget = &budget }});
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 0), budget.current());
    try std.testing.expect(budget.peakUsed() <= 128);
    try std.testing.expect(budget.peakUsed() >= 64);
}
