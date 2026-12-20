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
/// release it with out.deinit(allocator). Whole-value commands (HGETALL,
/// HKEYS, HVALS, HRANDFIELD, HSCAN) use this; single-field reads and writes
/// use the incremental API so they stay O(1) per field.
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
            const pairs = (args.len - 2) / 2;
            const entries = try temp.alloc(c.HashEntry, pairs);
            var i: usize = 2;
            for (entries) |*entry| {
                entry.* = .{ .field = args[i], .value = args[i + 1] };
                i += 2;
            }
            const outcome = try c.GarnetApi.hashSetFields(&sess, key, entries);
            if (outcome.status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            if (id == .HMSET) try out.ok() else try out.int(@intCast(outcome.added));
            return true;
        },

        .HSETNX => {
            const key = args[1];
            const field = args[2];
            var current: ?[]const u8 = null;
            switch (c.GarnetApi.hashField(&sess, key, field, &current)) {
                .found => if (current != null) {
                    try out.int(0);
                    return true;
                },
                .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            const entries = [_]c.HashEntry{.{ .field = field, .value = args[3] }};
            if ((try c.GarnetApi.hashSetFields(&sess, key, &entries)).status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            try out.int(1);
            return true;
        },

        .HGET => {
            var value: ?[]const u8 = null;
            switch (c.GarnetApi.hashField(&sess, args[1], args[2], &value)) {
                .found => {
                    if (value) |v| try out.bulk(v) else try out.nil();
                },
                .not_found => try out.nil(),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .HMGET => {
            const count = args.len - 2;
            switch (c.GarnetApi.valueType(&sess, args[1])) {
                .none => {
                    try out.arrayLen(count);
                    for (args[2..]) |_| try out.nil();
                },
                .hash => {
                    try out.arrayLen(count);
                    for (args[2..]) |field| {
                        var value: ?[]const u8 = null;
                        switch (c.GarnetApi.hashField(&sess, args[1], field, &value)) {
                            .found => {
                                if (value) |v| try out.bulk(v) else try out.nil();
                            },
                            else => try out.nil(),
                        }
                    }
                },
                else => try c.wrongType(out),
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
            const outcome = c.GarnetApi.hashDeleteFields(&sess, key, args[2..]);
            if (outcome.status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
            try out.int(@intCast(outcome.removed));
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
            var count: usize = 0;
            switch (c.GarnetApi.hashLen(&sess, args[1], &count)) {
                .found => try out.int(@intCast(count)),
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .HEXISTS => {
            var value: ?[]const u8 = null;
            switch (c.GarnetApi.hashField(&sess, args[1], args[2], &value)) {
                .found => try out.int(if (value != null) 1 else 0),
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .HSTRLEN => {
            var value: ?[]const u8 = null;
            switch (c.GarnetApi.hashField(&sess, args[1], args[2], &value)) {
                .found => try out.int(@intCast(if (value) |v| v.len else 0)),
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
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
            var current: ?[]const u8 = null;
            switch (c.GarnetApi.hashField(&sess, key, field, &current)) {
                .found, .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            var cur: i64 = 0;
            if (current) |raw| {
                cur = util.parseInt(raw) catch {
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
            const entries = [_]c.HashEntry{.{ .field = field, .value = s }};
            if ((try c.GarnetApi.hashSetFields(&sess, key, &entries)).status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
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
            var current: ?[]const u8 = null;
            switch (c.GarnetApi.hashField(&sess, key, field, &current)) {
                .found, .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            var cur: f64 = 0;
            if (current) |raw| {
                cur = util.parseFloat(raw) catch {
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
            const entries = [_]c.HashEntry{.{ .field = field, .value = s }};
            if ((try c.GarnetApi.hashSetFields(&sess, key, &entries)).status == .wrong_type) {
                try c.wrongType(out);
                return true;
            }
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
