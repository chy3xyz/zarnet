//! List commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

fn createList(db: *store.Database, key: []const u8) !*std.ArrayList([]u8) {
    try db.putEntry(key, .{ .value = .{ .list = .empty } });
    return &db.entryPtr(key).?.value.list;
}

fn maybeDeleteEmptyList(db: *store.Database, key: []const u8, len: usize) void {
    if (len == 0) {
        _ = db.remove(key);
    }
    db.bumpVersion(key);
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);

    switch (id) {
        .LPUSH, .RPUSH, .LPUSHX, .RPUSHX => {
            const left = id == .LPUSH or id == .LPUSHX;
            const only_existing = id == .LPUSHX or id == .RPUSHX;
            const key = args[1];
            var list: *std.ArrayList([]u8) = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .list => |*l| list = l,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                if (only_existing) {
                    try out.int(0);
                    return true;
                }
                list = try createList(db, key);
            }
            for (args[2..]) |elem| {
                try store.listPush(srv.gpa, list, elem, left);
            }
            db.bumpVersion(key);
            try out.int(@intCast(list.items.len));
            return true;
        },

        .LPOP, .RPOP => {
            const left = id == .LPOP;
            if (args.len > 3) {
                try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (left) "lpop" else "rpop"});
                return true;
            }
            var count: ?usize = null;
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
                if (count != null) try out.nilArray() else try out.nil();
                return true;
            };
            switch (e.value) {
                .list => |*l| {
                    if (count) |n| {
                        const take = @min(n, l.items.len);
                        try out.arrayLen(take);
                        var i: usize = 0;
                        while (i < take) : (i += 1) {
                            const item = store.listPop(l, srv.gpa, left).?;
                            try out.bulk(item);
                            srv.gpa.free(item);
                        }
                        maybeDeleteEmptyList(db, key, l.items.len);
                    } else {
                        if (l.items.len == 0) {
                            try out.nil();
                            return true;
                        }
                        const item = store.listPop(l, srv.gpa, left).?;
                        defer srv.gpa.free(item);
                        maybeDeleteEmptyList(db, key, l.items.len);
                        try out.bulk(item);
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .LLEN => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .list => |*l| try out.int(@intCast(l.items.len)),
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .LRANGE => {
            const start = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            const stop = util.parseInt(args[3]) catch {
                try c.integerErr(out);
                return true;
            };
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .list => |*l| {
                        const r = util.normalizeRange(start, stop, l.items.len);
                        if (r.empty) {
                            try out.arrayLen(0);
                        } else {
                            try out.arrayLen(r.stop - r.start + 1);
                            for (l.items[r.start .. r.stop + 1]) |item| try out.bulk(item);
                        }
                    },
                    else => try c.wrongType(out),
                }
            } else try out.arrayLen(0);
            return true;
        },

        .LINDEX => {
            const idx_in = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .list => |*l| {
                        var idx = idx_in;
                        if (idx < 0) idx += @as(i64, @intCast(l.items.len));
                        if (idx < 0 or idx >= @as(i64, @intCast(l.items.len))) {
                            try out.nil();
                        } else try out.bulk(l.items[@intCast(idx)]);
                    },
                    else => try c.wrongType(out),
                }
            } else try out.nil();
            return true;
        },

        .LSET => {
            const idx_in = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.err("ERR no such key");
                return true;
            };
            switch (e.value) {
                .list => |*l| {
                    var idx = idx_in;
                    if (idx < 0) idx += @as(i64, @intCast(l.items.len));
                    if (idx < 0 or idx >= @as(i64, @intCast(l.items.len))) {
                        try out.err("ERR index out of range");
                        return true;
                    }
                    const u: usize = @intCast(idx);
                    const copy = try srv.gpa.dupe(u8, args[3]);
                    srv.gpa.free(l.items[u]);
                    l.items[u] = copy;
                    db.bumpVersion(key);
                    try out.ok();
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .LREM => {
            const count_in = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            const key = args[1];
            const target = args[3];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .list => |*l| {
                    var removed: i64 = 0;
                    if (count_in >= 0) {
                        var i: usize = 0;
                        while (i < l.items.len) {
                            if (std.mem.eql(u8, l.items[i], target)) {
                                const item = l.items[i];
                                _ = l.orderedRemove(i);
                                srv.gpa.free(item);
                                removed += 1;
                                if (count_in > 0 and removed >= count_in) break;
                            } else i += 1;
                        }
                    } else {
                        var i: usize = l.items.len;
                        const max_remove = -count_in;
                        while (i > 0) {
                            i -= 1;
                            if (std.mem.eql(u8, l.items[i], target)) {
                                const item = l.items[i];
                                _ = l.orderedRemove(i);
                                srv.gpa.free(item);
                                removed += 1;
                                if (removed >= max_remove) break;
                            }
                        }
                    }
                    if (removed > 0) maybeDeleteEmptyList(db, key, l.items.len);
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .LTRIM => {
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
                try out.ok();
                return true;
            };
            switch (e.value) {
                .list => |*l| {
                    const r = util.normalizeRange(start, stop, l.items.len);
                    if (r.empty) {
                        for (l.items) |item| srv.gpa.free(item);
                        l.clearRetainingCapacity();
                    } else {
                        var drop_front = r.start;
                        while (drop_front > 0) : (drop_front -= 1) {
                            srv.gpa.free(l.orderedRemove(0));
                        }
                        const keep = r.stop - r.start + 1;
                        while (l.items.len > keep) {
                            srv.gpa.free(l.pop().?);
                        }
                    }
                    maybeDeleteEmptyList(db, key, l.items.len);
                    try out.ok();
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .LPOS => {
            const key = args[1];
            const target = args[2];
            var rank: i64 = 1;
            var count: ?usize = null;
            var maxlen: usize = 0;
            var i: usize = 3;
            while (i < args.len) : (i += 1) {
                if (c.eqi(args[i], "RANK") and i + 1 < args.len) {
                    i += 1;
                    rank = util.parseInt(args[i]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    if (rank == 0) {
                        try out.err("ERR RANK can't be zero: use 1 to start from the first match, 2 from the second ... or use negative to start from the end of the list");
                        return true;
                    }
                } else if (c.eqi(args[i], "COUNT") and i + 1 < args.len) {
                    i += 1;
                    const n = util.parseInt(args[i]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    if (n < 0) {
                        try out.err("ERR COUNT can't be negative");
                        return true;
                    }
                    count = @intCast(n);
                } else if (c.eqi(args[i], "MAXLEN") and i + 1 < args.len) {
                    i += 1;
                    const n = util.parseInt(args[i]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    if (n < 0) {
                        try out.err("ERR MAXLEN can't be negative");
                        return true;
                    }
                    maxlen = @intCast(n);
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            const e = db.getEntry(key, now) orelse {
                if (count != null) try out.arrayLen(0) else try out.nil();
                return true;
            };
            switch (e.value) {
                .list => |*l| {
                    var results: std.ArrayList(usize) = .empty;
                    defer results.deinit(srv.gpa);
                    const n = l.items.len;
                    const want = if (rank > 0) rank else -rank;
                    var matched: i64 = 0;
                    var scanned: usize = 0;
                    var step: usize = if (rank > 0) 0 else n;
                    const forward = rank > 0;
                    while (if (forward) step < n else step > 0) {
                        if (maxlen != 0 and scanned >= maxlen) break;
                        const idx = if (forward) step else step - 1;
                        if (std.mem.eql(u8, l.items[idx], target)) {
                            matched += 1;
                            if (matched >= want) {
                                try results.append(srv.gpa, idx);
                                if (count) |cn| {
                                    if (cn != 0 and results.items.len >= cn) break;
                                } else break;
                            }
                        }
                        scanned += 1;
                        if (forward) step += 1 else step -= 1;
                    }
                    if (count != null) {
                        try out.arrayLen(results.items.len);
                        for (results.items) |idx| try out.int(@intCast(idx));
                    } else if (results.items.len > 0) {
                        try out.int(@intCast(results.items[0]));
                    } else try out.nil();
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .LMOVE, .RPOPLPUSH => {
            const src: []const u8 = args[1];
            var dst: []const u8 = args[2];
            var from_left = false;
            var to_left = true;
            if (id == .LMOVE) {
                if (args.len != 5) {
                    try c.syntaxErr(out);
                    return true;
                }
                dst = args[2];
                if (c.eqi(args[3], "LEFT")) {
                    from_left = true;
                } else if (c.eqi(args[3], "RIGHT")) {
                    from_left = false;
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
                if (c.eqi(args[4], "LEFT")) {
                    to_left = true;
                } else if (c.eqi(args[4], "RIGHT")) {
                    to_left = false;
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            const src_entry = db.getEntry(src, now) orelse {
                try out.nil();
                return true;
            };
            switch (src_entry.value) {
                .list => |*l| {
                    if (l.items.len == 0) {
                        try out.nil();
                        return true;
                    }
                },
                else => {
                    try c.wrongType(out);
                    return true;
                },
            }
            // Validate destination type before mutating the source.
            var dst_list: *std.ArrayList([]u8) = undefined;
            if (db.getEntry(dst, now)) |de| {
                switch (de.value) {
                    .list => |*dl| dst_list = dl,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                dst_list = try createList(db, dst);
            }
            const src_list = &db.entryPtr(src).?.value.list;
            const item = store.listPop(src_list, srv.gpa, from_left) orelse {
                try out.nil();
                return true;
            };
            errdefer srv.gpa.free(item);
            try out.bulk(item);
            try store.listPush(srv.gpa, dst_list, item, to_left);
            srv.gpa.free(item);
            if (!std.mem.eql(u8, src, dst)) {
                maybeDeleteEmptyList(db, src, src_list.items.len);
                db.bumpVersion(dst);
            } else {
                db.bumpVersion(src);
            }
            return true;
        },

        .LINSERT => {
            const key = args[1];
            const before = if (c.eqi(args[2], "BEFORE")) true else if (c.eqi(args[2], "AFTER")) false else {
                try c.syntaxErr(out);
                return true;
            };
            const pivot = args[3];
            const value = args[4];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .list => |*l| {
                    var idx: ?usize = null;
                    for (l.items, 0..) |item, i| {
                        if (std.mem.eql(u8, item, pivot)) {
                            idx = i;
                            break;
                        }
                    }
                    if (idx) |found| {
                        const copy = try srv.gpa.dupe(u8, value);
                        errdefer srv.gpa.free(copy);
                        try l.insert(srv.gpa, if (before) found else found + 1, copy);
                        db.bumpVersion(key);
                        try out.int(@intCast(l.items.len));
                    } else {
                        try out.int(-1);
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },
        else => return false,
    }
}
