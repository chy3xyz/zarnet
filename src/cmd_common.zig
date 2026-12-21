//! Shared helpers for command handler modules.

const std = @import("std");
const server = @import("server.zig");
const resp = @import("resp.zig");
const util = @import("util.zig");
const storage_session = @import("storage/session/storage_session.zig");
const garnet_api = @import("api/garnet_api.zig");

pub const Allocator = std.mem.Allocator;
pub const Server = server.Server;
pub const Client = server.Client;
pub const Out = resp.Out;
pub const StorageSession = storage_session.StorageSession;
/// Default GarnetApi implementation backed by the sharded in-memory store.
pub const GarnetApi = garnet_api.Default;
pub const StringOutput = garnet_api.StringOutput;
pub const StringUpsert = garnet_api.StringUpsert;
pub const KeyInfo = garnet_api.KeyInfo;
pub const KeysOutput = garnet_api.KeysOutput;
pub const ZSetEntry = garnet_api.ZSetEntry;
pub const ZSetOutput = garnet_api.ZSetOutput;
pub const ZSetUpsert = garnet_api.ZSetUpsert;
pub const ZSetPage = garnet_api.ZSetPage;
pub const ZSetAddStatus = garnet_api.ZSetAddStatus;
pub const ZSetAddOutcome = garnet_api.ZSetAddOutcome;
pub const ZSetRemoveStatus = garnet_api.ZSetRemoveStatus;
pub const ZSetRemoveOutcome = garnet_api.ZSetRemoveOutcome;
pub const ZSetOpKind = garnet_api.ZSetOpKind;
pub const ZSetAggregate = garnet_api.ZSetAggregate;
pub const ZSetOpResult = garnet_api.ZSetOpResult;
pub const ListOutput = garnet_api.ListOutput;
pub const ListUpsert = garnet_api.ListUpsert;
pub const ListPushStatus = garnet_api.ListPushStatus;
pub const ListPushOutcome = garnet_api.ListPushOutcome;
pub const ListSetStatus = garnet_api.ListSetStatus;
pub const ListRemStatus = garnet_api.ListRemStatus;
pub const ListRemOutcome = garnet_api.ListRemOutcome;
pub const ListInsertStatus = garnet_api.ListInsertStatus;
pub const ListInsertOutcome = garnet_api.ListInsertOutcome;
pub const ListMoveStatus = garnet_api.ListMoveStatus;
pub const ListRangeView = garnet_api.ListRangeView;
pub const ListPosQuery = garnet_api.ListPosQuery;
pub const ListPosOutput = garnet_api.ListPosOutput;
pub const SetOutput = garnet_api.SetOutput;
pub const SetUpsert = garnet_api.SetUpsert;
pub const SetAddStatus = garnet_api.SetAddStatus;
pub const SetAddOutcome = garnet_api.SetAddOutcome;
pub const SetRemoveStatus = garnet_api.SetRemoveStatus;
pub const SetRemoveOutcome = garnet_api.SetRemoveOutcome;
pub const SetMoveStatus = garnet_api.SetMoveStatus;
pub const SetMembersPage = garnet_api.SetMembersPage;
pub const SetOpKind = garnet_api.SetOpKind;
pub const SetOpMembers = garnet_api.SetOpMembers;
pub const HashEntry = garnet_api.HashEntry;
pub const HashOutput = garnet_api.HashOutput;
pub const HashUpsert = garnet_api.HashUpsert;
pub const HashSetStatus = garnet_api.HashSetStatus;
pub const HashSetOutcome = garnet_api.HashSetOutcome;
pub const HashDeleteStatus = garnet_api.HashDeleteStatus;
pub const HashDeleteOutcome = garnet_api.HashDeleteOutcome;
pub const HashPage = garnet_api.HashPage;
pub const DbStats = garnet_api.DbStats;
pub const Status = garnet_api.Status;

pub const msg_wrongtype = "WRONGTYPE Operation against a key holding the wrong kind of value";
pub const msg_integer = "ERR value is not an integer or out of range";
pub const msg_float = "ERR value is not a valid float";
pub const msg_syntax = "ERR syntax error";

pub fn wrongType(out: *Out) !void {
    try out.err(msg_wrongtype);
}
pub fn integerErr(out: *Out) !void {
    try out.err(msg_integer);
}
pub fn floatErr(out: *Out) !void {
    try out.err(msg_float);
}
pub fn syntaxErr(out: *Out) !void {
    try out.err(msg_syntax);
}

pub fn eqi(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Build a storage session for the client's currently selected database.
/// The caller must already hold (or the command dispatcher holds) the shard
/// locks for any key accessed through the returned session.
pub fn openSession(srv: *Server, c: *Client, now: i64) StorageSession {
    return StorageSession.init(&srv.store, c.db, now);
}

/// Build a storage session for an explicit database index.
pub fn openSessionAt(srv: *Server, db_index: u16, now: i64) StorageSession {
    return StorageSession.init(&srv.store, db_index, now);
}

pub fn nowMs(srv: *Server) i64 {
    return Server.nowMs(srv.io);
}

/// Convert seconds to milliseconds with overflow checking.
pub fn secsToMs(s: []const u8) error{ InvalidInteger, Overflow }!i64 {
    const v = try util.parseInt(s);
    return std.math.mul(i64, v, 1000) catch error.Overflow;
}

/// Parse a TTL argument for SET/SETEX; returns error when <= 0.
pub fn parseTtlMs(s: []const u8, as_seconds: bool, now: i64) error{ InvalidInteger, Overflow, InvalidTtl }!i64 {
    const v = try util.parseInt(s);
    if (v <= 0) return error.InvalidTtl;
    if (as_seconds) {
        const ms = std.math.mul(i64, v, 1000) catch return error.Overflow;
        return std.math.add(i64, now, ms) catch return error.Overflow;
    }
    return std.math.add(i64, now, v) catch return error.Overflow;
}

pub fn parseAbsMs(s: []const u8, as_seconds: bool) error{ InvalidInteger, Overflow }!i64 {
    const v = try util.parseInt(s);
    if (as_seconds) return std.math.mul(i64, v, 1000) catch error.Overflow;
    return v;
}

// ---------------------------------------------------------------------------
// Sorted-set ordering helpers
// ---------------------------------------------------------------------------

pub const ZEntry = struct {
    member: []const u8,
    score: f64,
};

fn zLess(_: void, a: ZEntry, b: ZEntry) bool {
    if (a.score < b.score) return true;
    if (a.score > b.score) return false;
    return std.mem.order(u8, a.member, b.member) == .lt;
}

/// Collect all members of a sorted set ordered ascending by (score, member).
/// Caller owns the returned slice (members point into the zset).
pub fn collectSorted(alloc: Allocator, scores: *const std.StringHashMap(f64)) ![]ZEntry {
    var list: std.ArrayList(ZEntry) = .empty;
    errdefer list.deinit(alloc);
    var it = scores.iterator();
    while (it.next()) |e| {
        try list.append(alloc, .{ .member = e.key_ptr.*, .score = e.value_ptr.* });
    }
    const slice = try list.toOwnedSlice(alloc);
    std.mem.sort(ZEntry, slice, {}, zLess);
    return slice;
}

pub fn isFinite(f: f64) bool {
    return !std.math.isNan(f) and !std.math.isInf(f);
}

// ---------------------------------------------------------------------------
// Random helpers (uses the OS-backed Io CSPRNG)
// ---------------------------------------------------------------------------

pub fn randomBelow(srv: *Server, n: usize) usize {
    if (n <= 1) return 0;
    return @intCast(randomSeed(srv) % n);
}

/// Fresh 64-bit random seed from the Io random source for backend-local
/// selection (for example SPOP member shuffling).
pub fn randomSeed(srv: *Server) u64 {
    var buf: [8]u8 = undefined;
    std.Io.random(srv.io, &buf);
    return std.mem.readInt(u64, &buf, .big);
}

/// Shuffle a slice in place using the Io random source.
pub fn shuffle(srv: *Server, comptime T: type, items: []T) void {
    if (items.len < 2) return;
    var i: usize = items.len - 1;
    while (i > 0) : (i -= 1) {
        const j = randomBelow(srv, i + 1);
        const tmp = items[i];
        items[i] = items[j];
        items[j] = tmp;
    }
}
