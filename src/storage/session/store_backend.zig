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
const KeysOutput = api_types.KeysOutput;
const ZSetEntry = api_types.ZSetEntry;
const ZSetOutput = api_types.ZSetOutput;
const ZSetUpsert = api_types.ZSetUpsert;
const ListOutput = api_types.ListOutput;
const ListUpsert = api_types.ListUpsert;
const SetOutput = api_types.SetOutput;
const SetUpsert = api_types.SetUpsert;
const HashEntry = api_types.HashEntry;
const HashOutput = api_types.HashOutput;
const HashUpsert = api_types.HashUpsert;
const HashSetOutcome = api_types.HashSetOutcome;
const HashDeleteOutcome = api_types.HashDeleteOutcome;
const DbStats = api_types.DbStats;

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
        var size: usize = 64;
        switch (e.value) {
            .string => |s| size += s.len,
            .list => |*l| for (l.items) |item| {
                size += item.len + 16;
            },
            .set => |*m| size += m.count() * 32,
            .hash => |*m| {
                var it = m.iterator();
                while (it.next()) |kv| size += kv.key_ptr.len + kv.value_ptr.len + 32;
            },
            .zset => |*z| size += z.count() * 48,
        }
        out.* = .{ .value_type = valueTypeOf(e.value), .expire_at_ms = e.expire_at, .memory_bytes = size };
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

    /// Enumerate live keys matching a glob pattern and optional value type
    /// name, sorted lexicographically. Returned key slices borrow store memory
    /// and remain valid while the caller holds the shard locks covering all
    /// shards; out.keys is allocated with alloc and owned by the caller.
    pub fn listKeys(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        pattern: []const u8,
        type_filter: ?[]const u8,
        out: *KeysOutput,
    ) ApiError!void {
        const db = sess.db();
        const now = sess.now();
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(alloc);
        for (db.shards) |*shard| {
            var it = shard.entries.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.isExpired(now)) continue;
                if (pattern.len != 1 or pattern[0] != '*') {
                    if (!util.globMatch(pattern, e.key_ptr.*)) continue;
                }
                if (type_filter) |tf| {
                    if (!std.ascii.eqlIgnoreCase(e.value_ptr.value.typeName(), tf)) continue;
                }
                try list.append(alloc, e.key_ptr.*);
            }
        }
        const owned = try list.toOwnedSlice(alloc);
        std.mem.sort([]const u8, owned, {}, lessKey);
        out.* = .{ .keys = owned };
    }

    /// Count live (non-expired) keys in the session database.
    pub fn liveCount(sess: *const StorageSession) usize {
        return sess.db().liveCount(sess.now());
    }

    /// Number of logical databases configured on the backing store.
    pub fn dbCount(sess: *const StorageSession) usize {
        return sess.dbCount();
    }

    /// Remove every key in the session database. The caller must hold the
    /// all-shards lock for FLUSHDB.
    pub fn flushDb(sess: *const StorageSession) void {
        _ = sess.db().clear();
    }

    /// Remove every key in every logical database. The caller must hold the
    /// all-shards lock for FLUSHALL.
    pub fn flushAll(sess: *const StorageSession) void {
        _ = sess.store.flushAll();
    }

    /// Live key and expiring-key counts for one database, used by INFO
    /// keyspace. Returns .not_found when db_index is out of range.
    pub fn dbStats(sess: *const StorageSession, db_index: u16, out: *DbStats) Status {
        if (db_index >= sess.dbCount()) return .not_found;
        const st = sess.dbAt(db_index).liveStats(sess.now());
        out.* = .{ .keys = st.keys, .expires = st.expires };
        return .found;
    }

    /// Rename src to dst. Returns .not_found when src is absent,
    /// .already_exists for nx when src == dst or dst is present, and
    /// .created/.updated otherwise. Versions are bumped only when an entry
    /// actually moves; renaming onto itself is a no-op.
    pub fn renameKey(
        sess: *const StorageSession,
        src: []const u8,
        dst: []const u8,
        nx: bool,
    ) ApiError!Status {
        const db = sess.db();
        const now = sess.now();
        _ = db.getEntry(src, now) orelse return .not_found;
        if (std.mem.eql(u8, src, dst)) {
            return if (nx) .already_exists else .updated;
        }
        const dst_exists = db.getEntry(dst, now) != null;
        if (dst_exists and nx) return .already_exists;
        var moved = db.takeEntry(src).?;
        errdefer moved.deinit(sess.store.alloc);
        try db.putEntry(dst, moved);
        db.bumpVersion(src);
        db.bumpVersion(dst);
        return if (dst_exists) .updated else .created;
    }

    /// Copy src in src_sess to dst in dst_sess. Deep-copies compound values
    /// and preserves the source TTL; only the destination version is bumped.
    /// Returns .not_found when src is absent, .already_exists when dst is
    /// present and replace is false, and .created/.updated otherwise.
    pub fn copyKey(
        src_sess: *const StorageSession,
        dst_sess: *const StorageSession,
        src: []const u8,
        dst: []const u8,
        replace: bool,
    ) ApiError!Status {
        const src_db = src_sess.db();
        const dst_db = dst_sess.db();
        const alloc = src_sess.store.alloc;
        const src_entry = src_db.getEntry(src, src_sess.now()) orelse return .not_found;
        const expire_at = src_entry.expire_at;
        // Clone before touching the destination database: a destination
        // lookup may lazily purge an expired entry and rehash the shard,
        // invalidating src_entry.
        var cloned = try src_entry.value.clone(alloc);
        errdefer cloned.deinit(alloc);
        const dst_exists = dst_db.getEntry(dst, dst_sess.now()) != null;
        if (dst_exists and !replace) {
            cloned.deinit(alloc);
            return .already_exists;
        }
        try dst_db.putEntry(dst, .{ .value = cloned, .expire_at = expire_at });
        dst_db.bumpVersion(dst);
        return if (dst_exists) .updated else .created;
    }

    /// Move key from src_sess to dst_sess. Returns .not_found when absent in
    /// source, .already_exists when present in destination, and .created after
    /// moving the entry and bumping both versions.
    pub fn moveKey(
        src_sess: *const StorageSession,
        dst_sess: *const StorageSession,
        key: []const u8,
    ) ApiError!Status {
        const src_db = src_sess.db();
        const dst_db = dst_sess.db();
        _ = src_db.getEntry(key, src_sess.now()) orelse return .not_found;
        if (dst_db.getEntry(key, dst_sess.now()) != null) return .already_exists;
        var moved = src_db.takeEntry(key).?;
        errdefer moved.deinit(src_sess.store.alloc);
        try dst_db.putEntry(key, moved);
        src_db.bumpVersion(key);
        dst_db.bumpVersion(key);
        return .created;
    }

    /// Clone a sorted set into caller-owned memory, sorted by member for
    /// deterministic iteration. Slices are allocated with alloc and freed by
    /// ZSetOutput.deinit. Returns .not_found or .wrong_type with out empty.
    /// out must be a fresh or already deinit'ed value: out.* = .{} does not
    /// release any prior contents.
    pub fn readZSet(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        out: *ZSetOutput,
    ) ApiError!Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .zset => |*z| {
                const count = z.scores.count();
                if (count == 0) {
                    out.* = .{ .entries = &.{}, .expire_at_ms = e.expire_at };
                    return .found;
                }
                const entries = try alloc.alloc(ZSetEntry, count);
                var filled: usize = 0;
                errdefer {
                    for (entries[0..filled]) |entry| alloc.free(entry.member);
                    alloc.free(entries);
                }
                var it = z.scores.iterator();
                while (it.next()) |kv| {
                    const member = try alloc.dupe(u8, kv.key_ptr.*);
                    entries[filled] = .{ .member = member, .score = kv.value_ptr.* };
                    filled += 1;
                }
                std.mem.sort(ZSetEntry, entries, {}, zsetEntryLess);
                out.* = .{ .entries = entries, .expire_at_ms = e.expire_at };
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Replace a sorted set value. Empty entries delete any existing key
    /// regardless of its type (bumping its version) and return .deleted, or
    /// .not_found if absent; overwrite is ignored in that case.
    /// Otherwise an existing non-zset key yields .wrong_type unless overwrite
    /// is true; member bytes are copied and the key version is bumped.
    pub fn upsertZSet(sess: *const StorageSession, key: []const u8, input: ZSetUpsert) ApiError!Status {
        const db = sess.db();
        if (input.entries.len == 0) {
            if (db.remove(key)) {
                db.bumpVersion(key);
                return .deleted;
            }
            return .not_found;
        }
        const existing = db.getEntry(key, sess.now());
        if (existing) |e| {
            switch (e.value) {
                .zset => {},
                else => {
                    if (!input.overwrite) return .wrong_type;
                },
            }
        }
        const existed = existing != null;
        const alloc = sess.store.alloc;
        var z = store_mod.ZSet.init(alloc);
        errdefer z.deinit(alloc);
        for (input.entries) |entry| {
            _ = try z.set(alloc, entry.member, entry.score);
        }
        try db.putEntry(key, .{ .value = .{ .zset = z }, .expire_at = input.expire_at_ms });
        db.bumpVersion(key);
        return if (existed) .updated else .created;
    }

    /// Clone a list into caller-owned memory in list order. Slices are
    /// allocated with alloc and freed by ListOutput.deinit. Returns
    /// .not_found or .wrong_type with out empty. out must be a fresh or
    /// already deinit'ed value: out.* = .{} does not release prior contents.
    pub fn readList(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        out: *ListOutput,
    ) ApiError!Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .list => |*l| {
                const count = l.items.len;
                if (count == 0) {
                    out.* = .{ .items = &.{}, .expire_at_ms = e.expire_at };
                    return .found;
                }
                const items = try alloc.alloc([]const u8, count);
                var filled: usize = 0;
                errdefer {
                    for (items[0..filled]) |item| alloc.free(item);
                    alloc.free(items);
                }
                for (l.items) |src| {
                    items[filled] = try alloc.dupe(u8, src);
                    filled += 1;
                }
                out.* = .{ .items = items, .expire_at_ms = e.expire_at };
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Replace a list value. Empty items delete any existing key regardless
    /// of its type (bumping its version) and return .deleted, or .not_found
    /// if absent; overwrite is ignored in that case. Otherwise an existing
    /// non-list key yields .wrong_type unless overwrite is true; item bytes
    /// are copied and the key version is bumped.
    pub fn upsertList(sess: *const StorageSession, key: []const u8, input: ListUpsert) ApiError!Status {
        const db = sess.db();
        if (input.items.len == 0) {
            if (db.remove(key)) {
                db.bumpVersion(key);
                return .deleted;
            }
            return .not_found;
        }
        const existing = db.getEntry(key, sess.now());
        if (existing) |e| {
            switch (e.value) {
                .list => {},
                else => {
                    if (!input.overwrite) return .wrong_type;
                },
            }
        }
        const existed = existing != null;
        const alloc = sess.store.alloc;
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |item| alloc.free(item);
            list.deinit(alloc);
        }
        for (input.items) |item| {
            const copy = try alloc.dupe(u8, item);
            errdefer alloc.free(copy);
            try list.append(alloc, copy);
        }
        try db.putEntry(key, .{ .value = .{ .list = list }, .expire_at = input.expire_at_ms });
        db.bumpVersion(key);
        return if (existed) .updated else .created;
    }

    /// Clone a set into caller-owned memory, sorted by member for
    /// deterministic iteration. Slices are allocated with alloc and freed by
    /// SetOutput.deinit. Returns .not_found or .wrong_type with out empty.
    /// out must be a fresh or already deinit'ed value: out.* = .{} does not
    /// release any prior contents.
    pub fn readSet(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        out: *SetOutput,
    ) ApiError!Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .set => |*s| {
                const count = s.count();
                if (count == 0) {
                    out.* = .{ .members = &.{}, .expire_at_ms = e.expire_at };
                    return .found;
                }
                const members = try alloc.alloc([]const u8, count);
                var filled: usize = 0;
                errdefer {
                    for (members[0..filled]) |member| alloc.free(member);
                    alloc.free(members);
                }
                var it = s.iterator();
                while (it.next()) |kv| {
                    members[filled] = try alloc.dupe(u8, kv.key_ptr.*);
                    filled += 1;
                }
                std.mem.sort([]const u8, members, {}, lessKey);
                out.* = .{ .members = members, .expire_at_ms = e.expire_at };
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Replace a set value. Empty members delete any existing key regardless
    /// of its type (bumping its version) and return .deleted, or .not_found
    /// if absent; overwrite is ignored in that case. Otherwise an existing
    /// non-set key yields .wrong_type unless overwrite is true; member bytes
    /// are copied and the key version is bumped.
    pub fn upsertSet(sess: *const StorageSession, key: []const u8, input: SetUpsert) ApiError!Status {
        const db = sess.db();
        if (input.members.len == 0) {
            if (db.remove(key)) {
                db.bumpVersion(key);
                return .deleted;
            }
            return .not_found;
        }
        const existing = db.getEntry(key, sess.now());
        if (existing) |e| {
            switch (e.value) {
                .set => {},
                else => {
                    if (!input.overwrite) return .wrong_type;
                },
            }
        }
        const existed = existing != null;
        const alloc = sess.store.alloc;
        var set = std.StringHashMap(void).init(alloc);
        errdefer {
            var it = set.iterator();
            while (it.next()) |e| alloc.free(e.key_ptr.*);
            set.deinit();
        }
        for (input.members) |member| _ = try store_mod.setAdd(alloc, &set, member);
        try db.putEntry(key, .{ .value = .{ .set = set }, .expire_at = input.expire_at_ms });
        db.bumpVersion(key);
        return if (existed) .updated else .created;
    }

    /// Clone a hash into caller-owned memory, sorted by field for deterministic
    /// iteration. Slices are allocated with alloc and freed by
    /// HashOutput.deinit. Returns .not_found or .wrong_type with out empty.
    /// out must be a fresh or already deinit'ed value: out.* = .{} does not
    /// release prior contents.
    pub fn readHash(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        out: *HashOutput,
    ) ApiError!Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .hash => |*h| {
                const count = h.count();
                if (count == 0) {
                    out.* = .{ .entries = &.{}, .expire_at_ms = e.expire_at };
                    return .found;
                }
                const entries = try alloc.alloc(HashEntry, count);
                var filled: usize = 0;
                errdefer {
                    for (entries[0..filled]) |entry| {
                        alloc.free(entry.field);
                        alloc.free(entry.value);
                    }
                    alloc.free(entries);
                }
                var it = h.iterator();
                while (it.next()) |kv| {
                    const field = try alloc.dupe(u8, kv.key_ptr.*);
                    errdefer alloc.free(field);
                    const value = try alloc.dupe(u8, kv.value_ptr.*);
                    entries[filled] = .{ .field = field, .value = value };
                    filled += 1;
                }
                std.mem.sort(HashEntry, entries, {}, hashEntryLess);
                out.* = .{ .entries = entries, .expire_at_ms = e.expire_at };
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Replace a hash value. Empty entries delete any existing key regardless
    /// of its type (bumping its version) and return .deleted, or .not_found if
    /// absent; overwrite is ignored in that case. Otherwise an existing
    /// non-hash key yields .wrong_type unless overwrite is true; field/value
    /// bytes are copied and the key version is bumped.
    pub fn upsertHash(sess: *const StorageSession, key: []const u8, input: HashUpsert) ApiError!Status {
        const db = sess.db();
        if (input.entries.len == 0) {
            if (db.remove(key)) {
                db.bumpVersion(key);
                return .deleted;
            }
            return .not_found;
        }
        const existing = db.getEntry(key, sess.now());
        if (existing) |e| {
            switch (e.value) {
                .hash => {},
                else => {
                    if (!input.overwrite) return .wrong_type;
                },
            }
        }
        const existed = existing != null;
        const alloc = sess.store.alloc;
        var hash = std.StringHashMap([]u8).init(alloc);
        errdefer {
            var it = hash.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                alloc.free(e.value_ptr.*);
            }
            hash.deinit();
        }
        for (input.entries) |entry| {
            _ = try store_mod.hashSet(alloc, &hash, entry.field, entry.value);
        }
        try db.putEntry(key, .{ .value = .{ .hash = hash }, .expire_at = input.expire_at_ms });
        db.bumpVersion(key);
        return if (existed) .updated else .created;
    }

    /// Look up a single hash field without cloning the hash. On .found
    /// out.* points at the stored value or null when the field is absent.
    /// The slice stays valid only while the caller holds the key shard lock
    /// and does not mutate the hash.
    pub fn hashField(
        sess: *const StorageSession,
        key: []const u8,
        field: []const u8,
        out: *?[]const u8,
    ) Status {
        out.* = null;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .hash => |*h| {
                out.* = h.get(field);
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Field count of a live hash. Sets out to 0 for missing keys and wrong
    /// types.
    pub fn hashLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
        out.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .hash => |*h| {
                out.* = h.count();
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Insert or update hash fields in place. Only changed fields are copied;
    /// untouched entries stay where they are. An existing hash keeps its TTL
    /// and its key version is bumped only when a stored value actually
    /// changed. A missing key is created with no TTL (bumping the version)
    /// when entries is non-empty.
    pub fn hashSetFields(
        sess: *const StorageSession,
        key: []const u8,
        entries: []const HashEntry,
    ) ApiError!HashSetOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        if (db.getEntry(key, sess.now())) |e| {
            switch (e.value) {
                .hash => |*h| {
                    const applied = try hashApplyFields(alloc, h, entries);
                    if (applied.changed) db.bumpVersion(key);
                    return .{
                        .status = if (applied.changed) .updated else .unchanged,
                        .added = applied.added,
                    };
                },
                else => return .{ .status = .wrong_type },
            }
        }
        if (entries.len == 0) return .{ .status = .unchanged };
        var hash = std.StringHashMap([]u8).init(alloc);
        errdefer {
            var it = hash.iterator();
            while (it.next()) |kv| {
                alloc.free(kv.key_ptr.*);
                alloc.free(kv.value_ptr.*);
            }
            hash.deinit();
        }
        const applied = try hashApplyFields(alloc, &hash, entries);
        try db.putEntry(key, .{ .value = .{ .hash = hash }, .expire_at = null });
        db.bumpVersion(key);
        return .{ .status = .created, .added = applied.added };
    }

    /// Remove fields from a hash in place, freeing their storage. Returns
    /// .not_found for a missing key, .wrong_type for another type, .unchanged
    /// when no field matched, .updated when some fields remain, and .deleted
    /// when the last field was removed (the key is removed and its version
    /// bumped).
    pub fn hashDeleteFields(
        sess: *const StorageSession,
        key: []const u8,
        fields: []const []const u8,
    ) HashDeleteOutcome {
        const db = sess.db();
        const e = db.getEntry(key, sess.now()) orelse return .{ .status = .not_found };
        const h = switch (e.value) {
            .hash => |*map| map,
            else => return .{ .status = .wrong_type },
        };
        const alloc = sess.store.alloc;
        var removed: usize = 0;
        for (fields) |field| {
            if (h.fetchRemove(field)) |kv| {
                alloc.free(kv.key);
                alloc.free(kv.value);
                removed += 1;
            }
        }
        if (removed == 0) return .{ .status = .unchanged };
        if (h.count() == 0) {
            _ = db.remove(key);
            db.bumpVersion(key);
            return .{ .status = .deleted, .removed = removed };
        }
        db.bumpVersion(key);
        return .{ .status = .updated, .removed = removed };
    }
};

const HashApplyResult = struct {
    added: usize = 0,
    changed: bool = false,
};

/// Apply field updates directly to an owned hash map. Each update allocates
/// its replacement before freeing the previous value so a failed allocation
/// never leaves a dangling slot. Returns the number of new fields and whether
/// any stored value changed.
fn hashApplyFields(
    alloc: std.mem.Allocator,
    h: *std.StringHashMap([]u8),
    entries: []const HashEntry,
) ApiError!HashApplyResult {
    var result: HashApplyResult = .{};
    for (entries) |entry| {
        if (h.getPtr(entry.field)) |slot| {
            if (std.mem.eql(u8, slot.*, entry.value)) continue;
            const copy = try alloc.dupe(u8, entry.value);
            alloc.free(slot.*);
            slot.* = copy;
            result.changed = true;
            continue;
        }
        const key_copy = try alloc.dupe(u8, entry.field);
        errdefer alloc.free(key_copy);
        const value_copy = try alloc.dupe(u8, entry.value);
        errdefer alloc.free(value_copy);
        const gop = try h.getOrPut(key_copy);
        std.debug.assert(!gop.found_existing);
        gop.key_ptr.* = key_copy;
        gop.value_ptr.* = value_copy;
        result.added += 1;
        result.changed = true;
    }
    return result;
}

fn lessKey(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn zsetEntryLess(_: void, a: ZSetEntry, b: ZSetEntry) bool {
    return std.mem.order(u8, a.member, b.member) == .lt;
}

fn hashEntryLess(_: void, a: HashEntry, b: HashEntry) bool {
    return std.mem.order(u8, a.field, b.field) == .lt;
}

fn valueTypeOf(value: store_mod.Value) ValueType {
    return switch (value) {
        .string => .string,
        .list => .list,
        .set => .set,
        .hash => .hash,
        .zset => .zset,
    };
}
