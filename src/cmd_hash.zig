//! Hash commands. Whole-value reads (HGETALL/HKEYS/HVALS/HSCAN/HRANDFIELD)
//! stream through paged hash APIs without cloning the hash; single-field
//! reads and writes use incremental APIs.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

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
            const key = args[1];
            var total: usize = 0;
            switch (c.GarnetApi.hashLen(&sess, key, &total)) {
                .not_found => try out.mapLen(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    try out.mapLen(total);
                    var buf: [128]c.HashEntry = undefined;
                    var cur: u64 = 0;
                    while (true) {
                        var page = c.HashPage{};
                        switch (c.GarnetApi.hashEntriesPage(&sess, key, cur, buf[0..], &page)) {
                            .found => {},
                            else => unreachable,
                        }
                        for (page.entries) |entry| {
                            try out.bulk(entry.field);
                            try out.bulk(entry.value);
                        }
                        cur = page.next_cursor;
                        if (cur == 0) break;
                    }
                },
                else => unreachable,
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
            const key = args[1];
            var total: usize = 0;
            switch (c.GarnetApi.hashLen(&sess, key, &total)) {
                .not_found => try out.arrayLen(0),
                .wrong_type => try c.wrongType(out),
                .found => {
                    try out.arrayLen(total);
                    var buf: [128]c.HashEntry = undefined;
                    var cur: u64 = 0;
                    while (true) {
                        var page = c.HashPage{};
                        switch (c.GarnetApi.hashEntriesPage(&sess, key, cur, buf[0..], &page)) {
                            .found => {},
                            else => unreachable,
                        }
                        for (page.entries) |entry| {
                            try out.bulk(if (want_keys) entry.field else entry.value);
                        }
                        cur = page.next_cursor;
                        if (cur == 0) break;
                    }
                },
                else => unreachable,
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
            const key = args[1];
            if (count) |n| {
                var total: usize = 0;
                switch (c.GarnetApi.hashLen(&sess, key, &total)) {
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
                if (n >= 0) {
                    const take = @min(@as(usize, @intCast(n)), total);
                    if (take == 0) {
                        try out.arrayLen(0);
                        return true;
                    }
                    const buf = try srv.gpa.alloc(c.HashEntry, take);
                    defer srv.gpa.free(buf);
                    var got: usize = 0;
                    switch (c.GarnetApi.hashRandomDistinct(&sess, key, take, c.randomSeed(srv), buf, &got)) {
                        .found => {
                            try out.arrayLen(if (want_values) got * 2 else got);
                            for (buf[0..got]) |item| {
                                try out.bulk(item.field);
                                if (want_values) try out.bulk(item.value);
                            }
                        },
                        .not_found => try out.arrayLen(0),
                        .wrong_type => try c.wrongType(out),
                        else => unreachable,
                    }
                } else {
                    const take: usize = @intCast(@abs(@as(i128, n)));
                    if (total == 0) {
                        try out.arrayLen(0);
                        return true;
                    }
                    const elems: usize = if (want_values) blk: {
                        const expanded: i128 = @as(i128, take) * 2;
                        if (expanded > @as(i128, std.math.maxInt(usize))) {
                            try out.err("ERR value is out of range");
                            return true;
                        }
                        break :blk @intCast(expanded);
                    } else take;
                    try out.arrayLen(elems);
                    var seed = c.randomSeed(srv);
                    var i: usize = 0;
                    while (i < take) : (i += 1) {
                        var item: ?c.HashEntry = null;
                        switch (c.GarnetApi.hashRandomEntry(&sess, key, seed, &item)) {
                            .found => {
                                if (item) |entry| {
                                    try out.bulk(entry.field);
                                    if (want_values) try out.bulk(entry.value);
                                } else {
                                    try out.nil();
                                    if (want_values) try out.nil();
                                }
                            },
                            .not_found, .wrong_type => {
                                try out.nil();
                                if (want_values) try out.nil();
                            },
                            else => unreachable,
                        }
                        seed +%= 0x9e3779b97f4a7c15;
                    }
                }
            } else {
                var item: ?c.HashEntry = null;
                switch (c.GarnetApi.hashRandomEntry(&sess, key, c.randomSeed(srv), &item)) {
                    .found => {
                        if (item) |entry| try out.bulk(entry.field) else try out.nil();
                    },
                    .not_found => try out.nil(),
                    .wrong_type => try c.wrongType(out),
                    else => unreachable,
                }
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
            const key = args[1];
            var total: usize = 0;
            switch (c.GarnetApi.hashLen(&sess, key, &total)) {
                .not_found => {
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
                else => unreachable,
            }

            var matched: std.ArrayList(c.HashEntry) = .empty;
            defer matched.deinit(temp);
            var buf: [64]c.HashEntry = undefined;
            var cur: u64 = cursor;
            while (true) {
                const remaining = count - matched.items.len;
                const limit = @min(remaining, buf.len);
                var page = c.HashPage{};
                switch (c.GarnetApi.hashEntriesPage(&sess, key, cur, buf[0..limit], &page)) {
                    .found => {},
                    .not_found => {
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
                        if (!util.globMatch(pattern, entry.field)) continue;
                    }
                    try matched.append(temp, entry);
                }
                cur = page.next_cursor;
                if (cur == 0 or matched.items.len >= count) break;
            }
            var cbuf: [24]u8 = undefined;
            const cs = std.fmt.bufPrint(&cbuf, "{d}", .{cur}) catch unreachable;
            try out.arrayLen(2);
            try out.bulk(cs);
            try out.arrayLen(matched.items.len * 2);
            for (matched.items) |entry| {
                try out.bulk(entry.field);
                try out.bulk(entry.value);
            }
            return true;
        },

        else => return false,
    }
}
