//! GarnetApi: compile-time generic facade over a storage backend. Commands
//! depend on this interface instead of the concrete in-memory store so later
//! milestones can swap in alternative backends without rewriting handlers.
//!
//! Threading contract: every method requires the caller to hold the striped
//! shard lock(s) covering the keys it touches. Values returned by readString
//! borrow store memory and are valid only while those locks stay held.

const std = @import("std");
const api_types = @import("api_types.zig");
const session_mod = @import("../storage/session/storage_session.zig");
const store_backend_mod = @import("../storage/session/store_backend.zig");
const striped = @import("../sync/striped_lock.zig");
const store_mod = @import("../store.zig");

pub const StorageSession = session_mod.StorageSession;
pub const StoreBackend = store_backend_mod.StoreBackend;
pub const Status = api_types.Status;
pub const ApiError = api_types.ApiError;
pub const ValueType = api_types.ValueType;
pub const StringOutput = api_types.StringOutput;
pub const StringUpsert = api_types.StringUpsert;
pub const KeyInfo = api_types.KeyInfo;

pub fn GarnetApi(comptime Backend: type) type {
    return struct {
        pub fn readString(sess: *const StorageSession, key: []const u8, out: *StringOutput) Status {
            return Backend.readString(sess, key, out);
        }

        pub fn exists(sess: *const StorageSession, key: []const u8) bool {
            return Backend.exists(sess, key);
        }

        pub fn valueType(sess: *const StorageSession, key: []const u8) ValueType {
            return Backend.valueType(sess, key);
        }

        pub fn keyInfo(sess: *const StorageSession, key: []const u8, out: *KeyInfo) Status {
            return Backend.keyInfo(sess, key, out);
        }

        pub fn upsertString(sess: *const StorageSession, key: []const u8, input: StringUpsert) ApiError!Status {
            return Backend.upsertString(sess, key, input);
        }

        pub fn delete(sess: *const StorageSession, key: []const u8) bool {
            return Backend.delete(sess, key);
        }

        pub fn incrementInt(sess: *const StorageSession, key: []const u8, delta: i64, out: *i64) ApiError!Status {
            return Backend.incrementInt(sess, key, delta, out);
        }

        pub fn setExpireAt(sess: *const StorageSession, key: []const u8, expire_at_ms: ?i64) Status {
            return Backend.setExpireAt(sess, key, expire_at_ms);
        }

        pub fn watchVersion(sess: *const StorageSession, key: []const u8) u64 {
            return Backend.watchVersion(sess, key);
        }
    };
}

/// Default production API surface backed by the sharded in-memory store.
pub const Default = GarnetApi(StoreBackend);

test "garnet api string lifecycle and status transitions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);

    const key = "api:key";
    const hash_key = "api:hash";
    var g = locks.guard();
    g.addKey(key);
    g.addKey(hash_key);
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var out = StringOutput{};

    try std.testing.expect(!Default.exists(&sess, key));
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, key));
    try std.testing.expectEqual(Status.not_found, Default.readString(&sess, key, &out));
    const v0 = Default.watchVersion(&sess, key);

    var num: i64 = 0;
    try std.testing.expectEqual(Status.created, try Default.incrementInt(&sess, key, 5, &num));
    try std.testing.expectEqual(@as(i64, 5), num);
    try std.testing.expect(Default.watchVersion(&sess, key) != v0);
    try std.testing.expectEqual(Status.found, Default.readString(&sess, key, &out));
    try std.testing.expectEqualStrings("5", out.value);
    try std.testing.expectEqual(@as(?i64, null), out.expire_at_ms);

    // Setting a TTL through upsert is returned by readString.
    try std.testing.expectEqual(Status.updated, try Default.upsertString(&sess, key, .{ .value = "42", .expire_at_ms = 5000 }));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, key, &out));
    try std.testing.expectEqualStrings("42", out.value);
    try std.testing.expectEqual(@as(?i64, 5000), out.expire_at_ms);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, key));

    // incrementInt preserves the TTL.
    const before_inc = Default.watchVersion(&sess, key);
    try std.testing.expectEqual(Status.updated, try Default.incrementInt(&sess, key, -2, &num));
    try std.testing.expectEqual(@as(i64, 40), num);
    try std.testing.expect(Default.watchVersion(&sess, key) != before_inc);
    try std.testing.expectEqual(Status.found, Default.readString(&sess, key, &out));
    try std.testing.expectEqualStrings("40", out.value);
    try std.testing.expectEqual(@as(?i64, 5000), out.expire_at_ms);

    // TTL changes are visible and clearable.
    try std.testing.expectEqual(Status.not_found, Default.setExpireAt(&sess, "missing", 123));
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, key, null));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, key, &out));
    try std.testing.expectEqual(@as(?i64, null), out.expire_at_ms);

    // Invalid integer content yields invalid_value rather than corrupting.
    try std.testing.expectEqual(Status.updated, try Default.upsertString(&sess, key, .{ .value = "not-a-number" }));
    try std.testing.expectEqual(Status.invalid_value, try Default.incrementInt(&sess, key, 1, &num));

    // Type mismatch is reported without mutating the existing value.
    const empty_hash = std.StringHashMap([]u8).init(alloc);
    try st.db(0).putEntry(hash_key, .{ .value = .{ .hash = empty_hash } });
    try std.testing.expectEqual(ValueType.hash, Default.valueType(&sess, hash_key));
    try std.testing.expectEqual(Status.wrong_type, Default.readString(&sess, hash_key, &out));
    try std.testing.expectEqual(Status.wrong_type, try Default.upsertString(&sess, hash_key, .{ .value = "x" }));
    try std.testing.expectEqual(Status.wrong_type, try Default.incrementInt(&sess, hash_key, 1, &num));

    // keyInfo exposes type and expiry for any key without reading its value.
    var info = KeyInfo{};
    try std.testing.expectEqual(Status.not_found, Default.keyInfo(&sess, "missing", &info));
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, hash_key, &info));
    try std.testing.expectEqual(ValueType.hash, info.value_type);
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    _ = try Default.upsertString(&sess, key, .{ .value = "7", .expire_at_ms = 7000 });
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, key, &info));
    try std.testing.expectEqual(ValueType.string, info.value_type);
    try std.testing.expectEqual(@as(?i64, 7000), info.expire_at_ms);

    // overwrite=true replaces a non-string value (SET semantics).
    try std.testing.expectEqual(Status.updated, try Default.upsertString(&sess, hash_key, .{ .value = "now-string", .overwrite = true }));
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, hash_key));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, hash_key, &out));
    try std.testing.expectEqualStrings("now-string", out.value);

    // Overflow is distinct from invalid stored integer text.
    _ = try Default.upsertString(&sess, key, .{ .value = "9223372036854775807" });
    try std.testing.expectEqual(Status.overflow, try Default.incrementInt(&sess, key, 1, &num));
    _ = try Default.upsertString(&sess, key, .{ .value = "1_0" });
    try std.testing.expectEqual(Status.invalid_value, try Default.incrementInt(&sess, key, 1, &num));
    // undo the overwrite test on hash_key before delete/expiry checks below,
    // which only touch key and hash_key (hash_key stays a string from here).
    _ = Default.delete(&sess, hash_key);

    // delete reports whether the key existed and bumps the version.
    const before_del = Default.watchVersion(&sess, key);
    try std.testing.expect(Default.delete(&sess, key));
    try std.testing.expect(!Default.delete(&sess, key));
    try std.testing.expect(Default.watchVersion(&sess, key) != before_del);

    // Expiry is honored through the session timestamp.
    _ = try Default.upsertString(&sess, key, .{ .value = "temp", .expire_at_ms = 2000 });
    try std.testing.expect(Default.exists(&sess, key));
    sess.setNow(2001);
    try std.testing.expect(!Default.exists(&sess, key));
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, key));
}

const ApiCounterWorker = struct {
    locks: *striped.ShardLocks,
    store: *store_mod.Store,
    iterations: usize,

    fn run(self: ApiCounterWorker) void {
        var i: usize = 0;
        while (i < self.iterations) : (i += 1) {
            var g = self.locks.guard();
            g.addKey("counter");
            g.lock();
            var sess = StorageSession.init(self.store, 0, 0);
            var num: i64 = 0;
            _ = Default.incrementInt(&sess, "counter", 1, &num) catch {};
            g.unlock();
        }
    }
};

test "garnet api concurrent increments are serialized by shard locks" {
    const io = std.testing.io;
    var st = try store_mod.Store.init(std.heap.smp_allocator, 1);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, ApiCounterWorker.run, .{ApiCounterWorker{
            .locks = &locks,
            .store = &st,
            .iterations = 500,
        }});
    }
    for (threads) |t| t.join();

    var g = locks.guard();
    g.addKey("counter");
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 0);
    var out = StringOutput{};
    try std.testing.expectEqual(Status.found, Default.readString(&sess, "counter", &out));
    try std.testing.expectEqualStrings("2000", out.value);
}
