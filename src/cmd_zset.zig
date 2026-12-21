//! Sorted-set commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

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

fn entryScoreLess(_: void, a: c.ZSetEntry, b: c.ZSetEntry) bool {
    if (a.score < b.score) return true;
    if (a.score > b.score) return false;
    return std.mem.order(u8, a.member, b.member) == .lt;
}

fn entryMemberLess(_: void, a: c.ZSetEntry, b: c.ZSetEntry) bool {
    return std.mem.order(u8, a.member, b.member) == .lt;
}

fn scoreBulk(out: *Out, score: f64) !void {
    // RESP2: bulk string; RESP3: native double.
    try out.double(score);
}

fn emitEntries(out: *Out, entries: []const c.ZSetEntry, withscores: bool) !void {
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

const ZRead = enum { found, missing, wrong_type };

/// Collect all live entries of a sorted set into borrowed pairs via the
/// page API. Member slices stay valid while the shard lock is held; no
/// member bytes are copied and the caller only owns the list buffer.
fn collectZSet(
    srv: *Server,
    sess: *const c.StorageSession,
    key: []const u8,
    list: *std.ArrayList(c.ZSetEntry),
) !ZRead {
    var buf: [64]c.ZSetEntry = undefined;
    var cur: u64 = 0;
    while (true) {
        var page = c.ZSetPage{};
        switch (c.GarnetApi.zsetEntriesPage(sess, key, cur, buf[0..], &page)) {
            .found => {},
            .not_found => return .missing,
            .wrong_type => return .wrong_type,
            else => unreachable,
        }
        for (page.entries) |entry| try list.append(srv.gpa, entry);
        cur = page.next_cursor;
        if (cur == 0) break;
    }
    return .found;
}

fn handleZRangeMode(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out, flags: ZRangeFlags) !void {
    var entries: std.ArrayList(c.ZSetEntry) = .empty;
    defer entries.deinit(srv.gpa);
    switch (try collectZSet(srv, sess, args[1], &entries)) {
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
    const list = entries.items;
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
        std.mem.sort(c.ZSetEntry, list, {}, entryScoreLess);
        var selected: std.ArrayList(c.ZSetEntry) = .empty;
        defer selected.deinit(srv.gpa);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < list.len) : (idx += 1) {
            const entry = if (rev) list[list.len - 1 - idx] else list[idx];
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
        std.mem.sort(c.ZSetEntry, list, {}, entryMemberLess);
        var out_members: std.ArrayList([]const u8) = .empty;
        defer out_members.deinit(srv.gpa);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < list.len) : (idx += 1) {
            const m = if (rev) list[list.len - 1 - idx].member else list[idx].member;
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
    std.mem.sort(c.ZSetEntry, list, {}, entryScoreLess);
    if (rev) std.mem.reverse(c.ZSetEntry, list);
    const r = util.normalizeRange(start, stop, list.len);
    if (r.empty) {
        try out.arrayLen(0);
    } else {
        try emitEntries(out, list[r.start .. r.stop + 1], flags.withscores);
    }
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
/// clears the TTL. Safe when destination aliases a source because result
/// members borrow locked live storage and zsetReplaceEntries copies missing
/// members before removing stale ones.
fn storeResult(srv: *Server, sess: *const c.StorageSession, dest: []const u8, entries: []const c.ZSetEntry, out: *Out) !void {
    _ = srv;
    if (entries.len == 0) {
        _ = try c.GarnetApi.zsetReplaceEntries(sess, dest, &[_]c.ZSetEntry{});
        try out.int(0);
        return;
    }
    _ = try c.GarnetApi.zsetReplaceEntries(sess, dest, entries);
    try out.int(@intCast(entries.len));
}

/// Select members from borrowed live entries for ZRANGESTORE, mirroring the
/// semantics of handleZRangeMode (BYSCORE / BYLEX / rank, REV, LIMIT).
fn selectRangeEntries(
    srv: *Server,
    entries: []c.ZSetEntry,
    min_arg: []const u8,
    max_arg: []const u8,
    flags: ZRangeFlags,
    selected: *std.ArrayList(c.ZSetEntry),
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
        std.mem.sort(c.ZSetEntry, entries, {}, entryScoreLess);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < entries.len) : (idx += 1) {
            const entry = if (rev) entries[entries.len - 1 - idx] else entries[idx];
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
        std.mem.sort(c.ZSetEntry, entries, {}, entryMemberLess);
        var seen: i64 = 0;
        var emitted: i64 = 0;
        const cnt = flags.limit_count orelse -1;
        var idx: usize = 0;
        while (idx < entries.len) : (idx += 1) {
            const entry = if (rev) entries[entries.len - 1 - idx] else entries[idx];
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
    std.mem.sort(c.ZSetEntry, entries, {}, entryScoreLess);
    if (rev) std.mem.reverse(c.ZSetEntry, entries);
    const r = util.normalizeRange(start, stop, entries.len);
    if (!r.empty) {
        for (entries[r.start .. r.stop + 1]) |e| try selected.append(srv.gpa, e);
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
    var result = c.ZSetOpResult{};
    defer result.deinit(srv.gpa);
    switch (try c.GarnetApi.zsetOpEntries(sess, srv.gpa, keys, .diff, &[_]f64{}, .sum, &result)) {
        .found => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        else => unreachable,
    }
    if (is_store) {
        try storeResult(srv, sess, args[1], result.entries, out);
    } else {
        try emitEntries(out, result.entries, withscores);
    }
}

fn parseCombineAggregate(tok: []const u8) ?c.ZSetAggregate {
    if (isOption(tok, "SUM")) return .sum;
    if (isOption(tok, "MIN")) return .min;
    if (isOption(tok, "MAX")) return .max;
    return null;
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
    var agg: c.ZSetAggregate = .sum;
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
            agg = parseCombineAggregate(args[i]) orelse {
                try c.syntaxErr(out);
                return;
            };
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
    var result = c.ZSetOpResult{};
    defer result.deinit(srv.gpa);
    switch (try c.GarnetApi.zsetOpEntries(
        sess,
        srv.gpa,
        keys,
        if (is_inter) .inter else .union_,
        weights.items,
        agg,
        &result,
    )) {
        .found => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        else => unreachable,
    }
    try emitEntries(out, result.entries, withscores);
}

/// ZUNIONSTORE/ZINTERSTORE: WEIGHTS/AGGREGATE only (WITHSCORES is a syntax
/// error for the store variants). Sources are computed over live sorted sets
/// and the destination is written through zsetReplaceEntries, which deletes
/// any destination for an empty result and overwrites/clears the TTL for a
/// non-empty one.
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
    var agg: c.ZSetAggregate = .sum;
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
            agg = parseCombineAggregate(args[i]) orelse {
                try c.syntaxErr(out);
                return;
            };
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    if (!weights_given) {
        var j: usize = 0;
        while (j < nk) : (j += 1) try weights.append(srv.gpa, 1.0);
    }
    var result = c.ZSetOpResult{};
    defer result.deinit(srv.gpa);
    switch (try c.GarnetApi.zsetOpEntries(
        sess,
        srv.gpa,
        keys,
        if (is_inter) .inter else .union_,
        weights.items,
        agg,
        &result,
    )) {
        .found => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        else => unreachable,
    }
    try storeResult(srv, sess, dest, result.entries, out);
}

fn handleZInterCard(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
) !void {
    _ = srv;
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
    var n: usize = 0;
    switch (try c.GarnetApi.zsetInterCard(sess, keys, limit, &n)) {
        .found => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        else => unreachable,
    }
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
    var entries: std.ArrayList(c.ZSetEntry) = .empty;
    defer entries.deinit(srv.gpa);
    var found = false;
    switch (try collectZSet(srv, sess, source, &entries)) {
        .missing => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => found = true,
    }
    var selected: std.ArrayList(c.ZSetEntry) = .empty;
    defer selected.deinit(srv.gpa);
    if (found) {
        if (!try selectRangeEntries(srv, entries.items, args[3], args[4], flags, &selected, out)) return;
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
        switch (try c.GarnetApi.zsetPopMinMax(sess, srv.gpa, key, pop_min, count, &zout)) {
            .not_found => continue,
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            .found => {},
            else => unreachable,
        }
        defer zout.deinit(srv.gpa);
        if (zout.entries.len == 0) continue;
        try out.arrayLen(2);
        try out.bulk(key);
        try out.arrayLen(zout.entries.len);
        for (zout.entries) |entry| {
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
            var existed_key = false;
            var key_len: usize = 0;
            switch (c.GarnetApi.zsetLen(&sess, key, &key_len)) {
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .not_found => {},
                .found => existed_key = true,
                else => unreachable,
            }
            var computed: std.ArrayList(c.ZSetEntry) = .empty;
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
                var existing: ?f64 = null;
                if (existed_key) {
                    switch (c.GarnetApi.zsetScore(&sess, key, member, &existing)) {
                        .found => {},
                        .not_found => existing = null,
                        .wrong_type => {
                            try c.wrongType(out);
                            return true;
                        },
                        else => unreachable,
                    }
                }
                // Option decisions use the pre-command state, matching the
                // previous snapshot-based implementation.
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
                const outcome = try c.GarnetApi.zsetAddEntries(&sess, key, computed.items);
                if (outcome.status == .wrong_type) {
                    try c.wrongType(out);
                    return true;
                }
                added = @intCast(outcome.added);
                changed = @intCast(outcome.changed);
                if (incr) {
                    incr_applied = true;
                    incr_result = computed.items[computed.items.len - 1].score;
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
            const outcome = c.GarnetApi.zsetRemoveMembers(&sess, args[1], args[2..]);
            if (outcome.status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            try out.int(@intCast(outcome.removed));
            return true;
        },

        .ZSCORE => {
            var score: ?f64 = null;
            switch (c.GarnetApi.zsetScore(&sess, args[1], args[2], &score)) {
                .found => {
                    if (score) |s| try scoreBulk(out, s) else try out.nil();
                },
                .not_found => try out.nil(),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .ZMSCORE => {
            const key = args[1];
            var total: usize = 0;
            switch (c.GarnetApi.zsetLen(&sess, key, &total)) {
                .not_found => {
                    try out.arrayLen(args.len - 2);
                    var k: usize = 2;
                    while (k < args.len) : (k += 1) try out.nil();
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
                else => unreachable,
            }
            try out.arrayLen(args.len - 2);
            for (args[2..]) |member| {
                var score: ?f64 = null;
                switch (c.GarnetApi.zsetScore(&sess, key, member, &score)) {
                    .found => {
                        if (score) |s| try scoreBulk(out, s) else try out.nil();
                    },
                    .not_found, .wrong_type => unreachable,
                    else => unreachable,
                }
            }
            return true;
        },

        .ZCARD => {
            var total: usize = 0;
            switch (c.GarnetApi.zsetLen(&sess, args[1], &total)) {
                .found => try out.int(@intCast(total)),
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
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
            var buf: [64]c.ZSetEntry = undefined;
            var cur: u64 = 0;
            var n: i64 = 0;
            while (true) {
                var page = c.ZSetPage{};
                switch (c.GarnetApi.zsetEntriesPage(&sess, args[1], cur, buf[0..], &page)) {
                    .found => {},
                    .not_found => {
                        try out.int(0);
                        return true;
                    },
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
                for (page.entries) |e| {
                    if (scoreInBounds(e.score, min, max)) n += 1;
                }
                cur = page.next_cursor;
                if (cur == 0) break;
            }
            try out.int(n);
            return true;
        },

        .ZRANK, .ZREVRANK => {
            const rev = id == .ZREVRANK;
            const withscore = args.len >= 4 and isOption(args[3], "WITHSCORE");
            if (args.len > 4 or (args.len == 4 and !withscore)) {
                try c.syntaxErr(out);
                return true;
            }
            const key = args[1];
            const member = args[2];
            var target: ?f64 = null;
            switch (c.GarnetApi.zsetScore(&sess, key, member, &target)) {
                .not_found => {
                    if (withscore) try out.nilArray() else try out.nil();
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
                else => unreachable,
            }
            const target_score = target orelse {
                if (withscore) try out.nilArray() else try out.nil();
                return true;
            };
            var rank: i64 = 0;
            var buf: [64]c.ZSetEntry = undefined;
            var cur: u64 = 0;
            while (true) {
                var page = c.ZSetPage{};
                switch (c.GarnetApi.zsetEntriesPage(&sess, key, cur, buf[0..], &page)) {
                    .found => {},
                    .not_found, .wrong_type => unreachable,
                    else => unreachable,
                }
                for (page.entries) |e| {
                    const cmp = std.mem.order(u8, e.member, member);
                    if (rev) {
                        if (e.score > target_score or (e.score == target_score and cmp == .gt)) rank += 1;
                    } else {
                        if (e.score < target_score or (e.score == target_score and cmp == .lt)) rank += 1;
                    }
                }
                cur = page.next_cursor;
                if (cur == 0) break;
            }
            if (withscore) {
                try out.arrayLen(2);
                try out.int(rank);
                try scoreBulk(out, target_score);
            } else try out.int(rank);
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
            var buf: [64]c.ZSetEntry = undefined;
            var cur: u64 = 0;
            var n: i64 = 0;
            while (true) {
                var page = c.ZSetPage{};
                switch (c.GarnetApi.zsetEntriesPage(&sess, args[1], cur, buf[0..], &page)) {
                    .found => {},
                    .not_found => {
                        try out.int(0);
                        return true;
                    },
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
                for (page.entries) |e| {
                    if (lexInBounds(e.member, min, max)) n += 1;
                }
                cur = page.next_cursor;
                if (cur == 0) break;
            }
            try out.int(n);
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
            var existing: ?f64 = null;
            switch (c.GarnetApi.zsetScore(&sess, key, member, &existing)) {
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .not_found => existing = null,
                .found => {},
                else => unreachable,
            }
            const old = existing orelse 0;
            const next = old + delta;
            if (!c.isFinite(next)) {
                try out.err("ERR resulting score is not a number (NaN)");
                return true;
            }
            if (existing == null or next != old) {
                const entries = [_]c.ZSetEntry{.{ .member = member, .score = next }};
                const outcome = try c.GarnetApi.zsetAddEntries(&sess, key, &entries);
                if (outcome.status == .wrong_type) {
                    try c.wrongType(out);
                    return true;
                }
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
            var zout = c.ZSetOutput{};
            switch (try c.GarnetApi.zsetPopMinMax(&sess, srv.gpa, args[1], is_min, count, &zout)) {
                .not_found => {
                    try out.arrayLen(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => {},
                else => unreachable,
            }
            defer zout.deinit(srv.gpa);
            const take = zout.entries.len;
            if (take == 0) {
                try out.arrayLen(0);
                return true;
            }
            if (out.proto >= 3) try out.arrayLen(take) else try out.arrayLen(take * 2);
            for (zout.entries) |entry| {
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
            var entries: std.ArrayList(c.ZSetEntry) = .empty;
            defer entries.deinit(srv.gpa);
            switch (try collectZSet(srv, &sess, key, &entries)) {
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
            std.mem.sort(c.ZSetEntry, entries.items, {}, entryScoreLess);
            const r = util.normalizeRange(start, stop, entries.items.len);
            if (r.empty) {
                try out.int(0);
                return true;
            }
            const removed = r.stop - r.start + 1;
            const members = try srv.gpa.alloc([]const u8, removed);
            defer srv.gpa.free(members);
            for (entries.items[r.start .. r.stop + 1], 0..) |e, idx| members[idx] = e.member;
            const outcome = c.GarnetApi.zsetRemoveMembers(&sess, key, members);
            if (outcome.status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            try out.int(@intCast(outcome.removed));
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
            var matched: std.ArrayList([]const u8) = .empty;
            defer matched.deinit(srv.gpa);
            var buf: [64]c.ZSetEntry = undefined;
            var cur: u64 = 0;
            while (true) {
                var page = c.ZSetPage{};
                switch (c.GarnetApi.zsetEntriesPage(&sess, key, cur, buf[0..], &page)) {
                    .found => {},
                    .not_found => {
                        if (cur == 0 and matched.items.len == 0) {
                            try out.int(0);
                            return true;
                        }
                        break;
                    },
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
                for (page.entries) |e| {
                    if (scoreInBounds(e.score, min, max)) try matched.append(srv.gpa, e.member);
                }
                cur = page.next_cursor;
                if (cur == 0) break;
            }
            if (matched.items.len == 0) {
                try out.int(0);
                return true;
            }
            const outcome = c.GarnetApi.zsetRemoveMembers(&sess, key, matched.items);
            if (outcome.status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            try out.int(@intCast(outcome.removed));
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
            var matched: std.ArrayList([]const u8) = .empty;
            defer matched.deinit(srv.gpa);
            var buf: [64]c.ZSetEntry = undefined;
            var cur: u64 = 0;
            while (true) {
                var page = c.ZSetPage{};
                switch (c.GarnetApi.zsetEntriesPage(&sess, key, cur, buf[0..], &page)) {
                    .found => {},
                    .not_found => {
                        if (cur == 0 and matched.items.len == 0) {
                            try out.int(0);
                            return true;
                        }
                        break;
                    },
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
                for (page.entries) |e| {
                    if (lexInBounds(e.member, min, max)) try matched.append(srv.gpa, e.member);
                }
                cur = page.next_cursor;
                if (cur == 0) break;
            }
            if (matched.items.len == 0) {
                try out.int(0);
                return true;
            }
            const outcome = c.GarnetApi.zsetRemoveMembers(&sess, key, matched.items);
            if (outcome.status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            try out.int(@intCast(outcome.removed));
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
            const key = args[1];
            if (count) |n| {
                var total: usize = 0;
                switch (c.GarnetApi.zsetLen(&sess, key, &total)) {
                    .not_found => {
                        try out.arrayLen(0);
                        return true;
                    },
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    .found => {},
                    else => unreachable,
                }
                if (total == 0) {
                    try out.arrayLen(0);
                    return true;
                }
                if (n >= 0) {
                    const take = @min(@as(usize, @intCast(n)), total);
                    if (take == 0) {
                        try out.arrayLen(0);
                        return true;
                    }
                    const buf = try srv.gpa.alloc(c.ZSetEntry, take);
                    defer srv.gpa.free(buf);
                    var got: usize = 0;
                    switch (c.GarnetApi.zsetRandomDistinct(&sess, key, take, c.randomSeed(srv), buf, &got)) {
                        .found => try emitEntries(out, buf[0..got], want_scores),
                        .not_found => try out.arrayLen(0),
                        .wrong_type => try c.wrongType(out),
                        else => unreachable,
                    }
                } else {
                    const take: usize = @intCast(@abs(@as(i128, n)));
                    const pairs = want_scores and out.proto >= 3;
                    if (pairs) {
                        try out.arrayLen(take);
                    } else if (want_scores) {
                        const expanded: i128 = @as(i128, take) * 2;
                        if (expanded > @as(i128, std.math.maxInt(usize))) {
                            try out.err("ERR value is out of range");
                            return true;
                        }
                        try out.arrayLen(@intCast(expanded));
                    } else {
                        try out.arrayLen(take);
                    }
                    var seed = c.randomSeed(srv);
                    var i: usize = 0;
                    while (i < take) : (i += 1) {
                        var entry: ?c.ZSetEntry = null;
                        switch (c.GarnetApi.zsetRandomEntry(&sess, key, seed, &entry)) {
                            .found => {
                                const e = entry orelse unreachable;
                                if (pairs) try out.arrayLen(2);
                                try out.bulk(e.member);
                                if (want_scores) try scoreBulk(out, e.score);
                            },
                            .not_found, .wrong_type => unreachable,
                            else => unreachable,
                        }
                        seed +%= 0x9e3779b97f4a7c15;
                    }
                }
            } else {
                var entry: ?c.ZSetEntry = null;
                switch (c.GarnetApi.zsetRandomEntry(&sess, key, c.randomSeed(srv), &entry)) {
                    .found => {
                        if (entry) |e| try out.bulk(e.member) else try out.nil();
                    },
                    .not_found => try out.nil(),
                    .wrong_type => try c.wrongType(out),
                    else => unreachable,
                }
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
            const key = args[1];
            var matched: std.ArrayList(c.ZSetEntry) = .empty;
            defer matched.deinit(srv.gpa);
            var buf: [64]c.ZSetEntry = undefined;
            var cur: u64 = cursor;
            var first = true;
            while (true) {
                const remaining = count - matched.items.len;
                const limit = @min(remaining, buf.len);
                var page = c.ZSetPage{};
                switch (c.GarnetApi.zsetEntriesPage(&sess, key, cur, buf[0..limit], &page)) {
                    .found => first = false,
                    .not_found => {
                        if (first) {
                            try out.arrayLen(2);
                            try out.bulk("0");
                            try out.arrayLen(0);
                            return true;
                        }
                        cur = 0;
                        break;
                    },
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
                for (page.entries) |entry| {
                    if (pattern.len != 1 or pattern[0] != '*') {
                        if (!util.globMatch(pattern, entry.member)) continue;
                    }
                    try matched.append(srv.gpa, entry);
                }
                cur = page.next_cursor;
                if (cur == 0 or matched.items.len >= count) break;
            }
            var cbuf: [24]u8 = undefined;
            const cs = std.fmt.bufPrint(&cbuf, "{d}", .{cur}) catch unreachable;
            try out.arrayLen(2);
            try out.bulk(cs);
            try out.arrayLen(matched.items.len * 2);
            for (matched.items) |e| {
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

test "zset range and ordering helpers" {
    const testing = std.testing;
    // Score bounds inclusive/exclusive.
    const min: ScoreBound = .{ .value = 1.0, .exclusive = false };
    const max: ScoreBound = .{ .value = 3.0, .exclusive = true };
    try testing.expect(scoreInBounds(1.0, min, max));
    try testing.expect(scoreInBounds(2.5, min, max));
    try testing.expect(!scoreInBounds(3.0, min, max));
    try testing.expect(!scoreInBounds(0.5, min, max));
    // Lex bounds parse and compare.
    const lo = try parseLexBound("[b");
    const hi = try parseLexBound("(d");
    try testing.expect(!lexInBounds("a", lo, hi));
    try testing.expect(lexInBounds("b", lo, hi));
    try testing.expect(lexInBounds("c", lo, hi));
    try testing.expect(!lexInBounds("d", lo, hi));
    // Tie ordering is deterministic by (score, member).
    var ties = [_]c.ZSetEntry{
        .{ .member = "z", .score = 1.0 },
        .{ .member = "a", .score = 1.0 },
        .{ .member = "m", .score = 0.5 },
    };
    std.mem.sort(c.ZSetEntry, &ties, {}, entryScoreLess);
    try testing.expectEqualStrings("m", ties[0].member);
    try testing.expectEqualStrings("a", ties[1].member);
    try testing.expectEqualStrings("z", ties[2].member);
    std.mem.sort(c.ZSetEntry, &ties, {}, entryMemberLess);
    try testing.expectEqualStrings("a", ties[0].member);
    try testing.expectEqualStrings("m", ties[1].member);
    try testing.expectEqualStrings("z", ties[2].member);
    // Lex range edges.
    try testing.expect(!lexInBounds("z", .{ .kind = .pos_inf }, .{ .kind = .pos_inf }));
    try testing.expect(lexInBounds("z", .{ .kind = .neg_inf }, .{ .kind = .pos_inf }));
}
