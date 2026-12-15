//! In-memory key/value store. Each database mirrors a Redis database: a hash
//! map of keys to typed values with optional millisecond expiration, plus a
//! per-key version map used by WATCH/EXEC optimistic transactions.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const default_databases: usize = 16;

/// Sorted set stored as member -> score; ordering is computed on demand so the
/// representation stays compact and updates are O(1) average.
pub const ZSet = struct {
    scores: std.StringHashMap(f64),

    pub fn init(alloc: Allocator) ZSet {
        return .{ .scores = std.StringHashMap(f64).init(alloc) };
    }

    pub fn deinit(self: *ZSet, alloc: Allocator) void {
        var it = self.scores.iterator();
        while (it.next()) |e| alloc.free(e.key_ptr.*);
        self.scores.deinit();
        self.* = undefined;
    }

    /// Insert or update a member. Returns true when the member is new.
    pub fn set(self: *ZSet, alloc: Allocator, member: []const u8, score: f64) !bool {
        const gop = try self.scores.getOrPut(member);
        if (!gop.found_existing) {
            gop.key_ptr.* = try alloc.dupe(u8, member);
            gop.value_ptr.* = score;
            return true;
        }
        gop.value_ptr.* = score;
        return false;
    }

    pub fn remove(self: *ZSet, alloc: Allocator, member: []const u8) bool {
        if (self.scores.fetchRemove(member)) |kv| {
            alloc.free(kv.key);
            return true;
        }
        return false;
    }

    pub fn count(self: *const ZSet) usize {
        return self.scores.count();
    }
};

pub const Value = union(enum) {
    string: []u8,
    list: std.ArrayList([]u8),
    set: std.StringHashMap(void),
    hash: std.StringHashMap([]u8),
    zset: ZSet,

    pub fn deinit(self: *Value, alloc: Allocator) void {
        switch (self.*) {
            .string => |s| alloc.free(s),
            .list => |*l| {
                for (l.items) |item| alloc.free(item);
                l.deinit(alloc);
            },
            .set => |*m| {
                var it = m.iterator();
                while (it.next()) |e| alloc.free(e.key_ptr.*);
                m.deinit();
            },
            .hash => |*m| {
                var it = m.iterator();
                while (it.next()) |e| {
                    alloc.free(e.key_ptr.*);
                    alloc.free(e.value_ptr.*);
                }
                m.deinit();
            },
            .zset => |*z| z.deinit(alloc),
        }
        self.* = undefined;
    }

    pub fn typeName(self: *const Value) []const u8 {
        return switch (self.*) {
            .string => "string",
            .list => "list",
            .set => "set",
            .hash => "hash",
            .zset => "zset",
        };
    }

    /// Deep-copy a value; used by COPY and AOF replay helpers.
    pub fn clone(self: *const Value, alloc: Allocator) !Value {
        switch (self.*) {
            .string => |s| return .{ .string = try alloc.dupe(u8, s) },
            .list => |*l| {
                var out: std.ArrayList([]u8) = .empty;
                errdefer {
                    for (out.items) |item| alloc.free(item);
                    out.deinit(alloc);
                }
                for (l.items) |item| try out.append(alloc, try alloc.dupe(u8, item));
                return .{ .list = out };
            },
            .set => |*m| {
                var out = std.StringHashMap(void).init(alloc);
                errdefer {
                    var it = out.iterator();
                    while (it.next()) |e| alloc.free(e.key_ptr.*);
                    out.deinit();
                }
                var it = m.iterator();
                while (it.next()) |e| try out.put(try alloc.dupe(u8, e.key_ptr.*), {});
                return .{ .set = out };
            },
            .hash => |*m| {
                var out = std.StringHashMap([]u8).init(alloc);
                errdefer {
                    var it = out.iterator();
                    while (it.next()) |e| {
                        alloc.free(e.key_ptr.*);
                        alloc.free(e.value_ptr.*);
                    }
                    out.deinit();
                }
                var it = m.iterator();
                while (it.next()) |e| try out.put(try alloc.dupe(u8, e.key_ptr.*), try alloc.dupe(u8, e.value_ptr.*));
                return .{ .hash = out };
            },
            .zset => |*z| {
                var out = ZSet.init(alloc);
                errdefer out.deinit(alloc);
                var it = z.scores.iterator();
                while (it.next()) |e| _ = try out.set(alloc, e.key_ptr.*, e.value_ptr.*);
                return .{ .zset = out };
            },
        }
    }
};

pub const Entry = struct {
    value: Value,
    /// Absolute expiration time in Unix milliseconds, null when persistent.
    expire_at: ?i64 = null,

    pub fn deinit(self: *Entry, alloc: Allocator) void {
        self.value.deinit(alloc);
        self.* = undefined;
    }

    pub fn isExpired(self: *const Entry, now_ms: i64) bool {
        if (self.expire_at) |t| return t <= now_ms;
        return false;
    }
};

pub const Database = struct {
    alloc: Allocator,
    entries: std.StringHashMap(Entry),
    versions: std.StringHashMap(u64),
    version_seq: u64 = 0,

    pub fn init(alloc: Allocator) Database {
        return .{
            .alloc = alloc,
            .entries = std.StringHashMap(Entry).init(alloc),
            .versions = std.StringHashMap(u64).init(alloc),
        };
    }

    pub fn deinit(self: *Database) void {
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            e.value_ptr.deinit(self.alloc);
        }
        self.entries.deinit();
        var vit = self.versions.iterator();
        while (vit.next()) |e| self.alloc.free(e.key_ptr.*);
        self.versions.deinit();
        self.* = undefined;
    }

    /// Returns a mutable entry pointer, lazily deleting expired keys.
    pub fn getEntry(self: *Database, key: []const u8, now_ms: i64) ?*Entry {
        const e = self.entries.getPtr(key) orelse return null;
        if (e.isExpired(now_ms)) {
            _ = self.remove(key);
            self.bumpVersion(key);
            return null;
        }
        return e;
    }

    pub fn exists(self: *Database, key: []const u8, now_ms: i64) bool {
        return self.getEntry(key, now_ms) != null;
    }

    pub fn remove(self: *Database, key: []const u8) bool {
        if (self.entries.fetchRemove(key)) |kv| {
            self.alloc.free(kv.key);
            var v = kv.value;
            v.deinit(self.alloc);
            return true;
        }
        return false;
    }

    /// Insert or replace a value. Takes ownership of `entry`.
    pub fn putEntry(self: *Database, key: []const u8, entry: Entry) !void {
        if (self.entries.getPtr(key)) |existing| {
            existing.deinit(self.alloc);
            existing.* = entry;
            return;
        }
        const k = try self.alloc.dupe(u8, key);
        errdefer self.alloc.free(k);
        try self.entries.put(k, entry);
    }

    /// Bump the modification version for WATCH. Never fails the caller: on OOM
    /// the version bump is skipped (only affects transaction abort precision).
    pub fn bumpVersion(self: *Database, key: []const u8) void {
        self.version_seq += 1;
        if (self.versions.getPtr(key)) |v| {
            v.* = self.version_seq;
            return;
        }
        const k = self.alloc.dupe(u8, key) catch return;
        self.versions.put(k, self.version_seq) catch {
            self.alloc.free(k);
            return;
        };
    }

    /// Current version of a key for WATCH (0 means never modified / absent).
    /// Purging an expired key is treated as a modification.
    pub fn watchVersion(self: *Database, key: []const u8, now_ms: i64) u64 {
        _ = self.getEntry(key, now_ms);
        return self.versions.get(key) orelse 0;
    }

    /// Count live (non-expired) keys.
    pub fn liveCount(self: *Database, now_ms: i64) usize {
        var n: usize = 0;
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.isExpired(now_ms)) n += 1;
        }
        return n;
    }

    /// Delete every key; returns number of removed keys.
    pub fn clear(self: *Database) usize {
        const n = self.entries.count();
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            e.value_ptr.deinit(self.alloc);
        }
        self.entries.clearRetainingCapacity();
        // Keep versions map entries intact so watchers observe the change, but
        // bump every currently watched key is impossible; bump a synthetic
        // global counter by removing all versions and bumping keys touched by
        // watchers via their next check (documented approximating behavior).
        var vit = self.versions.iterator();
        while (vit.next()) |e| self.alloc.free(e.key_ptr.*);
        self.versions.clearRetainingCapacity();
        return n;
    }
};

pub const Store = struct {
    alloc: Allocator,
    dbs: []Database,

    pub fn init(alloc: Allocator, db_count: usize) !Store {
        const dbs = try alloc.alloc(Database, db_count);
        errdefer alloc.free(dbs);
        var initialized: usize = 0;
        errdefer for (dbs[0..initialized]) |*d| d.deinit();
        for (dbs) |*d| {
            d.* = Database.init(alloc);
            initialized += 1;
        }
        return .{ .alloc = alloc, .dbs = dbs };
    }

    pub fn deinit(self: *Store) void {
        for (self.dbs) |*d| d.deinit();
        self.alloc.free(self.dbs);
        self.* = undefined;
    }

    pub fn dbCount(self: *const Store) usize {
        return self.dbs.len;
    }

    pub fn db(self: *Store, index: u16) *Database {
        return &self.dbs[index];
    }

    pub fn flushAll(self: *Store) usize {
        var n: usize = 0;
        for (self.dbs) |*d| n += d.clear();
        return n;
    }
};

// ---------------------------------------------------------------------------
// Collection helpers (ownership-aware)
// ---------------------------------------------------------------------------

pub fn listPush(alloc: Allocator, list: *std.ArrayList([]u8), elem: []const u8, left: bool) !void {
    const copy = try alloc.dupe(u8, elem);
    errdefer alloc.free(copy);
    if (left) {
        try list.insert(alloc, 0, copy);
    } else {
        try list.append(alloc, copy);
    }
}

pub fn listPop(list: *std.ArrayList([]u8), alloc: Allocator, left: bool) ?[]u8 {
    if (list.items.len == 0) return null;
    const idx: usize = if (left) 0 else list.items.len - 1;
    const item = list.orderedRemove(idx);
    _ = alloc;
    return item;
}

pub fn hashSet(alloc: Allocator, map: *std.StringHashMap([]u8), field: []const u8, value: []const u8) !bool {
    const gop = try map.getOrPut(field);
    if (gop.found_existing) {
        const copy = try alloc.dupe(u8, value);
        alloc.free(gop.value_ptr.*);
        gop.value_ptr.* = copy;
        return false;
    }
    errdefer {
        _ = map.remove(field);
    }
    gop.key_ptr.* = try alloc.dupe(u8, field);
    errdefer alloc.free(gop.key_ptr.*);
    gop.value_ptr.* = try alloc.dupe(u8, value);
    return true;
}

pub fn setAdd(alloc: Allocator, set: *std.StringHashMap(void), member: []const u8) !bool {
    const gop = try set.getOrPut(member);
    if (gop.found_existing) return false;
    errdefer _ = set.remove(member);
    gop.key_ptr.* = try alloc.dupe(u8, member);
    gop.value_ptr.* = {};
    return true;
}

test "store string set get remove" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, default_databases);
    defer store.deinit();
    const db = store.db(0);

    try db.putEntry("hello", .{ .value = .{ .string = try alloc.dupe(u8, "world") } });
    try std.testing.expectEqualStrings("world", db.getEntry("hello", 0).?.value.string);
    try std.testing.expect(db.remove("hello"));
    try std.testing.expect(db.getEntry("hello", 0) == null);
}

test "store expiry is lazy and bumps version" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, 1);
    defer store.deinit();
    const db = store.db(0);
    try db.putEntry("k", .{ .value = .{ .string = try alloc.dupe(u8, "v") }, .expire_at = 1000 });
    db.bumpVersion("k");
    try std.testing.expect(db.getEntry("k", 999) != null);
    const before = db.watchVersion("k", 999);
    try std.testing.expect(before != 0);
    try std.testing.expectEqual(before, db.watchVersion("k", 999));
    try std.testing.expect(db.getEntry("k", 1001) == null);
    try std.testing.expect(db.watchVersion("k", 1001) != before);
    try std.testing.expectEqual(liveCount0(&store), 0);
}

fn liveCount0(store: *Store) usize {
    return store.db(0).liveCount(0);
}

test "value clone deep copies" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, 1);
    defer store.deinit();
    const db = store.db(0);
    var list: std.ArrayList([]u8) = .empty;
    try listPush(alloc, &list, "a", false);
    try listPush(alloc, &list, "b", true);
    try db.putEntry("l", .{ .value = .{ .list = list } });
    const src = &db.getEntry("l", 0).?.value;
    var copy = try src.clone(alloc);
    defer copy.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), copy.list.items.len);
    try std.testing.expectEqualStrings("b", copy.list.items[0]);
    try std.testing.expectEqualStrings("a", copy.list.items[1]);
}

test "zset set remove" {
    const alloc = std.testing.allocator;
    var z = ZSet.init(alloc);
    defer z.deinit(alloc);
    try std.testing.expect(try z.set(alloc, "b", 2));
    try std.testing.expect(!try z.set(alloc, "b", 3));
    try std.testing.expectEqual(@as(f64, 3), z.scores.get("b").?);
    try std.testing.expect(z.remove(alloc, "b"));
    try std.testing.expect(!z.remove(alloc, "b"));
}
