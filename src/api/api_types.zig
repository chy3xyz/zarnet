//! Value types shared between GarnetApi callers and storage backends.

const std = @import("std");

/// Outcome of a storage mutation or lookup. Commands translate these into
/// protocol replies; backends never write RESP directly.
pub const Status = enum {
    found,
    not_found,
    created,
    updated,
    deleted,
    wrong_type,
    invalid_value,
    /// Integer operation exceeded the i64 range (distinct from invalid_value).
    overflow,
    /// Destination key already exists for a create-only operation such as
    /// RENAMENX or COPY without REPLACE.
    already_exists,
};

/// Narrow error set for storage API operations. Allocation failure is the
/// only recoverable error; semantic outcomes use Status.
pub const ApiError = error{OutOfMemory};

pub const ValueType = enum {
    none,
    string,
    list,
    set,
    hash,
    zset,

    pub fn name(self: ValueType) []const u8 {
        return switch (self) {
            .none => "none",
            .string => "string",
            .list => "list",
            .set => "set",
            .hash => "hash",
            .zset => "zset",
        };
    }
};

/// Borrowed view of a string value returned by a backend. The value slice
/// points into storage and is only valid while the caller still holds the
/// shard lock protecting the key it came from.
pub const StringOutput = struct {
    value: []const u8 = "",
    expire_at_ms: ?i64 = null,
};

/// Input for upserting a string value. The backend copies the bytes.
/// When overwrite is false an existing non-string value yields .wrong_type;
/// when true (Redis SET/SETEX semantics) any existing value is replaced.
pub const StringUpsert = struct {
    value: []const u8,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Type and expiration metadata for any live key (used by TTL/EXPIRE/PERSIST
/// and SET KEEPTTL without requiring the value to be a string).
pub const KeyInfo = struct {
    value_type: ValueType = .none,
    expire_at_ms: ?i64 = null,
    /// Approximate memory footprint in bytes for MEMORY USAGE. Backends that
    /// do not track heap accounting report a deterministic estimate.
    memory_bytes: usize = 0,
};

/// Live key and live-expiring key counts for a logical database (INFO
/// keyspace). Mirrors store.Database.LiveStats without leaking store types.
pub const DbStats = struct {
    keys: usize = 0,
    expires: usize = 0,
};

/// Borrowed list of keys returned by key enumeration. The key slices point
/// into storage and stay valid only while the caller still holds the shard
/// locks covering the enumerated keys; the outer slice is allocated with the
/// allocator passed to the API call and must be freed by the caller.
pub const KeysOutput = struct {
    keys: [][]const u8 = &.{},
};

/// One member/score pair of a sorted set, used both in owned snapshots
/// returned by readZSet and as input to upsertZSet.
pub const ZSetEntry = struct {
    member: []const u8,
    score: f64,
};

/// Owned snapshot of a sorted set. Member slices and the outer entries slice
/// are allocated with the allocator passed to readZSet and stay valid until
/// the caller calls deinit. Callers must pass a fresh or deinitialized value
/// and call deinit after a .found result.
pub const ZSetOutput = struct {
    entries: []ZSetEntry = &.{},
    expire_at_ms: ?i64 = null,

    pub fn deinit(self: *ZSetOutput, alloc: std.mem.Allocator) void {
        if (self.entries.len != 0) {
            for (self.entries) |entry| alloc.free(entry.member);
            alloc.free(self.entries);
        }
        self.* = .{};
    }
};

/// Input for replacing a sorted set value. The backend copies member bytes.
/// Empty entries delete the destination key (returning .deleted when it
/// existed, .not_found otherwise). Empty entries delete any existing key
/// regardless of its type and ignore overwrite (GEOSEARCHSTORE / STORE
/// empty-result semantics). When entries are non-empty and overwrite is
/// false, an existing non-zset value yields .wrong_type; when overwrite is
/// true (GEOSEARCHSTORE / STORE semantics) any existing value is replaced.
pub const ZSetUpsert = struct {
    entries: []const ZSetEntry,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Owned snapshot of a list. Item slices and the outer items slice are
/// allocated with the allocator passed to readList and stay valid until the
/// caller calls deinit. Items stay in list order. Callers must pass a fresh or
/// deinitialized value and call deinit after a .found result.
pub const ListOutput = struct {
    items: [][]const u8 = &.{},
    expire_at_ms: ?i64 = null,

    pub fn deinit(self: *ListOutput, alloc: std.mem.Allocator) void {
        if (self.items.len != 0) {
            for (self.items) |item| alloc.free(item);
            alloc.free(self.items);
        }
        self.* = .{};
    }
};

/// Input for replacing a list value. The backend copies item bytes. Empty
/// items delete the destination key (returning .deleted when it existed,
/// .not_found otherwise) regardless of its type and ignore overwrite. When
/// items are non-empty and overwrite is false, an existing non-list value
/// yields .wrong_type; when overwrite is true any existing value is replaced.
pub const ListUpsert = struct {
    items: []const []const u8,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Owned snapshot of a set. Member slices and the outer members slice are
/// allocated with the allocator passed to readSet and stay valid until the
/// caller calls deinit. Members are sorted lexicographically for deterministic
/// iteration. Callers must pass a fresh or deinitialized value and call deinit
/// after a .found result.
pub const SetOutput = struct {
    members: [][]const u8 = &.{},
    expire_at_ms: ?i64 = null,

    pub fn deinit(self: *SetOutput, alloc: std.mem.Allocator) void {
        if (self.members.len != 0) {
            for (self.members) |member| alloc.free(member);
            alloc.free(self.members);
        }
        self.* = .{};
    }
};

/// Input for replacing a set value. The backend copies member bytes. Empty
/// members delete the destination key (returning .deleted when it existed,
/// .not_found otherwise) regardless of its type and ignore overwrite. When
/// members are non-empty and overwrite is false, an existing non-set value
/// yields .wrong_type; when overwrite is true any existing value is replaced.
pub const SetUpsert = struct {
    members: []const []const u8,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// One field/value pair of a hash, used both in owned snapshots returned by
/// readHash and as input to upsertHash.
pub const HashEntry = struct {
    field: []const u8,
    value: []const u8,
};

/// Owned snapshot of a hash. Field/value slices and the outer entries slice
/// are allocated with the allocator passed to readHash and stay valid until
/// the caller calls deinit. Entries are sorted lexicographically by field for
/// deterministic iteration. Callers must pass a fresh or deinitialized value
/// and call deinit after a .found result.
pub const HashOutput = struct {
    entries: []HashEntry = &.{},
    expire_at_ms: ?i64 = null,

    pub fn deinit(self: *HashOutput, alloc: std.mem.Allocator) void {
        if (self.entries.len != 0) {
            for (self.entries) |entry| {
                alloc.free(entry.field);
                alloc.free(entry.value);
            }
            alloc.free(self.entries);
        }
        self.* = .{};
    }
};

/// Input for replacing a hash value. The backend copies field and value bytes.
/// Empty entries delete the destination key (returning .deleted when it
/// existed, .not_found otherwise) regardless of its type and ignore overwrite.
/// When entries are non-empty and overwrite is false, an existing non-hash
/// value yields .wrong_type; when overwrite is true any existing value is
/// replaced.
pub const HashUpsert = struct {
    entries: []const HashEntry,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Outcome status of an incremental hash write (HSET/HMSET/HSETNX/HINCRBY).
pub const HashSetStatus = enum {
    /// A new hash key was created.
    created,
    /// An existing hash was modified.
    updated,
    /// The hash already held the requested values; nothing was written.
    unchanged,
    /// The key exists with a non-hash type; nothing was written.
    wrong_type,
};

/// Incremental hash write outcome. added counts fields that did not exist
/// before the call (the HSET return value).
pub const HashSetOutcome = struct {
    status: HashSetStatus = .unchanged,
    added: usize = 0,
};

/// Outcome status of an incremental hash field delete (HDEL).
pub const HashDeleteStatus = enum {
    /// Every field was removed and the empty hash key was deleted.
    deleted,
    /// Some fields were removed; the hash still holds entries.
    updated,
    /// No requested field existed; the hash was left untouched.
    unchanged,
    /// The key does not exist.
    not_found,
    /// The key exists with a non-hash type.
    wrong_type,
};

/// Incremental hash delete outcome. removed counts distinct fields that
/// existed and were removed (the HDEL return value).
pub const HashDeleteOutcome = struct {
    status: HashDeleteStatus = .unchanged,
    removed: usize = 0,
};
