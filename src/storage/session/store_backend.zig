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
const ZSetPage = api_types.ZSetPage;
const ZSetAddOutcome = api_types.ZSetAddOutcome;
const ZSetRemoveOutcome = api_types.ZSetRemoveOutcome;
const ZSetOpKind = api_types.ZSetOpKind;
const ZSetAggregate = api_types.ZSetAggregate;
const ZSetOpResult = api_types.ZSetOpResult;
const ListOutput = api_types.ListOutput;
const ListUpsert = api_types.ListUpsert;
const ListPushOutcome = api_types.ListPushOutcome;
const ListSetStatus = api_types.ListSetStatus;
const ListRemOutcome = api_types.ListRemOutcome;
const ListInsertOutcome = api_types.ListInsertOutcome;
const ListMoveStatus = api_types.ListMoveStatus;
const ListRangeView = api_types.ListRangeView;
const ListPosQuery = api_types.ListPosQuery;
const ListPosOutput = api_types.ListPosOutput;
const SetOutput = api_types.SetOutput;
const SetUpsert = api_types.SetUpsert;
const SetAddOutcome = api_types.SetAddOutcome;
const SetRemoveOutcome = api_types.SetRemoveOutcome;
const SetMoveStatus = api_types.SetMoveStatus;
const SetMembersPage = api_types.SetMembersPage;
const SetOpKind = api_types.SetOpKind;
const SetOpMembers = api_types.SetOpMembers;
const HashEntry = api_types.HashEntry;
const HashOutput = api_types.HashOutput;
const HashUpsert = api_types.HashUpsert;
const HashSetOutcome = api_types.HashSetOutcome;
const HashDeleteOutcome = api_types.HashDeleteOutcome;
const HashPage = api_types.HashPage;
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

    /// Member count of a live sorted set in O(1). Sets out to 0 for missing
    /// keys and wrong types.
    pub fn zsetLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
        out.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .zset => |*z| {
                out.* = z.count();
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Look up one member score without snapshotting. On .found out.* holds
    /// the score or null when the member is absent. On .not_found/.wrong_type
    /// out.* is null.
    pub fn zsetScore(
        sess: *const StorageSession,
        key: []const u8,
        member: []const u8,
        out: *?f64,
    ) Status {
        out.* = null;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .zset => |*z| {
                out.* = z.scores.get(member);
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Read a page of a live sorted set without snapshotting. cursor is the
    /// hash-map slot offset returned by the previous page (0 to start);
    /// entries borrow storage into the caller-provided buf and remain valid
    /// only while the caller holds the key shard lock without mutating the
    /// sorted set. next_cursor is 0 once iteration has reached the end. A
    /// cursor past the current capacity is clamped and yields an empty final
    /// page.
    pub fn zsetEntriesPage(
        sess: *const StorageSession,
        key: []const u8,
        cursor: u64,
        buf: []ZSetEntry,
        out: *ZSetPage,
    ) Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const z = switch (e.value) {
            .zset => |*v| v,
            else => return .wrong_type,
        };
        const capacity: u64 = z.scores.capacity();
        if (buf.len == 0 or z.scores.count() == 0) return .found;
        var it = z.scores.iterator();
        it.index = @intCast(@min(cursor, capacity));
        var n: usize = 0;
        while (n < buf.len) {
            const kv = it.next() orelse break;
            buf[n] = .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* };
            n += 1;
        }
        out.entries = buf[0..n];
        out.next_cursor = if (@as(u64, it.index) >= capacity) 0 else @as(u64, it.index);
        return .found;
    }

    /// Pick one random member/score pair from a live sorted set without
    /// snapshotting. out_entry borrows storage (null only for an empty set)
    /// and stays valid while the key shard lock is held. The caller supplies
    /// fresh seed randomness.
    pub fn zsetRandomEntry(
        sess: *const StorageSession,
        key: []const u8,
        seed: u64,
        out_entry: *?ZSetEntry,
    ) Status {
        out_entry.* = null;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const z = switch (e.value) {
            .zset => |*v| v,
            else => return .wrong_type,
        };
        const n: usize = @intCast(z.scores.count());
        if (n == 0) return .found;
        var state = seed;
        const target_idx: usize = @intCast(nextRandom(&state) % n);
        var it = z.scores.iterator();
        var idx: usize = 0;
        while (it.next()) |kv| : (idx += 1) {
            if (idx == target_idx) {
                out_entry.* = .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* };
                break;
            }
        }
        return .found;
    }

    /// Select up to count distinct random entries from a live sorted set using
    /// reservoir sampling over the live map, writing borrowed pairs into
    /// out_entries and the actual count into out_len. No full snapshot is
    /// allocated or copied; only the caller-provided result buffer is used.
    pub fn zsetRandomDistinct(
        sess: *const StorageSession,
        key: []const u8,
        count: usize,
        seed: u64,
        out_entries: []ZSetEntry,
        out_len: *usize,
    ) Status {
        out_len.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const z = switch (e.value) {
            .zset => |*v| v,
            else => return .wrong_type,
        };
        const n: usize = @intCast(z.scores.count());
        if (n == 0 or count == 0 or out_entries.len == 0) return .found;
        const k = @min(count, @min(n, out_entries.len));
        var state = seed;
        var it = z.scores.iterator();
        var i: usize = 0;
        while (it.next()) |kv| : (i += 1) {
            const entry = ZSetEntry{ .member = kv.key_ptr.*, .score = kv.value_ptr.* };
            if (i < k) {
                out_entries[i] = entry;
            } else {
                const j: usize = @intCast(nextRandom(&state) % (i + 1));
                if (j < k) out_entries[j] = entry;
            }
        }
        out_len.* = k;
        return .found;
    }

    /// Insert or update sorted-set members in place. Existing entries keep
    /// their storage and TTL; only missing member bytes are copied. Entries
    /// are applied in order: added counts newly inserted members and changed
    /// counts insertions plus score changes. When no insertion or score change
    /// occurs the key is left untouched (no version bump) and .unchanged is
    /// returned. A missing key is created without TTL. Allocation failures
    /// happen before mutation so the destination is unchanged on OOM.
    pub fn zsetAddEntries(
        sess: *const StorageSession,
        key: []const u8,
        entries: []const ZSetEntry,
    ) ApiError!ZSetAddOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const existing = db.getEntry(key, sess.now());
        if (existing) |e| {
            const z = switch (e.value) {
                .zset => |*v| v,
                else => return .{ .status = .wrong_type },
            };
            if (entries.len == 0) return .{ .status = .unchanged };
            // Pre-copy unique missing member names and reserve capacity so the
            // commit loop cannot fail.
            var copies = std.StringHashMap([]u8).init(alloc);
            defer {
                var cit = copies.iterator();
                while (cit.next()) |kv| alloc.free(kv.value_ptr.*);
                copies.deinit();
            }
            for (entries) |entry| {
                if (z.scores.contains(entry.member) or copies.contains(entry.member)) continue;
                const cp = try alloc.dupe(u8, entry.member);
                errdefer alloc.free(cp);
                try copies.put(entry.member, cp);
            }
            try z.scores.ensureTotalCapacity(@intCast(z.scores.count() + copies.count()));
            var added: usize = 0;
            var changed: usize = 0;
            for (entries) |entry| {
                if (z.scores.getPtr(entry.member)) |slot| {
                    if (slot.* != entry.score) {
                        slot.* = entry.score;
                        changed += 1;
                    }
                    continue;
                }
                const kv = copies.fetchRemove(entry.member).?;
                const cp = kv.value;
                const gop = z.scores.getOrPutAssumeCapacity(cp);
                std.debug.assert(!gop.found_existing);
                gop.key_ptr.* = cp;
                gop.value_ptr.* = entry.score;
                added += 1;
                changed += 1;
            }
            if (added == 0 and changed == 0) return .{ .status = .unchanged };
            db.bumpVersion(key);
            return .{ .status = .updated, .added = added, .changed = changed };
        }
        if (entries.len == 0) return .{ .status = .unchanged };
        var z = store_mod.ZSet.init(alloc);
        errdefer z.deinit(alloc);
        var added: usize = 0;
        var changed: usize = 0;
        for (entries) |entry| {
            if (z.scores.getPtr(entry.member)) |slot| {
                if (slot.* != entry.score) {
                    slot.* = entry.score;
                    changed += 1;
                }
                continue;
            }
            const cp = try alloc.dupe(u8, entry.member);
            errdefer alloc.free(cp);
            const gop = try z.scores.getOrPut(cp);
            std.debug.assert(!gop.found_existing);
            gop.key_ptr.* = cp;
            gop.value_ptr.* = entry.score;
            added += 1;
            changed += 1;
        }
        try db.putEntry(key, .{ .value = .{ .zset = z }, .expire_at = null });
        db.bumpVersion(key);
        return .{ .status = .created, .added = added, .changed = changed };
    }

    /// Remove members from a sorted set in place. Returns .unchanged without
    /// bumping when none existed, .updated when some remain, and .deleted when
    /// the last member was removed (key removed, version bumped). The TTL is
    /// preserved while entries remain.
    pub fn zsetRemoveMembers(
        sess: *const StorageSession,
        key: []const u8,
        members: []const []const u8,
    ) ZSetRemoveOutcome {
        const db = sess.db();
        const e = db.getEntry(key, sess.now()) orelse return .{ .status = .not_found };
        const z = switch (e.value) {
            .zset => |*v| v,
            else => return .{ .status = .wrong_type },
        };
        const alloc = sess.store.alloc;
        var removed: usize = 0;
        for (members) |member| {
            if (z.scores.fetchRemove(member)) |kv| {
                alloc.free(kv.key);
                removed += 1;
            }
        }
        if (removed == 0) return .{ .status = .unchanged };
        if (z.scores.count() == 0) {
            _ = db.remove(key);
            db.bumpVersion(key);
            return .{ .status = .deleted, .removed = removed };
        }
        db.bumpVersion(key);
        return .{ .status = .updated, .removed = removed };
    }

    /// Pop up to count minimum or maximum entries from a live sorted set into
    /// caller-owned out (released with ZSetOutput.deinit). Entries are ordered
    /// by (score, member): min pops ascending and max pops descending. Popped
    /// member bytes are transferred to out; the remaining sorted set keeps its
    /// TTL and is deleted when empty. Allocation happens before mutation.
    pub fn zsetPopMinMax(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        is_min: bool,
        count: usize,
        out: *ZSetOutput,
    ) ApiError!Status {
        out.* = .{};
        const db = sess.db();
        const e = db.getEntry(key, sess.now()) orelse return .not_found;
        const z = switch (e.value) {
            .zset => |*v| v,
            else => return .wrong_type,
        };
        const n = z.scores.count();
        if (count == 0 or n == 0) return .found;
        const take = @min(count, n);
        const scratch = try alloc.alloc(ZSetEntry, n);
        defer alloc.free(scratch);
        {
            var it = z.scores.iterator();
            var idx: usize = 0;
            while (it.next()) |kv| : (idx += 1) {
                scratch[idx] = .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* };
            }
        }
        std.mem.sort(ZSetEntry, scratch, {}, zsetScoreLess);
        const popped = try alloc.alloc(ZSetEntry, take);
        var filled: usize = 0;
        errdefer {
            for (popped[0..filled]) |p| alloc.free(p.member);
            alloc.free(popped);
        }
        while (filled < take) : (filled += 1) {
            const chosen = if (is_min) scratch[filled] else scratch[n - 1 - filled];
            const kv = z.scores.fetchRemove(chosen.member).?;
            popped[filled] = .{ .member = kv.key, .score = kv.value };
        }
        out.entries = popped;
        if (z.scores.count() == 0) {
            _ = db.remove(key);
        }
        db.bumpVersion(key);
        return .found;
    }

    /// Clone a list into caller-owned memory in list order. Slices are
    /// allocated with alloc and freed by ListOutput.deinit. Returns
    /// .not_found or .wrong_type with out empty. out must be a fresh or
    /// already deinit'ed value: out.* = .{} does not release prior contents.
    /// Replace the contents of key with entries, updating an existing sorted
    /// set in place: entries whose member already exists keep stored member
    /// bytes and get their score updated, stale members are removed, and only
    /// missing member bytes are copied. Empty entries delete any existing key
    /// regardless of type (bumping its version) and return .deleted, or
    /// .not_found when absent. Non-empty results always overwrite any existing
    /// type, clear the TTL, bump the key version, and return .updated when the
    /// key existed or .created when it did not. Allocation failures happen
    /// before mutation so the destination is left unchanged on OOM.
    pub fn zsetReplaceEntries(
        sess: *const StorageSession,
        key: []const u8,
        entries: []const ZSetEntry,
    ) ApiError!Status {
        const db = sess.db();
        if (entries.len == 0) {
            if (db.remove(key)) {
                db.bumpVersion(key);
                return .deleted;
            }
            return .not_found;
        }
        const alloc = sess.store.alloc;
        const existing = db.getEntry(key, sess.now());
        var existing_z: ?*store_mod.ZSet = null;
        if (existing) |e| {
            switch (e.value) {
                .zset => |*z| existing_z = z,
                else => {},
            }
        }
        if (existing_z) |dst| {
            var wanted = std.StringHashMap(f64).init(alloc);
            defer wanted.deinit();
            try wanted.ensureTotalCapacity(@intCast(entries.len));
            for (entries) |entry| {
                const gop = wanted.getOrPutAssumeCapacity(entry.member);
                if (!gop.found_existing) gop.key_ptr.* = entry.member;
                gop.value_ptr.* = entry.score;
            }
            var stale: std.ArrayList([]const u8) = .empty;
            defer stale.deinit(alloc);
            {
                var it = dst.scores.iterator();
                while (it.next()) |kv| {
                    if (!wanted.contains(kv.key_ptr.*)) try stale.append(alloc, kv.key_ptr.*);
                }
            }
            var copies = std.StringHashMap([]u8).init(alloc);
            defer {
                var cit = copies.iterator();
                while (cit.next()) |kv| alloc.free(kv.value_ptr.*);
                copies.deinit();
            }
            {
                var wit = wanted.keyIterator();
                while (wit.next()) |member_ptr| {
                    const member = member_ptr.*;
                    if (dst.scores.contains(member) or copies.contains(member)) continue;
                    const cp = try alloc.dupe(u8, member);
                    errdefer alloc.free(cp);
                    try copies.put(member, cp);
                }
            }
            try dst.scores.ensureTotalCapacity(@intCast(wanted.count()));
            // Update scores of retained members without touching their keys.
            {
                var wit = wanted.iterator();
                while (wit.next()) |kv| {
                    if (dst.scores.getPtr(kv.key_ptr.*)) |slot| slot.* = kv.value_ptr.*;
                }
            }
            for (stale.items) |member| {
                if (dst.scores.fetchRemove(member)) |kv| alloc.free(kv.key);
            }
            var cit = copies.iterator();
            while (cit.next()) |kv| {
                const cp = kv.value_ptr.*;
                const score = wanted.get(kv.key_ptr.*).?;
                const gop = dst.scores.getOrPutAssumeCapacity(cp);
                std.debug.assert(!gop.found_existing);
                gop.key_ptr.* = cp;
                gop.value_ptr.* = score;
            }
            copies.clearRetainingCapacity();
            if (existing) |e| e.expire_at = null;
            db.bumpVersion(key);
            return .updated;
        }
        const existed = existing != null;
        var z = store_mod.ZSet.init(alloc);
        errdefer z.deinit(alloc);
        try z.scores.ensureTotalCapacity(@intCast(entries.len));
        for (entries) |entry| {
            if (z.scores.getPtr(entry.member)) |slot| {
                slot.* = entry.score;
                continue;
            }
            const cp = try alloc.dupe(u8, entry.member);
            errdefer alloc.free(cp);
            const gop = z.scores.getOrPutAssumeCapacity(cp);
            std.debug.assert(!gop.found_existing);
            gop.key_ptr.* = cp;
            gop.value_ptr.* = entry.score;
        }
        try db.putEntry(key, .{ .value = .{ .zset = z }, .expire_at = null });
        db.bumpVersion(key);
        return if (existed) .updated else .created;
    }

    /// Compute a sorted-set operation over live sorted sets without
    /// snapshotting the sources. Result entries borrow member slices from the
    /// participating sorted sets, are allocated with alloc (outer slice only),
    /// sorted by (score, member), and released with ZSetOpResult.deinit.
    /// Missing keys count as empty sorted sets for union/diff and make inter
    /// empty; any key holding a non-zset value yields .wrong_type (checked
    /// across all keys, even when another key is missing). weights must have
    /// one entry per key for union/inter and is ignored for diff. Read-only:
    /// key versions are not bumped.
    pub fn zsetOpEntries(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        keys: []const []const u8,
        kind: ZSetOpKind,
        weights: []const f64,
        agg: ZSetAggregate,
        out: *ZSetOpResult,
    ) ApiError!Status {
        out.* = .{};
        if (keys.len == 0) return .found;
        const zsets = try alloc.alloc(?*store_mod.ZSet, keys.len);
        defer alloc.free(zsets);
        switch (collectZSetPointers(sess, keys, zsets)) {
            .found => {},
            .wrong_type => return .wrong_type,
            else => unreachable,
        }
        switch (kind) {
            .diff => {
                const first = zsets[0] orelse return .found;
                var list: std.ArrayList(ZSetEntry) = .empty;
                errdefer list.deinit(alloc);
                var it = first.scores.iterator();
                outer: while (it.next()) |kv| {
                    const member = kv.key_ptr.*;
                    for (zsets[1..]) |maybe_other| {
                        const other = maybe_other orelse continue;
                        if (other.scores.contains(member)) continue :outer;
                    }
                    try list.append(alloc, .{ .member = member, .score = kv.value_ptr.* });
                }
                const slice = try list.toOwnedSlice(alloc);
                std.mem.sort(ZSetEntry, slice, {}, zsetScoreLess);
                out.entries = slice;
                return .found;
            },
            .inter, .union_ => {
                std.debug.assert(weights.len == keys.len);
                if (kind == .inter) {
                    for (zsets) |maybe_z| {
                        if (maybe_z == null) return .found;
                    }
                    var driver_idx: usize = 0;
                    var driver_count: usize = zsets[0].?.scores.count();
                    for (zsets[1..], 1..) |maybe_z, idx| {
                        const cnt = maybe_z.?.scores.count();
                        if (cnt < driver_count) {
                            driver_count = cnt;
                            driver_idx = idx;
                        }
                    }
                    if (driver_count == 0) return .found;
                    const driver = zsets[driver_idx].?;
                    var list: std.ArrayList(ZSetEntry) = .empty;
                    errdefer list.deinit(alloc);
                    var it = driver.scores.iterator();
                    outer: while (it.next()) |kv| {
                        const member = kv.key_ptr.*;
                        for (zsets, 0..) |maybe_other, j| {
                            if (j == driver_idx) continue;
                            if (!maybe_other.?.scores.contains(member)) continue :outer;
                        }
                        var combined: f64 = 0;
                        for (zsets, 0..) |maybe_src, j| {
                            const raw = maybe_src.?.scores.get(member).?;
                            const weighted = raw * weights[j];
                            if (j == 0) {
                                combined = weighted;
                            } else {
                                combined = zsetCombineAggregate(agg, combined, weighted);
                            }
                        }
                        try list.append(alloc, .{ .member = member, .score = combined });
                    }
                    const slice = try list.toOwnedSlice(alloc);
                    std.mem.sort(ZSetEntry, slice, {}, zsetScoreLess);
                    out.entries = slice;
                    return .found;
                }
                var result = std.StringHashMap(f64).init(alloc);
                defer result.deinit();
                for (zsets, 0..) |maybe_z, idx| {
                    const z = maybe_z orelse continue;
                    var it = z.scores.iterator();
                    while (it.next()) |kv| {
                        const member = kv.key_ptr.*;
                        const weighted = kv.value_ptr.* * weights[idx];
                        const gop = try result.getOrPut(member);
                        if (!gop.found_existing) {
                            gop.key_ptr.* = member;
                            gop.value_ptr.* = weighted;
                        } else {
                            gop.value_ptr.* = zsetCombineAggregate(agg, gop.value_ptr.*, weighted);
                        }
                    }
                }
                var list: std.ArrayList(ZSetEntry) = .empty;
                errdefer list.deinit(alloc);
                var rit = result.iterator();
                while (rit.next()) |kv| {
                    try list.append(alloc, .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* });
                }
                const slice = try list.toOwnedSlice(alloc);
                std.mem.sort(ZSetEntry, slice, {}, zsetScoreLess);
                out.entries = slice;
                return .found;
            },
        }
    }

    /// Count members of the intersection of live sorted sets without
    /// snapshotting. limit == 0 means unlimited; a positive limit stops
    /// counting as soon as it is reached. Any key holding a non-zset value
    /// yields .wrong_type (checked across all keys, even when another key is
    /// missing); otherwise .found with out holding the count and missing keys
    /// counting as empty sorted sets. Read-only: key versions are not bumped.
    pub fn zsetInterCard(
        sess: *const StorageSession,
        keys: []const []const u8,
        limit: usize,
        out: *usize,
    ) ApiError!Status {
        out.* = 0;
        if (keys.len == 0) return .found;
        const alloc = sess.store.alloc;
        const zsets = try alloc.alloc(?*store_mod.ZSet, keys.len);
        defer alloc.free(zsets);
        switch (collectZSetPointers(sess, keys, zsets)) {
            .found => {},
            .wrong_type => return .wrong_type,
            else => unreachable,
        }
        var driver_idx: usize = 0;
        var driver_count: usize = std.math.maxInt(usize);
        for (zsets, 0..) |maybe_z, i| {
            const z = maybe_z orelse return .found;
            const cnt = z.scores.count();
            if (cnt < driver_count) {
                driver_count = cnt;
                driver_idx = i;
            }
        }
        if (driver_count == 0) return .found;
        const driver = zsets[driver_idx].?;
        var count: usize = 0;
        var it = driver.scores.iterator();
        while (it.next()) |kv| {
            const member = kv.key_ptr.*;
            var in_all = true;
            for (zsets, 0..) |maybe_other, j| {
                if (j == driver_idx) continue;
                if (!maybe_other.?.scores.contains(member)) {
                    in_all = false;
                    break;
                }
            }
            if (in_all) {
                count += 1;
                if (limit != 0 and count >= limit) break;
            }
        }
        out.* = count;
        return .found;
    }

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

    /// List length without cloning the list. out is zeroed for missing keys
    /// and wrong types.
    pub fn listLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
        out.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .list => |*l| {
                out.* = l.items.len;
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Borrow one list element by signed index without cloning the list. On
    /// .found out.* is null when index is out of range, otherwise it borrows
    /// storage and stays valid only while the caller holds the key shard lock
    /// without mutating the list.
    pub fn listIndex(sess: *const StorageSession, key: []const u8, index: i64, out: *?[]const u8) Status {
        out.* = null;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .list => |*l| {
                const idx = resolveListIndex(index, l.items.len) orelse return .found;
                out.* = l.items[idx];
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Borrow a slice of a live list by signed [start, stop] indices without
    /// cloning. On .found out.items borrows storage and remains valid only
    /// while the caller holds the key shard lock without mutating the list.
    /// Out-of-range ranges yield an empty view.
    pub fn listRange(
        sess: *const StorageSession,
        key: []const u8,
        start: i64,
        stop: i64,
        out: *ListRangeView,
    ) Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .list => |*l| {
                const r = util.normalizeRange(start, stop, l.items.len);
                if (!r.empty) out.items = l.items[r.start .. r.stop + 1];
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Scan a live list in place for LPOS semantics, collecting matching
    /// indices into out.indices (allocated with alloc; caller releases with
    /// ListPosOutput.deinit). No element snapshot is taken.
    pub fn listPos(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        target: []const u8,
        query: ListPosQuery,
        out: *ListPosOutput,
    ) ApiError!Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const list = switch (e.value) {
            .list => |*l| l,
            else => return .wrong_type,
        };
        const n = list.items.len;
        const forward = query.rank > 0;
        const want: u64 = if (query.rank > 0)
            @intCast(query.rank)
        else
            @intCast(-@as(i128, query.rank));
        var results: std.ArrayList(usize) = .empty;
        errdefer results.deinit(alloc);
        var matched: u64 = 0;
        var scanned: usize = 0;
        var step: usize = if (forward) 0 else n;
        while (if (forward) step < n else step > 0) {
            if (query.maxlen != 0 and scanned >= query.maxlen) break;
            const idx = if (forward) step else step - 1;
            if (std.mem.eql(u8, list.items[idx], target)) {
                matched += 1;
                if (matched >= want) {
                    try results.append(alloc, idx);
                    if (query.count) |cn| {
                        if (cn != 0 and results.items.len >= cn) break;
                    } else break;
                }
            }
            scanned += 1;
            if (forward) step += 1 else step -= 1;
        }
        out.indices = try results.toOwnedSlice(alloc);
        return .found;
    }

    /// Push items onto a list in place. LPUSH order is preserved (each item
    /// is prepended in argument order); existing entries are shifted once.
    /// An existing list keeps its TTL and is bumped only when items is
    /// non-empty. only_existing mirrors LPUSHX/RPUSHX (missing keys stay
    /// missing). A new list is created without TTL and bumped once.
    pub fn listPush(
        sess: *const StorageSession,
        key: []const u8,
        items: []const []const u8,
        left: bool,
        only_existing: bool,
    ) ApiError!ListPushOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        if (db.getEntry(key, sess.now())) |e| {
            switch (e.value) {
                .list => |*l| {
                    if (items.len == 0) return .{ .status = .unchanged, .len = l.items.len };
                    try pushListItems(alloc, l, items, left);
                    db.bumpVersion(key);
                    return .{ .status = .updated, .len = l.items.len };
                },
                else => return .{ .status = .wrong_type },
            }
        }
        if (items.len == 0) {
            return .{ .status = if (only_existing) .missing else .unchanged };
        }
        if (only_existing) return .{ .status = .missing };
        var list: std.ArrayList([]u8) = .empty;
        errdefer freeListValue(alloc, &list);
        try pushListItems(alloc, &list, items, left);
        try db.putEntry(key, .{ .value = .{ .list = list }, .expire_at = null });
        db.bumpVersion(key);
        return .{ .status = .created, .len = list.items.len };
    }

    /// Pop one element (count == null) or up to count elements from a list in
    /// place, copying the popped elements into caller-owned out (ListOutput).
    /// Elements are returned in pop order. count == 0 leaves the list
    /// untouched and reports .found with no items. Keys emptied by the pop are
    /// deleted and bumped; otherwise TTL is preserved and the version bumped.
    pub fn listPop(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        left: bool,
        count: ?usize,
        out: *ListOutput,
    ) ApiError!Status {
        out.* = .{};
        const db = sess.db();
        const e = db.getEntry(key, sess.now()) orelse return .not_found;
        const list = switch (e.value) {
            .list => |*l| l,
            else => return .wrong_type,
        };
        const expire = e.expire_at;
        if (count) |requested| {
            if (requested == 0 or list.items.len == 0) {
                out.* = .{ .items = &.{}, .expire_at_ms = expire };
                return .found;
            }
            const take = @min(requested, list.items.len);
            const items = try alloc.alloc([]const u8, take);
            var filled: usize = 0;
            errdefer {
                for (items[0..filled]) |item| alloc.free(item);
                alloc.free(items);
            }
            for (0..take) |i| {
                const src_idx: usize = if (left) i else list.items.len - 1 - i;
                items[filled] = try alloc.dupe(u8, list.items[src_idx]);
                filled += 1;
            }
            if (left) {
                for (list.items[0..take]) |item| alloc.free(item);
                const keep = list.items.len - take;
                std.mem.copyForwards([]u8, list.items[0..keep], list.items[take..]);
                list.items.len = keep;
            } else {
                for (list.items[list.items.len - take ..]) |item| alloc.free(item);
                list.items.len -= take;
            }
            if (list.items.len == 0) {
                _ = db.remove(key);
                db.bumpVersion(key);
                out.* = .{ .items = items, .expire_at_ms = null };
            } else {
                db.bumpVersion(key);
                out.* = .{ .items = items, .expire_at_ms = expire };
            }
            return .found;
        }
        if (list.items.len == 0) {
            out.* = .{ .items = &.{}, .expire_at_ms = expire };
            return .found;
        }
        const src_idx: usize = if (left) 0 else list.items.len - 1;
        const copy = try alloc.dupe(u8, list.items[src_idx]);
        errdefer alloc.free(copy);
        const single = try alloc.alloc([]const u8, 1);
        errdefer alloc.free(single);
        single[0] = copy;
        const removed = list.orderedRemove(src_idx);
        alloc.free(removed);
        if (list.items.len == 0) {
            _ = db.remove(key);
            db.bumpVersion(key);
            out.* = .{ .items = single, .expire_at_ms = null };
        } else {
            db.bumpVersion(key);
            out.* = .{ .items = single, .expire_at_ms = expire };
        }
        return .found;
    }

    /// Replace one list element by signed index in place, preserving TTL.
    /// Allocation happens before the old value is released. Matching Redis
    /// LSET, a successful write bumps the key version even when the value is
    /// unchanged.
    pub fn listSet(
        sess: *const StorageSession,
        key: []const u8,
        index: i64,
        value: []const u8,
    ) ApiError!ListSetStatus {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const e = db.getEntry(key, sess.now()) orelse return .not_found;
        const list = switch (e.value) {
            .list => |*l| l,
            else => return .wrong_type,
        };
        const idx = resolveListIndex(index, list.items.len) orelse return .out_of_range;
        const copy = try alloc.dupe(u8, value);
        alloc.free(list.items[idx]);
        list.items[idx] = copy;
        db.bumpVersion(key);
        return .updated;
    }

    /// Remove elements equal to target in place. count > 0 removes from head,
    /// count < 0 from tail, count == 0 removes all. The key version is bumped
    /// only when at least one element was removed; an emptied list deletes
    /// the key. TTL is preserved while elements remain.
    pub fn listRem(
        sess: *const StorageSession,
        key: []const u8,
        target: []const u8,
        count: i64,
    ) ListRemOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const e = db.getEntry(key, sess.now()) orelse return .{ .status = .not_found };
        const list = switch (e.value) {
            .list => |*l| l,
            else => return .{ .status = .wrong_type },
        };
        const n = list.items.len;
        var removed: usize = 0;

        if (count > 0) {
            const limit: usize = @intCast(count);
            var write: usize = 0;
            for (list.items, 0..) |item, read| {
                if (removed < limit and std.mem.eql(u8, item, target)) {
                    alloc.free(item);
                    removed += 1;
                } else {
                    if (write != read) list.items[write] = item;
                    write += 1;
                }
            }
            list.items.len = write;
        } else if (count == 0) {
            var write: usize = 0;
            for (list.items) |item| {
                if (std.mem.eql(u8, item, target)) {
                    alloc.free(item);
                    removed += 1;
                } else {
                    list.items[write] = item;
                    write += 1;
                }
            }
            list.items.len = write;
        } else {
            const limit: u64 = @intCast(-@as(i128, count));
            var cut: usize = n;
            var seen: u64 = 0;
            var i: usize = n;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, list.items[i], target)) {
                    seen += 1;
                    cut = i;
                    if (seen >= limit) break;
                }
            }
            var write: usize = 0;
            for (list.items, 0..) |item, read| {
                if (read >= cut and std.mem.eql(u8, item, target)) {
                    alloc.free(item);
                    removed += 1;
                } else {
                    if (write != read) list.items[write] = item;
                    write += 1;
                }
            }
            list.items.len = write;
        }

        if (removed == 0) return .{ .status = .unchanged, .removed = 0 };
        if (list.items.len == 0) {
            _ = db.remove(key);
            db.bumpVersion(key);
        } else {
            db.bumpVersion(key);
        }
        return .{ .status = .updated, .removed = removed };
    }

    /// Trim a list to [start, stop] in place, preserving TTL. Returns .not_found
    /// for a missing key, .wrong_type for another type, .deleted when the range
    /// is empty (key removed and version bumped), and .updated otherwise
    /// (version bumped, matching Redis LTRIM even when the whole list is kept).
    pub fn listTrim(sess: *const StorageSession, key: []const u8, start: i64, stop: i64) Status {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const e = db.getEntry(key, sess.now()) orelse return .not_found;
        const list = switch (e.value) {
            .list => |*l| l,
            else => return .wrong_type,
        };
        const len = list.items.len;
        const r = util.normalizeRange(start, stop, len);
        if (r.empty) {
            _ = db.remove(key);
            db.bumpVersion(key);
            return .deleted;
        }
        if (r.start == 0 and r.stop + 1 == len) {
            db.bumpVersion(key);
            return .updated;
        }
        for (list.items[0..r.start]) |item| alloc.free(item);
        for (list.items[r.stop + 1 ..]) |item| alloc.free(item);
        const keep = r.stop - r.start + 1;
        if (r.start != 0) {
            std.mem.copyForwards([]u8, list.items[0..keep], list.items[r.start .. r.stop + 1]);
        }
        list.items.len = keep;
        db.bumpVersion(key);
        return .updated;
    }

    /// Insert value before/after the first pivot in place, preserving TTL.
    /// Allocates before mutating so a failed allocation leaves the list intact.
    pub fn listInsert(
        sess: *const StorageSession,
        key: []const u8,
        before: bool,
        pivot: []const u8,
        value: []const u8,
    ) ApiError!ListInsertOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const e = db.getEntry(key, sess.now()) orelse return .{ .status = .not_found };
        const list = switch (e.value) {
            .list => |*l| l,
            else => return .{ .status = .wrong_type },
        };
        var found: ?usize = null;
        for (list.items, 0..) |item, i| {
            if (std.mem.eql(u8, item, pivot)) {
                found = i;
                break;
            }
        }
        const at = found orelse return .{ .status = .pivot_not_found, .len = list.items.len };
        const copy = try alloc.dupe(u8, value);
        errdefer alloc.free(copy);
        try list.ensureTotalCapacity(alloc, list.items.len + 1);
        list.insertAssumeCapacity(if (before) at else at + 1, copy);
        db.bumpVersion(key);
        return .{ .status = .inserted, .len = list.items.len };
    }

    /// Atomically move one element between lists in place. Validates both
    /// types before mutating; allocates response/destination copies before
    /// changing either key. On .moved or .no_op out_item holds an owned copy
    /// allocated with alloc that the caller must free. Source TTL is preserved
    /// while elements remain; an emptied source is deleted. The destination
    /// keeps its TTL when present and is created without TTL when missing.
    pub fn listMove(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        src: []const u8,
        dst: []const u8,
        from_left: bool,
        to_left: bool,
        out_item: *?[]u8,
    ) ApiError!ListMoveStatus {
        out_item.* = null;
        const db = sess.db();
        const now = sess.now();
        const same_key = std.mem.eql(u8, src, dst);

        // Purge expired entries and validate source/destination types before
        // taking any pointer that a later map mutation could invalidate.
        _ = db.getEntry(dst, now);
        const src_seen = db.getEntry(src, now) orelse return .not_found;
        switch (src_seen.value) {
            .list => |*l| if (l.items.len == 0) return .not_found,
            else => return .wrong_type,
        }
        _ = db.getEntry(dst, now);

        if (same_key) {
            const se = db.getEntry(src, now) orelse return .not_found;
            const list = switch (se.value) {
                .list => |*l| l,
                else => return .wrong_type,
            };
            if (list.items.len == 0) return .not_found;
            const src_idx: usize = if (from_left) 0 else list.items.len - 1;
            const copy = try alloc.dupe(u8, list.items[src_idx]);
            if (from_left == to_left or list.items.len == 1) {
                out_item.* = copy;
                return .no_op;
            }
            const moved = if (from_left) list.orderedRemove(0) else list.pop().?;
            if (to_left) {
                list.insertAssumeCapacity(0, moved);
            } else {
                list.appendAssumeCapacity(moved);
            }
            db.bumpVersion(src);
            out_item.* = copy;
            return .moved;
        }

        const dst_existed = if (db.getEntry(dst, now)) |de| blk: {
            switch (de.value) {
                .list => {},
                else => return .wrong_type,
            }
            break :blk true;
        } else false;

        const se2 = db.getEntry(src, now) orelse return .not_found;
        const src_list = switch (se2.value) {
            .list => |*l| l,
            else => return .wrong_type,
        };
        if (src_list.items.len == 0) return .not_found;
        const src_idx: usize = if (from_left) 0 else src_list.items.len - 1;
        const copy = try alloc.dupe(u8, src_list.items[src_idx]);
        errdefer alloc.free(copy);

        if (dst_existed) {
            const de = db.getEntry(dst, now) orelse return .not_found;
            const dst_list = switch (de.value) {
                .list => |*l| l,
                else => return .wrong_type,
            };
            try dst_list.ensureTotalCapacity(alloc, dst_list.items.len + 1);
            const moved = if (from_left) src_list.orderedRemove(0) else src_list.pop().?;
            if (to_left) {
                dst_list.insertAssumeCapacity(0, moved);
            } else {
                dst_list.appendAssumeCapacity(moved);
            }
            db.bumpVersion(dst);
            if (src_list.items.len == 0) {
                _ = db.remove(src);
            }
            db.bumpVersion(src);
            out_item.* = copy;
            return .moved;
        }

        // Destination missing: create it with its own copy before touching the
        // source so allocation failure leaves both keys intact. putEntry may
        // rehash the shard, so the source is looked up again afterwards.
        var new_list: std.ArrayList([]u8) = .empty;
        var committed = false;
        errdefer if (!committed) freeListValue(alloc, &new_list);
        try new_list.ensureTotalCapacity(alloc, 1);
        const item_copy = try alloc.dupe(u8, src_list.items[src_idx]);
        new_list.appendAssumeCapacity(item_copy);
        try db.putEntry(dst, .{ .value = .{ .list = new_list }, .expire_at = null });
        committed = true;

        const se3 = db.getEntry(src, now) orelse {
            _ = db.remove(dst);
            return .not_found;
        };
        const src_list3 = switch (se3.value) {
            .list => |*l| l,
            else => {
                _ = db.remove(dst);
                return .wrong_type;
            },
        };
        if (src_list3.items.len == 0) {
            _ = db.remove(dst);
            return .not_found;
        }
        const removed = if (from_left) src_list3.orderedRemove(0) else src_list3.pop().?;
        alloc.free(removed);
        if (src_list3.items.len == 0) {
            _ = db.remove(src);
        }
        db.bumpVersion(src);
        db.bumpVersion(dst);
        out_item.* = copy;
        return .moved;
    }

    /// Length of a live set in O(1). out is zeroed for missing keys and wrong
    /// types.
    pub fn setLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
        out.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .set => |*s| {
                out.* = @intCast(s.count());
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// O(1) membership check without snapshotting the set. out is false for
    /// missing keys and wrong types.
    pub fn setIsMember(sess: *const StorageSession, key: []const u8, member: []const u8, out: *bool) Status {
        out.* = false;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        switch (e.value) {
            .set => |*s| {
                out.* = s.contains(member);
                return .found;
            },
            else => return .wrong_type,
        }
    }

    /// Read a page of members from a live set without snapshotting. cursor is
    /// the hash-map slot offset returned by the previous page (0 to start);
    /// members borrow storage into the caller-provided buf and remain valid
    /// only while the caller holds the key shard lock without mutating the
    /// set. next_cursor is 0 once iteration has reached the end. A cursor past
    /// the current capacity is clamped and yields an empty final page.
    pub fn setMembersPage(
        sess: *const StorageSession,
        key: []const u8,
        cursor: u64,
        buf: [][]const u8,
        out: *SetMembersPage,
    ) Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const set = switch (e.value) {
            .set => |*s| s,
            else => return .wrong_type,
        };
        const capacity: u64 = set.capacity();
        if (buf.len == 0 or set.count() == 0) return .found;
        var it = set.iterator();
        it.index = @intCast(@min(cursor, capacity));
        var n: usize = 0;
        while (n < buf.len) {
            const kv = it.next() orelse break;
            buf[n] = kv.key_ptr.*;
            n += 1;
        }
        out.members = buf[0..n];
        out.next_cursor = if (@as(u64, it.index) >= capacity) 0 else @as(u64, it.index);
        return .found;
    }

    /// Pick one random member from a live set without snapshotting. out_member
    /// borrows storage (null only for an empty set) and stays valid while the
    /// key shard lock is held. The caller supplies fresh seed randomness.
    pub fn setRandomMember(
        sess: *const StorageSession,
        key: []const u8,
        seed: u64,
        out_member: *?[]const u8,
    ) Status {
        out_member.* = null;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const set = switch (e.value) {
            .set => |*s| s,
            else => return .wrong_type,
        };
        const n: usize = @intCast(set.count());
        if (n == 0) return .found;
        var state = seed;
        const target_idx: usize = @intCast(nextRandom(&state) % n);
        var it = set.iterator();
        var idx: usize = 0;
        while (it.next()) |kv| : (idx += 1) {
            if (idx == target_idx) {
                out_member.* = kv.key_ptr.*;
                break;
            }
        }
        return .found;
    }

    /// Select up to count distinct random members from a live set using
    /// reservoir sampling over the live map, writing borrowed member slices
    /// into out_members and the actual count into out_len. No full snapshot is
    /// allocated or copied; only the caller-provided result buffer is used.
    pub fn setRandomDistinct(
        sess: *const StorageSession,
        key: []const u8,
        count: usize,
        seed: u64,
        out_members: [][]const u8,
        out_len: *usize,
    ) Status {
        out_len.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const set = switch (e.value) {
            .set => |*s| s,
            else => return .wrong_type,
        };
        const n: usize = @intCast(set.count());
        if (n == 0 or count == 0 or out_members.len == 0) return .found;
        const k = @min(count, @min(n, out_members.len));
        var state = seed;
        var it = set.iterator();
        var i: usize = 0;
        while (it.next()) |kv| : (i += 1) {
            const member = kv.key_ptr.*;
            if (i < k) {
                out_members[i] = member;
            } else {
                const j: usize = @intCast(nextRandom(&state) % (i + 1));
                if (j < k) out_members[j] = member;
            }
        }
        out_len.* = k;
        return .found;
    }

    /// Add members to a set in place. All member copies and map capacity are
    /// reserved before the set is mutated so allocation failure leaves the set
    /// unchanged. Existing members are ignored; the version is bumped only
    /// when at least one member was added, and TTL is preserved.
    pub fn setAdd(
        sess: *const StorageSession,
        key: []const u8,
        members: []const []const u8,
    ) ApiError!SetAddOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        if (db.getEntry(key, sess.now())) |e| {
            switch (e.value) {
                .set => |*s| {
                    if (members.len == 0) return .{ .status = .unchanged };
                    var additions = std.StringHashMap(void).init(alloc);
                    defer additions.deinit();
                    for (members) |member| {
                        if (s.contains(member)) continue;
                        const gop = try additions.getOrPut(member);
                        if (!gop.found_existing) gop.key_ptr.* = member;
                    }
                    const add_count = additions.count();
                    if (add_count == 0) return .{ .status = .unchanged };
                    const copies = try alloc.alloc([]u8, add_count);
                    var filled: usize = 0;
                    errdefer {
                        for (copies[0..filled]) |copy| alloc.free(copy);
                        alloc.free(copies);
                    }
                    var it = additions.keyIterator();
                    while (it.next()) |k| {
                        copies[filled] = try alloc.dupe(u8, k.*);
                        filled += 1;
                    }
                    const needed: usize = @as(usize, s.count()) + @as(usize, add_count);
                    try s.ensureTotalCapacity(@intCast(needed));
                    for (copies) |copy| {
                        const gop = s.getOrPutAssumeCapacity(copy);
                        if (gop.found_existing) {
                            alloc.free(copy);
                        } else {
                            gop.key_ptr.* = copy;
                            gop.value_ptr.* = {};
                        }
                    }
                    alloc.free(copies);
                    db.bumpVersion(key);
                    return .{ .status = .updated, .added = @intCast(add_count) };
                },
                else => return .{ .status = .wrong_type },
            }
        }
        if (members.len == 0) return .{ .status = .unchanged };
        var set = std.StringHashMap(void).init(alloc);
        var committed = false;
        errdefer if (!committed) {
            var it = set.iterator();
            while (it.next()) |kv| alloc.free(kv.key_ptr.*);
            set.deinit();
        };
        var added_count: usize = 0;
        for (members) |member| {
            if (try store_mod.setAdd(alloc, &set, member)) added_count += 1;
        }
        try db.putEntry(key, .{ .value = .{ .set = set }, .expire_at = null });
        committed = true;
        db.bumpVersion(key);
        return .{ .status = .created, .added = added_count };
    }

    /// Remove members from a set in place. The key version is bumped only
    /// when at least one member was removed; removing the last member deletes
    /// the key. TTL is preserved while members remain.
    pub fn setRemove(
        sess: *const StorageSession,
        key: []const u8,
        members: []const []const u8,
    ) SetRemoveOutcome {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const e = db.getEntry(key, sess.now()) orelse return .{ .status = .not_found };
        const set = switch (e.value) {
            .set => |*s| s,
            else => return .{ .status = .wrong_type },
        };
        var removed: usize = 0;
        for (members) |member| {
            if (set.fetchRemove(member)) |kv| {
                alloc.free(kv.key);
                removed += 1;
            }
        }
        if (removed == 0) return .{ .status = .unchanged, .removed = 0 };
        if (set.count() == 0) {
            _ = db.remove(key);
            db.bumpVersion(key);
            return .{ .status = .deleted, .removed = removed };
        }
        db.bumpVersion(key);
        return .{ .status = .updated, .removed = removed };
    }

    /// Atomically move a member between sets. Validates types before mutating
    /// and reserves destination storage first so OOM leaves the source intact.
    /// Same-key moves report .no_op without bumping. A missing destination is
    /// created without TTL; an existing destination keeps its TTL.
    pub fn setMove(
        sess: *const StorageSession,
        src: []const u8,
        dst: []const u8,
        member: []const u8,
    ) ApiError!SetMoveStatus {
        const db = sess.db();
        const alloc = sess.store.alloc;
        const now = sess.now();
        const same_key = std.mem.eql(u8, src, dst);

        {
            const se = db.getEntry(src, now) orelse return .absent;
            const set = switch (se.value) {
                .set => |*s| s,
                else => return .wrong_type,
            };
            if (!set.contains(member)) return .absent;
        }
        if (same_key) return .no_op;

        const dst_present = db.getEntry(dst, now) != null;
        const se = db.getEntry(src, now) orelse return .absent;
        const src_set = switch (se.value) {
            .set => |*s| s,
            else => return .wrong_type,
        };
        if (!src_set.contains(member)) return .absent;

        if (dst_present) {
            const de = db.getEntry(dst, now) orelse return .absent;
            const dst_set = switch (de.value) {
                .set => |*s| s,
                else => return .wrong_type,
            };
            var added = false;
            if (!dst_set.contains(member)) {
                added = try store_mod.setAdd(alloc, dst_set, member);
            }
            if (src_set.fetchRemove(member)) |kv| alloc.free(kv.key);
            if (added) db.bumpVersion(dst);
            if (src_set.count() == 0) {
                _ = db.remove(src);
            }
            db.bumpVersion(src);
            return .moved;
        }

        var new_set = std.StringHashMap(void).init(alloc);
        var committed = false;
        errdefer if (!committed) {
            var it = new_set.iterator();
            while (it.next()) |kv| alloc.free(kv.key_ptr.*);
            new_set.deinit();
        };
        _ = try store_mod.setAdd(alloc, &new_set, member);
        try db.putEntry(dst, .{ .value = .{ .set = new_set }, .expire_at = null });
        committed = true;

        const se2 = db.getEntry(src, now) orelse {
            _ = db.remove(dst);
            return .absent;
        };
        const src_set2 = switch (se2.value) {
            .set => |*s| s,
            else => {
                _ = db.remove(dst);
                return .wrong_type;
            },
        };
        if (src_set2.fetchRemove(member)) |kv| {
            alloc.free(kv.key);
        } else {
            _ = db.remove(dst);
            return .absent;
        }
        if (src_set2.count() == 0) {
            _ = db.remove(src);
        }
        db.bumpVersion(src);
        db.bumpVersion(dst);
        return .moved;
    }

    /// Randomly pop one member (count == null) or up to count members from a
    /// set in place, copying them into caller-owned out (SetOutput). The seed
    /// drives a deterministic PRNG; callers pass fresh randomness. count == 0
    /// leaves the set untouched. Bumps the version and preserves TTL unless the
    /// pop deletes the key.
    pub fn setPopRandom(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        key: []const u8,
        count: ?usize,
        seed: u64,
        out: *SetOutput,
    ) ApiError!Status {
        out.* = .{};
        const db = sess.db();
        const e = db.getEntry(key, sess.now()) orelse return .not_found;
        const set = switch (e.value) {
            .set => |*s| s,
            else => return .wrong_type,
        };
        const expire = e.expire_at;
        const n: usize = @intCast(set.count());
        if (count) |requested| {
            if (requested == 0 or n == 0) {
                out.* = .{ .members = &.{}, .expire_at_ms = expire };
                return .found;
            }
            const borrowed = try alloc.alloc([]const u8, n);
            defer alloc.free(borrowed);
            var it = set.iterator();
            var i: usize = 0;
            while (it.next()) |kv| {
                borrowed[i] = kv.key_ptr.*;
                i += 1;
            }
            shuffleBorrowed(borrowed, seed);
            const take = @min(requested, n);
            const chosen = borrowed[0..take];
            const members = try alloc.alloc([]const u8, take);
            var filled: usize = 0;
            errdefer {
                for (members[0..filled]) |m| alloc.free(m);
                alloc.free(members);
            }
            for (chosen) |m| {
                members[filled] = try alloc.dupe(u8, m);
                filled += 1;
            }
            if (take == n) {
                _ = db.remove(key);
                db.bumpVersion(key);
                out.* = .{ .members = members, .expire_at_ms = null };
                return .found;
            }
            for (chosen) |m| {
                if (set.fetchRemove(m)) |kv| alloc.free(kv.key);
            }
            db.bumpVersion(key);
            out.* = .{ .members = members, .expire_at_ms = expire };
            return .found;
        }
        if (n == 0) {
            out.* = .{ .members = &.{}, .expire_at_ms = expire };
            return .found;
        }
        var state = seed;
        const target_idx: usize = @intCast(nextRandom(&state) % n);
        var it = set.iterator();
        var idx: usize = 0;
        var picked: ?[]const u8 = null;
        while (it.next()) |kv| {
            if (idx == target_idx) {
                picked = kv.key_ptr.*;
                break;
            }
            idx += 1;
        }
        const member = picked orelse return .not_found;
        const copy = try alloc.dupe(u8, member);
        errdefer alloc.free(copy);
        const single = try alloc.alloc([]const u8, 1);
        errdefer alloc.free(single);
        single[0] = copy;
        if (set.fetchRemove(member)) |kv| alloc.free(kv.key);
        if (set.count() == 0) {
            _ = db.remove(key);
            db.bumpVersion(key);
            out.* = .{ .members = single, .expire_at_ms = null };
        } else {
            db.bumpVersion(key);
            out.* = .{ .members = single, .expire_at_ms = expire };
        }
        return .found;
    }

    /// Compute the members of a set operation over live sets without
    /// snapshotting the sources. Result member slices borrow the participating
    /// sets; the outer slice is allocated with alloc and released with
    /// SetOpMembers.deinit. Missing keys count as empty sets; any key holding a
    /// non-set value yields .wrong_type (even when another key is missing).
    /// Success returns .found, including for empty results. Read-only: key
    /// versions are not bumped.
    pub fn setOpMembers(
        sess: *const StorageSession,
        alloc: std.mem.Allocator,
        keys: []const []const u8,
        op: SetOpKind,
        out: *SetOpMembers,
    ) ApiError!Status {
        out.* = .{};
        if (keys.len == 0) return .found;
        const sets = try alloc.alloc(?*std.StringHashMap(void), keys.len);
        defer alloc.free(sets);
        switch (collectSetPointers(sess, keys, sets)) {
            .found => {},
            .wrong_type => return .wrong_type,
            else => unreachable,
        }

        var result: std.ArrayList([]const u8) = .empty;
        errdefer result.deinit(alloc);
        switch (op) {
            .union_ => {
                var seen = std.StringHashMap(void).init(alloc);
                defer seen.deinit();
                for (sets) |maybe_set| {
                    const set = maybe_set orelse continue;
                    var it = set.iterator();
                    while (it.next()) |kv| {
                        const member = kv.key_ptr.*;
                        const gop = try seen.getOrPut(member);
                        if (!gop.found_existing) {
                            gop.key_ptr.* = member;
                            try result.append(alloc, member);
                        }
                    }
                }
            },
            .inter => {
                var all_present = true;
                for (sets) |maybe_set| {
                    if (maybe_set == null) {
                        all_present = false;
                        break;
                    }
                }
                if (all_present) {
                    var driver_idx: usize = 0;
                    var driver_count: usize = @intCast(sets[0].?.count());
                    for (sets[1..], 1..) |maybe_set, i| {
                        const n: usize = @intCast(maybe_set.?.count());
                        if (n < driver_count) {
                            driver_count = n;
                            driver_idx = i;
                        }
                    }
                    if (driver_count != 0) {
                        const driver = sets[driver_idx].?;
                        var it = driver.iterator();
                        while (it.next()) |kv| {
                            const member = kv.key_ptr.*;
                            var in_all = true;
                            for (sets, 0..) |maybe_other, j| {
                                if (j == driver_idx) continue;
                                if (!maybe_other.?.contains(member)) {
                                    in_all = false;
                                    break;
                                }
                            }
                            if (in_all) try result.append(alloc, member);
                        }
                    }
                }
            },
            .diff => {
                if (sets[0]) |first| {
                    var it = first.iterator();
                    while (it.next()) |kv| {
                        const member = kv.key_ptr.*;
                        var found_elsewhere = false;
                        for (sets[1..]) |maybe_other| {
                            const other = maybe_other orelse continue;
                            if (other.contains(member)) {
                                found_elsewhere = true;
                                break;
                            }
                        }
                        if (!found_elsewhere) try result.append(alloc, member);
                    }
                }
            },
        }
        if (result.items.len == 0) {
            result.deinit(alloc);
            return .found;
        }
        out.members = try result.toOwnedSlice(alloc);
        return .found;
    }

    /// Count members of the intersection of live sets without snapshotting.
    /// limit == 0 means unlimited; a positive limit stops counting as soon as
    /// it is reached. Any key holding a non-set value yields .wrong_type
    /// (checked across all keys, even when another key is missing); otherwise
    /// .found with out holding the count and missing keys counting as empty
    /// sets. Read-only: key versions are not bumped.
    pub fn setInterCard(
        sess: *const StorageSession,
        keys: []const []const u8,
        limit: usize,
        out: *usize,
    ) ApiError!Status {
        out.* = 0;
        if (keys.len == 0) return .found;
        const alloc = sess.store.alloc;
        const sets = try alloc.alloc(?*std.StringHashMap(void), keys.len);
        defer alloc.free(sets);
        switch (collectSetPointers(sess, keys, sets)) {
            .found => {},
            .wrong_type => return .wrong_type,
            else => unreachable,
        }
        var driver_idx: usize = 0;
        var driver_count: usize = std.math.maxInt(usize);
        for (sets, 0..) |maybe_set, i| {
            const set = maybe_set orelse return .found;
            const n: usize = @intCast(set.count());
            if (n < driver_count) {
                driver_count = n;
                driver_idx = i;
            }
        }
        if (driver_count == 0) return .found;
        const driver = sets[driver_idx].?;
        var count: usize = 0;
        var it = driver.iterator();
        while (it.next()) |kv| {
            const member = kv.key_ptr.*;
            var in_all = true;
            for (sets, 0..) |maybe_other, j| {
                if (j == driver_idx) continue;
                if (!maybe_other.?.contains(member)) {
                    in_all = false;
                    break;
                }
            }
            if (in_all) {
                count += 1;
                if (limit != 0 and count >= limit) break;
            }
        }
        out.* = count;
        return .found;
    }

    /// Replace the contents of key with members, updating an existing set in
    /// place: desired members already present are kept (stored bytes reused),
    /// stale members are removed, and only missing members are copied. Member
    /// bytes are copied with the store allocator. Empty members delete any
    /// existing key regardless of type (bumping its version) and return
    /// .deleted, or .not_found when absent. Non-empty results always overwrite
    /// any existing type, clear the TTL, bump the key version, and return
    /// .updated when the key existed or .created when it did not. Allocation
    /// failures happen before mutation so the destination is left unchanged on
    /// OOM.
    pub fn setReplaceMembers(
        sess: *const StorageSession,
        key: []const u8,
        members: []const []const u8,
    ) ApiError!Status {
        const db = sess.db();
        if (members.len == 0) {
            if (db.remove(key)) {
                db.bumpVersion(key);
                return .deleted;
            }
            return .not_found;
        }
        const alloc = sess.store.alloc;
        const existing = db.getEntry(key, sess.now());
        var existing_set: ?*std.StringHashMap(void) = null;
        if (existing) |e| {
            switch (e.value) {
                .set => |*s| existing_set = s,
                else => {},
            }
        }
        if (existing_set) |dst| {
            var wanted = std.StringHashMap(void).init(alloc);
            defer wanted.deinit();
            try wanted.ensureTotalCapacity(@intCast(members.len));
            for (members) |member| {
                const gop = wanted.getOrPutAssumeCapacity(member);
                if (!gop.found_existing) gop.key_ptr.* = member;
            }
            var stale: std.ArrayList([]const u8) = .empty;
            defer stale.deinit(alloc);
            {
                var it = dst.iterator();
                while (it.next()) |kv| {
                    if (!wanted.contains(kv.key_ptr.*)) try stale.append(alloc, kv.key_ptr.*);
                }
            }
            var copies: std.ArrayList([]u8) = .empty;
            var committed = false;
            defer {
                if (!committed) {
                    for (copies.items) |copy| alloc.free(copy);
                }
                copies.deinit(alloc);
            }
            {
                var wit = wanted.keyIterator();
                while (wit.next()) |member_ptr| {
                    if (dst.contains(member_ptr.*)) continue;
                    const copy = try alloc.dupe(u8, member_ptr.*);
                    errdefer alloc.free(copy);
                    try copies.append(alloc, copy);
                }
            }
            // Reserve capacity so the mutation below cannot fail.
            try dst.ensureTotalCapacity(@intCast(wanted.count()));
            for (stale.items) |member| {
                if (dst.fetchRemove(member)) |kv| alloc.free(kv.key);
            }
            for (copies.items) |copy| {
                const gop = dst.getOrPutAssumeCapacity(copy);
                if (gop.found_existing) {
                    alloc.free(copy);
                } else {
                    gop.key_ptr.* = copy;
                    gop.value_ptr.* = {};
                }
            }
            committed = true;
            if (existing) |e| e.expire_at = null;
            db.bumpVersion(key);
            return .updated;
        }
        const existed = existing != null;
        var set = std.StringHashMap(void).init(alloc);
        errdefer {
            var it = set.iterator();
            while (it.next()) |e| alloc.free(e.key_ptr.*);
            set.deinit();
        }
        try set.ensureTotalCapacity(@intCast(members.len));
        for (members) |member| _ = try store_mod.setAdd(alloc, &set, member);
        try db.putEntry(key, .{ .value = .{ .set = set }, .expire_at = null });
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

    /// Read a page of a live hash without snapshotting. cursor is the
    /// hash-map slot offset returned by the previous page (0 to start);
    /// field/value pairs borrow storage into the caller-provided buf and
    /// remain valid only while the caller holds the key shard lock without
    /// mutating the hash. next_cursor is 0 once iteration has reached the
    /// end. A cursor past the current capacity is clamped and yields an empty
    /// final page.
    pub fn hashEntriesPage(
        sess: *const StorageSession,
        key: []const u8,
        cursor: u64,
        buf: []HashEntry,
        out: *HashPage,
    ) Status {
        out.* = .{};
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const h = switch (e.value) {
            .hash => |*map| map,
            else => return .wrong_type,
        };
        const capacity: u64 = h.capacity();
        if (buf.len == 0 or h.count() == 0) return .found;
        var it = h.iterator();
        it.index = @intCast(@min(cursor, capacity));
        var n: usize = 0;
        while (n < buf.len) {
            const kv = it.next() orelse break;
            buf[n] = .{ .field = kv.key_ptr.*, .value = kv.value_ptr.* };
            n += 1;
        }
        out.entries = buf[0..n];
        out.next_cursor = if (@as(u64, it.index) >= capacity) 0 else @as(u64, it.index);
        return .found;
    }

    /// Pick one random field/value pair from a live hash without
    /// snapshotting. out_entry borrows storage (null only for an empty hash)
    /// and stays valid while the key shard lock is held. The caller supplies
    /// fresh seed randomness.
    pub fn hashRandomEntry(
        sess: *const StorageSession,
        key: []const u8,
        seed: u64,
        out_entry: *?HashEntry,
    ) Status {
        out_entry.* = null;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const h = switch (e.value) {
            .hash => |*map| map,
            else => return .wrong_type,
        };
        const n: usize = @intCast(h.count());
        if (n == 0) return .found;
        var state = seed;
        const target_idx: usize = @intCast(nextRandom(&state) % n);
        var it = h.iterator();
        var idx: usize = 0;
        while (it.next()) |kv| : (idx += 1) {
            if (idx == target_idx) {
                out_entry.* = .{ .field = kv.key_ptr.*, .value = kv.value_ptr.* };
                break;
            }
        }
        return .found;
    }

    /// Select up to count distinct random fields from a live hash using
    /// reservoir sampling over the live map, writing borrowed pairs into
    /// out_entries and the actual count into out_len. No full snapshot is
    /// allocated or copied; only the caller-provided result buffer is used.
    pub fn hashRandomDistinct(
        sess: *const StorageSession,
        key: []const u8,
        count: usize,
        seed: u64,
        out_entries: []HashEntry,
        out_len: *usize,
    ) Status {
        out_len.* = 0;
        const e = sess.db().getEntry(key, sess.now()) orelse return .not_found;
        const h = switch (e.value) {
            .hash => |*map| map,
            else => return .wrong_type,
        };
        const n: usize = @intCast(h.count());
        if (n == 0 or count == 0 or out_entries.len == 0) return .found;
        const k = @min(count, @min(n, out_entries.len));
        var state = seed;
        var it = h.iterator();
        var i: usize = 0;
        while (it.next()) |kv| : (i += 1) {
            const entry = HashEntry{ .field = kv.key_ptr.*, .value = kv.value_ptr.* };
            if (i < k) {
                out_entries[i] = entry;
            } else {
                const j: usize = @intCast(nextRandom(&state) % (i + 1));
                if (j < k) out_entries[j] = entry;
            }
        }
        out_len.* = k;
        return .found;
    }

    /// Insert or update hash fields in place. Untouched entries stay where
    /// they are and an existing hash keeps its TTL. Any write carrying at least
    /// one field bumps the key version, matching Redis (HSET signals key
    /// modification even when the stored values are identical); an empty write
    /// changes nothing. A missing key is created with no TTL (bumping the
    /// version) when entries is non-empty.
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
                    if (entries.len == 0) return .{ .status = .unchanged };
                    db.bumpVersion(key);
                    return .{
                        .status = .updated,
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
};

/// Apply field updates directly to an owned hash map. Each update allocates
/// its replacement before freeing the previous value so a failed allocation
/// never leaves a dangling slot. Returns the number of new fields.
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
    }
    return result;
}

/// Resolve a Redis-style signed list index against len using wide arithmetic
/// so negative extremes never overflow.
fn resolveListIndex(index: i64, len: usize) ?usize {
    const n: i128 = @intCast(len);
    const i: i128 = index;
    const resolved: i128 = if (i < 0) n + i else i;
    if (resolved < 0 or resolved >= n) return null;
    return @intCast(resolved);
}

fn freeListValue(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| alloc.free(item);
    list.deinit(alloc);
}

/// Copy and insert items without leaving partial state on allocation failure:
/// every element copy and the final capacity are reserved before the list is
/// touched, then the commit uses infallible insertion.
fn pushListItems(
    alloc: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    items: []const []const u8,
    left: bool,
) ApiError!void {
    if (items.len == 0) return;
    const copies = try alloc.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (copies[0..filled]) |copy| alloc.free(copy);
        alloc.free(copies);
    }
    for (items) |item| {
        copies[filled] = try alloc.dupe(u8, item);
        filled += 1;
    }
    const new_len = std.math.add(usize, list.items.len, items.len) catch return error.OutOfMemory;
    try list.ensureTotalCapacity(alloc, new_len);
    if (left) {
        // LPUSH a b c produces c b a: reverse the batch so a single
        // insert-slice at index 0 yields the same order as sequential pushes.
        var i: usize = 0;
        var j: usize = copies.len - 1;
        while (i < j) {
            const tmp = copies[i];
            copies[i] = copies[j];
            copies[j] = tmp;
            i += 1;
            j -= 1;
        }
        list.insertSliceAssumeCapacity(0, copies);
    } else {
        list.appendSliceAssumeCapacity(copies);
    }
    alloc.free(copies);
}

fn zsetScoreLess(_: void, a: ZSetEntry, b: ZSetEntry) bool {
    if (a.score < b.score) return true;
    if (a.score > b.score) return false;
    return std.mem.order(u8, a.member, b.member) == .lt;
}

fn zsetCombineAggregate(agg: ZSetAggregate, acc: f64, weighted: f64) f64 {
    return switch (agg) {
        .sum => acc + weighted,
        .min => @min(acc, weighted),
        .max => @max(acc, weighted),
    };
}

/// Resolve the sorted sets backing keys in two phases. The first pass calls
/// getEntry for every key, validating types and performing any lazy expiration
/// deletion; the second pass records pointers knowing no shard entry can be
/// purged while later keys are visited. Returns .wrong_type when any key holds
/// a non-zset value (even if an earlier key was missing); missing keys leave
/// null slots.
fn collectZSetPointers(
    sess: *const StorageSession,
    keys: []const []const u8,
    out_zsets: []?*store_mod.ZSet,
) Status {
    for (keys) |key| {
        const e = sess.db().getEntry(key, sess.now()) orelse continue;
        switch (e.value) {
            .zset => {},
            else => return .wrong_type,
        }
    }
    for (keys, 0..) |key, i| {
        const e = sess.db().getEntry(key, sess.now()) orelse {
            out_zsets[i] = null;
            continue;
        };
        out_zsets[i] = switch (e.value) {
            .zset => |*z| z,
            else => unreachable,
        };
    }
    return .found;
}

/// Resolve the sets backing keys in two phases. The first pass calls getEntry
/// for every key, validating types and performing any lazy expiration deletion;
/// the second pass records pointers knowing no shard entry can be purged while
/// later keys are visited. Returns .wrong_type when any key holds a non-set
/// value (even if an earlier key was missing); missing keys leave null slots.
fn collectSetPointers(
    sess: *const StorageSession,
    keys: []const []const u8,
    out_sets: []?*std.StringHashMap(void),
) Status {
    for (keys) |key| {
        const e = sess.db().getEntry(key, sess.now()) orelse continue;
        switch (e.value) {
            .set => {},
            else => return .wrong_type,
        }
    }
    for (keys, 0..) |key, i| {
        const e = sess.db().getEntry(key, sess.now()) orelse {
            out_sets[i] = null;
            continue;
        };
        out_sets[i] = switch (e.value) {
            .set => |*s| s,
            else => unreachable,
        };
    }
    return .found;
}

/// Deterministic SplitMix64 step used for SPOP selection. The caller seeds it
/// from the server's Io random source; distribution quality only needs to be
/// uniform for member selection, not cryptographic.
fn nextRandom(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn shuffleBorrowed(items: [][]const u8, seed: u64) void {
    if (items.len < 2) return;
    var state = seed;
    var i: usize = items.len - 1;
    while (i > 0) : (i -= 1) {
        const j: usize = @intCast(nextRandom(&state) % (i + 1));
        const tmp = items[i];
        items[i] = items[j];
        items[j] = tmp;
    }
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
