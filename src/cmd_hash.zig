//! Hash commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

fn createHash(db: *store.Database, key: []const u8) !*std.StringHashMap([]u8) {
    try db.putEntry(key, .{ .value = .{ .hash = std.StringHashMap([]u8).init(db.alloc) } });
    return &db.entryPtr(key).?.value.hash;
}

fn maybeDeleteEmptyHash(db: *store.Database, key: []const u8, count: usize) void {
    if (count == 0) _ = db.remove(key);
    db.bumpVersion(key);
}

fn updateField(srv: *Server, map: *std.StringHashMap([]u8), field: []const u8, value: []const u8) !void {
    const copy = try srv.gpa.dupe(u8, value);
    const old = map.getPtr(field).?;
    srv.gpa.free(old.*);
    old.* = copy;
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);

    switch (id) {
        .HSET, .HMSET => {
            if ((args.len - 2) % 2 != 0) {
                try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (id == .HSET) "hset" else "hmset"});
                return true;
            }
            const key = args[1];
            var map: *std.StringHashMap([]u8) = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .hash => |*h| map = h,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                map = try createHash(db, key);
            }
            var added: i64 = 0;
            var i: usize = 2;
            while (i < args.len) : (i += 2) {
                if (try store.hashSet(srv.gpa, map, args[i], args[i + 1])) added += 1;
            }
            db.bumpVersion(key);
            if (id == .HMSET) try out.ok() else try out.int(added);
            return true;
        },

        .HSETNX => {
            const key = args[1];
            var map: *std.StringHashMap([]u8) = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .hash => |*h| map = h,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                map = try createHash(db, key);
            }
            if (map.contains(args[2])) {
                try out.int(0);
                return true;
            }
            _ = try store.hashSet(srv.gpa, map, args[2], args[3]);
            db.bumpVersion(key);
            try out.int(1);
            return true;
        },

        .HGET => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| {
                        if (h.get(args[2])) |v| try out.bulk(v) else try out.nil();
                    },
                    else => try c.wrongType(out),
                }
            } else try out.nil();
            return true;
        },

        .HMGET => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| {
                        try out.arrayLen(args.len - 2);
                        for (args[2..]) |f| {
                            if (h.get(f)) |v| try out.bulk(v) else try out.nil();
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

        .HGETALL => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| {
                        try out.mapLen(h.count());
                        var it = h.iterator();
                        while (it.next()) |kv| {
                            try out.bulk(kv.key_ptr.*);
                            try out.bulk(kv.value_ptr.*);
                        }
                    },
                    else => try c.wrongType(out),
                }
            } else try out.mapLen(0);
            return true;
        },

        .HDEL => {
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .hash => |*h| {
                    var removed: i64 = 0;
                    for (args[2..]) |field| {
                        if (h.fetchRemove(field)) |kv| {
                            srv.gpa.free(kv.key);
                            srv.gpa.free(kv.value);
                            removed += 1;
                        }
                    }
                    if (removed > 0) maybeDeleteEmptyHash(db, key, h.count());
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .HKEYS, .HVALS => {
            const want_keys = id == .HKEYS;
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| {
                        try out.arrayLen(h.count());
                        var it = h.iterator();
                        while (it.next()) |kv| {
                            try out.bulk(if (want_keys) kv.key_ptr.* else kv.value_ptr.*);
                        }
                    },
                    else => try c.wrongType(out),
                }
            } else try out.arrayLen(0);
            return true;
        },

        .HLEN => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| try out.int(@intCast(h.count())),
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .HEXISTS => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| try out.int(if (h.contains(args[2])) 1 else 0),
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .HSTRLEN => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .hash => |*h| {
                        if (h.get(args[2])) |v| try out.int(@intCast(v.len)) else try out.int(0);
                    },
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .HINCRBY => {
            const delta = util.parseInt(args[3]) catch {
                try c.integerErr(out);
                return true;
            };
            const key = args[1];
            const field = args[2];
            var map: *std.StringHashMap([]u8) = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .hash => |*h| map = h,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                map = try createHash(db, key);
            }
            var cur: i64 = 0;
            if (map.get(field)) |v| {
                cur = util.parseInt(v) catch {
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
            if (map.getPtr(field) != null) {
                try updateField(srv, map, field, s);
            } else {
                _ = try store.hashSet(srv.gpa, map, field, s);
            }
            db.bumpVersion(key);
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
            var map: *std.StringHashMap([]u8) = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .hash => |*h| map = h,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                map = try createHash(db, key);
            }
            var cur: f64 = 0;
            if (map.get(field)) |v| {
                cur = util.parseFloat(v) catch {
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
            if (map.getPtr(field) != null) {
                try updateField(srv, map, field, s);
            } else {
                _ = try store.hashSet(srv.gpa, map, field, s);
            }
            db.bumpVersion(key);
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
            const e = db.getEntry(args[1], now) orelse {
                if (count != null) try out.arrayLen(0) else try out.nil();
                return true;
            };
            switch (e.value) {
                .hash => |*h| {
                    var items: std.ArrayList(struct { f: []const u8, v: []const u8 }) = .empty;
                    defer items.deinit(srv.gpa);
                    var it = h.iterator();
                    while (it.next()) |kv| try items.append(srv.gpa, .{ .f = kv.key_ptr.*, .v = kv.value_ptr.* });
                    if (count) |n| {
                        if (n >= 0) {
                            c.shuffle(srv, @TypeOf(items.items[0]), items.items);
                            const take = @min(@as(usize, @intCast(n)), items.items.len);
                            try out.arrayLen(if (want_values) take * 2 else take);
                            for (items.items[0..take]) |item| {
                                try out.bulk(item.f);
                                if (want_values) try out.bulk(item.v);
                            }
                        } else {
                            const take: usize = @intCast(-n);
                            try out.arrayLen(if (want_values) take * 2 else take);
                            var i: usize = 0;
                            while (i < take) : (i += 1) {
                                const item = items.items[c.randomBelow(srv, items.items.len)];
                                try out.bulk(item.f);
                                if (want_values) try out.bulk(item.v);
                            }
                        }
                    } else {
                        const item = items.items[c.randomBelow(srv, items.items.len)];
                        try out.bulk(item.f);
                    }
                },
                else => try c.wrongType(out),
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
            const e = db.getEntry(args[1], now);
            if (e == null) {
                try out.arrayLen(2);
                try out.bulk("0");
                try out.arrayLen(0);
                return true;
            }
            switch (e.?.value) {
                .hash => |*h| {
                    var fields: std.ArrayList([]const u8) = .empty;
                    defer fields.deinit(srv.gpa);
                    var it = h.iterator();
                    while (it.next()) |kv| {
                        if (pattern.len != 1 or pattern[0] != '*') {
                            if (!util.globMatch(pattern, kv.key_ptr.*)) continue;
                        }
                        try fields.append(srv.gpa, kv.key_ptr.*);
                    }
                    std.mem.sort([]const u8, fields.items, {}, struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lt);
                    const start: usize = @intCast(cursor);
                    if (start >= fields.items.len) {
                        try out.arrayLen(2);
                        try out.bulk("0");
                        try out.arrayLen(0);
                        return true;
                    }
                    const end = @min(fields.items.len, start + count);
                    const next: u64 = if (end >= fields.items.len) 0 else @intCast(end);
                    var cbuf: [24]u8 = undefined;
                    const cs = std.fmt.bufPrint(&cbuf, "{d}", .{next}) catch unreachable;
                    try out.arrayLen(2);
                    try out.bulk(cs);
                    try out.arrayLen((end - start) * 2);
                    for (fields.items[start..end]) |f| {
                        try out.bulk(f);
                        try out.bulk(h.get(f).?);
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },
        else => return false,
    }
}
