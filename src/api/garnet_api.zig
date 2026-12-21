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
pub const KeysOutput = api_types.KeysOutput;
pub const ZSetEntry = api_types.ZSetEntry;
pub const ZSetOutput = api_types.ZSetOutput;
pub const ZSetUpsert = api_types.ZSetUpsert;
pub const ZSetPage = api_types.ZSetPage;
pub const ZSetAddStatus = api_types.ZSetAddStatus;
pub const ZSetAddOutcome = api_types.ZSetAddOutcome;
pub const ZSetRemoveStatus = api_types.ZSetRemoveStatus;
pub const ZSetRemoveOutcome = api_types.ZSetRemoveOutcome;
pub const ZSetOpKind = api_types.ZSetOpKind;
pub const ZSetAggregate = api_types.ZSetAggregate;
pub const ZSetOpResult = api_types.ZSetOpResult;
pub const ListOutput = api_types.ListOutput;
pub const ListUpsert = api_types.ListUpsert;
pub const ListPushStatus = api_types.ListPushStatus;
pub const ListPushOutcome = api_types.ListPushOutcome;
pub const ListSetStatus = api_types.ListSetStatus;
pub const ListRemStatus = api_types.ListRemStatus;
pub const ListRemOutcome = api_types.ListRemOutcome;
pub const ListInsertStatus = api_types.ListInsertStatus;
pub const ListInsertOutcome = api_types.ListInsertOutcome;
pub const ListMoveStatus = api_types.ListMoveStatus;
pub const ListRangeView = api_types.ListRangeView;
pub const ListPosQuery = api_types.ListPosQuery;
pub const ListPosOutput = api_types.ListPosOutput;
pub const SetOutput = api_types.SetOutput;
pub const SetUpsert = api_types.SetUpsert;
pub const SetAddStatus = api_types.SetAddStatus;
pub const SetAddOutcome = api_types.SetAddOutcome;
pub const SetRemoveStatus = api_types.SetRemoveStatus;
pub const SetRemoveOutcome = api_types.SetRemoveOutcome;
pub const SetMoveStatus = api_types.SetMoveStatus;
pub const SetMembersPage = api_types.SetMembersPage;
pub const SetOpKind = api_types.SetOpKind;
pub const SetOpMembers = api_types.SetOpMembers;
pub const HashEntry = api_types.HashEntry;
pub const HashOutput = api_types.HashOutput;
pub const HashUpsert = api_types.HashUpsert;
pub const HashSetStatus = api_types.HashSetStatus;
pub const HashSetOutcome = api_types.HashSetOutcome;
pub const HashDeleteStatus = api_types.HashDeleteStatus;
pub const HashDeleteOutcome = api_types.HashDeleteOutcome;
pub const HashPage = api_types.HashPage;
pub const DbStats = api_types.DbStats;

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

        pub fn listKeys(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            pattern: []const u8,
            type_filter: ?[]const u8,
            out: *KeysOutput,
        ) ApiError!void {
            return Backend.listKeys(sess, alloc, pattern, type_filter, out);
        }

        pub fn liveCount(sess: *const StorageSession) usize {
            return Backend.liveCount(sess);
        }

        /// Number of logical databases on the backing store (SELECT/COPY/MOVE
        /// bounds validation).
        pub fn dbCount(sess: *const StorageSession) usize {
            return Backend.dbCount(sess);
        }

        /// Clear every key in the session database (FLUSHDB).
        pub fn flushDb(sess: *const StorageSession) void {
            Backend.flushDb(sess);
        }

        /// Clear every key in every logical database (FLUSHALL).
        pub fn flushAll(sess: *const StorageSession) void {
            Backend.flushAll(sess);
        }

        /// Live key/expiry counts for one database (INFO keyspace). Returns
        /// .not_found when db_index is out of range.
        pub fn dbStats(sess: *const StorageSession, db_index: u16, out: *DbStats) Status {
            return Backend.dbStats(sess, db_index, out);
        }

        pub fn renameKey(
            sess: *const StorageSession,
            src: []const u8,
            dst: []const u8,
            nx: bool,
        ) ApiError!Status {
            return Backend.renameKey(sess, src, dst, nx);
        }

        pub fn copyKey(
            src_sess: *const StorageSession,
            dst_sess: *const StorageSession,
            src: []const u8,
            dst: []const u8,
            replace: bool,
        ) ApiError!Status {
            return Backend.copyKey(src_sess, dst_sess, src, dst, replace);
        }

        pub fn moveKey(
            src_sess: *const StorageSession,
            dst_sess: *const StorageSession,
            key: []const u8,
        ) ApiError!Status {
            return Backend.moveKey(src_sess, dst_sess, key);
        }

        /// Snapshot a live sorted set. Members are cloned with alloc and
        /// owned by the caller through ZSetOutput.deinit; entries are sorted by
        /// member. Returns .not_found or .wrong_type without allocating.
        /// Retained for tests and future backends; ZSET and GEO command paths
        /// use the incremental APIs below.
        pub fn readZSet(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            out: *ZSetOutput,
        ) ApiError!Status {
            return Backend.readZSet(sess, alloc, key, out);
        }

        /// Replace a sorted set value (or delete it when entries is empty).
        /// Bumps the key version on success; preserves/sets expire_at_ms as
        /// provided by the caller. Retained for tests and future backends;
        /// ZSET and GEO command paths use zsetAddEntries/zsetReplaceEntries.
        pub fn upsertZSet(
            sess: *const StorageSession,
            key: []const u8,
            input: ZSetUpsert,
        ) ApiError!Status {
            return Backend.upsertZSet(sess, key, input);
        }

        /// Sorted-set cardinality in O(1). out is zeroed for missing keys and
        /// wrong types.
        pub fn zsetLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
            return Backend.zsetLen(sess, key, out);
        }

        /// Score lookup without snapshotting. On .found out.* holds the score
        /// or null when the member is absent.
        pub fn zsetScore(sess: *const StorageSession, key: []const u8, member: []const u8, out: *?f64) Status {
            return Backend.zsetScore(sess, key, member, out);
        }

        /// Read a page of a live sorted set without snapshotting. cursor is
        /// the hash-map slot cursor returned by the previous page (0 to
        /// start); entries borrow storage into the caller-provided buf.
        /// next_cursor is 0 once iteration is complete.
        pub fn zsetEntriesPage(
            sess: *const StorageSession,
            key: []const u8,
            cursor: u64,
            buf: []ZSetEntry,
            out: *ZSetPage,
        ) Status {
            return Backend.zsetEntriesPage(sess, key, cursor, buf, out);
        }

        /// Pick one random member/score pair from a live sorted set without
        /// snapshotting. The returned entry borrows storage; null only for an
        /// empty sorted set.
        pub fn zsetRandomEntry(
            sess: *const StorageSession,
            key: []const u8,
            seed: u64,
            out_entry: *?ZSetEntry,
        ) Status {
            return Backend.zsetRandomEntry(sess, key, seed, out_entry);
        }

        /// Reservoir-sample up to count distinct random entries without a
        /// full snapshot, writing borrowed pairs into out_entries and the
        /// actual count into out_len.
        pub fn zsetRandomDistinct(
            sess: *const StorageSession,
            key: []const u8,
            count: usize,
            seed: u64,
            out_entries: []ZSetEntry,
            out_len: *usize,
        ) Status {
            return Backend.zsetRandomDistinct(sess, key, count, seed, out_entries, out_len);
        }

        /// Insert or update sorted-set members in place (ZADD/ZINCRBY/GEOADD
        /// semantics), preserving TTL and skipping no-op version bumps.
        pub fn zsetAddEntries(
            sess: *const StorageSession,
            key: []const u8,
            entries: []const ZSetEntry,
        ) ApiError!ZSetAddOutcome {
            return Backend.zsetAddEntries(sess, key, entries);
        }

        /// Remove members from a sorted set in place (ZREM and range-removal
        /// semantics), deleting the key when the last member is removed.
        pub fn zsetRemoveMembers(
            sess: *const StorageSession,
            key: []const u8,
            members: []const []const u8,
        ) ZSetRemoveOutcome {
            return Backend.zsetRemoveMembers(sess, key, members);
        }

        /// Pop up to count min/max entries in place into caller-owned
        /// ZSetOutput in pop order.
        pub fn zsetPopMinMax(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            is_min: bool,
            count: usize,
            out: *ZSetOutput,
        ) ApiError!Status {
            return Backend.zsetPopMinMax(sess, alloc, key, is_min, count, out);
        }

        /// Replace sorted-set contents in place (STORE semantics): keeps
        /// existing member storage, clears the TTL, bumps the version, and
        /// deletes any existing destination for empty input.
        pub fn zsetReplaceEntries(
            sess: *const StorageSession,
            key: []const u8,
            entries: []const ZSetEntry,
        ) ApiError!Status {
            return Backend.zsetReplaceEntries(sess, key, entries);
        }

        /// Compute a sorted-set operation over live sorted sets without
        /// snapshots; result entries borrow the source sets and the outer
        /// slice is allocated with alloc and released via ZSetOpResult.deinit.
        pub fn zsetOpEntries(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            keys: []const []const u8,
            kind: ZSetOpKind,
            weights: []const f64,
            agg: ZSetAggregate,
            out: *ZSetOpResult,
        ) ApiError!Status {
            return Backend.zsetOpEntries(sess, alloc, keys, kind, weights, agg, out);
        }

        /// Count intersection cardinality in place with optional early stop
        /// (limit == 0 means unlimited).
        pub fn zsetInterCard(
            sess: *const StorageSession,
            keys: []const []const u8,
            limit: usize,
            out: *usize,
        ) ApiError!Status {
            return Backend.zsetInterCard(sess, keys, limit, out);
        }

        /// Snapshot a live list in list order. Items are cloned with alloc and
        /// owned by the caller through ListOutput.deinit. Returns .not_found
        /// or .wrong_type without allocating.
        pub fn readList(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            out: *ListOutput,
        ) ApiError!Status {
            return Backend.readList(sess, alloc, key, out);
        }

        /// Replace a list value (or delete it when items is empty). Bumps the
        /// key version on success; preserves/sets expire_at_ms as provided by
        /// the caller.
        pub fn upsertList(
            sess: *const StorageSession,
            key: []const u8,
            input: ListUpsert,
        ) ApiError!Status {
            return Backend.upsertList(sess, key, input);
        }

        /// List length in O(1). out is zeroed for missing keys and wrong types.
        pub fn listLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
            return Backend.listLen(sess, key, out);
        }

        /// Borrow one list element by signed index. On .found out.* is null
        /// when out of range; otherwise it borrows storage valid only while the
        /// caller holds the key shard lock without mutating the list.
        pub fn listIndex(sess: *const StorageSession, key: []const u8, index: i64, out: *?[]const u8) Status {
            return Backend.listIndex(sess, key, index, out);
        }

        /// Borrow a range of a live list without cloning. Items remain valid
        /// only while the caller holds the key shard lock without mutating the
        /// list; out-of-range requests yield an empty view.
        pub fn listRange(
            sess: *const StorageSession,
            key: []const u8,
            start: i64,
            stop: i64,
            out: *ListRangeView,
        ) Status {
            return Backend.listRange(sess, key, start, stop, out);
        }

        /// Scan a live list for LPOS semantics and return matching indices in
        /// caller-owned ListPosOutput (released with deinit). No element
        /// snapshot is taken.
        pub fn listPos(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            target: []const u8,
            query: ListPosQuery,
            out: *ListPosOutput,
        ) ApiError!Status {
            return Backend.listPos(sess, alloc, key, target, query, out);
        }

        /// Push items onto a list in place (LPUSH/RPUSH/LPUSHX/RPUSHX).
        /// Preserves TTL, bumps the version on non-empty writes, and creates a
        /// new list without TTL unless only_existing is set.
        pub fn listPush(
            sess: *const StorageSession,
            key: []const u8,
            items: []const []const u8,
            left: bool,
            only_existing: bool,
        ) ApiError!ListPushOutcome {
            return Backend.listPush(sess, key, items, left, only_existing);
        }

        /// Pop one or count elements in place into caller-owned ListOutput.
        pub fn listPop(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            left: bool,
            count: ?usize,
            out: *ListOutput,
        ) ApiError!Status {
            return Backend.listPop(sess, alloc, key, left, count, out);
        }

        /// Replace a list element by signed index in place, preserving TTL and
        /// bumping the version on success.
        pub fn listSet(
            sess: *const StorageSession,
            key: []const u8,
            index: i64,
            value: []const u8,
        ) ApiError!ListSetStatus {
            return Backend.listSet(sess, key, index, value);
        }

        /// Remove matching elements in place (LREM semantics).
        pub fn listRem(
            sess: *const StorageSession,
            key: []const u8,
            target: []const u8,
            count: i64,
        ) ListRemOutcome {
            return Backend.listRem(sess, key, target, count);
        }

        /// Trim a list in place (LTRIM semantics).
        pub fn listTrim(sess: *const StorageSession, key: []const u8, start: i64, stop: i64) Status {
            return Backend.listTrim(sess, key, start, stop);
        }

        /// Insert value before/after the first pivot in place.
        pub fn listInsert(
            sess: *const StorageSession,
            key: []const u8,
            before: bool,
            pivot: []const u8,
            value: []const u8,
        ) ApiError!ListInsertOutcome {
            return Backend.listInsert(sess, key, before, pivot, value);
        }

        /// Atomically move one element between lists in place. On .moved or
        /// .no_op out_item holds an owned copy the caller must free with alloc.
        pub fn listMove(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            src: []const u8,
            dst: []const u8,
            from_left: bool,
            to_left: bool,
            out_item: *?[]u8,
        ) ApiError!ListMoveStatus {
            return Backend.listMove(sess, alloc, src, dst, from_left, to_left, out_item);
        }

        /// Snapshot a live set, members sorted for deterministic iteration.
        /// Members are cloned with alloc and owned by the caller through
        /// SetOutput.deinit. Returns .not_found or .wrong_type without
        /// allocating. Retained for tests and future backends; set command
        /// paths use the incremental APIs below.
        pub fn readSet(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            out: *SetOutput,
        ) ApiError!Status {
            return Backend.readSet(sess, alloc, key, out);
        }

        /// Replace a set value (or delete it when members is empty). Bumps
        /// the key version on success; preserves/sets expire_at_ms as provided
        /// by the caller. Retained for tests and future backends; STORE
        /// command paths use setReplaceMembers.
        pub fn upsertSet(
            sess: *const StorageSession,
            key: []const u8,
            input: SetUpsert,
        ) ApiError!Status {
            return Backend.upsertSet(sess, key, input);
        }

        /// Set cardinality in O(1). out is zeroed for missing keys and wrong
        /// types.
        pub fn setLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
            return Backend.setLen(sess, key, out);
        }

        /// O(1) membership check without snapshotting the set.
        pub fn setIsMember(sess: *const StorageSession, key: []const u8, member: []const u8, out: *bool) Status {
            return Backend.setIsMember(sess, key, member, out);
        }

        /// Read a page of set members without snapshotting. cursor is the
        /// hash-map slot cursor returned by the previous page (0 to start);
        /// members borrow storage into the caller-provided buf. next_cursor is
        /// 0 once iteration is complete. Cursors past capacity are clamped.
        pub fn setMembersPage(
            sess: *const StorageSession,
            key: []const u8,
            cursor: u64,
            buf: [][]const u8,
            out: *SetMembersPage,
        ) Status {
            return Backend.setMembersPage(sess, key, cursor, buf, out);
        }

        /// Pick one random member of a live set without snapshotting. The
        /// returned slice borrows storage; null only for an empty set.
        pub fn setRandomMember(
            sess: *const StorageSession,
            key: []const u8,
            seed: u64,
            out_member: *?[]const u8,
        ) Status {
            return Backend.setRandomMember(sess, key, seed, out_member);
        }

        /// Reservoir-sample up to count distinct random members without a full
        /// snapshot, writing borrowed slices into out_members and the actual
        /// count into out_len.
        pub fn setRandomDistinct(
            sess: *const StorageSession,
            key: []const u8,
            count: usize,
            seed: u64,
            out_members: [][]const u8,
            out_len: *usize,
        ) Status {
            return Backend.setRandomDistinct(sess, key, count, seed, out_members, out_len);
        }

        /// Add members to a set in place (SADD semantics).
        pub fn setAdd(
            sess: *const StorageSession,
            key: []const u8,
            members: []const []const u8,
        ) ApiError!SetAddOutcome {
            return Backend.setAdd(sess, key, members);
        }

        /// Remove members from a set in place (SREM semantics).
        pub fn setRemove(
            sess: *const StorageSession,
            key: []const u8,
            members: []const []const u8,
        ) SetRemoveOutcome {
            return Backend.setRemove(sess, key, members);
        }

        /// Atomically move a member between sets (SMOVE semantics).
        pub fn setMove(
            sess: *const StorageSession,
            src: []const u8,
            dst: []const u8,
            member: []const u8,
        ) ApiError!SetMoveStatus {
            return Backend.setMove(sess, src, dst, member);
        }

        /// Randomly pop one or count members from a set in place into
        /// caller-owned SetOutput. The seed drives deterministic selection.
        pub fn setPopRandom(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            count: ?usize,
            seed: u64,
            out: *SetOutput,
        ) ApiError!Status {
            return Backend.setPopRandom(sess, alloc, key, count, seed, out);
        }

        /// Compute a set operation over live sets without snapshotting;
        /// result member slices borrow the source sets and the outer slice is
        /// allocated with alloc and released via SetOpMembers.deinit.
        pub fn setOpMembers(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            keys: []const []const u8,
            op: SetOpKind,
            out: *SetOpMembers,
        ) ApiError!Status {
            return Backend.setOpMembers(sess, alloc, keys, op, out);
        }

        /// Count intersection cardinality in place with optional early stop
        /// (limit == 0 means unlimited).
        pub fn setInterCard(
            sess: *const StorageSession,
            keys: []const []const u8,
            limit: usize,
            out: *usize,
        ) ApiError!Status {
            return Backend.setInterCard(sess, keys, limit, out);
        }

        /// Replace a set value incrementally, reusing existing members in
        /// place and deleting the key when members is empty.
        pub fn setReplaceMembers(
            sess: *const StorageSession,
            key: []const u8,
            members: []const []const u8,
        ) ApiError!Status {
            return Backend.setReplaceMembers(sess, key, members);
        }

        /// Snapshot a live hash, fields sorted lexicographically for
        /// deterministic iteration. Slices are cloned with alloc and owned by
        /// the caller through HashOutput.deinit. Returns .not_found or
        /// .wrong_type without allocating.
        pub fn readHash(
            sess: *const StorageSession,
            alloc: std.mem.Allocator,
            key: []const u8,
            out: *HashOutput,
        ) ApiError!Status {
            return Backend.readHash(sess, alloc, key, out);
        }

        /// Replace a hash value (or delete it when entries is empty). Bumps
        /// the key version on success; preserves/sets expire_at_ms as provided
        /// by the caller.
        pub fn upsertHash(
            sess: *const StorageSession,
            key: []const u8,
            input: HashUpsert,
        ) ApiError!Status {
            return Backend.upsertHash(sess, key, input);
        }

        /// Look up one hash field without cloning the whole hash. On .found
        /// out.* borrows the stored value (null when the field is absent) and
        /// stays valid only while the caller holds the key shard lock without
        /// mutating the hash. Returns .not_found or .wrong_type with out null.
        pub fn hashField(
            sess: *const StorageSession,
            key: []const u8,
            field: []const u8,
            out: *?[]const u8,
        ) Status {
            return Backend.hashField(sess, key, field, out);
        }

        /// Field count of a live hash. out is zeroed for missing keys and
        /// wrong types.
        pub fn hashLen(sess: *const StorageSession, key: []const u8, out: *usize) Status {
            return Backend.hashLen(sess, key, out);
        }

        /// Read a page of a live hash without snapshotting. cursor is the
        /// hash-map slot cursor returned by the previous page (0 to start);
        /// field/value pairs borrow storage into the caller-provided buf.
        /// next_cursor is 0 once iteration is complete. Cursors past capacity
        /// are clamped.
        pub fn hashEntriesPage(
            sess: *const StorageSession,
            key: []const u8,
            cursor: u64,
            buf: []HashEntry,
            out: *HashPage,
        ) Status {
            return Backend.hashEntriesPage(sess, key, cursor, buf, out);
        }

        /// Pick one random field/value pair of a live hash without
        /// snapshotting. Returned slices borrow storage; null only for an
        /// empty hash.
        pub fn hashRandomEntry(
            sess: *const StorageSession,
            key: []const u8,
            seed: u64,
            out_entry: *?HashEntry,
        ) Status {
            return Backend.hashRandomEntry(sess, key, seed, out_entry);
        }

        /// Reservoir-sample up to count distinct random fields without a full
        /// snapshot, writing borrowed pairs into out_entries and the actual
        /// count into out_len.
        pub fn hashRandomDistinct(
            sess: *const StorageSession,
            key: []const u8,
            count: usize,
            seed: u64,
            out_entries: []HashEntry,
            out_len: *usize,
        ) Status {
            return Backend.hashRandomDistinct(sess, key, count, seed, out_entries, out_len);
        }

        /// Insert or update hash fields in place without cloning untouched
        /// entries. The backend copies only changed field/value bytes and
        /// preserves any existing TTL. Returns the number of new fields and
        /// whether the key was created, updated, unchanged or held another
        /// type.
        pub fn hashSetFields(
            sess: *const StorageSession,
            key: []const u8,
            entries: []const HashEntry,
        ) ApiError!HashSetOutcome {
            return Backend.hashSetFields(sess, key, entries);
        }

        /// Remove fields from a hash in place. Deletes the key when the last
        /// field is removed and reports the removed count and resulting
        /// status.
        pub fn hashDeleteFields(
            sess: *const StorageSession,
            key: []const u8,
            fields: []const []const u8,
        ) HashDeleteOutcome {
            return Backend.hashDeleteFields(sess, key, fields);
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

fn expectListedKeys(
    sess: *const StorageSession,
    alloc: std.mem.Allocator,
    pattern: []const u8,
    type_filter: ?[]const u8,
    expected: []const []const u8,
) !void {
    var out = KeysOutput{};
    defer alloc.free(out.keys);
    try Default.listKeys(sess, alloc, pattern, type_filter, &out);
    try std.testing.expectEqual(expected.len, out.keys.len);
    for (expected, out.keys) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

test "garnet api listKeys filters, sorts and skips expired keys" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addAll();
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    _ = try Default.upsertString(&sess, "k:b", .{ .value = "2" });
    _ = try Default.upsertString(&sess, "k:a", .{ .value = "1" });
    _ = try Default.upsertString(&sess, "other", .{ .value = "o" });
    _ = try Default.upsertString(&sess, "gone", .{ .value = "x", .expire_at_ms = 1500 });
    try st.db(0).putEntry("h", .{ .value = .{ .hash = std.StringHashMap([]u8).init(alloc) } });

    try std.testing.expectEqual(@as(usize, 5), Default.liveCount(&sess));
    try expectListedKeys(&sess, alloc, "*", null, &.{ "gone", "h", "k:a", "k:b", "other" });
    try expectListedKeys(&sess, alloc, "k:*", null, &.{ "k:a", "k:b" });
    try expectListedKeys(&sess, alloc, "nope*", null, &.{});
    try expectListedKeys(&sess, alloc, "*", "hash", &.{"h"});
    try expectListedKeys(&sess, alloc, "*", "STRING", &.{ "gone", "k:a", "k:b", "other" });

    // Expired keys are filtered without being purged by listKeys.
    sess.setNow(1600);
    try std.testing.expectEqual(@as(usize, 4), Default.liveCount(&sess));
    try expectListedKeys(&sess, alloc, "*", null, &.{ "h", "k:a", "k:b", "other" });
}

test "garnet api rename copy move preserve ttl and version semantics" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addAll();
    g.lock();
    defer g.unlock();

    var s0 = StorageSession.init(&st, 0, 1000);
    var s1 = StorageSession.init(&st, 1, 1000);
    var out = StringOutput{};

    // renameKey: missing source, self-rename no-op, nx conflicts, move with TTL.
    _ = try Default.upsertString(&s0, "src", .{ .value = "value", .expire_at_ms = 9000 });
    const dst_before = Default.watchVersion(&s0, "dst");
    try std.testing.expectEqual(Status.not_found, try Default.renameKey(&s0, "missing", "x", false));
    const src_v = Default.watchVersion(&s0, "src");
    try std.testing.expectEqual(Status.updated, try Default.renameKey(&s0, "src", "src", false));
    try std.testing.expectEqual(Status.already_exists, try Default.renameKey(&s0, "src", "src", true));
    try std.testing.expectEqual(src_v, Default.watchVersion(&s0, "src"));
    try std.testing.expectEqual(Status.created, try Default.renameKey(&s0, "src", "dst", false));
    try std.testing.expect(!Default.exists(&s0, "src"));
    try std.testing.expect(Default.watchVersion(&s0, "src") != src_v);
    try std.testing.expect(Default.watchVersion(&s0, "dst") != dst_before);
    try std.testing.expectEqual(Status.found, Default.readString(&s0, "dst", &out));
    try std.testing.expectEqualStrings("value", out.value);
    try std.testing.expectEqual(@as(?i64, 9000), out.expire_at_ms);

    _ = try Default.upsertString(&s0, "other", .{ .value = "o" });
    try std.testing.expectEqual(Status.already_exists, try Default.renameKey(&s0, "other", "dst", true));
    try std.testing.expectEqual(Status.updated, try Default.renameKey(&s0, "other", "dst", false));
    try std.testing.expect(!Default.exists(&s0, "other"));
    try std.testing.expectEqual(Status.found, Default.readString(&s0, "dst", &out));
    try std.testing.expectEqualStrings("o", out.value);
    try std.testing.expectEqual(@as(?i64, null), out.expire_at_ms);

    // copyKey: cross-db copy keeps TTL and does not bump the source version.
    _ = try Default.upsertString(&s0, "src2", .{ .value = "v2", .expire_at_ms = 8000 });
    const src2_v = Default.watchVersion(&s0, "src2");
    const copy_dst_v = Default.watchVersion(&s1, "copy1");
    try std.testing.expectEqual(Status.not_found, try Default.copyKey(&s0, &s1, "missing", "copy1", false));
    try std.testing.expectEqual(Status.created, try Default.copyKey(&s0, &s1, "src2", "copy1", false));
    try std.testing.expectEqual(src2_v, Default.watchVersion(&s0, "src2"));
    try std.testing.expect(Default.watchVersion(&s1, "copy1") != copy_dst_v);
    try std.testing.expectEqual(Status.found, Default.readString(&s1, "copy1", &out));
    try std.testing.expectEqualStrings("v2", out.value);
    try std.testing.expectEqual(@as(?i64, 8000), out.expire_at_ms);
    try std.testing.expectEqual(Status.already_exists, try Default.copyKey(&s0, &s1, "src2", "copy1", false));
    _ = try Default.upsertString(&s0, "src2", .{ .value = "v2b", .expire_at_ms = 8000 });
    try std.testing.expectEqual(Status.updated, try Default.copyKey(&s0, &s1, "src2", "copy1", true));
    try std.testing.expectEqual(Status.found, Default.readString(&s1, "copy1", &out));
    try std.testing.expectEqualStrings("v2b", out.value);
    try std.testing.expectEqual(@as(?i64, 8000), out.expire_at_ms);

    // copyKey deep-copies compound values.
    var list_val: std.ArrayList([]u8) = .empty;
    try list_val.append(alloc, try alloc.dupe(u8, "a"));
    try list_val.append(alloc, try alloc.dupe(u8, "b"));
    try st.db(0).putEntry("clist", .{ .value = .{ .list = list_val }, .expire_at = 6000 });
    try std.testing.expectEqual(Status.created, try Default.copyKey(&s0, &s1, "clist", "clist_copy", false));
    try std.testing.expectEqual(ValueType.list, Default.valueType(&s1, "clist_copy"));
    try std.testing.expectEqual(ValueType.list, Default.valueType(&s0, "clist"));
    switch (st.db(1).getEntry("clist_copy", 1000).?.value) {
        .list => |l| {
            try std.testing.expectEqual(@as(usize, 2), l.items.len);
            try std.testing.expectEqualStrings("a", l.items[0]);
            try std.testing.expectEqualStrings("b", l.items[1]);
        },
        else => try std.testing.expect(false),
    }

    // moveKey: moves across databases, bumps both versions, rejects conflicts.
    _ = try Default.upsertString(&s0, "mv", .{ .value = "m", .expire_at_ms = 7000 });
    const mv_v0 = Default.watchVersion(&s0, "mv");
    const mv_dst_v0 = Default.watchVersion(&s1, "mv");
    try std.testing.expectEqual(Status.not_found, try Default.moveKey(&s0, &s1, "missing"));
    try std.testing.expectEqual(Status.created, try Default.moveKey(&s0, &s1, "mv"));
    try std.testing.expect(!Default.exists(&s0, "mv"));
    try std.testing.expect(Default.watchVersion(&s0, "mv") != mv_v0);
    try std.testing.expect(Default.watchVersion(&s1, "mv") != mv_dst_v0);
    try std.testing.expectEqual(Status.found, Default.readString(&s1, "mv", &out));
    try std.testing.expectEqualStrings("m", out.value);
    try std.testing.expectEqual(@as(?i64, 7000), out.expire_at_ms);
    try std.testing.expectEqual(Status.not_found, try Default.moveKey(&s0, &s1, "mv"));
    _ = try Default.upsertString(&s0, "mv", .{ .value = "second" });
    try std.testing.expectEqual(Status.already_exists, try Default.moveKey(&s0, &s1, "mv"));
    try std.testing.expect(Default.exists(&s0, "mv"));
}

test "garnet api zset lifecycle, overwrite, deletion and expiry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("geo:z");
    g.addKey("geo:str");
    g.addKey("geo:exp");
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var zout = ZSetOutput{};
    var sout = StringOutput{};

    // Missing key returns .not_found with an empty, non-owning output.
    try std.testing.expectEqual(Status.not_found, try Default.readZSet(&sess, alloc, "geo:z", &zout));
    try std.testing.expectEqual(@as(usize, 0), zout.entries.len);
    try std.testing.expectEqual(@as(?i64, null), zout.expire_at_ms);
    zout.deinit(alloc);

    // Creating a zset copies members, bumps the version and keeps TTL metadata.
    const seed = [_]ZSetEntry{
        .{ .member = "Palermo", .score = 3479099956230698.0 },
        .{ .member = "Catania", .score = 3479099956230699.0 },
    };
    const v0 = Default.watchVersion(&sess, "geo:z");
    try std.testing.expectEqual(Status.created, try Default.upsertZSet(&sess, "geo:z", .{ .entries = &seed, .expire_at_ms = 9000 }));
    try std.testing.expect(Default.watchVersion(&sess, "geo:z") != v0);
    try std.testing.expectEqual(ValueType.zset, Default.valueType(&sess, "geo:z"));
    try std.testing.expectEqual(Status.found, try Default.readZSet(&sess, alloc, "geo:z", &zout));
    try std.testing.expectEqual(@as(usize, 2), zout.entries.len);
    // readZSet returns entries sorted by member.
    try std.testing.expectEqualStrings("Catania", zout.entries[0].member);
    try std.testing.expectEqual(@as(f64, 3479099956230699.0), zout.entries[0].score);
    try std.testing.expectEqualStrings("Palermo", zout.entries[1].member);
    try std.testing.expectEqual(@as(?i64, 9000), zout.expire_at_ms);
    zout.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), zout.entries.len);

    // Updating replaces the whole member set and uses the requested TTL.
    const updated = [_]ZSetEntry{.{ .member = "Palermo", .score = 7.5 }};
    const v1 = Default.watchVersion(&sess, "geo:z");
    try std.testing.expectEqual(Status.updated, try Default.upsertZSet(&sess, "geo:z", .{ .entries = &updated, .expire_at_ms = 4000 }));
    try std.testing.expect(Default.watchVersion(&sess, "geo:z") != v1);
    try std.testing.expectEqual(Status.found, try Default.readZSet(&sess, alloc, "geo:z", &zout));
    try std.testing.expectEqual(@as(usize, 1), zout.entries.len);
    try std.testing.expectEqualStrings("Palermo", zout.entries[0].member);
    try std.testing.expectEqual(@as(f64, 7.5), zout.entries[0].score);
    try std.testing.expectEqual(@as(?i64, 4000), zout.expire_at_ms);
    zout.deinit(alloc);

    // A non-zset key yields .wrong_type unless overwrite is requested.
    _ = try Default.upsertString(&sess, "geo:str", .{ .value = "text", .expire_at_ms = 8000 });
    try std.testing.expectEqual(Status.wrong_type, try Default.readZSet(&sess, alloc, "geo:str", &zout));
    try std.testing.expectEqual(@as(usize, 0), zout.entries.len);
    try std.testing.expectEqual(Status.wrong_type, try Default.upsertZSet(&sess, "geo:str", .{ .entries = &updated }));
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "geo:str"));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, "geo:str", &sout));
    try std.testing.expectEqualStrings("text", sout.value);
    try std.testing.expectEqual(Status.updated, try Default.upsertZSet(&sess, "geo:str", .{ .entries = &updated, .overwrite = true }));
    try std.testing.expectEqual(ValueType.zset, Default.valueType(&sess, "geo:str"));
    try std.testing.expectEqual(Status.found, try Default.readZSet(&sess, alloc, "geo:str", &zout));
    try std.testing.expectEqual(@as(?i64, null), zout.expire_at_ms);
    zout.deinit(alloc);

    // Empty entries delete the destination of any type and bump its version;
    // deleting a missing key reports .not_found.
    _ = try Default.upsertString(&sess, "geo:str", .{ .value = "again", .overwrite = true });
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "geo:str"));
    const v2 = Default.watchVersion(&sess, "geo:str");
    try std.testing.expectEqual(Status.deleted, try Default.upsertZSet(&sess, "geo:str", .{ .entries = &.{} }));
    try std.testing.expect(Default.watchVersion(&sess, "geo:str") != v2);
    try std.testing.expect(!Default.exists(&sess, "geo:str"));
    try std.testing.expectEqual(Status.not_found, try Default.upsertZSet(&sess, "geo:missing", .{ .entries = &.{} }));

    // Expiry is honored through the session timestamp.
    try std.testing.expectEqual(Status.created, try Default.upsertZSet(&sess, "geo:exp", .{ .entries = &updated, .expire_at_ms = 1500 }));
    try std.testing.expectEqual(Status.found, try Default.readZSet(&sess, alloc, "geo:exp", &zout));
    zout.deinit(alloc);
    sess.setNow(1600);
    try std.testing.expectEqual(Status.not_found, try Default.readZSet(&sess, alloc, "geo:exp", &zout));
    try std.testing.expectEqual(@as(usize, 0), zout.entries.len);
}

test "garnet api list lifecycle, overwrite, deletion and expiry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("list:a");
    g.addKey("list:str");
    g.addKey("list:exp");
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var lout = ListOutput{};
    var sout = StringOutput{};

    // Missing key returns .not_found with an empty, non-owning output.
    try std.testing.expectEqual(Status.not_found, try Default.readList(&sess, alloc, "list:a", &lout));
    try std.testing.expectEqual(@as(usize, 0), lout.items.len);
    try std.testing.expectEqual(@as(?i64, null), lout.expire_at_ms);
    lout.deinit(alloc);

    // Creating a list copies items in order, bumps the version and keeps TTL.
    const seed = [_][]const u8{ "a", "b", "c" };
    const v0 = Default.watchVersion(&sess, "list:a");
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "list:a", .{ .items = &seed, .expire_at_ms = 9000 }));
    try std.testing.expect(Default.watchVersion(&sess, "list:a") != v0);
    try std.testing.expectEqual(ValueType.list, Default.valueType(&sess, "list:a"));
    try std.testing.expectEqual(Status.found, try Default.readList(&sess, alloc, "list:a", &lout));
    try std.testing.expectEqual(@as(usize, 3), lout.items.len);
    try std.testing.expectEqualStrings("a", lout.items[0]);
    try std.testing.expectEqualStrings("b", lout.items[1]);
    try std.testing.expectEqualStrings("c", lout.items[2]);
    try std.testing.expectEqual(@as(?i64, 9000), lout.expire_at_ms);
    lout.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), lout.items.len);
    try std.testing.expectEqual(@as(?i64, null), lout.expire_at_ms);

    // Updating replaces the whole list and uses the requested TTL.
    const updated = [_][]const u8{ "x", "y" };
    const v1 = Default.watchVersion(&sess, "list:a");
    try std.testing.expectEqual(Status.updated, try Default.upsertList(&sess, "list:a", .{ .items = &updated, .expire_at_ms = 4000 }));
    try std.testing.expect(Default.watchVersion(&sess, "list:a") != v1);
    try std.testing.expectEqual(Status.found, try Default.readList(&sess, alloc, "list:a", &lout));
    try std.testing.expectEqual(@as(usize, 2), lout.items.len);
    try std.testing.expectEqualStrings("x", lout.items[0]);
    try std.testing.expectEqualStrings("y", lout.items[1]);
    try std.testing.expectEqual(@as(?i64, 4000), lout.expire_at_ms);
    lout.deinit(alloc);

    // A non-list key yields .wrong_type unless overwrite is requested.
    _ = try Default.upsertString(&sess, "list:str", .{ .value = "text", .expire_at_ms = 8000 });
    try std.testing.expectEqual(Status.wrong_type, try Default.readList(&sess, alloc, "list:str", &lout));
    try std.testing.expectEqual(@as(usize, 0), lout.items.len);
    try std.testing.expectEqual(Status.wrong_type, try Default.upsertList(&sess, "list:str", .{ .items = &updated }));
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "list:str"));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, "list:str", &sout));
    try std.testing.expectEqualStrings("text", sout.value);
    try std.testing.expectEqual(Status.updated, try Default.upsertList(&sess, "list:str", .{ .items = &updated, .overwrite = true }));
    try std.testing.expectEqual(ValueType.list, Default.valueType(&sess, "list:str"));
    try std.testing.expectEqual(Status.found, try Default.readList(&sess, alloc, "list:str", &lout));
    try std.testing.expectEqual(@as(?i64, null), lout.expire_at_ms);
    try std.testing.expectEqual(@as(usize, 2), lout.items.len);
    lout.deinit(alloc);

    // Empty items delete the destination of any type and bump its version;
    // deleting a missing key reports .not_found.
    _ = try Default.upsertString(&sess, "list:str", .{ .value = "again", .overwrite = true });
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "list:str"));
    const v2 = Default.watchVersion(&sess, "list:str");
    try std.testing.expectEqual(Status.deleted, try Default.upsertList(&sess, "list:str", .{ .items = &.{} }));
    try std.testing.expect(Default.watchVersion(&sess, "list:str") != v2);
    try std.testing.expect(!Default.exists(&sess, "list:str"));
    try std.testing.expectEqual(Status.not_found, try Default.upsertList(&sess, "list:missing", .{ .items = &.{} }));

    // Expiry is honored through the session timestamp.
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "list:exp", .{ .items = &updated, .expire_at_ms = 1500 }));
    try std.testing.expectEqual(Status.found, try Default.readList(&sess, alloc, "list:exp", &lout));
    lout.deinit(alloc);
    sess.setNow(1600);
    try std.testing.expectEqual(Status.not_found, try Default.readList(&sess, alloc, "list:exp", &lout));
    try std.testing.expectEqual(@as(usize, 0), lout.items.len);
}

test "garnet api set lifecycle, overwrite, deletion and expiry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("set:a");
    g.addKey("set:str");
    g.addKey("set:exp");
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var mout = SetOutput{};
    var sout = StringOutput{};

    // Missing key returns .not_found with an empty, non-owning output.
    try std.testing.expectEqual(Status.not_found, try Default.readSet(&sess, alloc, "set:a", &mout));
    try std.testing.expectEqual(@as(usize, 0), mout.members.len);
    try std.testing.expectEqual(@as(?i64, null), mout.expire_at_ms);
    mout.deinit(alloc);

    // Creating a set copies members, bumps the version and keeps TTL.
    const seed = [_][]const u8{ "beta", "alpha", "gamma" };
    const v0 = Default.watchVersion(&sess, "set:a");
    try std.testing.expectEqual(Status.created, try Default.upsertSet(&sess, "set:a", .{ .members = &seed, .expire_at_ms = 9000 }));
    try std.testing.expect(Default.watchVersion(&sess, "set:a") != v0);
    try std.testing.expectEqual(ValueType.set, Default.valueType(&sess, "set:a"));
    try std.testing.expectEqual(Status.found, try Default.readSet(&sess, alloc, "set:a", &mout));
    // readSet returns members sorted lexicographically.
    try std.testing.expectEqual(@as(usize, 3), mout.members.len);
    try std.testing.expectEqualStrings("alpha", mout.members[0]);
    try std.testing.expectEqualStrings("beta", mout.members[1]);
    try std.testing.expectEqualStrings("gamma", mout.members[2]);
    try std.testing.expectEqual(@as(?i64, 9000), mout.expire_at_ms);
    mout.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), mout.members.len);
    try std.testing.expectEqual(@as(?i64, null), mout.expire_at_ms);

    // Updating replaces the whole member set and uses the requested TTL.
    const updated = [_][]const u8{"z"};
    const v1 = Default.watchVersion(&sess, "set:a");
    try std.testing.expectEqual(Status.updated, try Default.upsertSet(&sess, "set:a", .{ .members = &updated, .expire_at_ms = 4000 }));
    try std.testing.expect(Default.watchVersion(&sess, "set:a") != v1);
    try std.testing.expectEqual(Status.found, try Default.readSet(&sess, alloc, "set:a", &mout));
    try std.testing.expectEqual(@as(usize, 1), mout.members.len);
    try std.testing.expectEqualStrings("z", mout.members[0]);
    try std.testing.expectEqual(@as(?i64, 4000), mout.expire_at_ms);
    mout.deinit(alloc);

    // A non-set key yields .wrong_type unless overwrite is requested.
    _ = try Default.upsertString(&sess, "set:str", .{ .value = "text", .expire_at_ms = 8000 });
    try std.testing.expectEqual(Status.wrong_type, try Default.readSet(&sess, alloc, "set:str", &mout));
    try std.testing.expectEqual(@as(usize, 0), mout.members.len);
    try std.testing.expectEqual(Status.wrong_type, try Default.upsertSet(&sess, "set:str", .{ .members = &updated }));
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "set:str"));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, "set:str", &sout));
    try std.testing.expectEqualStrings("text", sout.value);
    try std.testing.expectEqual(Status.updated, try Default.upsertSet(&sess, "set:str", .{ .members = &updated, .overwrite = true }));
    try std.testing.expectEqual(ValueType.set, Default.valueType(&sess, "set:str"));
    try std.testing.expectEqual(Status.found, try Default.readSet(&sess, alloc, "set:str", &mout));
    try std.testing.expectEqual(@as(?i64, null), mout.expire_at_ms);
    try std.testing.expectEqual(@as(usize, 1), mout.members.len);
    mout.deinit(alloc);

    // Empty members delete the destination of any type and bump its version;
    // deleting a missing key reports .not_found.
    _ = try Default.upsertString(&sess, "set:str", .{ .value = "again", .overwrite = true });
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "set:str"));
    const v2 = Default.watchVersion(&sess, "set:str");
    try std.testing.expectEqual(Status.deleted, try Default.upsertSet(&sess, "set:str", .{ .members = &.{} }));
    try std.testing.expect(Default.watchVersion(&sess, "set:str") != v2);
    try std.testing.expect(!Default.exists(&sess, "set:str"));
    try std.testing.expectEqual(Status.not_found, try Default.upsertSet(&sess, "set:missing", .{ .members = &.{} }));

    // Expiry is honored through the session timestamp.
    try std.testing.expectEqual(Status.created, try Default.upsertSet(&sess, "set:exp", .{ .members = &updated, .expire_at_ms = 1500 }));
    try std.testing.expectEqual(Status.found, try Default.readSet(&sess, alloc, "set:exp", &mout));
    mout.deinit(alloc);
    sess.setNow(1600);
    try std.testing.expectEqual(Status.not_found, try Default.readSet(&sess, alloc, "set:exp", &mout));
    try std.testing.expectEqual(@as(usize, 0), mout.members.len);
}

test "garnet api hash lifecycle, overwrite, deletion and expiry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("hash:a");
    g.addKey("hash:str");
    g.addKey("hash:exp");
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var hout = HashOutput{};
    var sout = StringOutput{};

    // Missing key returns .not_found with an empty, non-owning output.
    try std.testing.expectEqual(Status.not_found, try Default.readHash(&sess, alloc, "hash:a", &hout));
    try std.testing.expectEqual(@as(usize, 0), hout.entries.len);
    try std.testing.expectEqual(@as(?i64, null), hout.expire_at_ms);
    hout.deinit(alloc);

    // Creating a hash copies fields/values, sorts by field and keeps TTL.
    const seed = [_]HashEntry{
        .{ .field = "beta", .value = "2" },
        .{ .field = "alpha", .value = "1" },
    };
    const v0 = Default.watchVersion(&sess, "hash:a");
    try std.testing.expectEqual(Status.created, try Default.upsertHash(&sess, "hash:a", .{ .entries = &seed, .expire_at_ms = 9000 }));
    try std.testing.expect(Default.watchVersion(&sess, "hash:a") != v0);
    try std.testing.expectEqual(ValueType.hash, Default.valueType(&sess, "hash:a"));
    try std.testing.expectEqual(Status.found, try Default.readHash(&sess, alloc, "hash:a", &hout));
    try std.testing.expectEqual(@as(usize, 2), hout.entries.len);
    try std.testing.expectEqualStrings("alpha", hout.entries[0].field);
    try std.testing.expectEqualStrings("1", hout.entries[0].value);
    try std.testing.expectEqualStrings("beta", hout.entries[1].field);
    try std.testing.expectEqual(@as(?i64, 9000), hout.expire_at_ms);
    hout.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), hout.entries.len);
    try std.testing.expectEqual(@as(?i64, null), hout.expire_at_ms);

    // Updating replaces the whole hash and uses the requested TTL.
    const updated = [_]HashEntry{.{ .field = "x", .value = "y" }};
    const v1 = Default.watchVersion(&sess, "hash:a");
    try std.testing.expectEqual(Status.updated, try Default.upsertHash(&sess, "hash:a", .{ .entries = &updated, .expire_at_ms = 4000 }));
    try std.testing.expect(Default.watchVersion(&sess, "hash:a") != v1);
    try std.testing.expectEqual(Status.found, try Default.readHash(&sess, alloc, "hash:a", &hout));
    try std.testing.expectEqual(@as(usize, 1), hout.entries.len);
    try std.testing.expectEqualStrings("x", hout.entries[0].field);
    try std.testing.expectEqualStrings("y", hout.entries[0].value);
    try std.testing.expectEqual(@as(?i64, 4000), hout.expire_at_ms);
    hout.deinit(alloc);

    // A non-hash key yields .wrong_type unless overwrite is requested.
    _ = try Default.upsertString(&sess, "hash:str", .{ .value = "text", .expire_at_ms = 8000 });
    try std.testing.expectEqual(Status.wrong_type, try Default.readHash(&sess, alloc, "hash:str", &hout));
    try std.testing.expectEqual(@as(usize, 0), hout.entries.len);
    try std.testing.expectEqual(Status.wrong_type, try Default.upsertHash(&sess, "hash:str", .{ .entries = &updated }));
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "hash:str"));
    try std.testing.expectEqual(Status.found, Default.readString(&sess, "hash:str", &sout));
    try std.testing.expectEqualStrings("text", sout.value);
    try std.testing.expectEqual(Status.updated, try Default.upsertHash(&sess, "hash:str", .{ .entries = &updated, .overwrite = true }));
    try std.testing.expectEqual(ValueType.hash, Default.valueType(&sess, "hash:str"));
    try std.testing.expectEqual(Status.found, try Default.readHash(&sess, alloc, "hash:str", &hout));
    try std.testing.expectEqual(@as(?i64, null), hout.expire_at_ms);
    try std.testing.expectEqual(@as(usize, 1), hout.entries.len);
    hout.deinit(alloc);

    // Empty entries delete the destination of any type and bump its version;
    // deleting a missing key reports .not_found.
    _ = try Default.upsertString(&sess, "hash:str", .{ .value = "again", .overwrite = true });
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "hash:str"));
    const v2 = Default.watchVersion(&sess, "hash:str");
    try std.testing.expectEqual(Status.deleted, try Default.upsertHash(&sess, "hash:str", .{ .entries = &.{} }));
    try std.testing.expect(Default.watchVersion(&sess, "hash:str") != v2);
    try std.testing.expect(!Default.exists(&sess, "hash:str"));
    try std.testing.expectEqual(Status.not_found, try Default.upsertHash(&sess, "hash:missing", .{ .entries = &.{} }));

    // Expiry is honored through the session timestamp.
    try std.testing.expectEqual(Status.created, try Default.upsertHash(&sess, "hash:exp", .{ .entries = &updated, .expire_at_ms = 1500 }));
    try std.testing.expectEqual(Status.found, try Default.readHash(&sess, alloc, "hash:exp", &hout));
    hout.deinit(alloc);
    sess.setNow(1600);
    try std.testing.expectEqual(Status.not_found, try Default.readHash(&sess, alloc, "hash:exp", &hout));
    try std.testing.expectEqual(@as(usize, 0), hout.entries.len);
}

test "garnet api keyspace control and stats" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 4);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("ks:a");
    g.addKey("ks:b");
    g.lock();
    defer g.unlock();

    var sess0 = StorageSession.init(&st, 0, 1000);
    var sess3 = StorageSession.init(&st, 3, 1000);
    try std.testing.expectEqual(@as(usize, 4), Default.dbCount(&sess0));

    try std.testing.expectEqual(Status.created, try Default.upsertString(&sess0, "ks:a", .{ .value = "alpha" }));
    try std.testing.expectEqual(Status.created, try Default.upsertString(&sess0, "ks:b", .{ .value = "beta", .expire_at_ms = 5000 }));
    try std.testing.expectEqual(Status.created, try Default.upsertString(&sess3, "ks:a", .{ .value = "other" }));

    var stats = DbStats{};
    try std.testing.expectEqual(Status.found, Default.dbStats(&sess0, 0, &stats));
    try std.testing.expectEqual(@as(usize, 2), stats.keys);
    try std.testing.expectEqual(@as(usize, 1), stats.expires);
    try std.testing.expectEqual(Status.found, Default.dbStats(&sess0, 3, &stats));
    try std.testing.expectEqual(@as(usize, 1), stats.keys);
    try std.testing.expectEqual(@as(usize, 0), stats.expires);
    try std.testing.expectEqual(Status.not_found, Default.dbStats(&sess0, 4, &stats));

    // keyInfo reports type, expiry and an approximate memory footprint.
    var info: KeyInfo = .{};
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess0, "ks:a", &info));
    try std.testing.expectEqual(ValueType.string, info.value_type);
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    try std.testing.expect(info.memory_bytes >= 64 + "alpha".len);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess0, "ks:b", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);

    // flushDb clears only the session database.
    Default.flushDb(&sess0);
    try std.testing.expectEqual(@as(usize, 0), Default.liveCount(&sess0));
    try std.testing.expectEqual(@as(usize, 1), Default.liveCount(&sess3));
    try std.testing.expect(Default.exists(&sess3, "ks:a"));

    // flushAll clears every logical database.
    Default.flushAll(&sess0);
    try std.testing.expectEqual(@as(usize, 0), Default.liveCount(&sess0));
    try std.testing.expectEqual(@as(usize, 0), Default.liveCount(&sess3));
}

test "garnet api incremental hash writes preserve ttl and versions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    g.addKey("ih:key");
    g.addKey("ih:str");
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var value: ?[]const u8 = null;
    var len: usize = 0;

    // Missing key: both lookups report .not_found and zero the outputs.
    try std.testing.expectEqual(Status.not_found, Default.hashField(&sess, "ih:key", "a", &value));
    try std.testing.expectEqual(@as(?[]const u8, null), value);
    try std.testing.expectEqual(Status.not_found, Default.hashLen(&sess, "ih:key", &len));
    try std.testing.expectEqual(@as(usize, 0), len);

    // Creating with duplicate fields counts distinct additions once and
    // keeps the last value; the key is created and bumped once.
    const seed = [_]HashEntry{
        .{ .field = "a", .value = "1" },
        .{ .field = "b", .value = "2" },
        .{ .field = "a", .value = "3" },
    };
    const v0 = Default.watchVersion(&sess, "ih:key");
    const created = try Default.hashSetFields(&sess, "ih:key", &seed);
    try std.testing.expectEqual(HashSetStatus.created, created.status);
    try std.testing.expectEqual(@as(usize, 2), created.added);
    try std.testing.expect(Default.watchVersion(&sess, "ih:key") != v0);
    try std.testing.expectEqual(Status.found, Default.hashLen(&sess, "ih:key", &len));
    try std.testing.expectEqual(@as(usize, 2), len);
    try std.testing.expectEqual(Status.found, Default.hashField(&sess, "ih:key", "a", &value));
    try std.testing.expectEqualStrings("3", value.?);

    // Setting identical values still reports .updated and bumps the key
    // version, matching Redis HSET's unconditional modification signal.
    const v1 = Default.watchVersion(&sess, "ih:key");
    const same_entries = [_]HashEntry{
        .{ .field = "a", .value = "3" },
        .{ .field = "b", .value = "2" },
    };
    const same = try Default.hashSetFields(&sess, "ih:key", &same_entries);
    try std.testing.expectEqual(HashSetStatus.updated, same.status);
    try std.testing.expectEqual(@as(usize, 0), same.added);
    const v_same = Default.watchVersion(&sess, "ih:key");
    try std.testing.expect(v_same != v1);

    // Mixed update/add flips one value and adds one field, bumping version.
    const mix = [_]HashEntry{
        .{ .field = "a", .value = "9" },
        .{ .field = "c", .value = "4" },
    };
    const updated = try Default.hashSetFields(&sess, "ih:key", &mix);
    try std.testing.expectEqual(HashSetStatus.updated, updated.status);
    try std.testing.expectEqual(@as(usize, 1), updated.added);
    try std.testing.expect(Default.watchVersion(&sess, "ih:key") != v_same);
    try std.testing.expectEqual(Status.found, Default.hashLen(&sess, "ih:key", &len));
    try std.testing.expectEqual(@as(usize, 3), len);

    // An existing TTL survives incremental writes.
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "ih:key", 5000));
    const exp = [_]HashEntry{.{ .field = "d", .value = "5" }};
    try std.testing.expectEqual(HashSetStatus.updated, (try Default.hashSetFields(&sess, "ih:key", &exp)).status);
    var hout = HashOutput{};
    try std.testing.expectEqual(Status.found, try Default.readHash(&sess, alloc, "ih:key", &hout));
    try std.testing.expectEqual(@as(?i64, 5000), hout.expire_at_ms);
    hout.deinit(alloc);

    // A non-hash key refuses writes and deletes without being modified.
    _ = try Default.upsertString(&sess, "ih:str", .{ .value = "text" });
    try std.testing.expectEqual(HashSetStatus.wrong_type, (try Default.hashSetFields(&sess, "ih:str", &seed)).status);
    try std.testing.expectEqual(Status.wrong_type, Default.hashField(&sess, "ih:str", "a", &value));
    try std.testing.expectEqual(Status.wrong_type, Default.hashLen(&sess, "ih:str", &len));
    try std.testing.expectEqual(HashDeleteStatus.wrong_type, Default.hashDeleteFields(&sess, "ih:str", &.{"a"}).status);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "ih:str"));

    // Deleting missing fields leaves the hash and version untouched.
    const v2 = Default.watchVersion(&sess, "ih:key");
    const none = Default.hashDeleteFields(&sess, "ih:key", &.{"zzz"});
    try std.testing.expectEqual(HashDeleteStatus.unchanged, none.status);
    try std.testing.expectEqual(@as(usize, 0), none.removed);
    try std.testing.expectEqual(v2, Default.watchVersion(&sess, "ih:key"));

    // Deleting a subset reports duplicates once and bumps the version.
    const v3 = Default.watchVersion(&sess, "ih:key");
    const partial = Default.hashDeleteFields(&sess, "ih:key", &.{ "a", "a", "missing" });
    try std.testing.expectEqual(HashDeleteStatus.updated, partial.status);
    try std.testing.expectEqual(@as(usize, 1), partial.removed);
    try std.testing.expect(Default.watchVersion(&sess, "ih:key") != v3);
    try std.testing.expectEqual(Status.found, Default.hashField(&sess, "ih:key", "a", &value));
    try std.testing.expectEqual(@as(?[]const u8, null), value);

    // Deleting the last fields removes the key entirely.
    const rest = Default.hashDeleteFields(&sess, "ih:key", &.{ "b", "c", "d" });
    try std.testing.expectEqual(HashDeleteStatus.deleted, rest.status);
    try std.testing.expectEqual(@as(usize, 3), rest.removed);
    try std.testing.expect(!Default.exists(&sess, "ih:key"));
    try std.testing.expectEqual(HashDeleteStatus.not_found, Default.hashDeleteFields(&sess, "ih:key", &.{"b"}).status);
}

test "garnet api incremental list writes preserve ttl and versions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "il:l", "il:rem", "il:trim", "il:src", "il:dst", "il:str" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var len: usize = 0;
    var value: ?[]const u8 = null;
    var item: ?[]u8 = null;

    // Missing key lookups.
    try std.testing.expectEqual(Status.not_found, Default.listLen(&sess, "il:l", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.not_found, Default.listIndex(&sess, "il:l", 0, &value));
    try std.testing.expectEqual(@as(?[]const u8, null), value);
    const missing_x = try Default.listPush(&sess, "il:l", &.{"x"}, true, true);
    try std.testing.expectEqual(ListPushStatus.missing, missing_x.status);
    try std.testing.expect(!Default.exists(&sess, "il:l"));

    // LPUSH argument order: LPUSH l a b c => c b a.
    const v0 = Default.watchVersion(&sess, "il:l");
    const created = try Default.listPush(&sess, "il:l", &.{ "a", "b", "c" }, true, false);
    try std.testing.expectEqual(ListPushStatus.created, created.status);
    try std.testing.expectEqual(@as(usize, 3), created.len);
    try std.testing.expect(Default.watchVersion(&sess, "il:l") != v0);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:l", 0, &value));
    try std.testing.expectEqualStrings("c", value.?);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:l", -1, &value));
    try std.testing.expectEqualStrings("a", value.?);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:l", 10, &value));
    try std.testing.expectEqual(@as(?[]const u8, null), value);

    // Existing TTL survives pushes and indexed/anchored writes.
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "il:l", 5000));
    const updated = try Default.listPush(&sess, "il:l", &.{ "d", "e" }, false, false);
    try std.testing.expectEqual(ListPushStatus.updated, updated.status);
    try std.testing.expectEqual(@as(usize, 5), updated.len);
    var info: KeyInfo = .{};
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "il:l", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);

    // LSET bumps the version even when writing the same value (Redis LSET).
    const v_lset = Default.watchVersion(&sess, "il:l");
    try std.testing.expectEqual(ListSetStatus.updated, try Default.listSet(&sess, "il:l", 1, "b"));
    try std.testing.expect(Default.watchVersion(&sess, "il:l") != v_lset);
    try std.testing.expectEqual(ListSetStatus.out_of_range, try Default.listSet(&sess, "il:l", 99, "x"));
    try std.testing.expectEqual(ListSetStatus.not_found, try Default.listSet(&sess, "il:missing", 0, "x"));
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:l", 1, &value));
    try std.testing.expectEqualStrings("b", value.?);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:l", -1, &value));
    try std.testing.expectEqualStrings("e", value.?);

    // LINSERT before/after the first pivot; missing pivot leaves version alone.
    const inserted = try Default.listInsert(&sess, "il:l", true, "b", "X");
    try std.testing.expectEqual(ListInsertStatus.inserted, inserted.status);
    try std.testing.expectEqual(@as(usize, 6), inserted.len);
    try std.testing.expectEqual(ListInsertStatus.pivot_not_found, (try Default.listInsert(&sess, "il:l", false, "zzz", "Q")).status);
    try std.testing.expectEqual(ListInsertStatus.not_found, (try Default.listInsert(&sess, "il:missing", false, "a", "Q")).status);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:l", 1, &value));
    try std.testing.expectEqualStrings("X", value.?);

    // LREM: count 0 removes all matches; no match does not bump.
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "il:rem", .{ .items = &.{ "a", "b", "a", "c", "a" } }));
    const v_rem = Default.watchVersion(&sess, "il:rem");
    const none = Default.listRem(&sess, "il:rem", "zzz", 0);
    try std.testing.expectEqual(ListRemStatus.unchanged, none.status);
    try std.testing.expectEqual(v_rem, Default.watchVersion(&sess, "il:rem"));
    const all_a = Default.listRem(&sess, "il:rem", "a", 0);
    try std.testing.expectEqual(ListRemStatus.updated, all_a.status);
    try std.testing.expectEqual(@as(usize, 3), all_a.removed);
    try std.testing.expect(Default.watchVersion(&sess, "il:rem") != v_rem);
    try std.testing.expectEqual(Status.found, Default.listLen(&sess, "il:rem", &len));
    try std.testing.expectEqual(@as(usize, 2), len);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:rem", 0, &value));
    try std.testing.expectEqualStrings("b", value.?);
    try std.testing.expectEqual(ListRemStatus.not_found, Default.listRem(&sess, "il:missing", "a", 0).status);

    // LTRIM trims in place; full range still bumps; empty range deletes key.
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "il:trim", .{ .items = &.{ "a", "b", "c", "d" } }));
    try std.testing.expectEqual(Status.updated, Default.listTrim(&sess, "il:trim", 1, -2));
    try std.testing.expectEqual(Status.found, Default.listLen(&sess, "il:trim", &len));
    try std.testing.expectEqual(@as(usize, 2), len);
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:trim", 0, &value));
    try std.testing.expectEqualStrings("b", value.?);
    const v_trim = Default.watchVersion(&sess, "il:trim");
    try std.testing.expectEqual(Status.updated, Default.listTrim(&sess, "il:trim", 0, -1));
    try std.testing.expect(Default.watchVersion(&sess, "il:trim") != v_trim);
    try std.testing.expectEqual(Status.deleted, Default.listTrim(&sess, "il:trim", 5, 10));
    try std.testing.expect(!Default.exists(&sess, "il:trim"));
    try std.testing.expectEqual(Status.not_found, Default.listTrim(&sess, "il:trim", 0, 1));

    // LPOP/RPOP copy out in pop order and delete an emptied key.
    try std.testing.expectEqual(Status.updated, try Default.upsertList(&sess, "il:l", .{ .items = &.{ "x", "y", "z" } }));
    const v_pop = Default.watchVersion(&sess, "il:l");
    var lout = ListOutput{};
    try std.testing.expectEqual(Status.found, try Default.listPop(&sess, alloc, "il:l", true, 0, &lout));
    try std.testing.expectEqual(@as(usize, 0), lout.items.len);
    lout.deinit(alloc);
    try std.testing.expectEqual(v_pop, Default.watchVersion(&sess, "il:l"));
    try std.testing.expectEqual(Status.found, try Default.listPop(&sess, alloc, "il:l", true, 2, &lout));
    try std.testing.expectEqual(@as(usize, 2), lout.items.len);
    try std.testing.expectEqualStrings("x", lout.items[0]);
    try std.testing.expectEqualStrings("y", lout.items[1]);
    lout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPop(&sess, alloc, "il:l", false, null, &lout));
    try std.testing.expectEqual(@as(usize, 1), lout.items.len);
    try std.testing.expectEqualStrings("z", lout.items[0]);
    lout.deinit(alloc);
    try std.testing.expect(!Default.exists(&sess, "il:l"));
    try std.testing.expectEqual(Status.not_found, try Default.listPop(&sess, alloc, "il:l", true, null, &lout));

    // LMOVE cross-key and same-key rotation plus no-op detection.
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "il:src", .{ .items = &.{ "1", "2", "3" } }));
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "il:dst", .{ .items = &.{ "x", "y" } }));
    try std.testing.expectEqual(ListMoveStatus.moved, try Default.listMove(&sess, alloc, "il:src", "il:dst", false, true, &item));
    try std.testing.expectEqualStrings("3", item.?);
    alloc.free(item.?);
    item = null;
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:dst", 0, &value));
    try std.testing.expectEqualStrings("3", value.?);
    const v_noop = Default.watchVersion(&sess, "il:src");
    try std.testing.expectEqual(ListMoveStatus.no_op, try Default.listMove(&sess, alloc, "il:src", "il:src", true, true, &item));
    try std.testing.expectEqualStrings("1", item.?);
    alloc.free(item.?);
    item = null;
    try std.testing.expectEqual(v_noop, Default.watchVersion(&sess, "il:src"));
    try std.testing.expectEqual(ListMoveStatus.moved, try Default.listMove(&sess, alloc, "il:src", "il:src", true, false, &item));
    try std.testing.expectEqualStrings("1", item.?);
    alloc.free(item.?);
    item = null;
    // Move into a missing destination creates it with no TTL.
    try std.testing.expectEqual(Status.deleted, try Default.upsertList(&sess, "il:dst", .{ .items = &.{} }));
    try std.testing.expectEqual(ListMoveStatus.moved, try Default.listMove(&sess, alloc, "il:src", "il:dst", true, false, &item));
    try std.testing.expectEqualStrings("2", item.?);
    alloc.free(item.?);
    item = null;
    try std.testing.expectEqual(Status.found, Default.listIndex(&sess, "il:dst", 0, &value));
    try std.testing.expectEqualStrings("2", value.?);
    try std.testing.expectEqual(ListMoveStatus.not_found, try Default.listMove(&sess, alloc, "il:missing", "il:dst", true, true, &item));

    // Wrong types refuse every incremental list operation.
    _ = try Default.upsertString(&sess, "il:str", .{ .value = "text" });
    try std.testing.expectEqual(Status.wrong_type, Default.listLen(&sess, "il:str", &len));
    try std.testing.expectEqual(Status.wrong_type, Default.listIndex(&sess, "il:str", 0, &value));
    try std.testing.expectEqual(ListPushStatus.wrong_type, (try Default.listPush(&sess, "il:str", &.{"a"}, false, false)).status);
    try std.testing.expectEqual(ListSetStatus.wrong_type, try Default.listSet(&sess, "il:str", 0, "a"));
    try std.testing.expectEqual(ListRemStatus.wrong_type, Default.listRem(&sess, "il:str", "a", 0).status);
    try std.testing.expectEqual(Status.wrong_type, Default.listTrim(&sess, "il:str", 0, -1));
    try std.testing.expectEqual(ListInsertStatus.wrong_type, (try Default.listInsert(&sess, "il:str", true, "a", "b")).status);
    try std.testing.expectEqual(ListMoveStatus.wrong_type, try Default.listMove(&sess, alloc, "il:src", "il:str", true, true, &item));
    var pops = ListOutput{};
    try std.testing.expectEqual(Status.wrong_type, try Default.listPop(&sess, alloc, "il:str", true, null, &pops));
}

test "garnet api incremental set writes preserve ttl and versions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "is:s", "is:m1", "is:m2", "is:p", "is:str" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();

    var sess = StorageSession.init(&st, 0, 1000);
    var len: usize = 0;
    var member: bool = false;

    // Missing key lookups.
    try std.testing.expectEqual(Status.not_found, Default.setLen(&sess, "is:s", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.not_found, Default.setIsMember(&sess, "is:s", "a", &member));
    try std.testing.expect(!member);

    // SADD dedupes within a call and counts distinct additions.
    const v0 = Default.watchVersion(&sess, "is:s");
    const created = try Default.setAdd(&sess, "is:s", &.{ "a", "b", "a", "c" });
    try std.testing.expectEqual(SetAddStatus.created, created.status);
    try std.testing.expectEqual(@as(usize, 3), created.added);
    try std.testing.expect(Default.watchVersion(&sess, "is:s") != v0);
    try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "is:s", "a", &member));
    try std.testing.expect(member);
    try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "is:s", "z", &member));
    try std.testing.expect(!member);

    // Re-adding existing members is a no-op; new members bump and keep TTL.
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "is:s", 5000));
    const v_ttl = Default.watchVersion(&sess, "is:s");
    const same = try Default.setAdd(&sess, "is:s", &.{ "a", "b" });
    try std.testing.expectEqual(SetAddStatus.unchanged, same.status);
    try std.testing.expectEqual(@as(usize, 0), same.added);
    try std.testing.expectEqual(v_ttl, Default.watchVersion(&sess, "is:s"));
    const added = try Default.setAdd(&sess, "is:s", &.{ "a", "d", "d" });
    try std.testing.expectEqual(SetAddStatus.updated, added.status);
    try std.testing.expectEqual(@as(usize, 1), added.added);
    try std.testing.expect(Default.watchVersion(&sess, "is:s") != v_ttl);
    var info: KeyInfo = .{};
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "is:s", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);
    try std.testing.expectEqual(Status.found, Default.setLen(&sess, "is:s", &len));
    try std.testing.expectEqual(@as(usize, 4), len);

    // SREM bumps only when a member was removed; deleting the last removes key.
    const v2 = Default.watchVersion(&sess, "is:s");
    const none = Default.setRemove(&sess, "is:s", &.{ "zzz", "a" });
    try std.testing.expectEqual(SetRemoveStatus.updated, none.status);
    try std.testing.expectEqual(@as(usize, 1), none.removed);
    try std.testing.expect(Default.watchVersion(&sess, "is:s") != v2);
    const v2b = Default.watchVersion(&sess, "is:s");
    const unchanged = Default.setRemove(&sess, "is:s", &.{"a"});
    try std.testing.expectEqual(SetRemoveStatus.unchanged, unchanged.status);
    try std.testing.expectEqual(v2b, Default.watchVersion(&sess, "is:s"));
    try std.testing.expectEqual(SetRemoveStatus.not_found, Default.setRemove(&sess, "is:missing", &.{"a"}).status);

    // SMOVE moves between sets, validates destination type first, and deletes
    // an emptied source.
    const m1_created = try Default.setAdd(&sess, "is:m1", &.{ "a", "b" });
    try std.testing.expectEqual(SetAddStatus.created, m1_created.status);
    const m2_created = try Default.setAdd(&sess, "is:m2", &.{"c"});
    try std.testing.expectEqual(SetAddStatus.created, m2_created.status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "is:m2", 7000));
    try std.testing.expectEqual(SetMoveStatus.no_op, try Default.setMove(&sess, "is:m1", "is:m1", "a"));
    try std.testing.expectEqual(SetMoveStatus.absent, try Default.setMove(&sess, "is:m1", "is:m2", "zzz"));
    try std.testing.expectEqual(SetMoveStatus.moved, try Default.setMove(&sess, "is:m1", "is:m2", "a"));
    try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "is:m2", "a", &member));
    try std.testing.expect(member);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "is:m2", &info));
    try std.testing.expectEqual(@as(?i64, 7000), info.expire_at_ms);
    try std.testing.expectEqual(SetMoveStatus.moved, try Default.setMove(&sess, "is:m1", "is:m2", "b"));
    try std.testing.expect(!Default.exists(&sess, "is:m1"));
    // Moving to a missing destination creates it with no TTL.
    try std.testing.expectEqual(SetMoveStatus.moved, try Default.setMove(&sess, "is:m2", "is:m1", "c"));
    try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "is:m1", "c", &member));
    try std.testing.expect(member);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "is:m1", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);

    // SPOP selects randomly without snapshotting, respects count, and deletes
    // the key when all members are popped.
    const pop_created = try Default.setAdd(&sess, "is:p", &.{ "x", "y", "z" });
    try std.testing.expectEqual(SetAddStatus.created, pop_created.status);
    var sout = SetOutput{};
    const v_pop = Default.watchVersion(&sess, "is:p");
    try std.testing.expectEqual(Status.found, try Default.setPopRandom(&sess, alloc, "is:p", 0, 42, &sout));
    try std.testing.expectEqual(@as(usize, 0), sout.members.len);
    sout.deinit(alloc);
    try std.testing.expectEqual(v_pop, Default.watchVersion(&sess, "is:p"));
    try std.testing.expectEqual(Status.found, try Default.setPopRandom(&sess, alloc, "is:p", null, 42, &sout));
    try std.testing.expectEqual(@as(usize, 1), sout.members.len);
    try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "is:p", sout.members[0], &member));
    try std.testing.expect(!member);
    sout.deinit(alloc);
    try std.testing.expectEqual(Status.found, Default.setLen(&sess, "is:p", &len));
    try std.testing.expectEqual(@as(usize, 2), len);
    try std.testing.expectEqual(Status.found, try Default.setPopRandom(&sess, alloc, "is:p", 5, 99, &sout));
    try std.testing.expectEqual(@as(usize, 2), sout.members.len);
    sout.deinit(alloc);
    try std.testing.expect(!Default.exists(&sess, "is:p"));
    try std.testing.expectEqual(Status.not_found, try Default.setPopRandom(&sess, alloc, "is:p", null, 1, &sout));

    // Wrong types refuse incremental set operations without mutation.
    _ = try Default.upsertString(&sess, "is:str", .{ .value = "text" });
    try std.testing.expectEqual(Status.wrong_type, Default.setLen(&sess, "is:str", &len));
    try std.testing.expectEqual(Status.wrong_type, Default.setIsMember(&sess, "is:str", "a", &member));
    try std.testing.expectEqual(SetAddStatus.wrong_type, (try Default.setAdd(&sess, "is:str", &.{"a"})).status);
    try std.testing.expectEqual(SetRemoveStatus.wrong_type, Default.setRemove(&sess, "is:str", &.{"a"}).status);
    try std.testing.expectEqual(SetMoveStatus.wrong_type, try Default.setMove(&sess, "is:m1", "is:str", "c"));
    try std.testing.expectEqual(SetMoveStatus.wrong_type, try Default.setMove(&sess, "is:str", "is:m1", "a"));
    try std.testing.expectEqual(Status.wrong_type, try Default.setPopRandom(&sess, alloc, "is:str", null, 1, &sout));
    try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "is:m1", "c", &member));
    try std.testing.expect(member);
}

test "garnet api list range and pos read without full snapshot" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "ir:l", "ir:str" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    var view = ListRangeView{};
    try std.testing.expectEqual(Status.not_found, Default.listRange(&sess, "ir:l", 0, -1, &view));
    try std.testing.expectEqual(@as(usize, 0), view.items.len);
    var pout = ListPosOutput{};
    try std.testing.expectEqual(Status.not_found, try Default.listPos(&sess, alloc, "ir:l", "a", .{}, &pout));
    try std.testing.expectEqual(@as(usize, 0), pout.indices.len);
    pout.deinit(alloc);

    const items = [_][]const u8{ "a", "b", "a", "c", "a", "d" };
    try std.testing.expectEqual(Status.created, try Default.upsertList(&sess, "ir:l", .{ .items = &items }));
    const v0 = Default.watchVersion(&sess, "ir:l");

    try std.testing.expectEqual(Status.found, Default.listRange(&sess, "ir:l", 0, -1, &view));
    try std.testing.expectEqual(@as(usize, 6), view.items.len);
    try std.testing.expectEqualStrings("a", view.items[0]);
    try std.testing.expectEqualStrings("d", view.items[5]);
    try std.testing.expectEqual(Status.found, Default.listRange(&sess, "ir:l", 1, 3, &view));
    try std.testing.expectEqual(@as(usize, 3), view.items.len);
    try std.testing.expectEqualStrings("b", view.items[0]);
    try std.testing.expectEqualStrings("a", view.items[1]);
    try std.testing.expectEqualStrings("c", view.items[2]);
    try std.testing.expectEqual(Status.found, Default.listRange(&sess, "ir:l", -2, -1, &view));
    try std.testing.expectEqual(@as(usize, 2), view.items.len);
    try std.testing.expectEqualStrings("a", view.items[0]);
    try std.testing.expectEqualStrings("d", view.items[1]);
    try std.testing.expectEqual(Status.found, Default.listRange(&sess, "ir:l", 10, 20, &view));
    try std.testing.expectEqual(@as(usize, 0), view.items.len);
    try std.testing.expectEqual(v0, Default.watchVersion(&sess, "ir:l"));

    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "a", .{}, &pout));
    try std.testing.expectEqual(@as(usize, 1), pout.indices.len);
    try std.testing.expectEqual(@as(usize, 0), pout.indices[0]);
    pout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "a", .{ .count = 0 }, &pout));
    try std.testing.expectEqual(@as(usize, 3), pout.indices.len);
    try std.testing.expectEqual(@as(usize, 0), pout.indices[0]);
    try std.testing.expectEqual(@as(usize, 2), pout.indices[1]);
    try std.testing.expectEqual(@as(usize, 4), pout.indices[2]);
    pout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "a", .{ .rank = -1 }, &pout));
    try std.testing.expectEqual(@as(usize, 1), pout.indices.len);
    try std.testing.expectEqual(@as(usize, 4), pout.indices[0]);
    pout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "a", .{ .rank = -1, .count = 2 }, &pout));
    try std.testing.expectEqual(@as(usize, 2), pout.indices.len);
    try std.testing.expectEqual(@as(usize, 4), pout.indices[0]);
    try std.testing.expectEqual(@as(usize, 2), pout.indices[1]);
    pout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "a", .{ .count = 0, .maxlen = 3 }, &pout));
    try std.testing.expectEqual(@as(usize, 2), pout.indices.len);
    try std.testing.expectEqual(@as(usize, 0), pout.indices[0]);
    try std.testing.expectEqual(@as(usize, 2), pout.indices[1]);
    pout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "zzz", .{ .count = 0 }, &pout));
    try std.testing.expectEqual(@as(usize, 0), pout.indices.len);
    pout.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.listPos(&sess, alloc, "ir:l", "a", .{ .rank = std.math.minInt(i64) }, &pout));
    try std.testing.expectEqual(@as(usize, 0), pout.indices.len);
    pout.deinit(alloc);
    try std.testing.expectEqual(v0, Default.watchVersion(&sess, "ir:l"));

    _ = try Default.upsertString(&sess, "ir:str", .{ .value = "text" });
    try std.testing.expectEqual(Status.wrong_type, Default.listRange(&sess, "ir:str", 0, -1, &view));
    try std.testing.expectEqual(Status.wrong_type, try Default.listPos(&sess, alloc, "ir:str", "a", .{}, &pout));
}

test "garnet api set paged and random reads avoid snapshots" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "ir:s", "ir:str" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    var buf: [2][]const u8 = undefined;
    var page = SetMembersPage{};
    try std.testing.expectEqual(Status.not_found, Default.setMembersPage(&sess, "ir:s", 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.members.len);
    var picked: ?[]const u8 = null;
    try std.testing.expectEqual(Status.not_found, Default.setRandomMember(&sess, "ir:s", 1, &picked));
    try std.testing.expectEqual(@as(?[]const u8, null), picked);
    var sample: [5][]const u8 = undefined;
    var sample_len: usize = 0;
    try std.testing.expectEqual(Status.not_found, Default.setRandomDistinct(&sess, "ir:s", 3, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);

    const members = [_][]const u8{ "a", "b", "c", "d", "e" };
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "ir:s", &members)).status);
    const v0 = Default.watchVersion(&sess, "ir:s");

    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    var cursor: u64 = 0;
    var pages: usize = 0;
    while (true) {
        try std.testing.expectEqual(Status.found, Default.setMembersPage(&sess, "ir:s", cursor, buf[0..], &page));
        for (page.members) |m| try seen.put(m, {});
        pages += 1;
        cursor = page.next_cursor;
        if (cursor == 0) break;
        try std.testing.expect(pages < 10);
    }
    try std.testing.expectEqual(@as(usize, 5), seen.count());

    // Empty buffer and a cursor past capacity are safe and finish iteration.
    try std.testing.expectEqual(Status.found, Default.setMembersPage(&sess, "ir:s", 0, &.{}, &page));
    try std.testing.expectEqual(@as(usize, 0), page.members.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    try std.testing.expectEqual(Status.found, Default.setMembersPage(&sess, "ir:s", std.math.maxInt(u64), buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.members.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);

    // Single random picks always belong to the live set.
    var seed: u64 = 7;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try std.testing.expectEqual(Status.found, Default.setRandomMember(&sess, "ir:s", seed, &picked));
        var present = false;
        try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "ir:s", picked.?, &present));
        try std.testing.expect(present);
        seed +%= 0x9e3779b97f4a7c15;
    }

    // Distinct sampling caps at set size, uses only the caller's buffer, and
    // never returns duplicates.
    try std.testing.expectEqual(Status.found, Default.setRandomDistinct(&sess, "ir:s", 0, 11, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(Status.found, Default.setRandomDistinct(&sess, "ir:s", 3, 11, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 3), sample_len);
    for (sample[0..sample_len], 0..) |m, idx| {
        var present = false;
        try std.testing.expectEqual(Status.found, Default.setIsMember(&sess, "ir:s", m, &present));
        try std.testing.expect(present);
        for (sample[0..idx]) |prev| try std.testing.expect(!std.mem.eql(u8, prev, m));
    }
    try std.testing.expectEqual(Status.found, Default.setRandomDistinct(&sess, "ir:s", 10, 12, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 5), sample_len);
    try std.testing.expectEqual(Status.found, Default.setRandomDistinct(&sess, "ir:s", 5, 13, buf[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 2), sample_len);
    try std.testing.expect(!std.mem.eql(u8, buf[0], buf[1]));
    try std.testing.expectEqual(v0, Default.watchVersion(&sess, "ir:s"));

    _ = try Default.upsertString(&sess, "ir:str", .{ .value = "text" });
    try std.testing.expectEqual(Status.wrong_type, Default.setMembersPage(&sess, "ir:str", 0, buf[0..], &page));
    try std.testing.expectEqual(Status.wrong_type, Default.setRandomMember(&sess, "ir:str", 1, &picked));
    try std.testing.expectEqual(Status.wrong_type, Default.setRandomDistinct(&sess, "ir:str", 2, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "ir:str"));
}

test "garnet api hash paged and random reads avoid snapshots" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "hr:h", "hr:str", "hr:exp" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    var len: usize = 0;
    var buf: [2]HashEntry = undefined;
    var page = HashPage{};
    try std.testing.expectEqual(Status.not_found, Default.hashLen(&sess, "hr:h", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.not_found, Default.hashEntriesPage(&sess, "hr:h", 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    var picked: ?HashEntry = null;
    try std.testing.expectEqual(Status.not_found, Default.hashRandomEntry(&sess, "hr:h", 1, &picked));
    if (picked) |_| return error.Unexpected;
    var sample: [5]HashEntry = undefined;
    var sample_len: usize = 0;
    try std.testing.expectEqual(Status.not_found, Default.hashRandomDistinct(&sess, "hr:h", 3, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);

    const seed = [_]HashEntry{
        .{ .field = "a", .value = "1" },
        .{ .field = "b", .value = "2" },
        .{ .field = "c", .value = "3" },
        .{ .field = "d", .value = "4" },
        .{ .field = "e", .value = "5" },
    };
    try std.testing.expectEqual(HashSetStatus.created, (try Default.hashSetFields(&sess, "hr:h", &seed)).status);
    const v0 = Default.watchVersion(&sess, "hr:h");

    // Page iteration with a two-entry buffer visits every live pair exactly
    // once and keeps field/value pairing intact.
    var seen = std.StringHashMap([]const u8).init(alloc);
    defer seen.deinit();
    var cursor: u64 = 0;
    var pages: usize = 0;
    while (true) {
        try std.testing.expectEqual(Status.found, Default.hashEntriesPage(&sess, "hr:h", cursor, buf[0..], &page));
        for (page.entries) |entry| {
            const gop = try seen.getOrPut(entry.field);
            try std.testing.expect(!gop.found_existing);
            gop.value_ptr.* = entry.value;
        }
        pages += 1;
        cursor = page.next_cursor;
        if (cursor == 0) break;
        try std.testing.expect(pages < 10);
    }
    try std.testing.expectEqual(@as(usize, 5), seen.count());
    for (seed) |entry| try std.testing.expectEqualStrings(entry.value, seen.get(entry.field).?);

    // Empty buffer and cursors past capacity are safe and finish iteration.
    try std.testing.expectEqual(Status.found, Default.hashEntriesPage(&sess, "hr:h", 0, &.{}, &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    try std.testing.expectEqual(Status.found, Default.hashEntriesPage(&sess, "hr:h", std.math.maxInt(u64), buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);

    // Single random picks always belong to the live hash with matching value.
    var seed_state: u64 = 7;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try std.testing.expectEqual(Status.found, Default.hashRandomEntry(&sess, "hr:h", seed_state, &picked));
        const chosen = picked orelse return error.Unexpected;
        var value: ?[]const u8 = null;
        try std.testing.expectEqual(Status.found, Default.hashField(&sess, "hr:h", chosen.field, &value));
        try std.testing.expectEqualStrings(chosen.value, value.?);
        seed_state +%= 0x9e3779b97f4a7c15;
    }

    // Distinct sampling clamps to hash size and buffer length, keeps pairs
    // intact, and never duplicates fields.
    try std.testing.expectEqual(Status.found, Default.hashRandomDistinct(&sess, "hr:h", 0, 11, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(Status.found, Default.hashRandomDistinct(&sess, "hr:h", 3, 11, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 3), sample_len);
    for (sample[0..sample_len], 0..) |entry, idx| {
        var value: ?[]const u8 = null;
        try std.testing.expectEqual(Status.found, Default.hashField(&sess, "hr:h", entry.field, &value));
        try std.testing.expectEqualStrings(entry.value, value.?);
        for (sample[0..idx]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.field, entry.field));
    }
    try std.testing.expectEqual(Status.found, Default.hashRandomDistinct(&sess, "hr:h", 10, 12, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 5), sample_len);
    try std.testing.expectEqual(Status.found, Default.hashRandomDistinct(&sess, "hr:h", 5, 13, buf[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 2), sample_len);
    try std.testing.expect(!std.mem.eql(u8, buf[0].field, buf[1].field));
    // Read-only paths must not bump the key version.
    try std.testing.expectEqual(v0, Default.watchVersion(&sess, "hr:h"));

    // Non-hash keys report wrong_type without touching their value.
    _ = try Default.upsertString(&sess, "hr:str", .{ .value = "text" });
    try std.testing.expectEqual(Status.wrong_type, Default.hashEntriesPage(&sess, "hr:str", 0, buf[0..], &page));
    try std.testing.expectEqual(Status.wrong_type, Default.hashRandomEntry(&sess, "hr:str", 1, &picked));
    try std.testing.expectEqual(Status.wrong_type, Default.hashRandomDistinct(&sess, "hr:str", 2, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "hr:str"));

    // Expiry is honored consistently by every incremental read API.
    try std.testing.expectEqual(HashSetStatus.created, (try Default.hashSetFields(&sess, "hr:exp", seed[0..1])).status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "hr:exp", 1500));
    sess.setNow(1600);
    try std.testing.expectEqual(Status.not_found, Default.hashEntriesPage(&sess, "hr:exp", 0, buf[0..], &page));
    try std.testing.expectEqual(Status.not_found, Default.hashRandomEntry(&sess, "hr:exp", 1, &picked));
    try std.testing.expectEqual(Status.not_found, Default.hashRandomDistinct(&sess, "hr:exp", 1, 1, sample[0..], &sample_len));
}

test "garnet api hash paged reads handle deletions and empty hashes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "hd:h", "hd:empty" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    const all = [_]HashEntry{
        .{ .field = "f0", .value = "v0" },
        .{ .field = "f1", .value = "v1" },
        .{ .field = "f2", .value = "v2" },
        .{ .field = "f3", .value = "v3" },
        .{ .field = "f4", .value = "v4" },
        .{ .field = "f5", .value = "v5" },
        .{ .field = "f6", .value = "v6" },
        .{ .field = "f7", .value = "v7" },
        .{ .field = "f8", .value = "v8" },
        .{ .field = "f9", .value = "v9" },
        .{ .field = "f10", .value = "v10" },
        .{ .field = "f11", .value = "v11" },
    };
    try std.testing.expectEqual(HashSetStatus.created, (try Default.hashSetFields(&sess, "hd:h", &all)).status);
    const drop = [_][]const u8{ "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8" };
    try std.testing.expectEqual(HashDeleteStatus.updated, Default.hashDeleteFields(&sess, "hd:h", &drop).status);
    const v0 = Default.watchVersion(&sess, "hd:h");

    // Single-entry pages still walk the deletion-heavy map exactly once.
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    var buf: [1]HashEntry = undefined;
    var page = HashPage{};
    var cursor: u64 = 0;
    var pages: usize = 0;
    while (true) {
        try std.testing.expectEqual(Status.found, Default.hashEntriesPage(&sess, "hd:h", cursor, buf[0..], &page));
        for (page.entries) |entry| {
            try std.testing.expect(!seen.contains(entry.field));
            try seen.put(entry.field, {});
        }
        pages += 1;
        cursor = page.next_cursor;
        if (cursor == 0) break;
        try std.testing.expect(pages < 100);
    }
    try std.testing.expectEqual(@as(usize, 3), seen.count());
    try std.testing.expect(seen.contains("f9"));
    try std.testing.expect(seen.contains("f10"));
    try std.testing.expect(seen.contains("f11"));

    var sample: [5]HashEntry = undefined;
    var sample_len: usize = 0;
    try std.testing.expectEqual(Status.found, Default.hashRandomDistinct(&sess, "hd:h", 5, 3, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 3), sample_len);
    for (sample[0..sample_len], 0..) |entry, idx| {
        try std.testing.expect(seen.contains(entry.field));
        for (sample[0..idx]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.field, entry.field));
    }
    var picked: ?HashEntry = null;
    try std.testing.expectEqual(Status.found, Default.hashRandomEntry(&sess, "hd:h", 9, &picked));
    if (picked) |entry| {
        try std.testing.expect(seen.contains(entry.field));
    } else return error.Unexpected;
    try std.testing.expectEqual(v0, Default.watchVersion(&sess, "hd:h"));

    // An empty hash (present key, zero fields) finishes immediately and
    // reports no random entry.
    try st.db(0).putEntry("hd:empty", .{ .value = .{ .hash = std.StringHashMap([]u8).init(alloc) } });
    var len: usize = 0;
    try std.testing.expectEqual(Status.found, Default.hashLen(&sess, "hd:empty", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.found, Default.hashEntriesPage(&sess, "hd:empty", 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    try std.testing.expectEqual(Status.found, Default.hashRandomEntry(&sess, "hd:empty", 1, &picked));
    if (picked) |_| return error.Unexpected;
    try std.testing.expectEqual(Status.found, Default.hashRandomDistinct(&sess, "hd:empty", 4, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
}

fn expectSameMembers(members: []const []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, members.len);
    for (expected) |want| {
        var found = false;
        for (members) |m| {
            if (std.mem.eql(u8, m, want)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
    for (members, 0..) |m, i| {
        for (members[0..i]) |prev| try std.testing.expect(!std.mem.eql(u8, m, prev));
    }
}

fn liveSetMap(st: *store_mod.Store, key: []const u8) *std.StringHashMap(void) {
    const e = st.db(0).entryPtr(key).?;
    return switch (e.value) {
        .set => |*s| s,
        else => unreachable,
    };
}

fn expectLiveMembers(map: *std.StringHashMap(void), expected: []const []const u8) !void {
    var buf: [32][]const u8 = undefined;
    var n: usize = 0;
    var it = map.iterator();
    while (it.next()) |kv| {
        try std.testing.expect(n < buf.len);
        buf[n] = kv.key_ptr.*;
        n += 1;
    }
    try expectSameMembers(buf[0..n], expected);
}

fn findMemberPtr(map: *std.StringHashMap(void), member: []const u8) ?[*]const u8 {
    var it = map.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, member)) return kv.key_ptr.*.ptr;
    }
    return null;
}

test "garnet api set operations read live sets without snapshots" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var exp_src_buf: [24]u8 = undefined;
    var exp_dest_buf: [24]u8 = undefined;
    var exp_src: []const u8 = undefined;
    var exp_dest: []const u8 = undefined;
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const candidate = std.fmt.bufPrint(&exp_src_buf, "so:es{d}", .{suffix}) catch unreachable;
        if (striped.shardForKey(candidate) == striped.shardForKey("so:s3")) {
            exp_src = candidate;
            break;
        }
    }
    suffix = 0;
    while (true) : (suffix += 1) {
        const candidate = std.fmt.bufPrint(&exp_dest_buf, "so:ed{d}", .{suffix}) catch unreachable;
        if (striped.shardForKey(candidate) == striped.shardForKey("so:s3")) {
            exp_dest = candidate;
            break;
        }
    }
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "so:s1", "so:s2", "so:s3", "so:str", "so:empty", "so:big", "so:bigsub" };
    for (keys) |key| g.addKey(key);
    g.addKey(exp_src);
    g.addKey(exp_dest);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    const s1 = [_][]const u8{ "a", "b", "c", "d" };
    const s2 = [_][]const u8{ "b", "c", "e" };
    const s3 = [_][]const u8{ "c", "d", "e", "f" };
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "so:s1", &s1)).status);
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "so:s2", &s2)).status);
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "so:s3", &s3)).status);
    _ = try Default.upsertString(&sess, "so:str", .{ .value = "text" });
    try st.db(0).putEntry("so:empty", .{ .value = .{ .set = std.StringHashMap(void).init(alloc) } });
    const v_s1 = Default.watchVersion(&sess, "so:s1");
    const v_s2 = Default.watchVersion(&sess, "so:s2");

    var res = SetOpMembers{};
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s2" }, .inter, &res));
    try expectSameMembers(res.members, &.{ "b", "c" });
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s2", "so:s3" }, .inter, &res));
    try expectSameMembers(res.members, &.{"c"});
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s2" }, .union_, &res));
    try expectSameMembers(res.members, &.{ "a", "b", "c", "d", "e" });
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s2" }, .diff, &res));
    try expectSameMembers(res.members, &.{ "a", "d" });
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s2", "so:s1" }, .diff, &res));
    try expectSameMembers(res.members, &.{"e"});
    res.deinit(alloc);

    // Missing keys act as empty sets.
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:missing" }, .inter, &res));
    try expectSameMembers(res.members, &.{});
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:missing", "so:s2" }, .inter, &res));
    try expectSameMembers(res.members, &.{});
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:missing", "so:s2" }, .union_, &res));
    try expectSameMembers(res.members, &.{ "b", "c", "e" });
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:missing" }, .diff, &res));
    try expectSameMembers(res.members, &s1);
    res.deinit(alloc);

    // Duplicate keys and single-key calls keep set semantics.
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s1" }, .inter, &res));
    try expectSameMembers(res.members, &s1);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s1" }, .union_, &res));
    try expectSameMembers(res.members, &s1);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:s1" }, .diff, &res));
    try expectSameMembers(res.members, &.{});
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{"so:s1"}, .diff, &res));
    try expectSameMembers(res.members, &s1);
    res.deinit(alloc);

    // A present empty set yields empty intersections and differences.
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:empty" }, .union_, &res));
    try expectSameMembers(res.members, &s1);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:empty" }, .inter, &res));
    try expectSameMembers(res.members, &.{});
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:empty", "so:s1" }, .diff, &res));
    try expectSameMembers(res.members, &.{});
    res.deinit(alloc);

    // Wrong types are rejected even when an earlier key is missing.
    try std.testing.expectEqual(Status.wrong_type, try Default.setOpMembers(&sess, alloc, &.{ "so:s1", "so:str" }, .inter, &res));
    try std.testing.expectEqual(@as(usize, 0), res.members.len);
    try std.testing.expectEqual(Status.wrong_type, try Default.setOpMembers(&sess, alloc, &.{ "so:missing", "so:str" }, .union_, &res));
    try std.testing.expectEqual(@as(usize, 0), res.members.len);
    try std.testing.expectEqual(Status.wrong_type, try Default.setOpMembers(&sess, alloc, &.{ "so:str", "so:s1" }, .diff, &res));
    try std.testing.expectEqual(@as(usize, 0), res.members.len);

    // SINTERCARD counts in place and stops at LIMIT; 0 means unlimited.
    var card: usize = 0;
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:s2" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 2), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:s2" }, 1, &card));
    try std.testing.expectEqual(@as(usize, 1), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:s2" }, 2, &card));
    try std.testing.expectEqual(@as(usize, 2), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:s2" }, 99, &card));
    try std.testing.expectEqual(@as(usize, 2), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{"so:s1"}, 0, &card));
    try std.testing.expectEqual(@as(usize, 4), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:s1" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 4), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:missing" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:s1", "so:empty" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    try std.testing.expectEqual(Status.wrong_type, try Default.setInterCard(&sess, &.{ "so:missing", "so:str" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    // Read-only operations never bump versions.
    try std.testing.expectEqual(v_s1, Default.watchVersion(&sess, "so:s1"));
    try std.testing.expectEqual(v_s2, Default.watchVersion(&sess, "so:s2"));

    // Large sets are handled without sorted snapshot copies.
    var big_refs: [160][]const u8 = undefined;
    var big_bufs: [160][8]u8 = undefined;
    for (0..160) |i| {
        big_refs[i] = try std.fmt.bufPrint(&big_bufs[i], "m{d}", .{i});
    }
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "so:big", big_refs[0..])).status);
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "so:bigsub", big_refs[20..70])).status);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:big", "so:bigsub" }, .inter, &res));
    try expectSameMembers(res.members, big_refs[20..70]);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:big", "so:bigsub" }, .union_, &res));
    try expectSameMembers(res.members, big_refs[0..160]);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:big", "so:bigsub" }, .diff, &res));
    var diff_expected: [110][]const u8 = undefined;
    for (big_refs[0..20], 0..) |m, i| diff_expected[i] = m;
    for (big_refs[70..160], 0..) |m, i| diff_expected[20 + i] = m;
    try expectSameMembers(res.members, diff_expected[0..]);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:big", "so:bigsub" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 50), card);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ "so:big", "so:bigsub" }, 7, &card));
    try std.testing.expectEqual(@as(usize, 7), card);

    // Expired keys are honored; purging an expired key in the same shard as a
    // live source must not invalidate pointers collected for the operation.
    const late_set = [_][]const u8{ "z1", "z2" };
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, exp_src, &late_set)).status);
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, exp_dest, &late_set)).status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, exp_src, 1500));
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, exp_dest, 1500));
    sess.setNow(1600);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ exp_src, "so:s3", "so:s3" }, .union_, &res));
    try expectSameMembers(res.members, &s3);
    res.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.setInterCard(&sess, &.{ exp_src, "so:s3" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "so:s3", "so:s3" }, .union_, &res));
    try std.testing.expectEqual(Status.created, try Default.setReplaceMembers(&sess, exp_dest, res.members));
    res.deinit(alloc);
    try expectLiveMembers(liveSetMap(&st, exp_dest), &s3);
    try expectLiveMembers(liveSetMap(&st, "so:s3"), &s3);
}

test "garnet api set replace members updates sets incrementally" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "sr:dest", "sr:other", "sr:str", "sr:missing", "sr:exp" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    const seed = [_][]const u8{ "a", "b", "c" };
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "sr:dest", &seed)).status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "sr:dest", 5000));
    const v0 = Default.watchVersion(&sess, "sr:dest");
    const map0 = liveSetMap(&st, "sr:dest");
    const b_ptr = findMemberPtr(map0, "b").?;
    const c_ptr = findMemberPtr(map0, "c").?;

    // Existing set: keep shared members in place, drop stale, copy additions,
    // clear TTL, and bump the version.
    const repl = [_][]const u8{ "b", "c", "d", "e" };
    try std.testing.expectEqual(Status.updated, try Default.setReplaceMembers(&sess, "sr:dest", &repl));
    const map1 = liveSetMap(&st, "sr:dest");
    try expectLiveMembers(map1, &repl);
    try std.testing.expect(b_ptr == findMemberPtr(map1, "b").?);
    try std.testing.expect(c_ptr == findMemberPtr(map1, "c").?);
    try std.testing.expect(findMemberPtr(map1, "a") == null);
    var info = KeyInfo{};
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "sr:dest", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    const v1 = Default.watchVersion(&sess, "sr:dest");
    try std.testing.expect(v1 != v0);

    // Duplicate input members collapse and kept member bytes stay reused.
    const dup = [_][]const u8{ "b", "b", "c" };
    try std.testing.expectEqual(Status.updated, try Default.setReplaceMembers(&sess, "sr:dest", &dup));
    try expectLiveMembers(liveSetMap(&st, "sr:dest"), &.{ "b", "c" });
    try std.testing.expect(b_ptr == findMemberPtr(liveSetMap(&st, "sr:dest"), "b").?);

    // dest == source aliasing through set operations: union keeps existing
    // member bytes, other sources stay untouched.
    const other = [_][]const u8{ "c", "d", "x" };
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "sr:other", &other)).status);
    const v_other = Default.watchVersion(&sess, "sr:other");
    var res = SetOpMembers{};
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "sr:dest", "sr:other" }, .union_, &res));
    try std.testing.expectEqual(Status.updated, try Default.setReplaceMembers(&sess, "sr:dest", res.members));
    res.deinit(alloc);
    try expectLiveMembers(liveSetMap(&st, "sr:dest"), &.{ "b", "c", "d", "x" });
    try std.testing.expect(b_ptr == findMemberPtr(liveSetMap(&st, "sr:dest"), "b").?);
    try expectLiveMembers(liveSetMap(&st, "sr:other"), &other);
    try std.testing.expectEqual(v_other, Default.watchVersion(&sess, "sr:other"));

    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "sr:dest", "sr:other" }, .inter, &res));
    try std.testing.expectEqual(Status.updated, try Default.setReplaceMembers(&sess, "sr:dest", res.members));
    res.deinit(alloc);
    try expectLiveMembers(liveSetMap(&st, "sr:dest"), &.{ "c", "d", "x" });
    try std.testing.expect(c_ptr == findMemberPtr(liveSetMap(&st, "sr:dest"), "c").?);

    // Empty results delete any destination type and bump the version.
    try std.testing.expectEqual(Status.found, try Default.setOpMembers(&sess, alloc, &.{ "sr:dest", "sr:other" }, .diff, &res));
    try std.testing.expectEqual(@as(usize, 0), res.members.len);
    const v_dest = Default.watchVersion(&sess, "sr:dest");
    try std.testing.expectEqual(Status.deleted, try Default.setReplaceMembers(&sess, "sr:dest", res.members));
    res.deinit(alloc);
    try std.testing.expect(st.db(0).entryPtr("sr:dest") == null);
    try std.testing.expect(Default.watchVersion(&sess, "sr:dest") != v_dest);

    _ = try Default.upsertString(&sess, "sr:str", .{ .value = "text", .expire_at_ms = 9000 });
    const v_str = Default.watchVersion(&sess, "sr:str");
    try std.testing.expectEqual(Status.deleted, try Default.setReplaceMembers(&sess, "sr:str", &.{}));
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, "sr:str"));
    try std.testing.expect(Default.watchVersion(&sess, "sr:str") != v_str);

    // Non-empty results overwrite non-set values and clear their TTL.
    _ = try Default.upsertString(&sess, "sr:str", .{ .value = "text", .expire_at_ms = 9000 });
    const v_str2 = Default.watchVersion(&sess, "sr:str");
    const xy = [_][]const u8{ "x", "y" };
    try std.testing.expectEqual(Status.updated, try Default.setReplaceMembers(&sess, "sr:str", &xy));
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "sr:str", &info));
    try std.testing.expectEqual(ValueType.set, info.value_type);
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    try std.testing.expect(Default.watchVersion(&sess, "sr:str") != v_str2);
    try expectLiveMembers(liveSetMap(&st, "sr:str"), &xy);

    // Missing keys are created; deleting an absent key reports not_found
    // without bumping its version.
    try std.testing.expectEqual(Status.created, try Default.setReplaceMembers(&sess, "sr:missing", &xy));
    try expectLiveMembers(liveSetMap(&st, "sr:missing"), &xy);
    try std.testing.expectEqual(Status.deleted, try Default.setReplaceMembers(&sess, "sr:missing", &.{}));
    const v_missing = Default.watchVersion(&sess, "sr:missing");
    try std.testing.expectEqual(Status.not_found, try Default.setReplaceMembers(&sess, "sr:missing", &.{}));
    try std.testing.expectEqual(v_missing, Default.watchVersion(&sess, "sr:missing"));

    // An expired destination is treated as absent and recreated.
    const old = [_][]const u8{"old"};
    try std.testing.expectEqual(SetAddStatus.created, (try Default.setAdd(&sess, "sr:exp", &old)).status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "sr:exp", 1500));
    sess.setNow(1600);
    const fresh = [_][]const u8{ "n1", "n2" };
    try std.testing.expectEqual(Status.created, try Default.setReplaceMembers(&sess, "sr:exp", &fresh));
    try expectLiveMembers(liveSetMap(&st, "sr:exp"), &fresh);

    // Allocation failures before commit leave the destination untouched.
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const f_alloc = fa.allocator();
        var st2 = store_mod.Store.init(f_alloc, 2) catch continue;
        defer st2.deinit();
        var locks2 = striped.ShardLocks.init(io);
        var g2 = locks2.guard();
        g2.addKey("or:dest");
        g2.lock();
        defer g2.unlock();
        var sess2 = StorageSession.init(&st2, 0, 1000);
        const base = [_][]const u8{ "a", "b", "c" };
        const seeded = Default.setAdd(&sess2, "or:dest", &base) catch continue;
        if (seeded.status != .created) continue;
        if (Default.setExpireAt(&sess2, "or:dest", 5000) != .updated) continue;
        const v_before = Default.watchVersion(&sess2, "or:dest");
        const next = [_][]const u8{ "b", "c", "d", "e" };
        if (Default.setReplaceMembers(&sess2, "or:dest", &next)) |status| {
            try std.testing.expectEqual(Status.updated, status);
            try expectLiveMembers(liveSetMap(&st2, "or:dest"), &next);
            var oinfo = KeyInfo{};
            try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "or:dest", &oinfo));
            try std.testing.expectEqual(@as(?i64, null), oinfo.expire_at_ms);
        } else |err| switch (err) {
            error.OutOfMemory => {
                saw_oom = true;
                try expectLiveMembers(liveSetMap(&st2, "or:dest"), &base);
                try std.testing.expectEqual(v_before, Default.watchVersion(&sess2, "or:dest"));
                var oinfo = KeyInfo{};
                try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "or:dest", &oinfo));
                try std.testing.expectEqual(@as(?i64, 5000), oinfo.expire_at_ms);
            },
        }
    }
    try std.testing.expect(saw_oom);
}

test "garnet api zset incremental reads avoid snapshots" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();

    var exp_src_buf: [24]u8 = undefined;
    var exp_dest_buf: [24]u8 = undefined;
    var exp_src: []const u8 = undefined;
    var exp_dest: []const u8 = undefined;
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const candidate = std.fmt.bufPrint(&exp_src_buf, "zr:es{d}", .{suffix}) catch unreachable;
        if (striped.shardForKey(candidate) == striped.shardForKey("zr:z3")) {
            exp_src = candidate;
            break;
        }
    }
    suffix = 0;
    while (true) : (suffix += 1) {
        const candidate = std.fmt.bufPrint(&exp_dest_buf, "zr:ed{d}", .{suffix}) catch unreachable;
        if (striped.shardForKey(candidate) == striped.shardForKey("zr:z3")) {
            exp_dest = candidate;
            break;
        }
    }

    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "zr:z1", "zr:z2", "zr:z3", "zr:exp", "zr:str", "zr:empty", "zr:big", "zr:bigsub" };
    for (keys) |key| g.addKey(key);
    g.addKey(exp_src);
    g.addKey(exp_dest);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    var len: usize = 0;
    var score: ?f64 = null;
    var buf: [2]ZSetEntry = undefined;
    var page = ZSetPage{};
    try std.testing.expectEqual(Status.not_found, Default.zsetLen(&sess, "zr:z1", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.not_found, Default.zsetScore(&sess, "zr:z1", "a", &score));
    try std.testing.expectEqual(@as(?f64, null), score);
    try std.testing.expectEqual(Status.not_found, Default.zsetEntriesPage(&sess, "zr:z1", 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    var picked: ?ZSetEntry = null;
    try std.testing.expectEqual(Status.not_found, Default.zsetRandomEntry(&sess, "zr:z1", 1, &picked));
    if (picked) |_| return error.Unexpected;
    var sample: [6]ZSetEntry = undefined;
    var sample_len: usize = 0;
    try std.testing.expectEqual(Status.not_found, Default.zsetRandomDistinct(&sess, "zr:z1", 3, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    var prod = ZSetOpResult{};
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{"zr:z1"}, .union_, &[_]f64{1}, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);
    var card: usize = 0;
    try std.testing.expectEqual(Status.found, try Default.zsetInterCard(&sess, &.{"zr:z1"}, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);

    const z1 = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
        .{ .member = "d", .score = 4 },
    };
    const z2 = [_]ZSetEntry{
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 5 },
        .{ .member = "e", .score = 6 },
    };
    const z3 = [_]ZSetEntry{
        .{ .member = "c", .score = 3 },
        .{ .member = "d", .score = 4 },
        .{ .member = "e", .score = 6 },
        .{ .member = "f", .score = 7 },
    };
    const add_z1 = try Default.zsetAddEntries(&sess, "zr:z1", &z1);
    try std.testing.expectEqual(ZSetAddStatus.created, add_z1.status);
    try std.testing.expectEqual(@as(usize, 4), add_z1.added);
    const add_z2 = try Default.zsetAddEntries(&sess, "zr:z2", &z2);
    try std.testing.expectEqual(ZSetAddStatus.created, add_z2.status);
    try std.testing.expectEqual(@as(usize, 3), add_z2.added);
    const add_z3 = try Default.zsetAddEntries(&sess, "zr:z3", &z3);
    try std.testing.expectEqual(ZSetAddStatus.created, add_z3.status);
    try std.testing.expectEqual(@as(usize, 4), add_z3.added);
    const v_z1 = Default.watchVersion(&sess, "zr:z1");
    const v_z2 = Default.watchVersion(&sess, "zr:z2");
    const v_z3 = Default.watchVersion(&sess, "zr:z3");
    const b_ptr = findZSetMemberPtr(liveZSetMap(&st, "zr:z1"), "b").?;

    // O(1) cardinality and score lookups.
    try std.testing.expectEqual(Status.found, Default.zsetLen(&sess, "zr:z1", &len));
    try std.testing.expectEqual(@as(usize, 4), len);
    try std.testing.expectEqual(Status.found, Default.zsetScore(&sess, "zr:z1", "b", &score));
    try std.testing.expectEqual(@as(?f64, 2.0), score);
    try std.testing.expectEqual(Status.found, Default.zsetScore(&sess, "zr:z1", "zz", &score));
    try std.testing.expectEqual(@as(?f64, null), score);

    // Paged iteration visits every borrowed member/score pair exactly once.
    var seen = std.StringHashMap(f64).init(alloc);
    defer seen.deinit();
    var cursor: u64 = 0;
    var pages: usize = 0;
    while (true) {
        try std.testing.expectEqual(Status.found, Default.zsetEntriesPage(&sess, "zr:z1", cursor, buf[0..], &page));
        for (page.entries) |entry| {
            if (std.mem.eql(u8, entry.member, "b")) try std.testing.expect(entry.member.ptr == b_ptr);
            const gop = try seen.getOrPut(entry.member);
            try std.testing.expect(!gop.found_existing);
            gop.value_ptr.* = entry.score;
        }
        pages += 1;
        cursor = page.next_cursor;
        if (cursor == 0) break;
        try std.testing.expect(pages < 10);
    }
    try std.testing.expectEqual(@as(usize, 4), seen.count());
    for (z1) |entry| try std.testing.expectEqual(entry.score, seen.get(entry.member).?);
    try std.testing.expectEqual(Status.found, Default.zsetEntriesPage(&sess, "zr:z1", 0, &.{}, &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    try std.testing.expectEqual(Status.found, Default.zsetEntriesPage(&sess, "zr:z1", std.math.maxInt(u64), buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);

    // Single random picks and distinct reservoir sampling borrow live pairs.
    var seed_state: u64 = 7;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try std.testing.expectEqual(Status.found, Default.zsetRandomEntry(&sess, "zr:z1", seed_state, &picked));
        const chosen = picked orelse return error.Unexpected;
        try std.testing.expectEqual(Status.found, Default.zsetScore(&sess, "zr:z1", chosen.member, &score));
        try std.testing.expectEqual(chosen.score, score.?);
        if (std.mem.eql(u8, chosen.member, "b")) try std.testing.expect(chosen.member.ptr == b_ptr);
        seed_state +%= 0x9e3779b97f4a7c15;
    }
    try std.testing.expectEqual(Status.found, Default.zsetRandomDistinct(&sess, "zr:z1", 0, 11, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(Status.found, Default.zsetRandomDistinct(&sess, "zr:z1", 3, 11, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 3), sample_len);
    for (sample[0..sample_len], 0..) |entry, idx| {
        try std.testing.expectEqual(Status.found, Default.zsetScore(&sess, "zr:z1", entry.member, &score));
        try std.testing.expectEqual(entry.score, score.?);
        for (sample[0..idx]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.member, entry.member));
    }
    try std.testing.expectEqual(Status.found, Default.zsetRandomDistinct(&sess, "zr:z1", 10, 12, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 4), sample_len);
    try std.testing.expectEqual(Status.found, Default.zsetRandomDistinct(&sess, "zr:z1", 5, 13, buf[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 2), sample_len);
    try std.testing.expect(!std.mem.eql(u8, buf[0].member, buf[1].member));

    // Union with weights and aggregates over live sorted sets; result entries
    // borrow source members and are ordered by (score, member).
    var weights = [_]f64{ 1, 1 };
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .union_, &weights, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 4 },
        .{ .member = "d", .score = 4 },
        .{ .member = "e", .score = 6 },
        .{ .member = "c", .score = 8 },
    });
    for (prod.entries) |entry| {
        if (std.mem.eql(u8, entry.member, "b")) try std.testing.expect(entry.member.ptr == b_ptr);
    }
    prod.deinit(alloc);
    try std.testing.expect(b_ptr == findZSetMemberPtr(liveZSetMap(&st, "zr:z1"), "b").?);

    const w23 = [_]f64{ 2, 3 };
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .union_, &w23, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 2 },
        .{ .member = "d", .score = 8 },
        .{ .member = "b", .score = 10 },
        .{ .member = "e", .score = 18 },
        .{ .member = "c", .score = 21 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .union_, &w23, .min, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 2 },
        .{ .member = "b", .score = 4 },
        .{ .member = "c", .score = 6 },
        .{ .member = "d", .score = 8 },
        .{ .member = "e", .score = 18 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .union_, &w23, .max, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 2 },
        .{ .member = "b", .score = 6 },
        .{ .member = "d", .score = 8 },
        .{ .member = "c", .score = 15 },
        .{ .member = "e", .score = 18 },
    });
    prod.deinit(alloc);

    // Intersections use weighted aggregation over shared members.
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .inter, &weights, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "b", .score = 4 },
        .{ .member = "c", .score = 8 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .inter, &w23, .min, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "b", .score = 4 },
        .{ .member = "c", .score = 6 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .inter, &w23, .max, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "b", .score = 6 },
        .{ .member = "c", .score = 15 },
    });
    prod.deinit(alloc);
    const w112 = [_]f64{ 1, 1, 2 };
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2", "zr:z3" }, .inter, &w112, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{.{ .member = "c", .score = 14 }});
    prod.deinit(alloc);

    // Differences keep scores from the first sorted set.
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2" }, .diff, &[_]f64{}, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 1 },
        .{ .member = "d", .score = 4 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z2", "zr:z1" }, .diff, &[_]f64{}, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{.{ .member = "e", .score = 6 }});
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z2", "zr:z3" }, .diff, &[_]f64{}, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{.{ .member = "a", .score = 1 }});
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{"zr:z1"}, .diff, &[_]f64{}, .sum, &prod));
    try expectZSetEntries(prod.entries, &z1);
    prod.deinit(alloc);

    // Duplicate keys combine with their own weights and differences cancel.
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z1" }, .union_, &weights, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 2 },
        .{ .member = "b", .score = 4 },
        .{ .member = "c", .score = 6 },
        .{ .member = "d", .score = 8 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z1" }, .inter, &weights, .sum, &prod));
    try expectZSetEntries(prod.entries, &.{
        .{ .member = "a", .score = 2 },
        .{ .member = "b", .score = 4 },
        .{ .member = "c", .score = 6 },
        .{ .member = "d", .score = 8 },
    });
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:z1" }, .diff, &[_]f64{}, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);

    // Missing keys act as empty sorted sets.
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:missing" }, .union_, &weights, .sum, &prod));
    try expectZSetEntries(prod.entries, &z1);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:missing" }, .inter, &weights, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:missing" }, .diff, &[_]f64{}, .sum, &prod));
    try expectZSetEntries(prod.entries, &z1);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:missing", "zr:z1" }, .diff, &[_]f64{}, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);

    // Present-but-empty sorted sets behave as empty sources.
    try st.db(0).putEntry("zr:empty", .{ .value = .{ .zset = store_mod.ZSet.init(alloc) } });
    try std.testing.expectEqual(Status.found, Default.zsetLen(&sess, "zr:empty", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.found, Default.zsetScore(&sess, "zr:empty", "a", &score));
    try std.testing.expectEqual(@as(?f64, null), score);
    try std.testing.expectEqual(Status.found, Default.zsetEntriesPage(&sess, "zr:empty", 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    try std.testing.expectEqual(Status.found, Default.zsetRandomEntry(&sess, "zr:empty", 1, &picked));
    if (picked) |_| return error.Unexpected;
    try std.testing.expectEqual(Status.found, Default.zsetRandomDistinct(&sess, "zr:empty", 3, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:empty" }, .union_, &weights, .sum, &prod));
    try expectZSetEntries(prod.entries, &z1);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:empty" }, .inter, &weights, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:empty", "zr:z1" }, .diff, &[_]f64{}, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetInterCard(&sess, &.{ "zr:z1", "zr:empty" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);

    // Wrong types are rejected by every read API, and set operations report
    // wrong_type even when an earlier key is missing.
    _ = try Default.upsertString(&sess, "zr:str", .{ .value = "text" });
    try std.testing.expectEqual(Status.wrong_type, Default.zsetLen(&sess, "zr:str", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.wrong_type, Default.zsetScore(&sess, "zr:str", "a", &score));
    try std.testing.expectEqual(@as(?f64, null), score);
    try std.testing.expectEqual(Status.wrong_type, Default.zsetEntriesPage(&sess, "zr:str", 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(u64, 0), page.next_cursor);
    try std.testing.expectEqual(Status.wrong_type, Default.zsetRandomEntry(&sess, "zr:str", 1, &picked));
    if (picked) |_| return error.Unexpected;
    try std.testing.expectEqual(Status.wrong_type, Default.zsetRandomDistinct(&sess, "zr:str", 2, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:str" }, .union_, &weights, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:missing", "zr:str" }, .union_, &weights, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 0), prod.entries.len);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:z1", "zr:str" }, .inter, &weights, .sum, &prod));
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:str", "zr:z1" }, .diff, &[_]f64{}, .sum, &prod));
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:missing", "zr:str" }, .diff, &[_]f64{}, .sum, &prod));
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetInterCard(&sess, &.{ "zr:z1", "zr:str" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetInterCard(&sess, &.{ "zr:missing", "zr:str" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "zr:str"));

    // Larger sorted sets are scanned without snapshot copies; operations and
    // intersections work over their live maps.
    var big_refs: [120][]const u8 = undefined;
    var big_bufs: [120][8]u8 = undefined;
    var big_entries: [120]ZSetEntry = undefined;
    for (0..120) |idx| {
        big_refs[idx] = try std.fmt.bufPrint(&big_bufs[idx], "m{d}", .{idx});
        big_entries[idx] = .{ .member = big_refs[idx], .score = @floatFromInt(idx) };
    }
    const big_add = try Default.zsetAddEntries(&sess, "zr:big", &big_entries);
    try std.testing.expectEqual(ZSetAddStatus.created, big_add.status);
    try std.testing.expectEqual(@as(usize, 120), big_add.added);
    const sub_add = try Default.zsetAddEntries(&sess, "zr:bigsub", big_entries[20..90]);
    try std.testing.expectEqual(ZSetAddStatus.created, sub_add.status);
    try std.testing.expectEqual(@as(usize, 70), sub_add.added);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:big", "zr:bigsub" }, .inter, &weights, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 70), prod.entries.len);
    try std.testing.expectEqualStrings("m20", prod.entries[0].member);
    try std.testing.expectEqual(@as(f64, 40), prod.entries[0].score);
    try std.testing.expectEqualStrings("m89", prod.entries[69].member);
    try std.testing.expectEqual(@as(f64, 178), prod.entries[69].score);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zr:big", "zr:bigsub" }, .diff, &[_]f64{}, .sum, &prod));
    try std.testing.expectEqual(@as(usize, 50), prod.entries.len);
    try std.testing.expectEqualStrings("m0", prod.entries[0].member);
    try std.testing.expectEqual(@as(f64, 0), prod.entries[0].score);
    try std.testing.expectEqualStrings("m119", prod.entries[49].member);
    try std.testing.expectEqual(@as(f64, 119), prod.entries[49].score);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetInterCard(&sess, &.{ "zr:big", "zr:bigsub" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 70), card);
    try std.testing.expectEqual(Status.found, try Default.zsetInterCard(&sess, &.{ "zr:big", "zr:bigsub" }, 7, &card));
    try std.testing.expectEqual(@as(usize, 7), card);
    try std.testing.expectEqual(Status.found, Default.zsetRandomDistinct(&sess, "zr:big", 10, 17, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 6), sample_len);
    for (sample[0..sample_len], 0..) |entry, idx| {
        try std.testing.expectEqual(Status.found, Default.zsetScore(&sess, "zr:big", entry.member, &score));
        try std.testing.expectEqual(entry.score, score.?);
        for (sample[0..idx]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.member, entry.member));
    }

    // Read-only APIs never bump key versions.
    try std.testing.expectEqual(v_z1, Default.watchVersion(&sess, "zr:z1"));
    try std.testing.expectEqual(v_z2, Default.watchVersion(&sess, "zr:z2"));
    try std.testing.expectEqual(v_z3, Default.watchVersion(&sess, "zr:z3"));

    // Purging an expired key in the same shard as a live source must not
    // invalidate pointers collected for the operation.
    const late_z = [_]ZSetEntry{
        .{ .member = "c", .score = 3 },
        .{ .member = "z", .score = 9 },
    };
    const es_add = try Default.zsetAddEntries(&sess, exp_src, &late_z);
    try std.testing.expectEqual(ZSetAddStatus.created, es_add.status);
    const ed_add = try Default.zsetAddEntries(&sess, exp_dest, &late_z);
    try std.testing.expectEqual(ZSetAddStatus.created, ed_add.status);
    const exp_add = try Default.zsetAddEntries(&sess, "zr:exp", &late_z);
    try std.testing.expectEqual(ZSetAddStatus.created, exp_add.status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, exp_src, 1500));
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, exp_dest, 1500));
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "zr:exp", 1500));
    sess.setNow(1600);
    const w110 = [_]f64{ 1, 1, 0 };
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ exp_src, "zr:z3", "zr:z3" }, .union_, &w110, .sum, &prod));
    try expectZSetEntries(prod.entries, &z3);
    prod.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetInterCard(&sess, &.{ exp_src, "zr:z3" }, 0, &card));
    try std.testing.expectEqual(@as(usize, 0), card);
    try std.testing.expectEqual(Status.not_found, Default.zsetLen(&sess, exp_src, &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.not_found, Default.zsetScore(&sess, exp_src, "c", &score));
    try std.testing.expectEqual(@as(?f64, null), score);
    try std.testing.expectEqual(Status.not_found, Default.zsetEntriesPage(&sess, exp_src, 0, buf[0..], &page));
    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(Status.not_found, Default.zsetRandomEntry(&sess, exp_src, 1, &picked));
    if (picked) |_| return error.Unexpected;
    try std.testing.expectEqual(Status.not_found, Default.zsetRandomDistinct(&sess, exp_src, 2, 1, sample[0..], &sample_len));
    try std.testing.expectEqual(@as(usize, 0), sample_len);
    try std.testing.expectEqual(Status.not_found, Default.zsetLen(&sess, "zr:exp", &len));
    try std.testing.expectEqual(@as(usize, 0), len);
    try std.testing.expectEqual(Status.not_found, Default.zsetScore(&sess, "zr:exp", "c", &score));
    try std.testing.expectEqual(@as(?f64, null), score);
    try std.testing.expectEqual(Status.not_found, Default.zsetEntriesPage(&sess, "zr:exp", 0, buf[0..], &page));
    try std.testing.expectEqual(Status.not_found, Default.zsetRandomEntry(&sess, "zr:exp", 1, &picked));
    if (picked) |_| return error.Unexpected;
    try std.testing.expectEqual(Status.not_found, Default.zsetRandomDistinct(&sess, "zr:exp", 2, 1, sample[0..], &sample_len));
    // Replacing an expired destination recreates it as a fresh key without TTL.
    try std.testing.expectEqual(Status.created, try Default.zsetReplaceEntries(&sess, exp_dest, &z3));
    try expectLiveZScores(liveZSetMap(&st, exp_dest), &z3);
    var einfo = KeyInfo{};
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, exp_dest, &einfo));
    try std.testing.expectEqual(@as(?i64, null), einfo.expire_at_ms);
    try std.testing.expectEqual(v_z1, Default.watchVersion(&sess, "zr:z1"));
    try std.testing.expectEqual(v_z2, Default.watchVersion(&sess, "zr:z2"));
    try std.testing.expectEqual(v_z3, Default.watchVersion(&sess, "zr:z3"));
}

test "garnet api zset incremental writes mutate live zsets in place" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var st = try store_mod.Store.init(alloc, 2);
    defer st.deinit();
    var locks = striped.ShardLocks.init(io);
    var g = locks.guard();
    const keys = [_][]const u8{ "zw:z", "zw:z2", "zw:z3", "zw:dest", "zw:other", "zw:str", "zw:missing", "zw:new", "zw:dup", "zw:exp" };
    for (keys) |key| g.addKey(key);
    g.lock();
    defer g.unlock();
    var sess = StorageSession.init(&st, 0, 1000);

    // Adding to a missing key creates it without TTL.
    const seed = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
    };
    const add_new = try Default.zsetAddEntries(&sess, "zw:z", &seed);
    try std.testing.expectEqual(ZSetAddStatus.created, add_new.status);
    try std.testing.expectEqual(@as(usize, 3), add_new.added);
    try std.testing.expectEqual(@as(usize, 3), add_new.changed);
    try std.testing.expectEqual(ValueType.zset, Default.valueType(&sess, "zw:z"));
    var info = KeyInfo{};
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:z", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    const v0 = Default.watchVersion(&sess, "zw:z");
    const map0 = liveZSetMap(&st, "zw:z");
    const b_ptr = findZSetMemberPtr(map0, "b").?;
    const c_ptr = findZSetMemberPtr(map0, "c").?;

    // Re-adding identical scores is a no-op that does not bump the version.
    const noop = try Default.zsetAddEntries(&sess, "zw:z", &seed);
    try std.testing.expectEqual(ZSetAddStatus.unchanged, noop.status);
    try std.testing.expectEqual(@as(usize, 0), noop.added);
    try std.testing.expectEqual(@as(usize, 0), noop.changed);
    try std.testing.expectEqual(v0, Default.watchVersion(&sess, "zw:z"));

    // Existing members keep their storage; new members and score changes are
    // applied in order (duplicates within one call update the stored score).
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "zw:z", 5000));
    const v_ttl = Default.watchVersion(&sess, "zw:z");
    const upd = [_]ZSetEntry{
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 9 },
        .{ .member = "d", .score = 4 },
        .{ .member = "d", .score = 5 },
        .{ .member = "a", .score = 1 },
    };
    const add_upd = try Default.zsetAddEntries(&sess, "zw:z", &upd);
    try std.testing.expectEqual(ZSetAddStatus.updated, add_upd.status);
    try std.testing.expectEqual(@as(usize, 1), add_upd.added);
    try std.testing.expectEqual(@as(usize, 3), add_upd.changed);
    const map1 = liveZSetMap(&st, "zw:z");
    try expectLiveZScores(map1, &.{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 9 },
        .{ .member = "d", .score = 5 },
    });
    try std.testing.expect(b_ptr == findZSetMemberPtr(map1, "b").?);
    try std.testing.expect(c_ptr == findZSetMemberPtr(map1, "c").?);
    try std.testing.expect(Default.watchVersion(&sess, "zw:z") != v_ttl);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:z", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);

    // Empty input neither creates a key nor bumps an existing version.
    const v_empty = Default.watchVersion(&sess, "zw:z");
    const empty_existing = try Default.zsetAddEntries(&sess, "zw:z", &[_]ZSetEntry{});
    try std.testing.expectEqual(ZSetAddStatus.unchanged, empty_existing.status);
    try std.testing.expectEqual(v_empty, Default.watchVersion(&sess, "zw:z"));
    const empty_missing = try Default.zsetAddEntries(&sess, "zw:missing", &[_]ZSetEntry{});
    try std.testing.expectEqual(ZSetAddStatus.unchanged, empty_missing.status);
    try std.testing.expect(!Default.exists(&sess, "zw:missing"));

    // Adding to a non-zset key reports wrong_type and leaves the value alone.
    _ = try Default.upsertString(&sess, "zw:str", .{ .value = "text", .expire_at_ms = 8000 });
    const add_wrong = try Default.zsetAddEntries(&sess, "zw:str", &seed);
    try std.testing.expectEqual(ZSetAddStatus.wrong_type, add_wrong.status);
    try std.testing.expectEqual(@as(usize, 0), add_wrong.added);
    try std.testing.expectEqual(@as(usize, 0), add_wrong.changed);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "zw:str"));
    var sout = StringOutput{};
    try std.testing.expectEqual(Status.found, Default.readString(&sess, "zw:str", &sout));
    try std.testing.expectEqualStrings("text", sout.value);

    // Member removal reports every outcome and deletes emptied keys.
    const rm_missing = Default.zsetRemoveMembers(&sess, "zw:missing", &.{"a"});
    try std.testing.expectEqual(ZSetRemoveStatus.not_found, rm_missing.status);
    try std.testing.expectEqual(@as(usize, 0), rm_missing.removed);
    const rm_wrong = Default.zsetRemoveMembers(&sess, "zw:str", &.{"a"});
    try std.testing.expectEqual(ZSetRemoveStatus.wrong_type, rm_wrong.status);
    try std.testing.expectEqual(@as(usize, 0), rm_wrong.removed);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "zw:str"));
    const v_rm0 = Default.watchVersion(&sess, "zw:z");
    const rm_none = Default.zsetRemoveMembers(&sess, "zw:z", &.{"zz"});
    try std.testing.expectEqual(ZSetRemoveStatus.unchanged, rm_none.status);
    try std.testing.expectEqual(@as(usize, 0), rm_none.removed);
    try std.testing.expectEqual(v_rm0, Default.watchVersion(&sess, "zw:z"));
    const rm_one = Default.zsetRemoveMembers(&sess, "zw:z", &.{ "b", "zz", "b" });
    try std.testing.expectEqual(ZSetRemoveStatus.updated, rm_one.status);
    try std.testing.expectEqual(@as(usize, 1), rm_one.removed);
    try std.testing.expect(Default.watchVersion(&sess, "zw:z") != v_rm0);
    try expectLiveZScores(liveZSetMap(&st, "zw:z"), &.{
        .{ .member = "a", .score = 1 },
        .{ .member = "c", .score = 9 },
        .{ .member = "d", .score = 5 },
    });
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:z", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);
    const v_rm_all = Default.watchVersion(&sess, "zw:z");
    const rm_all = Default.zsetRemoveMembers(&sess, "zw:z", &.{ "a", "c", "d" });
    try std.testing.expectEqual(ZSetRemoveStatus.deleted, rm_all.status);
    try std.testing.expectEqual(@as(usize, 3), rm_all.removed);
    try std.testing.expect(Default.watchVersion(&sess, "zw:z") != v_rm_all);
    try std.testing.expect(st.db(0).entryPtr("zw:z") == null);
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, "zw:z"));

    // Popping min/max returns owned entries in pop order, preserves TTL while
    // entries remain, and deletes the key when the last member is popped.
    const pop_seed = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
        .{ .member = "d", .score = 4 },
        .{ .member = "e", .score = 5 },
    };
    const pop_add = try Default.zsetAddEntries(&sess, "zw:z2", &pop_seed);
    try std.testing.expectEqual(ZSetAddStatus.created, pop_add.status);
    try std.testing.expectEqual(@as(usize, 5), pop_add.added);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "zw:z2", 5000));
    const vp0 = Default.watchVersion(&sess, "zw:z2");
    var popped = ZSetOutput{};
    try std.testing.expectEqual(Status.found, try Default.zsetPopMinMax(&sess, alloc, "zw:z2", true, 0, &popped));
    try std.testing.expectEqual(@as(usize, 0), popped.entries.len);
    popped.deinit(alloc);
    try std.testing.expectEqual(vp0, Default.watchVersion(&sess, "zw:z2"));

    try std.testing.expectEqual(Status.found, try Default.zsetPopMinMax(&sess, alloc, "zw:z2", true, 2, &popped));
    try expectZSetEntries(popped.entries, &.{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
    });
    popped.deinit(alloc);
    try std.testing.expect(Default.watchVersion(&sess, "zw:z2") != vp0);
    try expectLiveZScores(liveZSetMap(&st, "zw:z2"), &.{
        .{ .member = "c", .score = 3 },
        .{ .member = "d", .score = 4 },
        .{ .member = "e", .score = 5 },
    });
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:z2", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);

    const vp1 = Default.watchVersion(&sess, "zw:z2");
    try std.testing.expectEqual(Status.found, try Default.zsetPopMinMax(&sess, alloc, "zw:z2", false, 1, &popped));
    try expectZSetEntries(popped.entries, &.{.{ .member = "e", .score = 5 }});
    popped.deinit(alloc);
    try std.testing.expect(Default.watchVersion(&sess, "zw:z2") != vp1);
    try expectLiveZScores(liveZSetMap(&st, "zw:z2"), &.{
        .{ .member = "c", .score = 3 },
        .{ .member = "d", .score = 4 },
    });
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:z2", &info));
    try std.testing.expectEqual(@as(?i64, 5000), info.expire_at_ms);

    const vp2 = Default.watchVersion(&sess, "zw:z2");
    try std.testing.expectEqual(Status.found, try Default.zsetPopMinMax(&sess, alloc, "zw:z2", false, 99, &popped));
    try expectZSetEntries(popped.entries, &.{
        .{ .member = "d", .score = 4 },
        .{ .member = "c", .score = 3 },
    });
    try std.testing.expect(st.db(0).entryPtr("zw:z2") == null);
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, "zw:z2"));
    try std.testing.expect(Default.watchVersion(&sess, "zw:z2") != vp2);
    popped.deinit(alloc);
    try std.testing.expectEqual(Status.not_found, try Default.zsetPopMinMax(&sess, alloc, "zw:z2", true, 1, &popped));
    try std.testing.expectEqual(@as(usize, 0), popped.entries.len);
    popped.deinit(alloc);
    try std.testing.expectEqual(Status.wrong_type, try Default.zsetPopMinMax(&sess, alloc, "zw:str", true, 1, &popped));
    try std.testing.expectEqual(@as(usize, 0), popped.entries.len);
    popped.deinit(alloc);
    try std.testing.expectEqual(ValueType.string, Default.valueType(&sess, "zw:str"));

    // Equal scores order by member: min pops ascending, max pops descending.
    const tie = [_]ZSetEntry{
        .{ .member = "m2", .score = 1 },
        .{ .member = "m1", .score = 1 },
        .{ .member = "m3", .score = 1 },
    };
    const tie_add = try Default.zsetAddEntries(&sess, "zw:z3", &tie);
    try std.testing.expectEqual(ZSetAddStatus.created, tie_add.status);
    try std.testing.expectEqual(Status.found, try Default.zsetPopMinMax(&sess, alloc, "zw:z3", true, 1, &popped));
    try expectZSetEntries(popped.entries, &.{.{ .member = "m1", .score = 1 }});
    popped.deinit(alloc);
    try std.testing.expectEqual(Status.found, try Default.zsetPopMinMax(&sess, alloc, "zw:z3", false, 1, &popped));
    try expectZSetEntries(popped.entries, &.{.{ .member = "m3", .score = 1 }});
    popped.deinit(alloc);
    try expectLiveZScores(liveZSetMap(&st, "zw:z3"), &.{.{ .member = "m2", .score = 1 }});

    // Replacement keeps existing member bytes, collapses duplicates with the
    // last score winning, clears TTL, and bumps the version.
    const dseed = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
    };
    const dest_add = try Default.zsetAddEntries(&sess, "zw:dest", &dseed);
    try std.testing.expectEqual(ZSetAddStatus.created, dest_add.status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "zw:dest", 5000));
    const vd0 = Default.watchVersion(&sess, "zw:dest");
    const dest_map0 = liveZSetMap(&st, "zw:dest");
    const d_b_ptr = findZSetMemberPtr(dest_map0, "b").?;
    const d_c_ptr = findZSetMemberPtr(dest_map0, "c").?;
    const repl = [_]ZSetEntry{
        .{ .member = "b", .score = 20 },
        .{ .member = "b", .score = 25 },
        .{ .member = "c", .score = 30 },
        .{ .member = "d", .score = 40 },
        .{ .member = "e", .score = 50 },
    };
    try std.testing.expectEqual(Status.updated, try Default.zsetReplaceEntries(&sess, "zw:dest", &repl));
    const dest_map1 = liveZSetMap(&st, "zw:dest");
    try expectLiveZScores(dest_map1, &.{
        .{ .member = "b", .score = 25 },
        .{ .member = "c", .score = 30 },
        .{ .member = "d", .score = 40 },
        .{ .member = "e", .score = 50 },
    });
    try std.testing.expect(d_b_ptr == findZSetMemberPtr(dest_map1, "b").?);
    try std.testing.expect(d_c_ptr == findZSetMemberPtr(dest_map1, "c").?);
    try std.testing.expect(findZSetMemberPtr(dest_map1, "a") == null);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:dest", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    try std.testing.expect(Default.watchVersion(&sess, "zw:dest") != vd0);

    const d_e_ptr = findZSetMemberPtr(dest_map1, "e").?;
    const dup_repl = [_]ZSetEntry{
        .{ .member = "e", .score = 50 },
        .{ .member = "e", .score = 55 },
        .{ .member = "d", .score = 40 },
    };
    try std.testing.expectEqual(Status.updated, try Default.zsetReplaceEntries(&sess, "zw:dest", &dup_repl));
    const dest_map2 = liveZSetMap(&st, "zw:dest");
    try expectLiveZScores(dest_map2, &.{
        .{ .member = "d", .score = 40 },
        .{ .member = "e", .score = 55 },
    });
    try std.testing.expect(d_e_ptr == findZSetMemberPtr(dest_map2, "e").?);

    // dest == source through set operations: retained members keep bytes and
    // the other source is untouched.
    const other = [_]ZSetEntry{
        .{ .member = "e", .score = 5 },
        .{ .member = "x", .score = 60 },
    };
    const other_add = try Default.zsetAddEntries(&sess, "zw:other", &other);
    try std.testing.expectEqual(ZSetAddStatus.created, other_add.status);
    const v_other = Default.watchVersion(&sess, "zw:other");
    const w11 = [_]f64{ 1, 1 };
    var opres = ZSetOpResult{};
    try std.testing.expectEqual(Status.found, try Default.zsetOpEntries(&sess, alloc, &.{ "zw:dest", "zw:other" }, .union_, &w11, .sum, &opres));
    try expectZSetEntries(opres.entries, &.{
        .{ .member = "d", .score = 40 },
        .{ .member = "e", .score = 60 },
        .{ .member = "x", .score = 60 },
    });
    try std.testing.expectEqual(Status.updated, try Default.zsetReplaceEntries(&sess, "zw:dest", opres.entries));
    opres.deinit(alloc);
    const dest_map3 = liveZSetMap(&st, "zw:dest");
    try expectLiveZScores(dest_map3, &.{
        .{ .member = "d", .score = 40 },
        .{ .member = "e", .score = 60 },
        .{ .member = "x", .score = 60 },
    });
    try std.testing.expect(d_e_ptr == findZSetMemberPtr(dest_map3, "e").?);
    try expectLiveZScores(liveZSetMap(&st, "zw:other"), &other);
    try std.testing.expectEqual(v_other, Default.watchVersion(&sess, "zw:other"));

    // Empty results delete any destination type and bump the version; missing
    // destinations report not_found without bumping.
    const v_dest = Default.watchVersion(&sess, "zw:dest");
    try std.testing.expectEqual(Status.deleted, try Default.zsetReplaceEntries(&sess, "zw:dest", &[_]ZSetEntry{}));
    try std.testing.expect(st.db(0).entryPtr("zw:dest") == null);
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, "zw:dest"));
    try std.testing.expect(Default.watchVersion(&sess, "zw:dest") != v_dest);
    const v_missing = Default.watchVersion(&sess, "zw:missing");
    try std.testing.expectEqual(Status.not_found, try Default.zsetReplaceEntries(&sess, "zw:missing", &[_]ZSetEntry{}));
    try std.testing.expectEqual(v_missing, Default.watchVersion(&sess, "zw:missing"));
    try std.testing.expect(!Default.exists(&sess, "zw:missing"));

    // Non-empty replacement creates missing keys, overwrites other types, and
    // collapses duplicate members with the last score winning.
    const xy = [_]ZSetEntry{
        .{ .member = "x", .score = 1 },
        .{ .member = "y", .score = 2 },
    };
    try std.testing.expectEqual(Status.created, try Default.zsetReplaceEntries(&sess, "zw:new", &xy));
    try expectLiveZScores(liveZSetMap(&st, "zw:new"), &xy);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:new", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    const dup_new = [_]ZSetEntry{
        .{ .member = "m1", .score = 1 },
        .{ .member = "m2", .score = 2 },
        .{ .member = "m1", .score = 3 },
    };
    try std.testing.expectEqual(Status.created, try Default.zsetReplaceEntries(&sess, "zw:dup", &dup_new));
    try expectLiveZScores(liveZSetMap(&st, "zw:dup"), &.{
        .{ .member = "m1", .score = 3 },
        .{ .member = "m2", .score = 2 },
    });
    _ = try Default.upsertString(&sess, "zw:str", .{ .value = "text", .expire_at_ms = 9000 });
    const v_str = Default.watchVersion(&sess, "zw:str");
    try std.testing.expectEqual(Status.deleted, try Default.zsetReplaceEntries(&sess, "zw:str", &[_]ZSetEntry{}));
    try std.testing.expect(st.db(0).entryPtr("zw:str") == null);
    try std.testing.expectEqual(ValueType.none, Default.valueType(&sess, "zw:str"));
    try std.testing.expect(Default.watchVersion(&sess, "zw:str") != v_str);
    _ = try Default.upsertString(&sess, "zw:str", .{ .value = "again", .expire_at_ms = 9000 });
    const v_str2 = Default.watchVersion(&sess, "zw:str");
    try std.testing.expectEqual(Status.updated, try Default.zsetReplaceEntries(&sess, "zw:str", &xy));
    try expectLiveZScores(liveZSetMap(&st, "zw:str"), &xy);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:str", &info));
    try std.testing.expectEqual(ValueType.zset, info.value_type);
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    try std.testing.expect(Default.watchVersion(&sess, "zw:str") != v_str2);

    // Expired keys are treated as absent by writes and recreated without TTL.
    const old = [_]ZSetEntry{.{ .member = "old", .score = 1 }};
    const exp_add = try Default.zsetAddEntries(&sess, "zw:exp", &old);
    try std.testing.expectEqual(ZSetAddStatus.created, exp_add.status);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "zw:exp", 1500));
    sess.setNow(1600);
    const exp_rm = Default.zsetRemoveMembers(&sess, "zw:exp", &.{"old"});
    try std.testing.expectEqual(ZSetRemoveStatus.not_found, exp_rm.status);
    try std.testing.expectEqual(@as(usize, 0), exp_rm.removed);
    try std.testing.expectEqual(Status.not_found, try Default.zsetPopMinMax(&sess, alloc, "zw:exp", true, 1, &popped));
    try std.testing.expectEqual(@as(usize, 0), popped.entries.len);
    popped.deinit(alloc);
    const fresh = [_]ZSetEntry{.{ .member = "fresh", .score = 5 }};
    const exp_add2 = try Default.zsetAddEntries(&sess, "zw:exp", &fresh);
    try std.testing.expectEqual(ZSetAddStatus.created, exp_add2.status);
    try std.testing.expectEqual(@as(usize, 1), exp_add2.added);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:exp", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    try expectLiveZScores(liveZSetMap(&st, "zw:exp"), &fresh);
    try std.testing.expectEqual(Status.updated, Default.setExpireAt(&sess, "zw:exp", 1500));
    const exp_repl = [_]ZSetEntry{
        .{ .member = "r1", .score = 1 },
        .{ .member = "r2", .score = 2 },
    };
    try std.testing.expectEqual(Status.created, try Default.zsetReplaceEntries(&sess, "zw:exp", &exp_repl));
    try expectLiveZScores(liveZSetMap(&st, "zw:exp"), &exp_repl);
    try std.testing.expectEqual(Status.found, Default.keyInfo(&sess, "zw:exp", &info));
    try std.testing.expectEqual(@as(?i64, null), info.expire_at_ms);
    sess.setNow(1000);

    // Allocation failures before commit leave the destination untouched.
    var saw_add_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        try zsetOomAdd(io, fail_index, &saw_add_oom);
    }
    try std.testing.expect(saw_add_oom);
    var saw_pop_oom = false;
    fail_index = 0;
    while (fail_index < 64) : (fail_index += 1) {
        try zsetOomPop(io, fail_index, &saw_pop_oom);
    }
    try std.testing.expect(saw_pop_oom);
    var saw_repl_oom = false;
    fail_index = 0;
    while (fail_index < 64) : (fail_index += 1) {
        try zsetOomReplace(io, fail_index, &saw_repl_oom);
    }
    try std.testing.expect(saw_repl_oom);
}

fn zsetOomAdd(io: anytype, fail_index: usize, saw_oom: *bool) !void {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
    const f_alloc = fa.allocator();
    var st2 = store_mod.Store.init(f_alloc, 2) catch return;
    defer st2.deinit();
    var locks2 = striped.ShardLocks.init(io);
    var g2 = locks2.guard();
    g2.addKey("oa:z");
    g2.lock();
    defer g2.unlock();
    var sess2 = StorageSession.init(&st2, 0, 1000);
    const base = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
    };
    const seeded = Default.zsetAddEntries(&sess2, "oa:z", &base) catch return;
    if (seeded.status != .created) return;
    if (Default.setExpireAt(&sess2, "oa:z", 5000) != .updated) return;
    const v_before = Default.watchVersion(&sess2, "oa:z");
    const next = [_]ZSetEntry{
        .{ .member = "b", .score = 20 },
        .{ .member = "c", .score = 3 },
        .{ .member = "d", .score = 4 },
        .{ .member = "e", .score = 5 },
    };
    if (Default.zsetAddEntries(&sess2, "oa:z", &next)) |outcome| {
        try std.testing.expectEqual(ZSetAddStatus.updated, outcome.status);
        try std.testing.expectEqual(@as(usize, 2), outcome.added);
        try std.testing.expectEqual(@as(usize, 3), outcome.changed);
        try expectLiveZScores(liveZSetMap(&st2, "oa:z"), &.{
            .{ .member = "a", .score = 1 },
            .{ .member = "b", .score = 20 },
            .{ .member = "c", .score = 3 },
            .{ .member = "d", .score = 4 },
            .{ .member = "e", .score = 5 },
        });
        var oinfo = KeyInfo{};
        try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "oa:z", &oinfo));
        try std.testing.expectEqual(@as(?i64, 5000), oinfo.expire_at_ms);
    } else |err| switch (err) {
        error.OutOfMemory => {
            saw_oom.* = true;
            try expectLiveZScores(liveZSetMap(&st2, "oa:z"), &base);
            try std.testing.expectEqual(v_before, Default.watchVersion(&sess2, "oa:z"));
            var oinfo = KeyInfo{};
            try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "oa:z", &oinfo));
            try std.testing.expectEqual(@as(?i64, 5000), oinfo.expire_at_ms);
        },
    }
}

fn zsetOomPop(io: anytype, fail_index: usize, saw_oom: *bool) !void {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
    const f_alloc = fa.allocator();
    var st2 = store_mod.Store.init(f_alloc, 2) catch return;
    defer st2.deinit();
    var locks2 = striped.ShardLocks.init(io);
    var g2 = locks2.guard();
    g2.addKey("op:z");
    g2.lock();
    defer g2.unlock();
    var sess2 = StorageSession.init(&st2, 0, 1000);
    const base = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
    };
    const seeded = Default.zsetAddEntries(&sess2, "op:z", &base) catch return;
    if (seeded.status != .created) return;
    if (Default.setExpireAt(&sess2, "op:z", 5000) != .updated) return;
    const v_before = Default.watchVersion(&sess2, "op:z");
    var popped = ZSetOutput{};
    if (Default.zsetPopMinMax(&sess2, f_alloc, "op:z", true, 2, &popped)) |status| {
        defer popped.deinit(f_alloc);
        try std.testing.expectEqual(Status.found, status);
        try expectZSetEntries(popped.entries, &.{
            .{ .member = "a", .score = 1 },
            .{ .member = "b", .score = 2 },
        });
        try expectLiveZScores(liveZSetMap(&st2, "op:z"), &.{.{ .member = "c", .score = 3 }});
        try std.testing.expect(Default.watchVersion(&sess2, "op:z") != v_before);
        var oinfo = KeyInfo{};
        try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "op:z", &oinfo));
        try std.testing.expectEqual(@as(?i64, 5000), oinfo.expire_at_ms);
    } else |err| switch (err) {
        error.OutOfMemory => {
            saw_oom.* = true;
            try std.testing.expectEqual(@as(usize, 0), popped.entries.len);
            try expectLiveZScores(liveZSetMap(&st2, "op:z"), &base);
            try std.testing.expectEqual(v_before, Default.watchVersion(&sess2, "op:z"));
            var oinfo = KeyInfo{};
            try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "op:z", &oinfo));
            try std.testing.expectEqual(@as(?i64, 5000), oinfo.expire_at_ms);
        },
    }
}

fn zsetOomReplace(io: anytype, fail_index: usize, saw_oom: *bool) !void {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
    const f_alloc = fa.allocator();
    var st2 = store_mod.Store.init(f_alloc, 2) catch return;
    defer st2.deinit();
    var locks2 = striped.ShardLocks.init(io);
    var g2 = locks2.guard();
    g2.addKey("or:z");
    g2.lock();
    defer g2.unlock();
    var sess2 = StorageSession.init(&st2, 0, 1000);
    const base = [_]ZSetEntry{
        .{ .member = "a", .score = 1 },
        .{ .member = "b", .score = 2 },
        .{ .member = "c", .score = 3 },
    };
    const seeded = Default.zsetAddEntries(&sess2, "or:z", &base) catch return;
    if (seeded.status != .created) return;
    if (Default.setExpireAt(&sess2, "or:z", 5000) != .updated) return;
    const v_before = Default.watchVersion(&sess2, "or:z");
    const next = [_]ZSetEntry{
        .{ .member = "b", .score = 20 },
        .{ .member = "c", .score = 30 },
        .{ .member = "d", .score = 40 },
        .{ .member = "e", .score = 50 },
    };
    if (Default.zsetReplaceEntries(&sess2, "or:z", &next)) |status| {
        try std.testing.expectEqual(Status.updated, status);
        try expectLiveZScores(liveZSetMap(&st2, "or:z"), &next);
        var oinfo = KeyInfo{};
        try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "or:z", &oinfo));
        try std.testing.expectEqual(@as(?i64, null), oinfo.expire_at_ms);
        try std.testing.expect(Default.watchVersion(&sess2, "or:z") != v_before);
    } else |err| switch (err) {
        error.OutOfMemory => {
            saw_oom.* = true;
            try expectLiveZScores(liveZSetMap(&st2, "or:z"), &base);
            try std.testing.expectEqual(v_before, Default.watchVersion(&sess2, "or:z"));
            var oinfo = KeyInfo{};
            try std.testing.expectEqual(Status.found, Default.keyInfo(&sess2, "or:z", &oinfo));
            try std.testing.expectEqual(@as(?i64, 5000), oinfo.expire_at_ms);
        },
    }
}

fn expectZSetEntries(entries: []const ZSetEntry, expected: []const ZSetEntry) !void {
    try std.testing.expectEqual(expected.len, entries.len);
    for (expected, 0..) |want, i| {
        try std.testing.expectEqualStrings(want.member, entries[i].member);
        try std.testing.expectEqual(want.score, entries[i].score);
    }
}

fn liveZSetMap(st: *store_mod.Store, key: []const u8) *std.StringHashMap(f64) {
    const e = st.db(0).entryPtr(key).?;
    return switch (e.value) {
        .zset => |*z| &z.scores,
        else => unreachable,
    };
}

fn expectLiveZScores(map: *std.StringHashMap(f64), expected: []const ZSetEntry) !void {
    try std.testing.expectEqual(expected.len, map.count());
    for (expected) |want| {
        const score = map.get(want.member) orelse return error.Unexpected;
        try std.testing.expectEqual(want.score, score);
    }
}

fn findZSetMemberPtr(map: *std.StringHashMap(f64), member: []const u8) ?[*]const u8 {
    var it = map.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, member)) return kv.key_ptr.*.ptr;
    }
    return null;
}
