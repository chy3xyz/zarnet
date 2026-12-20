//! Sorted-set commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;
const ZEntry = c.ZEntry;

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

fn handleZRangeMode(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out, flags: ZRangeFlags) !void {
    var zout = c.ZSetOutput{};
    defer zout.deinit(srv.gpa);
    switch (try readZSetKey(srv, sess, args[1], &zout)) {
        .missing => {
            try out.arrayLen(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    const entries = zout.entries;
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
        const sorted = try snapshotByScore(srv.gpa, entries);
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
        // readZSet snapshots are already sorted by member, so BYLEX needs no
        // extra sort; REV walks the snapshot from the end.
        var out_members: std.ArrayList([]const u8) = .empty;
        defer out_members.deinit(srv.gpa);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < entries.len) : (idx += 1) {
            const m = if (rev) entries[entries.len - 1 - idx].member else entries[idx].member;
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
    const sorted = try snapshotByScore(srv.gpa, entries);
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

/// Convert an owned readZSet snapshot (sorted by member) into a scratch
/// array sorted by (score, member). Members stay borrowed from the snapshot.
fn snapshotByScore(alloc: std.mem.Allocator, entries: []const c.ZSetEntry) ![]ZEntry {
    const sorted = try alloc.alloc(ZEntry, entries.len);
    for (entries, 0..) |e, idx| sorted[idx] = .{ .member = e.member, .score = e.score };
    std.mem.sort(ZEntry, sorted, {}, zEntryLess);
    return sorted;
}

/// Materialize a member->score working map into upsert input. Member slices
/// stay borrowed from the map keys' owners (snapshots or command args).
fn mapToEntries(alloc: std.mem.Allocator, scores: *const std.StringHashMap(f64)) ![]c.ZSetEntry {
    const entries = try alloc.alloc(c.ZSetEntry, scores.count());
    var idx: usize = 0;
    var it = scores.iterator();
    while (it.next()) |kv| : (idx += 1) {
        entries[idx] = .{ .member = kv.key_ptr.*, .score = kv.value_ptr.* };
    }
    return entries;
}

/// Write a mutation result through GarnetApi. Empty entries delete the key
/// (bumping its version); non-empty entries replace the zset and preserve the
/// caller-provided TTL.
fn writeZSetEntries(
    sess: *const c.StorageSession,
    key: []const u8,
    entries: []const c.ZSetEntry,
    expire_at_ms: ?i64,
) !void {
    _ = try c.GarnetApi.upsertZSet(sess, key, .{
        .entries = entries,
        .expire_at_ms = expire_at_ms,
        .overwrite = false,
    });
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
fn findEntryIndex(entries: []const c.ZSetEntry, member: []const u8) ?usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].member, member)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return mid,
        }
    }
    return null;
}

fn findScore(entries: []const c.ZSetEntry, member: []const u8) ?f64 {
    const idx = findEntryIndex(entries, member) orelse return null;
    return entries[idx].score;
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

/// ZUNIONSTORE/ZINTERSTORE: WEIGHTS/AGGREGATE only (WITHSCORES is a syntax
/// error for the store variants). Sources are read through GarnetApi and the
/// destination is written through storeResult, which deletes any destination
/// for an empty result and overwrites/clears the TTL for a non-empty one.
fn handleZSetStoreCombine(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
    is_inter: bool,
) !void {
    const dest = args[1];
    const nk = (try parseNumkeys(args, 2, 3, msg_need_key, out)) orelse return;
    const keys = args[3 .. 3 + nk];
    var weights: std.ArrayList(f64) = .empty;
    defer weights.deinit(srv.gpa);
    var agg: Aggregate = .sum;
    var weights_given = false;
    var i: usize = 3 + nk;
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
    try storeResult(srv, sess, dest, result, out);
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
    const now = c.nowMs(srv);
    const sess = c.openSession(srv, cl, now);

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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            var existed_key = false;
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .missing => {},
                .found => existed_key = true,
            }
            const Change = struct { member: []const u8, score: f64 };
            var computed: std.ArrayList(Change) = .empty;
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
                // Option decisions use the pre-command snapshot, matching the
                // previous live-store implementation.
                const existing = findScore(zout.entries, member);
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
                try computed.append(srv.gpa, .{ .member = member, .score = new_score });
            }
            var added: i64 = 0;
            var changed: i64 = 0;
            var incr_applied = false;
            var incr_result: f64 = 0;
            if (computed.items.len > 0) {
                var work = std.StringHashMap(f64).init(srv.gpa);
                defer work.deinit();
                for (zout.entries) |e| try work.put(e.member, e.score);
                for (computed.items) |ch_entry| {
                    const prior = work.get(ch_entry.member);
                    try work.put(ch_entry.member, ch_entry.score);
                    if (prior) |old| {
                        if (old != ch_entry.score) changed += 1;
                    } else {
                        added += 1;
                        changed += 1;
                    }
                    if (incr) {
                        incr_applied = true;
                        incr_result = ch_entry.score;
                    }
                }
                // Only write back when a member was actually added or changed.
                if (added > 0 or changed > 0) {
                    const new_entries = try mapToEntries(srv.gpa, &work);
                    defer srv.gpa.free(new_entries);
                    try writeZSetEntries(&sess, key, new_entries, if (existed_key) zout.expire_at_ms else null);
                }
            }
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .missing => {
                    try out.int(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            var work = std.StringHashMap(f64).init(srv.gpa);
            defer work.deinit();
            for (zout.entries) |e| try work.put(e.member, e.score);
            var removed: i64 = 0;
            for (args[2..]) |m| {
                if (work.remove(m)) removed += 1;
            }
            if (removed > 0) {
                if (work.count() == 0) {
                    try writeZSetEntries(&sess, key, &[_]c.ZSetEntry{}, zout.expire_at_ms);
                } else {
                    const remaining = try mapToEntries(srv.gpa, &work);
                    defer srv.gpa.free(remaining);
                    try writeZSetEntries(&sess, key, remaining, zout.expire_at_ms);
                }
            }
            try out.int(removed);
            return true;
        },

        .ZSCORE => {
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => try out.nil(),
                .wrong_type => try c.wrongType(out),
                .found => {
                    if (findScore(zout.entries, args[2])) |s| try scoreBulk(out, s) else try out.nil();
                },
            }
            return true;
        },

        .ZMSCORE => {
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => {
                    try out.arrayLen(args.len - 2);
                    var i: usize = 2;
                    while (i < args.len) : (i += 1) try out.nil();
                },
                .wrong_type => try c.wrongType(out),
                .found => {
                    try out.arrayLen(args.len - 2);
                    for (args[2..]) |m| {
                        if (findScore(zout.entries, m)) |s| try scoreBulk(out, s) else try out.nil();
                    }
                },
            }
            return true;
        },

        .ZCARD => {
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => try out.int(0),
                .wrong_type => try c.wrongType(out),
                .found => try out.int(@intCast(zout.entries.len)),
            }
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => try out.int(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    var n: i64 = 0;
                    for (zout.entries) |e| {
                        if (scoreInBounds(e.score, min, max)) n += 1;
                    }
                    try out.int(n);
                },
            }
            return true;
        },

        .ZRANK, .ZREVRANK => {
            const rev = id == .ZREVRANK;
            const withscore = args.len >= 4 and isOption(args[3], "WITHSCORE");
            if (args.len > 4 or (args.len == 4 and !withscore)) {
                try c.syntaxErr(out);
                return true;
            }
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => {
                    if (withscore) try out.nilArray() else try out.nil();
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            const sorted = try snapshotByScore(srv.gpa, zout.entries);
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
            return true;
        },

        .ZRANGE => {
            const flags = (try parseZRangeFlags(args, 4, true, out)) orelse return true;
            try handleZRangeMode(srv, &sess, args, out, flags);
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
            try handleZRangeMode(srv, &sess, args, out, flags);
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
            try handleZRangeMode(srv, &sess, args, out, f);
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => try out.int(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    var n: i64 = 0;
                    for (zout.entries) |e| {
                        if (lexInBounds(e.member, min, max)) n += 1;
                    }
                    try out.int(n);
                },
            }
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            var existed_key = false;
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .missing => {},
                .found => existed_key = true,
            }
            const idx = findEntryIndex(zout.entries, member);
            const old = if (idx) |k| zout.entries[k].score else 0;
            const next = old + delta;
            if (!c.isFinite(next)) {
                try out.err("ERR resulting score is not a number (NaN)");
                return true;
            }
            if (idx == null or next != old) {
                const entries = try srv.gpa.alloc(c.ZSetEntry, zout.entries.len + @as(usize, if (idx == null) 1 else 0));
                defer srv.gpa.free(entries);
                @memcpy(entries[0..zout.entries.len], zout.entries);
                if (idx) |k| {
                    entries[k].score = next;
                } else {
                    entries[zout.entries.len] = .{ .member = member, .score = next };
                }
                try writeZSetEntries(&sess, key, entries, if (existed_key) zout.expire_at_ms else null);
            }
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .missing => {
                    try out.arrayLen(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            if (count == 0 or zout.entries.len == 0) {
                try out.arrayLen(0);
                return true;
            }
            const sorted = try snapshotByScore(srv.gpa, zout.entries);
            defer srv.gpa.free(sorted);
            const take = @min(count, sorted.len);
            var remaining: std.ArrayList(c.ZSetEntry) = .empty;
            defer remaining.deinit(srv.gpa);
            try remaining.ensureTotalCapacity(srv.gpa, sorted.len - take);
            const keep = if (is_min) sorted[take..] else sorted[0 .. sorted.len - take];
            for (keep) |e| remaining.appendAssumeCapacity(.{ .member = e.member, .score = e.score });
            try writeZSetEntries(&sess, key, remaining.items, zout.expire_at_ms);
            if (out.proto >= 3) try out.arrayLen(take) else try out.arrayLen(take * 2);
            var i: usize = 0;
            while (i < take) : (i += 1) {
                const entry = if (is_min) sorted[i] else sorted[sorted.len - 1 - i];
                if (out.proto >= 3) try out.arrayLen(2);
                try out.bulk(entry.member);
                try scoreBulk(out, entry.score);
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .missing => {
                    try out.int(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            const sorted = try snapshotByScore(srv.gpa, zout.entries);
            defer srv.gpa.free(sorted);
            const r = util.normalizeRange(start, stop, sorted.len);
            if (r.empty) {
                try out.int(0);
                return true;
            }
            const removed = r.stop - r.start + 1;
            var remaining: std.ArrayList(c.ZSetEntry) = .empty;
            defer remaining.deinit(srv.gpa);
            try remaining.ensureTotalCapacity(srv.gpa, sorted.len - removed);
            for (sorted[0..r.start]) |e| remaining.appendAssumeCapacity(.{ .member = e.member, .score = e.score });
            for (sorted[r.stop + 1 ..]) |e| remaining.appendAssumeCapacity(.{ .member = e.member, .score = e.score });
            try writeZSetEntries(&sess, key, remaining.items, zout.expire_at_ms);
            try out.int(@intCast(removed));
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .missing => {
                    try out.int(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            var remaining: std.ArrayList(c.ZSetEntry) = .empty;
            defer remaining.deinit(srv.gpa);
            for (zout.entries) |e| {
                if (!scoreInBounds(e.score, min, max)) try remaining.append(srv.gpa, e);
            }
            const removed = zout.entries.len - remaining.items.len;
            if (removed == 0) {
                try out.int(0);
                return true;
            }
            try writeZSetEntries(&sess, key, remaining.items, zout.expire_at_ms);
            try out.int(@intCast(removed));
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, key, &zout)) {
                .missing => {
                    try out.int(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            var remaining: std.ArrayList(c.ZSetEntry) = .empty;
            defer remaining.deinit(srv.gpa);
            for (zout.entries) |e| {
                if (!lexInBounds(e.member, min, max)) try remaining.append(srv.gpa, e);
            }
            const removed = zout.entries.len - remaining.items.len;
            if (removed == 0) {
                try out.int(0);
                return true;
            }
            try writeZSetEntries(&sess, key, remaining.items, zout.expire_at_ms);
            try out.int(@intCast(removed));
            return true;
        },

        .ZUNIONSTORE, .ZINTERSTORE => {
            try handleZSetStoreCombine(srv, &sess, args, out, id == .ZINTERSTORE);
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => {
                    if (count != null) try out.arrayLen(0) else try out.nil();
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            if (zout.entries.len == 0) {
                if (count != null) try out.arrayLen(0) else try out.nil();
                return true;
            }
            const items = try srv.gpa.alloc(ZEntry, zout.entries.len);
            defer srv.gpa.free(items);
            for (zout.entries, 0..) |e, idx| items[idx] = .{ .member = e.member, .score = e.score };
            if (count) |n| {
                if (n >= 0) {
                    c.shuffle(srv, ZEntry, items);
                    const take = @min(@as(usize, @intCast(n)), items.len);
                    try emitEntries(out, items[0..take], want_scores);
                } else {
                    const take: usize = @intCast(-n);
                    const pairs = want_scores and out.proto >= 3;
                    if (pairs) try out.arrayLen(take) else try out.arrayLen(if (want_scores) take * 2 else take);
                    var i: usize = 0;
                    while (i < take) : (i += 1) {
                        const item = items[c.randomBelow(srv, items.len)];
                        if (pairs) try out.arrayLen(2);
                        try out.bulk(item.member);
                        if (want_scores) try scoreBulk(out, item.score);
                    }
                }
            } else {
                const item = items[c.randomBelow(srv, items.len)];
                try out.bulk(item.member);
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
            var zout = c.ZSetOutput{};
            defer zout.deinit(srv.gpa);
            switch (try readZSetKey(srv, &sess, args[1], &zout)) {
                .missing => {
                    try out.arrayLen(2);
                    try out.bulk("0");
                    try out.arrayLen(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
            }
            var matched: std.ArrayList(c.ZSetEntry) = .empty;
            defer matched.deinit(srv.gpa);
            for (zout.entries) |e| {
                if (pattern.len != 1 or pattern[0] != '*') {
                    if (!util.globMatch(pattern, e.member)) continue;
                }
                try matched.append(srv.gpa, e);
            }
            // readZSet snapshots are already sorted by member.
            const start: usize = @intCast(cursor);
            if (start >= matched.items.len) {
                try out.arrayLen(2);
                try out.bulk("0");
                try out.arrayLen(0);
                return true;
            }
            const end = @min(matched.items.len, start + count);
            const next: u64 = if (end >= matched.items.len) 0 else @intCast(end);
            var cbuf: [24]u8 = undefined;
            const cs = std.fmt.bufPrint(&cbuf, "{d}", .{next}) catch unreachable;
            try out.arrayLen(2);
            try out.bulk(cs);
            try out.arrayLen((end - start) * 2);
            for (matched.items[start..end]) |e| {
                try out.bulk(e.member);
                try scoreBulk(out, e.score);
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
