//! StorageSession binds a logical database selection and a command timestamp
//! to a storage backend. It is a plain value intended to be created per
//! command execution and never shared across threads.

const std = @import("std");
const store_mod = @import("../../store.zig");

pub const StorageSession = struct {
    store: *store_mod.Store,
    db_index: u16 = 0,
    now_ms: i64 = 0,

    pub fn init(store: *store_mod.Store, db_index: u16, now_ms: i64) StorageSession {
        std.debug.assert(db_index < store.dbCount());
        return .{ .store = store, .db_index = db_index, .now_ms = now_ms };
    }

    /// The currently selected database. Callers must hold the shard lock for
    /// any key they access through it.
    pub fn db(self: *const StorageSession) *store_mod.Database {
        return self.store.db(self.db_index);
    }

    pub fn dbAt(self: *const StorageSession, index: u16) *store_mod.Database {
        std.debug.assert(index < self.store.dbCount());
        return self.store.db(index);
    }

    pub fn dbCount(self: *const StorageSession) usize {
        return self.store.dbCount();
    }

    pub fn isValidDbIndex(self: *const StorageSession, index: i64) bool {
        return index >= 0 and index < @as(i64, @intCast(self.store.dbCount()));
    }

    pub fn now(self: *const StorageSession) i64 {
        return self.now_ms;
    }

    pub fn setNow(self: *StorageSession, now_ms: i64) void {
        self.now_ms = now_ms;
    }

    pub fn select(self: *StorageSession, index: u16) void {
        std.debug.assert(index < self.store.dbCount());
        self.db_index = index;
    }
};

test "storage session tracks database selection and timestamp" {
    const store_mod_ = @import("../../store.zig");
    const alloc = std.testing.allocator;
    var st = try store_mod_.Store.init(alloc, 4);
    defer st.deinit();

    var sess = StorageSession.init(&st, 1, 1234);
    try std.testing.expectEqual(@as(u16, 1), sess.db_index);
    try std.testing.expectEqual(@as(i64, 1234), sess.now());
    try std.testing.expectEqual(@as(usize, 4), sess.dbCount());
    try std.testing.expect(sess.isValidDbIndex(3));
    try std.testing.expect(!sess.isValidDbIndex(4));
    try std.testing.expect(!sess.isValidDbIndex(-1));
    try std.testing.expect(sess.db() == sess.dbAt(1));

    sess.select(3);
    sess.setNow(9999);
    try std.testing.expectEqual(@as(u16, 3), sess.db_index);
    try std.testing.expectEqual(@as(i64, 9999), sess.now());
    try std.testing.expect(sess.db() == st.db(3));
}
