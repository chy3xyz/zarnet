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

/// One member/score pair of a sorted set. Owned pairs appear in snapshots
/// returned by readZSet and pop results; borrowed pairs appear in pages,
/// random reads, operation results and incremental inputs whose slices stay
/// valid only while the relevant key shard locks are held.
pub const ZSetEntry = struct {
    member: []const u8,
    score: f64,
};

/// Owned snapshot or pop result of a sorted set. Member slices and the outer
/// entries slice are allocated with the allocator passed to readZSet or
/// zsetPopMinMax and stay valid until the caller calls deinit. readZSet sorts
/// entries by member; zsetPopMinMax returns popped entries in pop order.
/// Callers must pass a fresh or deinitialized value and call deinit after a
/// .found result. readZSet is retained for tests and future backends; ZSET and
/// GEO command paths use the incremental APIs.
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
/// Retained for tests and future backends; ZSET and GEO command paths use
/// zsetAddEntries/zsetReplaceEntries for incremental writeback.
pub const ZSetUpsert = struct {
    entries: []const ZSetEntry,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Borrowed page of a live sorted set filled by zsetEntriesPage. Member
/// slices borrow storage and remain valid only while the caller holds the key
/// shard lock without mutating the sorted set; no snapshot copy is made.
/// next_cursor is 0 once iteration has reached the end.
pub const ZSetPage = struct {
    entries: []const ZSetEntry = &.{},
    next_cursor: u64 = 0,
};

/// Outcome status of an incremental sorted-set add (ZADD/ZINCRBY/GEOADD).
pub const ZSetAddStatus = enum {
    /// A new sorted-set key was created.
    created,
    /// An existing sorted set was modified.
    updated,
    /// Every pair matched the stored state; nothing was written and the
    /// version was not bumped.
    unchanged,
    /// The key exists with a non-zset type; nothing was written.
    wrong_type,
};

/// Incremental sorted-set add outcome. added counts newly inserted members;
/// changed counts inserted members plus existing members whose score changed
/// while applying the input in order.
pub const ZSetAddOutcome = struct {
    status: ZSetAddStatus = .unchanged,
    added: usize = 0,
    changed: usize = 0,
};

/// Outcome status of an incremental sorted-set member removal (ZREM and range
/// removals).
pub const ZSetRemoveStatus = enum {
    /// Every member was removed and the empty sorted-set key was deleted.
    deleted,
    /// Some members were removed; the key still holds entries.
    updated,
    /// No requested member existed; the key was left untouched.
    unchanged,
    /// The key does not exist.
    not_found,
    /// The key exists with a non-zset type.
    wrong_type,
};

/// Incremental sorted-set removal outcome. removed counts distinct members
/// deleted.
pub const ZSetRemoveOutcome = struct {
    status: ZSetRemoveStatus = .unchanged,
    removed: usize = 0,
};

/// Sorted-set operation kind shared by ZDIFF/ZUNION/ZINTER and the *STORE
/// variants.
pub const ZSetOpKind = enum { inter, union_, diff };

/// Aggregation applied to weighted scores in ZUNION/ZINTER.
pub const ZSetAggregate = enum { sum, min, max };

/// Result of a sorted-set operation computed over live sorted sets without
/// snapshots. The outer entries slice is allocated with the caller's allocator
/// and released with deinit; member bytes borrow the participating source
/// sorted sets and stay valid only while the caller holds the key shard locks
/// without mutating those sources. Entries are sorted by (score, member).
/// deinit frees only the outer slice, never the borrowed member bytes.
pub const ZSetOpResult = struct {
    entries: []ZSetEntry = &.{},

    pub fn deinit(self: *ZSetOpResult, alloc: std.mem.Allocator) void {
        if (self.entries.len != 0) alloc.free(self.entries);
        self.* = .{};
    }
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
/// after a .found result. Retained for tests and future backends; set command
/// paths use the incremental APIs (setOpMembers/setInterCard/setReplaceMembers).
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
/// Retained for tests and future backends; STORE command paths use
/// setReplaceMembers for incremental in-place writeback.
pub const SetUpsert = struct {
    members: []const []const u8,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Borrowed view of a list range returned by listRange. Items and their bytes
/// borrow storage and remain valid only while the caller holds the key shard
/// lock without mutating the list; no snapshot copy is made.
pub const ListRangeView = struct {
    items: []const []const u8 = &.{},
};

/// Options for list position lookup (LPOS). rank must be non-zero.
pub const ListPosQuery = struct {
    rank: i64 = 1,
    count: ?usize = null,
    maxlen: usize = 0,
};

/// Owned list of matching positions returned by listPos. indices is allocated
/// with the caller's allocator and released with deinit.
pub const ListPosOutput = struct {
    indices: []usize = &.{},

    pub fn deinit(self: *ListPosOutput, alloc: std.mem.Allocator) void {
        if (self.indices.len != 0) alloc.free(self.indices);
        self.* = .{};
    }
};

/// Borrowed page of set members filled by setMembersPage. members points into
/// the caller-provided buffer; slices borrow storage and stay valid only while
/// the caller holds the key shard lock without mutating the set. next_cursor
/// is 0 when iteration is complete, otherwise the hash-map slot cursor to
/// pass to the next call.
pub const SetMembersPage = struct {
    members: []const []const u8 = &.{},
    next_cursor: u64 = 0,
};

/// Set operation kind shared by SINTER/SUNION/SDIFF and SINTERCARD.
pub const SetOpKind = enum { inter, union_, diff };

/// Result of a set operation computed over live sets without snapshots. The
/// outer members slice is allocated with the caller's allocator and released
/// with deinit; member bytes borrow the participating source sets and stay
/// valid only while the caller holds the key shard locks without mutating
/// those sources. Result order is unspecified. deinit frees only the outer
/// slice, never the borrowed member bytes.
pub const SetOpMembers = struct {
    members: [][]const u8 = &.{},

    pub fn deinit(self: *SetOpMembers, alloc: std.mem.Allocator) void {
        if (self.members.len != 0) alloc.free(self.members);
        self.* = .{};
    }
};

/// Outcome status of an incremental list push (LPUSH/RPUSH/LPUSHX/RPUSHX).
pub const ListPushStatus = enum {
    /// A new list key was created.
    created,
    /// An existing list was extended.
    updated,
    /// An empty push request changed nothing.
    unchanged,
    /// The key did not exist and the push was conditional (LPUSHX/RPUSHX).
    missing,
    /// The key exists with a non-list type; nothing was written.
    wrong_type,
};

/// Incremental list push outcome. len is the list length after the call.
pub const ListPushOutcome = struct {
    status: ListPushStatus = .missing,
    len: usize = 0,
};

/// Outcome status of an indexed list write (LSET).
pub const ListSetStatus = enum {
    /// The element was replaced; the key version is bumped (matching Redis
    /// LSET, even when the new value equals the old one).
    updated,
    /// The key does not exist.
    not_found,
    /// The index is outside the list bounds.
    out_of_range,
    /// The key exists with a non-list type.
    wrong_type,
};

/// Outcome status of an incremental list removal (LREM).
pub const ListRemStatus = enum {
    /// One or more matching elements were removed.
    updated,
    /// No element matched and the list was untouched.
    unchanged,
    /// The key does not exist.
    not_found,
    /// The key exists with a non-list type.
    wrong_type,
};

/// Incremental list removal outcome. removed counts elements deleted.
pub const ListRemOutcome = struct {
    status: ListRemStatus = .unchanged,
    removed: usize = 0,
};

/// Outcome status of an anchored list insertion (LINSERT).
pub const ListInsertStatus = enum {
    /// The value was inserted; len is the new list length.
    inserted,
    /// The list exists but the pivot was not found.
    pivot_not_found,
    /// The key does not exist.
    not_found,
    /// The key exists with a non-list type.
    wrong_type,
};

/// Incremental list insertion outcome.
pub const ListInsertOutcome = struct {
    status: ListInsertStatus = .not_found,
    len: usize = 0,
};

/// Outcome status of an atomic list move (LMOVE/RPOPLPUSH). On .moved and
/// .no_op the caller receives an owned copy of the moved element.
pub const ListMoveStatus = enum {
    /// The element was popped from the source and pushed to the destination.
    moved,
    /// Source and destination are the same key and the move leaves the list
    /// unchanged (same side, or a single-element list).
    no_op,
    /// The source key does not exist.
    not_found,
    /// The source or destination exists with a non-list type.
    wrong_type,
};

/// Outcome status of an incremental set add (SADD).
pub const SetAddStatus = enum {
    /// A new set key was created.
    created,
    /// New members were added to an existing set.
    updated,
    /// Every member already existed; nothing was written.
    unchanged,
    /// The key exists with a non-set type; nothing was written.
    wrong_type,
};

/// Incremental set add outcome. added counts members that did not exist.
pub const SetAddOutcome = struct {
    status: SetAddStatus = .unchanged,
    added: usize = 0,
};

/// Outcome status of an incremental set removal (SREM).
pub const SetRemoveStatus = enum {
    /// Every member was removed and the empty set key was deleted.
    deleted,
    /// Some members were removed; the set still holds entries.
    updated,
    /// No requested member existed; the set was left untouched.
    unchanged,
    /// The key does not exist.
    not_found,
    /// The key exists with a non-set type.
    wrong_type,
};

/// Incremental set removal outcome. removed counts distinct members deleted.
pub const SetRemoveOutcome = struct {
    status: SetRemoveStatus = .unchanged,
    removed: usize = 0,
};

/// Outcome status of an atomic set move (SMOVE).
pub const SetMoveStatus = enum {
    /// The member was removed from the source (and added to the destination
    /// when absent there).
    moved,
    /// Source and destination are the same key; the member exists and nothing
    /// was modified.
    no_op,
    /// The source key or member does not exist.
    absent,
    /// The source or destination exists with a non-set type.
    wrong_type,
};

/// One field/value pair of a hash. Owned pairs appear in snapshots returned
/// by readHash and as input to upsertHash; hashEntriesPage and the random-read
/// APIs return borrowed pairs whose slices live only while the shard lock is
/// held.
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
    /// An existing hash was written.
    updated,
    /// The call carried no fields; nothing was written.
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

/// Borrowed page of a live hash filled by hashEntriesPage. Field/value slices
/// point into storage and remain valid only while the caller holds the key
/// shard lock without mutating the hash; no snapshot copy is made.
/// next_cursor is 0 once iteration has reached the end.
pub const HashPage = struct {
    entries: []const HashEntry = &.{},
    next_cursor: u64 = 0,
};
