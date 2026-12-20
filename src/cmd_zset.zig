//! Sorted-set commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;
const ZEntry = c.ZEntry;

fn createZSet(db: *store.Database, key: []const u8) !*store.ZSet {
    try db.putEntry(key, .{ .value = .{ .zset = store.ZSet.init(db.alloc) } });
    return &db.entryPtr(key).?.value.zset;
}

fn maybeDeleteEmptyZSet(db: *store.Database, key: []const u8, count: usize) void {
    if (count == 0) _ = db.remove(key);
    db.bumpVersion(key);
}

const ZRangeFlags = struct {
    by_score: bool,
    by_lex: bool,
    rev: bool,
    withscores: bool,
    limit_offset: i64,
    limit_count: ?i64,
};

const ScoreBound = struct { value: f64, exclusive: bool };

fn parseScoreBound(s: []const u8) !ScoreBound {
    if (s.len == 0) return error.InvalidFloat;
    if (s[0] == '(') {
        return .{ .value = try util.parseFloat(s[1..]), .exclusive = true };
    }
    return .{ .value = try util.parseFloat(s), .exclusive = false };
}

fn scoreInBounds(score: f64, min: ScoreBound, max: ScoreBound) bool {
    const lo = if (min.exclusive) score > min.value else score >= min.value;
    const hi = if (max.exclusive) score < max.value else score <= max.value;
    return lo and hi;
}

const LexKind = enum { neg_inf, pos_inf, inclusive, exclusive };
const LexBound = struct { kind: LexKind, value: []const u8 = "" };

fn parseLexBound(s: []const u8) error{InvalidLex}!LexBound {
    if (s.len == 0) return error.InvalidLex;
    if (std.mem.eql(u8, s, "-")) return .{ .kind = .neg_inf };
    if (std.mem.eql(u8, s, "+")) return .{ .kind = .pos_inf };
    if (s[0] == '[') return .{ .kind = .inclusive, .value = s[1..] };
    if (s[0] == '(') return .{ .kind = .exclusive, .value = s[1..] };
    return error.InvalidLex;
}

fn lexInBounds(member: []const u8, min: LexBound, max: LexBound) bool {
    if (min.kind == .pos_inf or max.kind == .neg_inf) return false;
    const lo = switch (min.kind) {
        .neg_inf => true,
        .inclusive => std.mem.order(u8, member, min.value) != .lt,
        .exclusive => std.mem.order(u8, member, min.value) == .gt,
        .pos_inf => false,
    };
    if (!lo) return false;
    const hi = switch (max.kind) {
        .pos_inf => true,
        .inclusive => std.mem.order(u8, member, max.value) != .gt,
        .exclusive => std.mem.order(u8, member, max.value) == .lt,
        .neg_inf => false,
    };
    return hi;
}

fn lexLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn scoreBulk(out: *Out, score: f64) !void {
    // RESP2: bulk string; RESP3: native double.
    try out.double(score);
}

fn emitEntries(out: *Out, entries: []const ZEntry, withscores: bool) !void {
    if (!withscores) {
        try out.arrayLen(entries.len);
        for (entries) |e| try out.bulk(e.member);
        return;
    }
    if (out.proto >= 3) {
        // RESP3: array of [member, score] pairs.
        try out.arrayLen(entries.len);
        for (entries) |e| {
            try out.arrayLen(2);
            try out.bulk(e.member);
            try scoreBulk(out, e.score);
        }
    } else {
        try out.arrayLen(entries.len * 2);
        for (entries) |e| {
            try out.bulk(e.member);
            try scoreBulk(out, e.score);
        }
    }
}

fn emitMembers(out: *Out, members: []const []const u8) !void {
    try out.arrayLen(members.len);
    for (members) |m| try out.bulk(m);
}

fn isOption(tok: []const u8, comptime name: []const u8) bool {
    return c.eqi(tok, name);
}

fn parseZRangeFlags(args: []const []const u8, opt_start: usize, allow_withscores: bool, out: *Out) !?ZRangeFlags {
    var f: ZRangeFlags = .{
        .by_score = false,
        .by_lex = false,
        .rev = false,
        .withscores = false,
        .limit_offset = @as(i64, 0),
        .limit_count = @as(?i64, null),
    };
    var i: usize = opt_start;
    while (i < args.len) : (i += 1) {
        if (isOption(args[i], "BYSCORE")) {
            f.by_score = true;
        } else if (isOption(args[i], "BYLEX")) {
            f.by_lex = true;
        } else if (isOption(args[i], "REV")) {
            f.rev = true;
        } else if (isOption(args[i], "WITHSCORES")) {
            if (!allow_withscores) {
                try c.syntaxErr(out);
                return null;
            }
            f.withscores = true;
        } else if (isOption(args[i], "LIMIT")) {
            if (i + 2 >= args.len) {
                try c.syntaxErr(out);
                return null;
            }
            const off = util.parseInt(args[i + 1]) catch {
                try c.integerErr(out);
                return null;
            };
            const cnt = util.parseInt(args[i + 2]) catch {
                try c.integerErr(out);
                return null;
            };
            f.limit_offset = off;
            f.limit_count = cnt;
            i += 2;
        } else {
            try c.syntaxErr(out);
            return null;
        }
    }
    if (f.by_score and f.by_lex) {
        try out.err("ERR BYSCORE and BYLEX options are not compatible");
        return null;
    }
    if (f.limit_count != null and !f.by_score and !f.by_lex) {
        try out.err("ERR syntax error, LIMIT is only supported in combination with either BYSCORE or BYLEX");
        return null;
    }
    if (f.by_lex and f.withscores) {
        try out.err("ERR syntax error, WITHSCORES not supported in combination with BYLEX");
        return null;
    }
    return f;
}

fn handleZRangeMode(srv: *Server, db: *store.Database, args: []const []const u8, out: *Out, flags: ZRangeFlags) !void {
    const now = c.nowMs(srv);
    const e = db.getEntry(args[1], now);
    if (e == null) {
        try out.arrayLen(0);
        return;
    }
    const scores = switch (e.?.value) {
        .zset => |*z| &z.scores,
        else => {
            try c.wrongType(out);
            return;
        },
    };
    const rev = flags.rev;
    if (flags.by_score) {
        const min_s = if (rev) args[3] else args[2];
        const max_s = if (rev) args[2] else args[3];
        const min = parseScoreBound(min_s) catch {
            try c.floatErr(out);
            return;
        };
        const max = parseScoreBound(max_s) catch {
            try c.floatErr(out);
            return;
        };
        const sorted = try c.collectSorted(srv.gpa, scores);
        defer srv.gpa.free(sorted);
        var selected: std.ArrayList(ZEntry) = .empty;
        defer selected.deinit(srv.gpa);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < sorted.len) : (idx += 1) {
            const entry = if (rev) sorted[sorted.len - 1 - idx] else sorted[idx];
            if (!scoreInBounds(entry.score, min, max)) continue;
            if (seen < flags.limit_offset) {
                seen += 1;
                continue;
            }
            seen += 1;
            if (cnt >= 0 and emitted >= cnt) break;
            try selected.append(srv.gpa, entry);
            emitted += 1;
        }
        try emitEntries(out, selected.items, flags.withscores);
        return;
    }
    if (flags.by_lex) {
        const min_s = if (rev) args[3] else args[2];
        const max_s = if (rev) args[2] else args[3];
        const min = parseLexBound(min_s) catch {
            try out.err("ERR min or max not valid string range item");
            return;
        };
        const max = parseLexBound(max_s) catch {
            try out.err("ERR min or max not valid string range item");
            return;
        };
        var members: std.ArrayList([]const u8) = .empty;
        defer members.deinit(srv.gpa);
        try members.ensureTotalCapacity(srv.gpa, scores.count());
        var it = scores.iterator();
        while (it.next()) |kv| members.appendAssumeCapacity(kv.key_ptr.*);
        std.mem.sort([]const u8, members.items, {}, lexLess);
        var out_members: std.ArrayList([]const u8) = .empty;
        defer out_members.deinit(srv.gpa);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < members.items.len) : (idx += 1) {
            const m = if (rev) members.items[members.items.len - 1 - idx] else members.items[idx];
            if (!lexInBounds(m, min, max)) continue;
            if (seen < flags.limit_offset) {
                seen += 1;
                continue;
            }
            seen += 1;
            if (cnt >= 0 and emitted >= cnt) break;
            try out_members.append(srv.gpa, m);
            emitted += 1;
        }
        try emitMembers(out, out_members.items);
        return;
    }
    // Rank mode.
    const start = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const stop = util.parseInt(args[3]) catch {
        try c.integerErr(out);
        return;
    };
    const sorted = try c.collectSorted(srv.gpa, scores);
    defer srv.gpa.free(sorted);
    if (rev) std.mem.reverse(ZEntry, sorted);
    const r = util.normalizeRange(start, stop, sorted.len);
    if (r.empty) {
        try out.arrayLen(0);
    } else {
        try emitEntries(out, sorted[r.start .. r.stop + 1], flags.withscores);
    }
}

// ---------------------------------------------------------------------------
// GarnetApi-backed helpers and pure logic for sorted-set set operations
// ---------------------------------------------------------------------------

const ReadOutcome = enum { found, missing, wrong_type };

fn readZSetKey(
    srv: *Server,
    sess: *const c.StorageSession,
    key: []const u8,
    out: *c.ZSetOutput,
) !ReadOutcome {
    switch (try c.GarnetApi.readZSet(sess, srv.gpa, key, out)) {
        .found => return .found,
        .not_found => return .missing,
        .wrong_type => return .wrong_type,
        else => unreachable,
    }
}

const ZSnap = struct {
    out: c.ZSetOutput = .{},
    found: bool = false,
};

fn loadSnaps(
    srv: *Server,
    sess: *const c.StorageSession,
    keys: []const []const u8,
    snaps: *std.ArrayList(ZSnap),
    out: *Out,
) !bool {
    for (keys) |key| {
        var so = c.ZSetOutput{};
        switch (try readZSetKey(srv, sess, key, &so)) {
            .found => snaps.append(srv.gpa, .{ .out = so, .found = true }) catch |err| {
                so.deinit(srv.gpa);
                return err;
            },
            .missing => try snaps.append(srv.gpa, .{ .out = .{}, .found = false }),
            .wrong_type => {
                try c.wrongType(out);
                return false;
            },
        }
    }
    return true;
}

fn freeSnaps(alloc: std.mem.Allocator, snaps: *std.ArrayList(ZSnap)) void {
    for (snaps.items) |*s| {
        if (s.found) s.out.deinit(alloc);
    }
    snaps.deinit(alloc);
}

/// Binary search a snapshot produced by GarnetApi.readZSet (sorted by member).
fn findScore(entries: []const c.ZSetEntry, member: []const u8) ?f64 {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].member, member)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return entries[mid].score,
        }
    }
    return null;
}

fn zEntryLess(_: void, a: c.ZEntry, b: c.ZEntry) bool {
    if (a.score < b.score) return true;
    if (a.score > b.score) return false;
    return std.mem.order(u8, a.member, b.member) == .lt;
}

fn memberLexLess(_: void, a: c.ZEntry, b: c.ZEntry) bool {
    return std.mem.order(u8, a.member, b.member) == .lt;
}

const Aggregate = enum { sum, min, max };

fn combineAggregate(agg: Aggregate, acc: f64, weighted: f64) f64 {
    return switch (agg) {
        .sum => acc + weighted,
        .min => @min(acc, weighted),
        .max => @max(acc, weighted),
    };
}

/// ZDIFF core: members of sources[0] absent from every other non-null source.
/// Missing keys are passed as null. Every non-null source must be sorted by
/// member (as returned by readZSet). Result is sorted by (score, member).
fn diffEntries(alloc: std.mem.Allocator, sources: []const ?[]const c.ZSetEntry) ![]c.ZEntry {
    var list: std.ArrayList(c.ZEntry) = .empty;
    errdefer list.deinit(alloc);
    if (sources.len > 0) {
        if (sources[0]) |first| {
            outer: for (first) |kv| {
                var j: usize = 1;
                while (j < sources.len) : (j += 1) {
                    const other = sources[j] orelse continue;
                    if (findScore(other, kv.member) != null) continue :outer;
                }
                try list.append(alloc, .{ .member = kv.member, .score = kv.score });
            }
        }
    }
    const slice = try list.toOwnedSlice(alloc);
    std.mem.sort(c.ZEntry, slice, {}, zEntryLess);
    return slice;
}

/// ZINTER/ZUNION core. For ZINTER any missing (null) source yields an empty
/// result; for ZUNION missing sources are skipped. Weights must match sources.
/// Weights are applied per source before aggregating; result is sorted by
/// (score, member) to stay deterministic.
fn combineEntries(
    alloc: std.mem.Allocator,
    sources: []const ?[]const c.ZSetEntry,
    is_inter: bool,
    weights: []const f64,
    agg: Aggregate,
) ![]c.ZEntry {
    var result = std.StringHashMap(f64).init(alloc);
    defer result.deinit();
    if (is_inter) {
        var any_missing = false;
        for (sources) |s| {
            if (s == null) {
                any_missing = true;
                break;
            }
        }
        if (!any_missing and sources.len > 0) {
            const base = sources[0].?;
            outer: for (base) |kv| {
                var agg_score = kv.score * weights[0];
                var j: usize = 1;
                while (j < sources.len) : (j += 1) {
                    const sc = findScore(sources[j].?, kv.member) orelse continue :outer;
                    agg_score = combineAggregate(agg, agg_score, sc * weights[j]);
                }
                try result.put(kv.member, agg_score);
            }
        }
    } else {
        for (sources, 0..) |maybe_s, idx| {
            const s = maybe_s orelse continue;
            for (s) |kv| {
                const weighted = kv.score * weights[idx];
                const gop = try result.getOrPut(kv.member);
                if (!gop.found_existing) {
                    gop.key_ptr.* = kv.member;
                    gop.value_ptr.* = weighted;
                } else {
                    gop.value_ptr.* = combineAggregate(agg, gop.value_ptr.*, weighted);
                }
            }
        }
    }
    var list: std.ArrayList(c.ZEntry) = .empty;
    errdefer list.deinit(alloc);
    var it = result.iterator();
    while (it.next()) |kv| {
        try list.append(alloc, .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* });
    }
    const slice = try list.toOwnedSlice(alloc);
    std.mem.sort(c.ZEntry, slice, {}, zEntryLess);
    return slice;
}

/// ZINTERCARD core: cardinality of the intersection, stopping at limit when
/// limit > 0 (0 means unlimited). Missing keys yield 0.
fn interCard(sources: []const ?[]const c.ZSetEntry, limit: usize) usize {
    var any_missing = false;
    for (sources) |s| {
        if (s == null) {
            any_missing = true;
            break;
        }
    }
    if (any_missing or sources.len == 0) return 0;
    var base_idx: usize = 0;
    for (sources, 0..) |s, idx| {
        if (s.?.len < sources[base_idx].?.len) base_idx = idx;
    }
    var cnt: usize = 0;
    for (sources[base_idx].?) |kv| {
        var present = true;
        for (sources, 0..) |s, idx| {
            if (idx == base_idx) continue;
            if (findScore(s.?, kv.member) == null) {
                present = false;
                break;
            }
        }
        if (!present) continue;
        cnt += 1;
        if (limit > 0 and cnt >= limit) break;
    }
    return cnt;
}

const msg_need_key = "ERR at least 1 input key is needed for ZUNIONSTORE/ZINTERSTORE";

fn parseNumkeys(
    args: []const []const u8,
    numkeys_idx: usize,
    keys_start: usize,
    msg: []const u8,
    out: *Out,
) !?usize {
    const numkeys = util.parseInt(args[numkeys_idx]) catch {
        try c.integerErr(out);
        return null;
    };
    if (numkeys <= 0 or keys_start > args.len or @as(usize, @intCast(numkeys)) > args.len - keys_start) {
        try out.err(msg);
        return null;
    }
    return @intCast(numkeys);
}

/// Write a result through GarnetApi as destination: empty deletes any
/// existing destination and returns 0; non-empty overwrites any type and
/// clears the TTL. Safe when destination aliases a source because callers
/// hold API-owned snapshots of the sources.
fn storeResult(
    srv: *Server,
    sess: *const c.StorageSession,
    dest: []const u8,
    entries: []const c.ZEntry,
    out: *Out,
) !void {
    if (entries.len == 0) {
        _ = try c.GarnetApi.upsertZSet(sess, dest, .{ .entries = &[_]c.ZSetEntry{}, .overwrite = true });
        try out.int(0);
        return;
    }
    const zentries = try srv.gpa.alloc(c.ZSetEntry, entries.len);
    defer srv.gpa.free(zentries);
    for (entries, 0..) |e, idx| {
        zentries[idx] = .{ .member = e.member, .score = e.score };
    }
    _ = try c.GarnetApi.upsertZSet(sess, dest, .{
        .entries = zentries,
        .expire_at_ms = null,
        .overwrite = true,
    });
    try out.int(@intCast(entries.len));
}

/// Select members from a source snapshot for ZRANGESTORE, mirroring the
/// semantics of handleZRangeMode (BYSCORE / BYLEX / rank, REV, LIMIT).
fn selectFromSnapshot(
    srv: *Server,
    snapshot: []const c.ZSetEntry,
    min_arg: []const u8,
    max_arg: []const u8,
    flags: ZRangeFlags,
    selected: *std.ArrayList(c.ZEntry),
    out: *Out,
) !bool {
    const rev = flags.rev;
    if (flags.by_score) {
        const min_s = if (rev) max_arg else min_arg;
        const max_s = if (rev) min_arg else max_arg;
        const min = parseScoreBound(min_s) catch {
            try c.floatErr(out);
            return false;
        };
        const max = parseScoreBound(max_s) catch {
            try c.floatErr(out);
            return false;
        };
        const sorted = try srv.gpa.alloc(c.ZEntry, snapshot.len);
        defer srv.gpa.free(sorted);
        for (snapshot, 0..) |e, i| sorted[i] = .{ .member = e.member, .score = e.score };
        std.mem.sort(c.ZEntry, sorted, {}, zEntryLess);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < sorted.len) : (idx += 1) {
            const entry = if (rev) sorted[sorted.len - 1 - idx] else sorted[idx];
            if (!scoreInBounds(entry.score, min, max)) continue;
            if (seen < flags.limit_offset) {
                seen += 1;
                continue;
            }
            seen += 1;
            if (cnt >= 0 and emitted >= cnt) break;
            try selected.append(srv.gpa, entry);
            emitted += 1;
        }
        return true;
    }
    if (flags.by_lex) {
        const min_s = if (rev) max_arg else min_arg;
        const max_s = if (rev) min_arg else max_arg;
        const min = parseLexBound(min_s) catch {
            try out.err("ERR min or max not valid string range item");
            return false;
        };
        const max = parseLexBound(max_s) catch {
            try out.err("ERR min or max not valid string range item");
            return false;
        };
        const sorted = try srv.gpa.alloc(c.ZEntry, snapshot.len);
        defer srv.gpa.free(sorted);
        for (snapshot, 0..) |e, i| sorted[i] = .{ .member = e.member, .score = e.score };
        std.mem.sort(c.ZEntry, sorted, {}, memberLexLess);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < sorted.len) : (idx += 1) {
            const entry = if (rev) sorted[sorted.len - 1 - idx] else sorted[idx];
            if (!lexInBounds(entry.member, min, max)) continue;
            if (seen < flags.limit_offset) {
                seen += 1;
                continue;
            }
            seen += 1;
            if (cnt >= 0 and emitted >= cnt) break;
            try selected.append(srv.gpa, entry);
            emitted += 1;
        }
        return true;
    }
    // Rank mode.
    const start = util.parseInt(min_arg) catch {
        try c.integerErr(out);
        return false;
    };
    const stop = util.parseInt(max_arg) catch {
        try c.integerErr(out);
        return false;
    };
    const sorted = try srv.gpa.alloc(c.ZEntry, snapshot.len);
    defer srv.gpa.free(sorted);
    for (snapshot, 0..) |e, i| sorted[i] = .{ .member = e.member, .score = e.score };
    std.mem.sort(c.ZEntry, sorted, {}, zEntryLess);
    if (rev) std.mem.reverse(c.ZEntry, sorted);
    const r = util.normalizeRange(start, stop, sorted.len);
    if (!r.empty) {
        for (sorted[r.start .. r.stop + 1]) |e| try selected.append(srv.gpa, e);
    }
    return true;
}

fn handleZSetDiff(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
    is_store: bool,
) !void {
    const numkeys_idx: usize = if (is_store) 2 else 1;
    const keys_start: usize = if (is_store) 3 else 2;
    const nk = (try parseNumkeys(args, numkeys_idx, keys_start, msg_need_key, out)) orelse return;
    const keys = args[keys_start .. keys_start + nk];
    var withscores = false;
    if (is_store) {
        if (keys_start + nk != args.len) {
            try c.syntaxErr(out);
            return;
        }
    } else {
        var i = keys_start + nk;
        while (i < args.len) : (i += 1) {
            if (isOption(args[i], "WITHSCORES")) {
                withscores = true;
            } else {
                try c.syntaxErr(out);
                return;
            }
        }
    }
    var snaps: std.ArrayList(ZSnap) = .empty;
    defer freeSnaps(srv.gpa, &snaps);
    if (!try loadSnaps(srv, sess, keys, &snaps, out)) return;
    var sources: std.ArrayList(?[]const c.ZSetEntry) = .empty;
    defer sources.deinit(srv.gpa);
    for (snaps.items) |s| try sources.append(srv.gpa, if (s.found) s.out.entries else null);
    const result = try diffEntries(srv.gpa, sources.items);
    defer srv.gpa.free(result);
    if (is_store) {
        try storeResult(srv, sess, args[1], result, out);
    } else {
        try emitEntries(out, result, withscores);
    }
}

fn handleZSetCombine(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
    is_inter: bool,
) !void {
    const nk = (try parseNumkeys(args, 1, 2, msg_need_key, out)) orelse return;
    const keys = args[2 .. 2 + nk];
    var weights: std.ArrayList(f64) = .empty;
    defer weights.deinit(srv.gpa);
    var agg: Aggregate = .sum;
    var withscores = false;
    var weights_given = false;
    var i: usize = 2 + nk;
    while (i < args.len) : (i += 1) {
        if (isOption(args[i], "WEIGHTS")) {
            if (i + nk >= args.len) {
                try c.syntaxErr(out);
                return;
            }
            weights.clearRetainingCapacity();
            var j: usize = 0;
            while (j < nk) : (j += 1) {
                const w = util.parseFloat(args[i + 1 + j]) catch {
                    try out.err("ERR weight value is not a float");
                    return;
                };
                try weights.append(srv.gpa, w);
            }
            weights_given = true;
            i += nk;
        } else if (isOption(args[i], "AGGREGATE")) {
            if (i + 1 >= args.len) {
                try c.syntaxErr(out);
                return;
            }
            i += 1;
            if (isOption(args[i], "SUM")) {
                agg = .sum;
            } else if (isOption(args[i], "MIN")) {
                agg = .min;
            } else if (isOption(args[i], "MAX")) {
                agg = .max;
            } else {
                try c.syntaxErr(out);
                return;
            }
        } else if (isOption(args[i], "WITHSCORES")) {
            withscores = true;
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    if (!weights_given) {
        var j: usize = 0;
        while (j < nk) : (j += 1) try weights.append(srv.gpa, 1.0);
    }
    var snaps: std.ArrayList(ZSnap) = .empty;
    defer freeSnaps(srv.gpa, &snaps);
    if (!try loadSnaps(srv, sess, keys, &snaps, out)) return;
    var sources: std.ArrayList(?[]const c.ZSetEntry) = .empty;
    defer sources.deinit(srv.gpa);
    for (snaps.items) |s| try sources.append(srv.gpa, if (s.found) s.out.entries else null);
    const result = try combineEntries(srv.gpa, sources.items, is_inter, weights.items, agg);
    defer srv.gpa.free(result);
    try emitEntries(out, result, withscores);
}

fn handleZInterCard(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
) !void {
    const nk = (try parseNumkeys(args, 1, 2, "ERR numkeys should be greater than 0", out)) orelse return;
    const keys = args[2 .. 2 + nk];
    var limit: usize = 0;
    var i: usize = 2 + nk;
    while (i < args.len) : (i += 1) {
        if (isOption(args[i], "LIMIT") and i + 1 < args.len) {
            i += 1;
            const n = util.parseInt(args[i]) catch {
                try c.integerErr(out);
                return;
            };
            if (n < 0) {
                try out.err("ERR LIMIT can't be negative");
                return;
            }
            limit = @intCast(n);
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    var snaps: std.ArrayList(ZSnap) = .empty;
    defer freeSnaps(srv.gpa, &snaps);
    if (!try loadSnaps(srv, sess, keys, &snaps, out)) return;
    var sources: std.ArrayList(?[]const c.ZSetEntry) = .empty;
    defer sources.deinit(srv.gpa);
    for (snaps.items) |s| try sources.append(srv.gpa, if (s.found) s.out.entries else null);
    const n = interCard(sources.items, limit);
    try out.int(@intCast(n));
}

fn handleZRangeStore(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
) !void {
    const dest = args[1];
    const source = args[2];
    const flags = (try parseZRangeFlags(args, 5, false, out)) orelse return;
    var zout = c.ZSetOutput{};
    var found = false;
    switch (try readZSetKey(srv, sess, source, &zout)) {
        .missing => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => found = true,
    }
    defer if (found) zout.deinit(srv.gpa);
    var selected: std.ArrayList(c.ZEntry) = .empty;
    defer selected.deinit(srv.gpa);
    if (found) {
        if (!try selectFromSnapshot(srv, zout.entries, args[3], args[4], flags, &selected, out)) return;
    }
    try storeResult(srv, sess, dest, selected.items, out);
}

fn handleZMpop(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
) !void {
    const nk = (try parseNumkeys(args, 1, 2, "ERR numkeys should be greater than 0", out)) orelse return;
    const keys = args[2 .. 2 + nk];
    if (2 + nk >= args.len) {
        try c.syntaxErr(out);
        return;
    }
    const dir = args[2 + nk];
    var pop_min = false;
    if (isOption(dir, "MIN")) {
        pop_min = true;
    } else if (isOption(dir, "MAX")) {
        pop_min = false;
    } else {
        try c.syntaxErr(out);
        return;
    }
    var count: usize = 1;
    const opt_i: usize = 3 + nk;
    if (opt_i < args.len) {
        if (!isOption(args[opt_i], "COUNT") or opt_i + 2 != args.len) {
            try c.syntaxErr(out);
            return;
        }
        const n = util.parseInt(args[opt_i + 1]) catch {
            try c.integerErr(out);
            return;
        };
        if (n <= 0) {
            try out.err("ERR count should be greater than 0");
            return;
        }
        count = @intCast(n);
    }
    for (keys) |key| {
        var zout = c.ZSetOutput{};
        switch (try readZSetKey(srv, sess, key, &zout)) {
            .missing => continue,
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            .found => {},
        }
        defer zout.deinit(srv.gpa);
        if (zout.entries.len == 0) continue;
        const sorted = try srv.gpa.alloc(c.ZEntry, zout.entries.len);
        defer srv.gpa.free(sorted);
        for (zout.entries, 0..) |e, idx| sorted[idx] = .{ .member = e.member, .score = e.score };
        std.mem.sort(c.ZEntry, sorted, {}, zEntryLess);
        const take = @min(count, sorted.len);
        var remaining: std.ArrayList(c.ZSetEntry) = .empty;
        defer remaining.deinit(srv.gpa);
        if (pop_min) {
            try remaining.ensureTotalCapacity(srv.gpa, sorted.len - take);
            for (sorted[take..]) |e| remaining.appendAssumeCapacity(.{ .member = e.member, .score = e.score });
        } else {
            try remaining.ensureTotalCapacity(srv.gpa, sorted.len - take);
            for (sorted[0 .. sorted.len - take]) |e| remaining.appendAssumeCapacity(.{ .member = e.member, .score = e.score });
        }
        _ = try c.GarnetApi.upsertZSet(sess, key, .{
            .entries = remaining.items,
            .expire_at_ms = zout.expire_at_ms,
            .overwrite = false,
        });
        try out.arrayLen(2);
        try out.bulk(key);
        try out.arrayLen(take);
        var j: usize = 0;
        while (j < take) : (j += 1) {
            const entry = if (pop_min) sorted[j] else sorted[sorted.len - 1 - j];
            try out.arrayLen(2);
            try out.bulk(entry.member);
            try scoreBulk(out, entry.score);
        }
        return;
    }
    try out.nilArray();
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);
    var sess = c.openSession(srv, cl, now);

    switch (id) {
        .ZADD => {
            const key = args[1];
            var nx = false;
            var xx = false;
            var gt = false;
            var lt = false;
            var ch = false;
            var incr = false;
            var i: usize = 2;
            while (i < args.len) : (i += 1) {
                if (isOption(args[i], "NX")) nx = true else if (isOption(args[i], "XX")) xx = true else if (isOption(args[i], "GT")) gt = true else if (isOption(args[i], "LT")) lt = true else if (isOption(args[i], "CH")) ch = true else if (isOption(args[i], "INCR")) incr = true else break;
            }
            if (nx and xx) {
                try out.err("ERR XX and NX options at the same time are not compatible");
                return true;
            }
            if ((gt and lt) or (nx and (gt or lt))) {
                try out.err("ERR GT, LT, and/or NX options at the same time are not compatible");
                return true;
            }
            const rem = args.len - i;
            if (rem == 0 or rem % 2 != 0) {
                try out.err("ERR wrong number of arguments for 'zadd' command");
                return true;
            }
            if (incr and rem != 2) {
                try out.err("ERR INCR option supports a single increment-element pair");
                return true;
            }
            var zset_ptr: ?*store.ZSet = null;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .zset => |*z| zset_ptr = z,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            }
            var added: i64 = 0;
            var changed: i64 = 0;
            var incr_applied = false;
            var incr_result: f64 = 0;
            var computed: std.ArrayList(struct { member: []const u8, score: f64, is_new: bool }) = .empty;
            defer computed.deinit(srv.gpa);
            var j = i;
            while (j < args.len) : (j += 2) {
                const member = args[j + 1];
                const raw_score = util.parseFloat(args[j]) catch {
                    try c.floatErr(out);
                    return true;
                };
                if (!c.isFinite(raw_score)) {
                    try out.err("ERR resulting score is not a number (NaN)");
                    return true;
                }
                const existing = if (zset_ptr) |z| z.scores.get(member) else null;
                if (nx and existing != null) continue;
                if (xx and existing == null) continue;
                var new_score = raw_score;
                if (incr and existing != null) new_score = existing.? + raw_score;
                if (!c.isFinite(new_score)) {
                    try out.err("ERR resulting score is not a number (NaN)");
                    return true;
                }
                if (existing) |old| {
                    if (gt and new_score <= old) continue;
                    if (lt and new_score >= old) continue;
                }
                try computed.append(srv.gpa, .{ .member = member, .score = new_score, .is_new = existing == null });
            }
            // Apply computed changes; create the key only when needed.
            for (computed.items) |ch_entry| {
                if (zset_ptr == null) zset_ptr = try createZSet(db, key);
                const z = zset_ptr.?;
                const existed = z.scores.contains(ch_entry.member);
                const old_score = z.scores.get(ch_entry.member);
                _ = try z.set(srv.gpa, ch_entry.member, ch_entry.score);
                if (!existed) {
                    added += 1;
                    changed += 1;
                } else if (old_score.? != ch_entry.score) {
                    changed += 1;
                }
                if (incr) {
                    incr_applied = true;
                    incr_result = ch_entry.score;
                }
            }
            if (zset_ptr != null) db.bumpVersion(key);
            if (incr) {
                if (incr_applied) try scoreBulk(out, incr_result) else try out.nil();
            } else if (ch) {
                try out.int(changed);
            } else {
                try out.int(added);
            }
            return true;
        },

        .ZREM => {
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    var removed: i64 = 0;
                    for (args[2..]) |m| {
                        if (z.remove(srv.gpa, m)) removed += 1;
                    }
                    if (removed > 0) maybeDeleteEmptyZSet(db, key, z.count());
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZSCORE => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .zset => |*z| {
                        if (z.scores.get(args[2])) |s| try scoreBulk(out, s) else try out.nil();
                    },
                    else => try c.wrongType(out),
                }
            } else try out.nil();
            return true;
        },

        .ZMSCORE => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .zset => |*z| {
                        try out.arrayLen(args.len - 2);
                        for (args[2..]) |m| {
                            if (z.scores.get(m)) |s| try scoreBulk(out, s) else try out.nil();
                        }
                    },
                    else => try c.wrongType(out),
                }
            } else {
                try out.arrayLen(args.len - 2);
                var i: usize = 2;
                while (i < args.len) : (i += 1) try out.nil();
            }
            return true;
        },

        .ZCARD => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .zset => |*z| try out.int(@intCast(z.count())),
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .ZCOUNT => {
            const min = parseScoreBound(args[2]) catch {
                try out.err("ERR min or max is not a float");
                return true;
            };
            const max = parseScoreBound(args[3]) catch {
                try out.err("ERR min or max is not a float");
                return true;
            };
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .zset => |*z| {
                        var n: i64 = 0;
                        var it = z.scores.iterator();
                        while (it.next()) |kv| {
                            if (scoreInBounds(kv.value_ptr.*, min, max)) n += 1;
                        }
                        try out.int(n);
                    },
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .ZRANK, .ZREVRANK => {
            const rev = id == .ZREVRANK;
            const withscore = args.len >= 4 and isOption(args[3], "WITHSCORE");
            if (args.len > 4 or (args.len == 4 and !withscore)) {
                try c.syntaxErr(out);
                return true;
            }
            const e = db.getEntry(args[1], now) orelse {
                if (withscore) try out.nilArray() else try out.nil();
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    const sorted = try c.collectSorted(srv.gpa, &z.scores);
                    defer srv.gpa.free(sorted);
                    var found: ?usize = null;
                    for (sorted, 0..) |entry, idx| {
                        if (std.mem.eql(u8, entry.member, args[2])) {
                            found = idx;
                            break;
                        }
                    }
                    if (found) |idx| {
                        const rank: i64 = if (rev) @intCast(sorted.len - 1 - idx) else @intCast(idx);
                        if (withscore) {
                            try out.arrayLen(2);
                            try out.int(rank);
                            try scoreBulk(out, sorted[idx].score);
                        } else try out.int(rank);
                    } else {
                        if (withscore) try out.nilArray() else try out.nil();
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZRANGE => {
            const flags = (try parseZRangeFlags(args, 4, true, out)) orelse return true;
            try handleZRangeMode(srv, db, args, out, flags);
            return true;
        },

        .ZREVRANGE => {
            // ZREVRANGE key start stop [WITHSCORES]
            if (args.len > 5) {
                try c.syntaxErr(out);
                return true;
            }
            const flags: ZRangeFlags = .{
                .by_score = false,
                .by_lex = false,
                .rev = true,
                .withscores = args.len == 5,
                .limit_offset = @as(i64, 0),
                .limit_count = @as(?i64, null),
            };
            if (args.len == 5 and !isOption(args[4], "WITHSCORES")) {
                try c.syntaxErr(out);
                return true;
            }
            try handleZRangeMode(srv, db, args, out, flags);
            return true;
        },

        .ZRANGEBYSCORE, .ZREVRANGEBYSCORE, .ZRANGEBYLEX, .ZREVRANGEBYLEX => {
            const is_score = id == .ZRANGEBYSCORE or id == .ZREVRANGEBYSCORE;
            const is_rev = id == .ZREVRANGEBYSCORE or id == .ZREVRANGEBYLEX;
            const flags: ZRangeFlags = .{
                .by_score = is_score,
                .by_lex = !is_score,
                .rev = is_rev,
                .withscores = false,
                .limit_offset = @as(i64, 0),
                .limit_count = @as(?i64, null),
            };
            // Options parsed manually, then delegate.
            var f = flags;
            var i: usize = 4;
            while (i < args.len) : (i += 1) {
                if (isOption(args[i], "WITHSCORES") and is_score) {
                    f.withscores = true;
                } else if (isOption(args[i], "LIMIT")) {
                    if (i + 2 >= args.len) {
                        try c.syntaxErr(out);
                        return true;
                    }
                    const off = util.parseInt(args[i + 1]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    const cnt = util.parseInt(args[i + 2]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    f.limit_offset = off;
                    f.limit_count = cnt;
                    i += 2;
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            try handleZRangeMode(srv, db, args, out, f);
            return true;
        },

        .ZLEXCOUNT => {
            const min = parseLexBound(args[2]) catch {
                try out.err("ERR min or max not valid string range item");
                return true;
            };
            const max = parseLexBound(args[3]) catch {
                try out.err("ERR min or max not valid string range item");
                return true;
            };
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .zset => |*z| {
                        var n: i64 = 0;
                        var it = z.scores.iterator();
                        while (it.next()) |kv| {
                            if (lexInBounds(kv.key_ptr.*, min, max)) n += 1;
                        }
                        try out.int(n);
                    },
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .ZINCRBY => {
            const delta = util.parseFloat(args[2]) catch {
                try c.floatErr(out);
                return true;
            };
            if (!c.isFinite(delta)) {
                try out.err("ERR resulting score is not a number (NaN)");
                return true;
            }
            const key = args[1];
            const member = args[3];
            var z: *store.ZSet = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .zset => |*zz| z = zz,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                z = try createZSet(db, key);
            }
            const old = z.scores.get(member) orelse 0;
            const next = old + delta;
            if (!c.isFinite(next)) {
                try out.err("ERR resulting score is not a number (NaN)");
                return true;
            }
            _ = try z.set(srv.gpa, member, next);
            db.bumpVersion(key);
            try scoreBulk(out, next);
            return true;
        },

        .ZPOPMIN, .ZPOPMAX => {
            const is_min = id == .ZPOPMIN;
            if (args.len > 3) {
                try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (is_min) "zpopmin" else "zpopmax"});
                return true;
            }
            var count: usize = 1;
            if (args.len == 3) {
                const n = util.parseInt(args[2]) catch {
                    try c.integerErr(out);
                    return true;
                };
                if (n < 0) {
                    try out.err("ERR value is out of range, must be positive");
                    return true;
                }
                count = @intCast(n);
            }
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.arrayLen(0);
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    if (count == 0 or z.count() == 0) {
                        try out.arrayLen(0);
                        return true;
                    }
                    const sorted = try c.collectSorted(srv.gpa, &z.scores);
                    defer srv.gpa.free(sorted);
                    const take = @min(count, sorted.len);
                    if (out.proto >= 3) try out.arrayLen(take) else try out.arrayLen(take * 2);
                    var i: usize = 0;
                    while (i < take) : (i += 1) {
                        const entry = if (is_min) sorted[i] else sorted[sorted.len - 1 - i];
                        if (out.proto >= 3) try out.arrayLen(2);
                        try out.bulk(entry.member);
                        try scoreBulk(out, entry.score);
                        if (z.scores.fetchRemove(entry.member)) |kv| srv.gpa.free(kv.key);
                    }
                    maybeDeleteEmptyZSet(db, key, z.count());
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZREMRANGEBYRANK => {
            const start = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            const stop = util.parseInt(args[3]) catch {
                try c.integerErr(out);
                return true;
            };
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    const sorted = try c.collectSorted(srv.gpa, &z.scores);
                    defer srv.gpa.free(sorted);
                    const r = util.normalizeRange(start, stop, sorted.len);
                    var removed: i64 = 0;
                    if (!r.empty) {
                        for (sorted[r.start .. r.stop + 1]) |entry| {
                            if (z.remove(srv.gpa, entry.member)) removed += 1;
                        }
                    }
                    if (removed > 0) maybeDeleteEmptyZSet(db, key, z.count());
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZREMRANGEBYSCORE => {
            const min = parseScoreBound(args[2]) catch {
                try out.err("ERR min or max is not a float");
                return true;
            };
            const max = parseScoreBound(args[3]) catch {
                try out.err("ERR min or max is not a float");
                return true;
            };
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    var doomed: std.ArrayList([]const u8) = .empty;
                    defer doomed.deinit(srv.gpa);
                    var it = z.scores.iterator();
                    while (it.next()) |kv| {
                        if (scoreInBounds(kv.value_ptr.*, min, max)) try doomed.append(srv.gpa, kv.key_ptr.*);
                    }
                    var removed: i64 = 0;
                    for (doomed.items) |m| {
                        if (z.scores.fetchRemove(m)) |kv| {
                            srv.gpa.free(kv.key);
                            removed += 1;
                        }
                    }
                    if (removed > 0) maybeDeleteEmptyZSet(db, key, z.count());
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZREMRANGEBYLEX => {
            const min = parseLexBound(args[2]) catch {
                try out.err("ERR min or max not valid string range item");
                return true;
            };
            const max = parseLexBound(args[3]) catch {
                try out.err("ERR min or max not valid string range item");
                return true;
            };
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    var doomed: std.ArrayList([]const u8) = .empty;
                    defer doomed.deinit(srv.gpa);
                    var it = z.scores.iterator();
                    while (it.next()) |kv| {
                        if (lexInBounds(kv.key_ptr.*, min, max)) try doomed.append(srv.gpa, kv.key_ptr.*);
                    }
                    var removed: i64 = 0;
                    for (doomed.items) |m| {
                        if (z.scores.fetchRemove(m)) |kv| {
                            srv.gpa.free(kv.key);
                            removed += 1;
                        }
                    }
                    if (removed > 0) maybeDeleteEmptyZSet(db, key, z.count());
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZUNIONSTORE, .ZINTERSTORE => {
            const is_inter = id == .ZINTERSTORE;
            const dest = args[1];
            const numkeys = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            if (numkeys <= 0 or @as(usize, @intCast(numkeys)) + 3 > args.len) {
                try out.err("ERR at least 1 input key is needed for ZUNIONSTORE/ZINTERSTORE");
                return true;
            }
            const nk: usize = @intCast(numkeys);
            const keys = args[3 .. 3 + nk];
            var weights: std.ArrayList(f64) = .empty;
            defer weights.deinit(srv.gpa);
            var agg: enum { sum, min, max } = .sum;
            var i: usize = 3 + nk;
            var weights_given = false;
            while (i < args.len) : (i += 1) {
                if (isOption(args[i], "WEIGHTS")) {
                    if (i + nk >= args.len) {
                        try c.syntaxErr(out);
                        return true;
                    }
                    weights.clearRetainingCapacity();
                    var j: usize = 0;
                    while (j < nk) : (j += 1) {
                        const w = util.parseFloat(args[i + 1 + j]) catch {
                            try out.err("ERR weight value is not a float");
                            return true;
                        };
                        try weights.append(srv.gpa, w);
                    }
                    weights_given = true;
                    i += nk;
                } else if (isOption(args[i], "AGGREGATE") and i + 1 < args.len) {
                    i += 1;
                    if (isOption(args[i], "SUM")) agg = .sum else if (isOption(args[i], "MIN")) agg = .min else if (isOption(args[i], "MAX")) agg = .max else {
                        try c.syntaxErr(out);
                        return true;
                    }
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            if (!weights_given) {
                var j: usize = 0;
                while (j < nk) : (j += 1) try weights.append(srv.gpa, 1.0);
            }
            // Validate and collect source zsets.
            var sets: std.ArrayList(?*std.StringHashMap(f64)) = .empty;
            defer sets.deinit(srv.gpa);
            for (keys) |k| {
                if (db.getEntry(k, now)) |e| {
                    switch (e.value) {
                        .zset => |*z| try sets.append(srv.gpa, &z.scores),
                        else => {
                            try c.wrongType(out);
                            return true;
                        },
                    }
                } else try sets.append(srv.gpa, null);
            }
            // result map borrows member slices from source zsets.
            var result = std.StringHashMap(f64).init(srv.gpa);
            defer result.deinit();
            if (is_inter) {
                var any_missing = false;
                for (sets.items) |s| if (s == null) {
                    any_missing = true;
                    break;
                };
                if (!any_missing and sets.items.len > 0) {
                    var it = sets.items[0].?.iterator();
                    outer: while (it.next()) |kv| {
                        var agg_score = kv.value_ptr.* * weights.items[0];
                        var j: usize = 1;
                        while (j < sets.items.len) : (j += 1) {
                            const sc_opt = sets.items[j].?.get(kv.key_ptr.*);
                            if (sc_opt == null) continue :outer;
                            const weighted = sc_opt.? * weights.items[j];
                            agg_score = switch (agg) {
                                .sum => agg_score + weighted,
                                .min => @min(agg_score, weighted),
                                .max => @max(agg_score, weighted),
                            };
                        }
                        try result.put(kv.key_ptr.*, agg_score);
                    }
                }
            } else {
                for (sets.items, 0..) |maybe_s, idx| {
                    const s = maybe_s orelse continue;
                    var it = s.iterator();
                    while (it.next()) |kv| {
                        const weighted = kv.value_ptr.* * weights.items[idx];
                        const gop = try result.getOrPut(kv.key_ptr.*);
                        if (!gop.found_existing) {
                            gop.key_ptr.* = kv.key_ptr.*;
                            gop.value_ptr.* = weighted;
                        } else {
                            gop.value_ptr.* = switch (agg) {
                                .sum => gop.value_ptr.* + weighted,
                                .min => @min(gop.value_ptr.*, weighted),
                                .max => @max(gop.value_ptr.*, weighted),
                            };
                        }
                    }
                }
            }
            if (result.count() == 0) {
                _ = db.remove(dest);
                db.bumpVersion(dest);
                try out.int(0);
                return true;
            }
            var new_z = store.ZSet.init(srv.gpa);
            errdefer new_z.deinit(srv.gpa);
            var rit = result.iterator();
            while (rit.next()) |kv| _ = try new_z.set(srv.gpa, kv.key_ptr.*, kv.value_ptr.*);
            try db.putEntry(dest, .{ .value = .{ .zset = new_z } });
            db.bumpVersion(dest);
            try out.int(@intCast(result.count()));
            return true;
        },

        .ZRANDMEMBER => {
            const want_scores = args.len >= 4 and isOption(args[args.len - 1], "WITHSCORES");
            var count: ?i64 = null;
            if (args.len >= 3) {
                if (want_scores) {
                    if (args.len != 4) {
                        try c.syntaxErr(out);
                        return true;
                    }
                } else if (args.len != 3) {
                    try c.syntaxErr(out);
                    return true;
                }
                count = util.parseInt(args[2]) catch {
                    try c.integerErr(out);
                    return true;
                };
            }
            const e = db.getEntry(args[1], now) orelse {
                if (count != null) try out.arrayLen(0) else try out.nil();
                return true;
            };
            switch (e.value) {
                .zset => |*z| {
                    var items: std.ArrayList(ZEntry) = .empty;
                    defer items.deinit(srv.gpa);
                    var it = z.scores.iterator();
                    while (it.next()) |kv| try items.append(srv.gpa, .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* });
                    if (items.items.len == 0) {
                        if (count != null) try out.arrayLen(0) else try out.nil();
                        return true;
                    }
                    if (count) |n| {
                        if (n >= 0) {
                            c.shuffle(srv, ZEntry, items.items);
                            const take = @min(@as(usize, @intCast(n)), items.items.len);
                            try emitEntries(out, items.items[0..take], want_scores);
                        } else {
                            const take: usize = @intCast(-n);
                            const pairs = want_scores and out.proto >= 3;
                            if (pairs) try out.arrayLen(take) else try out.arrayLen(if (want_scores) take * 2 else take);
                            var i: usize = 0;
                            while (i < take) : (i += 1) {
                                const item = items.items[c.randomBelow(srv, items.items.len)];
                                if (pairs) try out.arrayLen(2);
                                try out.bulk(item.member);
                                if (want_scores) try scoreBulk(out, item.score);
                            }
                        }
                    } else {
                        const item = items.items[c.randomBelow(srv, items.items.len)];
                        try out.bulk(item.member);
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZSCAN => {
            const cursor = util.parseUint(args[2]) catch {
                try out.err("ERR invalid cursor");
                return true;
            };
            var pattern: []const u8 = "*";
            var count: usize = 10;
            var i: usize = 3;
            while (i < args.len) : (i += 1) {
                if (isOption(args[i], "MATCH") and i + 1 < args.len) {
                    i += 1;
                    pattern = args[i];
                } else if (isOption(args[i], "COUNT") and i + 1 < args.len) {
                    i += 1;
                    const n = util.parseInt(args[i]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    count = if (n <= 0) 10 else @intCast(n);
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            const e = db.getEntry(args[1], now);
            if (e == null) {
                try out.arrayLen(2);
                try out.bulk("0");
                try out.arrayLen(0);
                return true;
            }
            switch (e.?.value) {
                .zset => |*z| {
                    var members: std.ArrayList([]const u8) = .empty;
                    defer members.deinit(srv.gpa);
                    var it = z.scores.iterator();
                    while (it.next()) |kv| {
                        if (pattern.len != 1 or pattern[0] != '*') {
                            if (!util.globMatch(pattern, kv.key_ptr.*)) continue;
                        }
                        try members.append(srv.gpa, kv.key_ptr.*);
                    }
                    std.mem.sort([]const u8, members.items, {}, lexLess);
                    const start: usize = @intCast(cursor);
                    if (start >= members.items.len) {
                        try out.arrayLen(2);
                        try out.bulk("0");
                        try out.arrayLen(0);
                        return true;
                    }
                    const end = @min(members.items.len, start + count);
                    const next: u64 = if (end >= members.items.len) 0 else @intCast(end);
                    var cbuf: [24]u8 = undefined;
                    const cs = std.fmt.bufPrint(&cbuf, "{d}", .{next}) catch unreachable;
                    try out.arrayLen(2);
                    try out.bulk(cs);
                    try out.arrayLen((end - start) * 2);
                    for (members.items[start..end]) |m| {
                        try out.bulk(m);
                        try scoreBulk(out, z.scores.get(m).?);
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .ZDIFF => {
            try handleZSetDiff(srv, &sess, args, out, false);
            return true;
        },

        .ZDIFFSTORE => {
            try handleZSetDiff(srv, &sess, args, out, true);
            return true;
        },

        .ZINTER => {
            try handleZSetCombine(srv, &sess, args, out, true);
            return true;
        },

        .ZUNION => {
            try handleZSetCombine(srv, &sess, args, out, false);
            return true;
        },

        .ZINTERCARD => {
            try handleZInterCard(srv, &sess, args, out);
            return true;
        },

        .ZRANGESTORE => {
            try handleZRangeStore(srv, &sess, args, out);
            return true;
        },

        .ZMPOP => {
            try handleZMpop(srv, &sess, args, out);
            return true;
        },

        else => return false,
    }
}

test "zset set-operation pure helpers" {
    const testing = std.testing;
    const a = [_]c.ZSetEntry{
        .{ .member = "a", .score = 1.0 },
        .{ .member = "b", .score = 2.0 },
        .{ .member = "c", .score = 3.0 },
    };
    const b = [_]c.ZSetEntry{
        .{ .member = "b", .score = 10.0 },
        .{ .member = "c", .score = 20.0 },
        .{ .member = "d", .score = 30.0 },
    };
    // Snapshots use member-ordered binary search.
    try testing.expectEqual(@as(?f64, 10.0), findScore(&b, "b"));
    try testing.expectEqual(@as(?f64, null), findScore(&b, "z"));

    // ZDIFF: members of first key not present in remaining keys.
    const diff_sources = [_]?[]const c.ZSetEntry{ &a, &b, null };
    const diff = try diffEntries(testing.allocator, &diff_sources);
    defer testing.allocator.free(diff);
    try testing.expectEqual(@as(usize, 1), diff.len);
    try testing.expectEqualStrings("a", diff[0].member);
    try testing.expectEqual(@as(f64, 1.0), diff[0].score);

    // ZINTER with weights and SUM aggregation.
    const inter_sources = [_]?[]const c.ZSetEntry{ &a, &b };
    const weights = [_]f64{ 2.0, 1.0 };
    const inter = try combineEntries(testing.allocator, &inter_sources, true, &weights, .sum);
    defer testing.allocator.free(inter);
    try testing.expectEqual(@as(usize, 2), inter.len);
    try testing.expectEqualStrings("b", inter[0].member);
    try testing.expectEqual(@as(f64, 14.0), inter[0].score);
    try testing.expectEqualStrings("c", inter[1].member);
    try testing.expectEqual(@as(f64, 26.0), inter[1].score);

    // ZINTER with a missing key yields an empty result.
    const missing_sources = [_]?[]const c.ZSetEntry{ &a, null };
    const inter_missing = try combineEntries(testing.allocator, &missing_sources, true, &weights, .sum);
    defer testing.allocator.free(inter_missing);
    try testing.expectEqual(@as(usize, 0), inter_missing.len);

    // ZUNION with weights, missing key skipped, MIN aggregation.
    const union_sources = [_]?[]const c.ZSetEntry{ &a, null, &b };
    const union_weights = [_]f64{ 2.0, 5.0, 1.0 };
    const union_min = try combineEntries(testing.allocator, &union_sources, false, &union_weights, .min);
    defer testing.allocator.free(union_min);
    try testing.expectEqual(@as(usize, 4), union_min.len);
    try testing.expectEqualStrings("a", union_min[0].member);
    try testing.expectEqual(@as(f64, 2.0), union_min[0].score);
    try testing.expectEqualStrings("b", union_min[1].member);
    try testing.expectEqual(@as(f64, 4.0), union_min[1].score);
    try testing.expectEqualStrings("c", union_min[2].member);
    try testing.expectEqual(@as(f64, 6.0), union_min[2].score);
    try testing.expectEqualStrings("d", union_min[3].member);
    try testing.expectEqual(@as(f64, 30.0), union_min[3].score);

    // ZINTERCARD with and without LIMIT, plus missing-key short circuit.
    try testing.expectEqual(@as(usize, 2), interCard(&inter_sources, 0));
    try testing.expectEqual(@as(usize, 1), interCard(&inter_sources, 1));
    try testing.expectEqual(@as(usize, 0), interCard(&missing_sources, 0));

    // Tie ordering is deterministic by (score, member).
    var ties = [_]c.ZEntry{
        .{ .member = "z", .score = 1.0 },
        .{ .member = "a", .score = 1.0 },
        .{ .member = "m", .score = 0.5 },
    };
    std.mem.sort(c.ZEntry, &ties, {}, zEntryLess);
    try testing.expectEqualStrings("m", ties[0].member);
    try testing.expectEqualStrings("a", ties[1].member);
    try testing.expectEqualStrings("z", ties[2].member);
}
