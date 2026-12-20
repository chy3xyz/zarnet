//! Hash commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

const ReadOutcome = enum { found, missing, wrong_type };

/// Snapshot a hash through GarnetApi. On .found the caller owns out and must
/// release it with out.deinit(allocator).
fn readHash(
    sess: *const c.StorageSession,
    alloc: c.Allocator,
    key: []const u8,
    out: *c.HashOutput,
) !ReadOutcome {
    switch (try c.GarnetApi.readHash(sess, alloc, key, out)) {
        .found => return .found,
        .not_found => return .missing,
        .wrong_type => return .wrong_type,
        else => unreachable,
    }
}

/// Binary search for a field in a readHash snapshot (sorted by field).
fn findField(entries: []const c.HashEntry, field: []const u8) ?usize {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, entries[mid].field, field)) {
            .eq => return mid,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

fn hashEntryLess(_: void, a: c.HashEntry, b: c.HashEntry) bool {
    return std.mem.order(u8, a.field, b.field) == .lt;
}

/// Write a full hash snapshot back through GarnetApi. Empty entries delete the
/// key. New keys get no TTL; existing keys keep their original expiry.
fn writeHash(
    sess: *const c.StorageSession,
    key: []const u8,
    existed: bool,
    expire_at_ms: ?i64,
    entries: []const c.HashEntry,
) !void {
    _ = try c.GarnetApi.upsertHash(sess, key, .{
        .entries = entries,
        .expire_at_ms = if (existed) expire_at_ms else null,
        .overwrite = false,
    });
}

/// Copy a snapshot into a borrowed-slice work list for mutation. Extra
/// capacity avoids reallocation while adding fields. Slices stay owned by the
/// snapshot, arguments, or caller-owned buffers.
fn snapshotWork(
    alloc: c.Allocator,
    entries: []const c.HashEntry,
    extra: usize,
) !std.ArrayList(c.HashEntry) {
    var work: std.ArrayList(c.HashEntry) = .empty;
    errdefer work.deinit(alloc);
    try work.ensureTotalCapacity(alloc, entries.len + extra);
    for (entries) |e| work.appendAssumeCapacity(e);
    return work;
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    var arena_state = std.heap.ArenaAllocator.init(srv.gpa);
    defer arena_state.deinit();
    const temp = arena_state.allocator();
    var sess = c.openSession(srv, cl, c.nowMs(srv));

    switch (id) {
        .HSET, .HMSET => {
            if ((args.len - 2) % 2 != 0) {
                try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (id == .HSET) "hset" else "hmset"});
                return true;
            }
            const key = args[1];
            var hout = c.HashOutput{};
            var existed = false;
            switch (try readHash(&sess, temp, key, &hout)) {
                .missing => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => existed = true,
            }
            defer hout.deinit(temp);

            const pairs = (args.len - 2) / 2;
            var work = try snapshotWork(temp, hout.entries, pairs);
            defer work.deinit(temp);
            var index = std.StringHashMap(usize).init(temp);
            defer index.deinit();
            for (work.items, 0..) |e, idx| try index.put(e.field, idx);

            var added: i64 = 0;
            var i: usize = 2;
            while (i < args.len) : (i += 2) {
                const field = args[i];
                const value = args[i + 1];
                const gop = try index.getOrPut(field);
                if (gop.found_existing) {
                    work.items[gop.value_ptr.*].value = value;
                } else {
                    gop.key_ptr.* = field;
                    gop.value_ptr.* = work.items.len;
                    work.appendAssumeCapacity(.{ .field = field, .value = value });
                    added += 1;
                }
            }
            try writeHash(&sess, key, existed, hout.expire_at_ms, work.items);
            if (id == .HMSET) try out.ok() else try out.int(added);
            return true;
        },

        .HSETNX => {
            const key = args[1];
            const field = args[2];
            const value = args[3];
            var hout = c.HashOutput{};
            var existed = false;
            switch (try readHash(&sess, temp, key, &hout)) {
                .missing => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => existed = true,
            }
            defer hout.deinit(temp);

            if (findField(hout.entries, field) != null) {
                try out.int(0);
                return true;
            }
            var work = try snapshotWork(temp, hout.entries, 1);
            defer work.deinit(temp);
            work.appendAssumeCapacity(.{ .field = field, .value = value });
            try writeHash(&sess, key, existed, hout.expire_at_ms, work.items);
            try out.int(1);
            return true;
        },

        .HGET => {
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => try out.nil(),
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    if (findField(hout.entries, args[2])) |idx| {
                        try out.bulk(hout.entries[idx].value);
                    } else {
                        try out.nil();
                    }
                },
            }
            return true;
        },

        .HMGET => {
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => {
                    try out.arrayLen(args.len - 2);
                    var i: usize = 2;
                    while (i < args.len) : (i += 1) try out.nil();
                },
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    try out.arrayLen(args.len - 2);
                    for (args[2..]) |f| {
                        if (findField(hout.entries, f)) |idx| {
                            try out.bulk(hout.entries[idx].value);
                        } else {
                            try out.nil();
                        }
                    }
                },
            }
            return true;
        },

        .HGETALL => {
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => try out.mapLen(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    try out.mapLen(hout.entries.len);
                    for (hout.entries) |e| {
                        try out.bulk(e.field);
                        try out.bulk(e.value);
                    }
                },
            }
            return true;
        },

        .HDEL => {
            const key = args[1];
            var hout = c.HashOutput{};
            var existed = false;
            switch (try readHash(&sess, temp, key, &hout)) {
                .missing => {
                    try out.int(0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => existed = true,
            }
            defer hout.deinit(temp);

            var requested = std.StringHashMap(void).init(temp);
            defer requested.deinit();
            for (args[2..]) |field| try requested.put(field, {});

            var remaining: std.ArrayList(c.HashEntry) = .empty;
            defer remaining.deinit(temp);
            try remaining.ensureTotalCapacity(temp, hout.entries.len);
            var removed: i64 = 0;
            for (hout.entries) |e| {
                if (requested.contains(e.field)) {
                    removed += 1;
                } else {
                    remaining.appendAssumeCapacity(e);
                }
            }
            if (removed > 0) {
                try writeHash(&sess, key, existed, hout.expire_at_ms, remaining.items);
            }
            try out.int(removed);
            return true;
        },

        .HKEYS, .HVALS => {
            const want_keys = id == .HKEYS;
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => try out.arrayLen(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    try out.arrayLen(hout.entries.len);
                    for (hout.entries) |e| {
                        try out.bulk(if (want_keys) e.field else e.value);
                    }
                },
            }
            return true;
        },

        .HLEN => {
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => try out.int(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    try out.int(@intCast(hout.entries.len));
                },
            }
            return true;
        },

        .HEXISTS => {
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => try out.int(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    try out.int(if (findField(hout.entries, args[2]) != null) 1 else 0);
                },
            }
            return true;
        },

        .HSTRLEN => {
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
                .missing => try out.int(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    defer hout.deinit(temp);
                    if (findField(hout.entries, args[2])) |idx| {
                        try out.int(@intCast(hout.entries[idx].value.len));
                    } else {
                        try out.int(0);
                    }
                },
            }
            return true;
        },

        .HINCRBY => {
            const delta = util.parseInt(args[3]) catch {
                try c.integerErr(out);
                return true;
            };
            const key = args[1];
            const field = args[2];
            var hout = c.HashOutput{};
            var existed = false;
            switch (try readHash(&sess, temp, key, &hout)) {
                .missing => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => existed = true,
            }
            defer hout.deinit(temp);

            const field_idx = findField(hout.entries, field);
            var cur: i64 = 0;
            if (field_idx) |idx| {
                cur = util.parseInt(hout.entries[idx].value) catch {
                    try out.err("ERR hash value is not an integer");
                    return true;
                };
            }
            const next = std.math.add(i64, cur, delta) catch {
                try out.err("ERR increment or decrement would overflow");
                return true;
            };
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{next}) catch unreachable;

            var work = try snapshotWork(temp, hout.entries, 1);
            defer work.deinit(temp);
            if (field_idx) |idx| {
                work.items[idx].value = s;
            } else {
                work.appendAssumeCapacity(.{ .field = field, .value = s });
            }
            try writeHash(&sess, key, existed, hout.expire_at_ms, work.items);
            try out.int(next);
            return true;
        },

        .HINCRBYFLOAT => {
            const delta = util.parseFloat(args[3]) catch {
                try c.floatErr(out);
                return true;
            };
            if (!c.isFinite(delta)) {
                try out.err("ERR increment would produce NaN or Infinity");
                return true;
            }
            const key = args[1];
            const field = args[2];
            var hout = c.HashOutput{};
            var existed = false;
            switch (try readHash(&sess, temp, key, &hout)) {
                .missing => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                .found => existed = true,
            }
            defer hout.deinit(temp);

            const field_idx = findField(hout.entries, field);
            var cur: f64 = 0;
            if (field_idx) |idx| {
                cur = util.parseFloat(hout.entries[idx].value) catch {
                    try out.err("ERR hash value is not a float");
                    return true;
                };
            }
            const next = cur + delta;
            if (!c.isFinite(next)) {
                try out.err("ERR increment would produce NaN or Infinity");
                return true;
            }
            var buf: [64]u8 = undefined;
            const s = util.formatFloat(&buf, next);

            var work = try snapshotWork(temp, hout.entries, 1);
            defer work.deinit(temp);
            if (field_idx) |idx| {
                work.items[idx].value = s;
            } else {
                work.appendAssumeCapacity(.{ .field = field, .value = s });
            }
            try writeHash(&sess, key, existed, hout.expire_at_ms, work.items);
            try out.bulk(s);
            return true;
        },

        .HRANDFIELD => {
            const want_values = args.len >= 4 and c.eqi(args[args.len - 1], "WITHVALUES");
            var count: ?i64 = null;
            if (args.len >= 3) {
                // If WITHVALUES is present, the count must be args[2].
                if (want_values and args.len != 4) {
                    try c.syntaxErr(out);
                    return true;
                }
                if (!want_values and args.len != 3) {
                    try c.syntaxErr(out);
                    return true;
                }
                count = util.parseInt(args[2]) catch {
                    try c.integerErr(out);
                    return true;
                };
            }
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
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
            defer hout.deinit(temp);

            const entries = hout.entries;
            if (entries.len == 0) {
                if (count != null) try out.arrayLen(0) else try out.nil();
                return true;
            }
            if (count) |n| {
                if (n >= 0) {
                    c.shuffle(srv, c.HashEntry, entries);
                    const take = @min(@as(usize, @intCast(n)), entries.len);
                    try out.arrayLen(if (want_values) take * 2 else take);
                    for (entries[0..take]) |item| {
                        try out.bulk(item.field);
                        if (want_values) try out.bulk(item.value);
                    }
                } else {
                    const take: usize = @intCast(-n);
                    try out.arrayLen(if (want_values) take * 2 else take);
                    var i: usize = 0;
                    while (i < take) : (i += 1) {
                        const item = entries[c.randomBelow(srv, entries.len)];
                        try out.bulk(item.field);
                        if (want_values) try out.bulk(item.value);
                    }
                }
            } else {
                const item = entries[c.randomBelow(srv, entries.len)];
                try out.bulk(item.field);
            }
            return true;
        },

        .HSCAN => {
            const cursor = util.parseUint(args[2]) catch {
                try out.err("ERR invalid cursor");
                return true;
            };
            var pattern: []const u8 = "*";
            var count: usize = 10;
            var i: usize = 3;
            while (i < args.len) : (i += 1) {
                if (c.eqi(args[i], "MATCH") and i + 1 < args.len) {
                    i += 1;
                    pattern = args[i];
                } else if (c.eqi(args[i], "COUNT") and i + 1 < args.len) {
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
            var hout = c.HashOutput{};
            switch (try readHash(&sess, temp, args[1], &hout)) {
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
            defer hout.deinit(temp);

            var matches: std.ArrayList(c.HashEntry) = .empty;
            defer matches.deinit(temp);
            for (hout.entries) |e| {
                if (pattern.len != 1 or pattern[0] != '*') {
                    if (!util.globMatch(pattern, e.field)) continue;
                }
                try matches.append(temp, e);
            }
            std.mem.sort(c.HashEntry, matches.items, {}, hashEntryLess);
            const start: usize = @intCast(cursor);
            if (start >= matches.items.len) {
                try out.arrayLen(2);
                try out.bulk("0");
                try out.arrayLen(0);
                return true;
            }
            const end = @min(matches.items.len, start + count);
            const next: u64 = if (end >= matches.items.len) 0 else @intCast(end);
            var cbuf: [24]u8 = undefined;
            const cs = std.fmt.bufPrint(&cbuf, "{d}", .{next}) catch unreachable;
            try out.arrayLen(2);
            try out.bulk(cs);
            try out.arrayLen((end - start) * 2);
            for (matches.items[start..end]) |e| {
                try out.bulk(e.field);
                try out.bulk(e.value);
            }
            return true;
        },

        else => return false,
    }
}
