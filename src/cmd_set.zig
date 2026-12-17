//! Set commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

fn createSet(db: *store.Database, key: []const u8) !*std.StringHashMap(void) {
    try db.putEntry(key, .{ .value = .{ .set = std.StringHashMap(void).init(db.alloc) } });
    return &db.entryPtr(key).?.value.set;
}

fn maybeDeleteEmptySet(db: *store.Database, key: []const u8, count: usize) void {
    if (count == 0) _ = db.remove(key);
    db.bumpVersion(key);
}

const SetOp = enum { inter, union_, diff };

/// Compute a set operation. Returns null when a WRONGTYPE error was written.
/// Member slices are borrowed from the database and stay valid until the store
/// is mutated. Caller frees the returned slice (not its elements).
fn computeSetOp(srv: *Server, db: *store.Database, keys: []const []const u8, now: i64, op: SetOp, out: *Out) !?[][]const u8 {
    // Validate types first and collect pointers.
    var sets: std.ArrayList(?*std.StringHashMap(void)) = .empty;
    defer sets.deinit(srv.gpa);
    for (keys) |key| {
        if (db.getEntry(key, now)) |e| {
            switch (e.value) {
                .set => |*s| try sets.append(srv.gpa, s),
                else => {
                    try c.wrongType(out);
                    return null;
                },
            }
        } else {
            try sets.append(srv.gpa, null);
        }
    }
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(srv.gpa);
    switch (op) {
        .union_ => {
            var seen = std.StringHashMap(void).init(srv.gpa);
            defer seen.deinit();
            for (sets.items) |maybe_set| {
                const s = maybe_set orelse continue;
                var it = s.iterator();
                while (it.next()) |e| {
                    const gop = try seen.getOrPut(e.key_ptr.*);
                    if (!gop.found_existing) {
                        gop.key_ptr.* = e.key_ptr.*;
                        try result.append(srv.gpa, e.key_ptr.*);
                    }
                }
            }
        },
        .inter => {
            if (sets.items.len == 0) return try result.toOwnedSlice(srv.gpa);
            const first = sets.items[0] orelse return try result.toOwnedSlice(srv.gpa);
            var i: usize = 1;
            while (i < sets.items.len) : (i += 1) {
                if (sets.items[i] == null) return try result.toOwnedSlice(srv.gpa);
            }
            var it = first.iterator();
            while (it.next()) |e| {
                var in_all = true;
                i = 1;
                while (i < sets.items.len) : (i += 1) {
                    if (!sets.items[i].?.contains(e.key_ptr.*)) {
                        in_all = false;
                        break;
                    }
                }
                if (in_all) try result.append(srv.gpa, e.key_ptr.*);
            }
        },
        .diff => {
            if (sets.items.len == 0) return try result.toOwnedSlice(srv.gpa);
            const first = sets.items[0] orelse return try result.toOwnedSlice(srv.gpa);
            var it = first.iterator();
            while (it.next()) |e| {
                var found_elsewhere = false;
                var i: usize = 1;
                while (i < sets.items.len) : (i += 1) {
                    if (sets.items[i]) |s| {
                        if (s.contains(e.key_ptr.*)) {
                            found_elsewhere = true;
                            break;
                        }
                    }
                }
                if (!found_elsewhere) try result.append(srv.gpa, e.key_ptr.*);
            }
        },
    }
    return try result.toOwnedSlice(srv.gpa);
}

const StoreMode = enum { none, inter, union_, diff };

fn handleSetOp(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);
    var mode: StoreMode = .none;
    var op: SetOp = .inter;
    var keys_start: usize = 1;
    var dest: ?[]const u8 = null;
    if (id == .SINTER or id == .SINTERSTORE) {
        op = .inter;
        if (id == .SINTERSTORE) {
            mode = .inter;
            dest = args[1];
            keys_start = 2;
        }
    } else if (id == .SUNION or id == .SUNIONSTORE) {
        op = .union_;
        if (id == .SUNIONSTORE) {
            mode = .union_;
            dest = args[1];
            keys_start = 2;
        }
    } else if (id == .SDIFF or id == .SDIFFSTORE) {
        op = .diff;
        if (id == .SDIFFSTORE) {
            mode = .diff;
            dest = args[1];
            keys_start = 2;
        }
    } else return false;

    const members = (try computeSetOp(srv, db, args[keys_start..], now, op, out)) orelse return true;
    defer srv.gpa.free(members);

    if (mode == .none) {
        try out.arrayLen(members.len);
        for (members) |m| try out.bulk(m);
        return true;
    }
    const dkey = dest.?;
    if (members.len == 0) {
        _ = db.remove(dkey);
        db.bumpVersion(dkey);
        try out.int(0);
        return true;
    }
    var new_set = std.StringHashMap(void).init(srv.gpa);
    errdefer {
        var it = new_set.iterator();
        while (it.next()) |e| srv.gpa.free(e.key_ptr.*);
        new_set.deinit();
    }
    for (members) |m| _ = try store.setAdd(srv.gpa, &new_set, m);
    try db.putEntry(dkey, .{ .value = .{ .set = new_set } });
    db.bumpVersion(dkey);
    try out.int(@intCast(members.len));
    return true;
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);

    switch (id) {
        .SINTER, .SUNION, .SDIFF, .SINTERSTORE, .SUNIONSTORE, .SDIFFSTORE => {
            return try handleSetOp(srv, cl, id, args, out);
        },

        .SADD => {
            const key = args[1];
            var set: *std.StringHashMap(void) = undefined;
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .set => |*s| set = s,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                set = try createSet(db, key);
            }
            var added: i64 = 0;
            for (args[2..]) |member| {
                if (try store.setAdd(srv.gpa, set, member)) added += 1;
            }
            db.bumpVersion(key);
            try out.int(added);
            return true;
        },

        .SREM => {
            const key = args[1];
            const e = db.getEntry(key, now) orelse {
                try out.int(0);
                return true;
            };
            switch (e.value) {
                .set => |*s| {
                    var removed: i64 = 0;
                    for (args[2..]) |member| {
                        if (s.fetchRemove(member)) |kv| {
                            srv.gpa.free(kv.key);
                            removed += 1;
                        }
                    }
                    if (removed > 0) maybeDeleteEmptySet(db, key, s.count());
                    try out.int(removed);
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .SMEMBERS => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .set => |*s| {
                        try out.arrayLen(s.count());
                        var it = s.iterator();
                        while (it.next()) |kv| try out.bulk(kv.key_ptr.*);
                    },
                    else => try c.wrongType(out),
                }
            } else try out.arrayLen(0);
            return true;
        },

        .SISMEMBER => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .set => |*s| try out.int(if (s.contains(args[2])) 1 else 0),
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .SMISMEMBER => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .set => |*s| {
                        try out.arrayLen(args.len - 2);
                        for (args[2..]) |m| try out.int(if (s.contains(m)) 1 else 0);
                    },
                    else => try c.wrongType(out),
                }
            } else {
                try out.arrayLen(args.len - 2);
                var i: usize = 2;
                while (i < args.len) : (i += 1) try out.int(0);
            }
            return true;
        },

        .SCARD => {
            if (db.getEntry(args[1], now)) |e| {
                switch (e.value) {
                    .set => |*s| try out.int(@intCast(s.count())),
                    else => try c.wrongType(out),
                }
            } else try out.int(0);
            return true;
        },

        .SPOP => {
            if (args.len > 3) {
                try out.err("ERR wrong number of arguments for 'spop' command");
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
                if (count != null) try out.arrayLen(0) else try out.nil();
                return true;
            };
            switch (e.value) {
                .set => |*s| {
                    if (count) |cn| {
                        if (cn == 0 or s.count() == 0) {
                            try out.arrayLen(0);
                            return true;
                        }
                        const take = @min(cn, s.count());
                        var borrowed: std.ArrayList([]const u8) = .empty;
                        defer borrowed.deinit(srv.gpa);
                        var it = s.iterator();
                        while (it.next()) |kv| try borrowed.append(srv.gpa, kv.key_ptr.*);
                        c.shuffle(srv, []const u8, borrowed.items);
                        var chosen: std.ArrayList([]u8) = .empty;
                        defer {
                            for (chosen.items) |m| srv.gpa.free(m);
                            chosen.deinit(srv.gpa);
                        }
                        for (borrowed.items[0..take]) |m| try chosen.append(srv.gpa, try srv.gpa.dupe(u8, m));
                        for (chosen.items) |m| {
                            if (s.fetchRemove(m)) |kv| srv.gpa.free(kv.key);
                        }
                        if (s.count() == 0) _ = db.remove(key);
                        db.bumpVersion(key);
                        try out.arrayLen(chosen.items.len);
                        for (chosen.items) |m| try out.bulk(m);
                        var log_args: std.ArrayList([]const u8) = .empty;
                        defer log_args.deinit(srv.gpa);
                        try log_args.append(srv.gpa, "SREM");
                        try log_args.append(srv.gpa, key);
                        for (chosen.items) |m| try log_args.append(srv.gpa, m);
                        srv.aofLog(cl.db, log_args.items);
                    } else {
                        if (s.count() == 0) {
                            try out.nil();
                            return true;
                        }
                        const idx = c.randomBelow(srv, s.count());
                        var it = s.iterator();
                        var i: usize = 0;
                        var pick: []const u8 = "";
                        while (it.next()) |kv| {
                            if (i == idx) {
                                pick = kv.key_ptr.*;
                                break;
                            }
                            i += 1;
                        }
                        const kv = s.fetchRemove(pick).?;
                        defer srv.gpa.free(kv.key);
                        try out.bulk(kv.key);
                        if (s.count() == 0) _ = db.remove(key);
                        db.bumpVersion(key);
                        srv.aofLog(cl.db, &.{ "SREM", key, kv.key });
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .SRANDMEMBER => {
            if (args.len > 3) {
                try out.err("ERR wrong number of arguments for 'srandmember' command");
                return true;
            }
            var count: ?i64 = null;
            if (args.len == 3) {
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
                .set => |*s| {
                    var borrowed: std.ArrayList([]const u8) = .empty;
                    defer borrowed.deinit(srv.gpa);
                    var it = s.iterator();
                    while (it.next()) |kv| try borrowed.append(srv.gpa, kv.key_ptr.*);
                    if (borrowed.items.len == 0) {
                        if (count != null) try out.arrayLen(0) else try out.nil();
                        return true;
                    }
                    if (count) |n| {
                        if (n >= 0) {
                            c.shuffle(srv, []const u8, borrowed.items);
                            const take = @min(@as(usize, @intCast(n)), borrowed.items.len);
                            try out.arrayLen(take);
                            for (borrowed.items[0..take]) |m| try out.bulk(m);
                        } else {
                            const take: usize = @intCast(-n);
                            try out.arrayLen(take);
                            var i: usize = 0;
                            while (i < take) : (i += 1) {
                                try out.bulk(borrowed.items[c.randomBelow(srv, borrowed.items.len)]);
                            }
                        }
                    } else {
                        try out.bulk(borrowed.items[c.randomBelow(srv, borrowed.items.len)]);
                    }
                },
                else => try c.wrongType(out),
            }
            return true;
        },

        .SMOVE => {
            const src = args[1];
            const dst = args[2];
            const member = args[3];
            const src_entry = db.getEntry(src, now) orelse {
                try out.int(0);
                return true;
            };
            switch (src_entry.value) {
                .set => |*ss| {
                    if (!ss.contains(member)) {
                        try out.int(0);
                        return true;
                    }
                },
                else => {
                    try c.wrongType(out);
                    return true;
                },
            }
            if (std.mem.eql(u8, src, dst)) {
                try out.int(1);
                return true;
            }
            var dst_set: *std.StringHashMap(void) = undefined;
            if (db.getEntry(dst, now)) |de| {
                switch (de.value) {
                    .set => |*ds| dst_set = ds,
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            } else {
                dst_set = try createSet(db, dst);
            }
            const ss = &db.entryPtr(src).?.value.set;
            if (ss.fetchRemove(member)) |kv| srv.gpa.free(kv.key);
            _ = try store.setAdd(srv.gpa, dst_set, member);
            maybeDeleteEmptySet(db, src, ss.count());
            db.bumpVersion(dst);
            try out.int(1);
            return true;
        },

        .SINTERCARD => {
            const numkeys = util.parseInt(args[1]) catch {
                try c.integerErr(out);
                return true;
            };
            if (numkeys <= 0 or @as(usize, @intCast(numkeys)) + 2 > args.len) {
                try out.err("ERR numkeys should be greater than 0");
                return true;
            }
            const nk: usize = @intCast(numkeys);
            var limit: usize = 0;
            var i: usize = 2 + nk;
            while (i < args.len) : (i += 1) {
                if (c.eqi(args[i], "LIMIT") and i + 1 < args.len) {
                    i += 1;
                    const n = util.parseInt(args[i]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    if (n < 0) {
                        try out.err("ERR LIMIT can't be negative");
                        return true;
                    }
                    limit = @intCast(n);
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            const members = (try computeSetOp(srv, db, args[2 .. 2 + nk], now, .inter, out)) orelse return true;
            defer srv.gpa.free(members);
            var n = members.len;
            if (limit > 0 and n > limit) n = limit;
            try out.int(@intCast(n));
            return true;
        },

        .SSCAN => {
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
                .set => |*s| {
                    var members: std.ArrayList([]const u8) = .empty;
                    defer members.deinit(srv.gpa);
                    var it = s.iterator();
                    while (it.next()) |kv| {
                        if (pattern.len != 1 or pattern[0] != '*') {
                            if (!util.globMatch(pattern, kv.key_ptr.*)) continue;
                        }
                        try members.append(srv.gpa, kv.key_ptr.*);
                    }
                    std.mem.sort([]const u8, members.items, {}, struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lt);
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
                    try out.arrayLen(end - start);
                    for (members.items[start..end]) |m| try out.bulk(m);
                },
                else => try c.wrongType(out),
            }
            return true;
        },
        else => return false,
    }
}
