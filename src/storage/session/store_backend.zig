//! In-memory sharded store backend implementing the GarnetApi contract.
//! Every method requires the caller to hold the striped shard locks covering
//! the keys it touches; the backend never acquires locks itself.

const std = @import("std");
const api_types = @import("../../api/api_types.zig");
const store_mod = @import("../../store.zig");
const util = @import("../../util.zig");
const session_mod = @import("../session/storage_session.zig");

const StorageSession = session_mod.StorageSession;
const Status = api_types.Status;
const ApiError = api_types.ApiError;
const StringOutput = api_types.StringOutput;
const StringUpsert = api_types.StringUpsert;
const ValueType = api_types.ValueType;
const KeyInfo = api_types.KeyInfo;

pub const StoreBackend = struct {
    /// Reads a string value. `out.value` borrows from the store and stays
    /// valid only while the caller holds the key shard lock.
    pub fn readString(sess: *const StorageSession, key: []const u8, out: *StringOutput) Status {
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .string => |s| {
                out.* = .{ .value = s, .expire_at_ms = e.expire_at };
                return .found;
            },
            else => return .wrong_type,
        }
    }

    pub fn exists(sess: *const StorageSession, key: []const u8) bool {
        return sess.db().exists(key, sess.now());
    }

    pub fn valueType(sess: *const StorageSession, key: []const u8) ValueType {
        const e = sess.db().getEntry(key, sess.now()) orelse return .none;
        return valueTypeOf(e.value);
    }

    /// Type and absolute expiry of any live key. Returns .not_found when the
    /// key is absent or already expired at the session timestamp.
    pub fn keyInfo(sess: *const StorageSession, key: []const u8, out: *KeyInfo) Status {
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        out.* = .{ .value_type = valueTypeOf(e.value), .expire_at_ms = e.expire_at };
        return .found;
    }

    /// Insert or replace a string value. Returns .wrong_type when the key
    /// exists with another type, .created for a new key and .updated when an
    /// existing string was replaced. On success the version is bumped.
    pub fn upsertString(sess: *const StorageSession, key: []const u8, input: StringUpsert) ApiError!Status {
        const db = sess.db();
        const existing = db.getEntry(key, sess.now());
        if (existing) |e| {
            switch (e.value) {
                .string => {},
                else => {
                    if (!input.overwrite) return .wrong_type;
                },
            }
        }
        const alloc = sess.store.alloc;
        const copy = try alloc.dupe(u8, input.value);
        var entry = store_mod.Entry{
            .value = .{ .string = copy },
            .expire_at = input.expire_at_ms,
        };
        errdefer entry.deinit(alloc);
        try db.putEntry(key, entry);
        db.bumpVersion(key);
        return if (existing != null) .updated else .created;
    }

    /// Remove a key. Returns true when a live key was removed; the version is
    /// bumped so watchers observe the deletion.
    pub fn delete(sess: *const StorageSession, key: []const u8) bool {
        const db = sess.db();
        if (db.remove(key)) {
            db.bumpVersion(key);
            return true;
        }
        return false;
    }

    /// Atomic integer increment on a string key. Preserves any existing TTL
    /// and bumps the version. Returns .wrong_type for non-string values and
    /// .invalid_value when the stored bytes are not an i64 or the add
    /// overflows.
    pub fn incrementInt(sess: *const StorageSession, key: []const u8, delta: i64, out: *i64) ApiError!Status {
        const db = sess.db();
        const existing = db.getEntry(key, sess.now());
        var current: i64 = 0;
        if (existing) |e| {
            switch (e.value) {
                .string => |s| current = util.parseInt(s) catch return .invalid_value,
                else => return .wrong_type,
            }
        }
        const next = std.math.add(i64, current, delta) catch return .overflow;
        var num_buf: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&num_buf, "{d}", .{next}) catch unreachable;
        const alloc = sess.store.alloc;
        const copy = try alloc.dupe(u8, text);
        var entry = store_mod.Entry{
            .value = .{ .string = copy },
            .expire_at = if (existing) |e| e.expire_at else null,
        };
        errdefer entry.deinit(alloc);
        try db.putEntry(key, entry);
        db.bumpVersion(key);
        out.* = next;
        return if (existing != null) .updated else .created;
    }

    /// Set or clear the absolute expiration timestamp of an existing key.
    /// Timestamps in the past are left to lazy expiration. Returns .not_found
    /// when the key is absent and .updated otherwise.
    pub fn setExpireAt(sess: *const StorageSession, key: []const u8, expire_at_ms: ?i64) Status {
        const db = sess.db();
        const e = db.getEntry(key, sess.now()) orelse return .not_found;
        e.expire_at = expire_at_ms;
        db.bumpVersion(key);
        return .updated;
    }

    /// Current WATCH version of a key (0 when never modified).
    pub fn watchVersion(sess: *const StorageSession, key: []const u8) u64 {
        return sess.db().watchVersion(key, sess.now());
    }
};

fn valueTypeOf(value: store_mod.Value) ValueType {
    return switch (value) {
        .string => .string,
        .list => .list,
        .set => .set,
        .hash => .hash,
        .zset => .zset,
    };
}
