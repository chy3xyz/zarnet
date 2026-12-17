//! Generic key-space commands: expiration, scanning, rename/copy/move, flush.

const std = @import("std");
const c = @import("cmd_common.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn collectKeys(srv: *Server, db: *store.Database, now: i64, pattern: []const u8, type_filter: ?[]const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(srv.gpa);
    for (db.shards) |*shard| {
        var it = shard.entries.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.isExpired(now)) continue;
            if (pattern.len != 1 or pattern[0] != '*') {
                if (!util.globMatch(pattern, e.key_ptr.*)) continue;
            }
            if (type_filter) |tf| {
                if (!c.eqi(e.value_ptr.value.typeName(), tf)) continue;
            }
            try list.append(srv.gpa, e.key_ptr.*);
        }
    }
    const owned = try list.toOwnedSlice(srv.gpa);
    std.mem.sort([]const u8, owned, {}, lessStr);
    return owned;
}

fn expireGeneric(srv: *Server, cl: *Client, cmd: []const u8, args: []const []const u8, out: *Out) !void {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);
    const key = args[1];
    const raw = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    var abs: i64 = 0;
    if (c.eqi(cmd, "EXPIRE") or c.eqi(cmd, "PEXPIRE")) {
        const as_sec = c.eqi(cmd, "EXPIRE");
        const delta = if (as_sec) std.math.mul(i64, raw, 1000) catch {
            try out.errFmt("ERR invalid expire time in '{s}' command", .{lowerCmd(cmd)});
            return;
        } else raw;
        abs = std.math.add(i64, now, delta) catch {
            try out.errFmt("ERR invalid expire time in '{s}' command", .{lowerCmd(cmd)});
            return;
        };
    } else {
        const as_sec = c.eqi(cmd, "EXPIREAT");
        abs = if (as_sec) std.math.mul(i64, raw, 1000) catch {
            try out.errFmt("ERR invalid expire time in '{s}' command", .{lowerCmd(cmd)});
            return;
        } else raw;
    }

    var nx = false;
    var xx = false;
    var gt = false;
    var lt = false;
    if (args.len >= 4) {
        var oi: usize = 3;
        while (oi < args.len) : (oi += 1) {
            const opt = args[oi];
            if (c.eqi(opt, "NX")) nx = true else if (c.eqi(opt, "XX")) xx = true else if (c.eqi(opt, "GT")) gt = true else if (c.eqi(opt, "LT")) lt = true else {
                try out.errFmt("ERR Unsupported option {s}", .{opt});
                return;
            }
        }
        if ((nx and (xx or gt or lt)) or (gt and lt)) {
            try out.err("ERR NX and XX, GT or LT options at the same time are not compatible");
            return;
        }
    }

    const e = db.getEntry(key, now) orelse {
        try out.int(0);
        return;
    };
    const current = e.expire_at;
    if (nx and current != null) {
        try out.int(0);
        return;
    }
    if (xx and current == null) {
        try out.int(0);
        return;
    }
    if (gt) {
        // No expiry means +infinity; nothing is greater.
        if (current == null or abs <= current.?) {
            try out.int(0);
            return;
        }
    }
    if (lt) {
        if (current) |cur| {
            if (abs >= cur) {
                try out.int(0);
                return;
            }
        }
    }

    if (abs <= now) {
        _ = db.remove(key);
        db.bumpVersion(key);
    } else {
        e.expire_at = abs;
        db.bumpVersion(key);
    }
    var tbuf: [24]u8 = undefined;
    const ts = std.fmt.bufPrint(&tbuf, "{d}", .{abs}) catch return;
    srv.aofLog(cl.db, &.{ "PEXPIREAT", key, ts });
    try out.int(1);
}

fn lowerCmd(cmd: []const u8) []const u8 {
    // cmd arrives uppercase; map to lowercase names for error messages.
    if (c.eqi(cmd, "EXPIRE")) return "expire";
    if (c.eqi(cmd, "PEXPIRE")) return "pexpire";
    if (c.eqi(cmd, "EXPIREAT")) return "expireat";
    if (c.eqi(cmd, "PEXPIREAT")) return "pexpireat";
    return cmd;
}

pub fn dispatch(srv: *Server, cl: *Client, cmd: []const u8, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);

    if (c.eqi(cmd, "DEL") or c.eqi(cmd, "UNLINK")) {
        var removed: i64 = 0;
        for (args[1..]) |key| {
            if (db.remove(key)) {
                removed += 1;
                db.bumpVersion(key);
            }
        }
        try out.int(removed);
        return true;
    }

    if (c.eqi(cmd, "EXISTS")) {
        var sess = c.openSession(srv, cl, now);
        var count: i64 = 0;
        for (args[1..]) |key| {
            if (c.GarnetApi.exists(&sess, key)) count += 1;
        }
        try out.int(count);
        return true;
    }

    if (c.eqi(cmd, "TOUCH")) {
        var count: i64 = 0;
        for (args[1..]) |key| {
            if (db.getEntry(key, now) != null) count += 1;
        }
        try out.int(count);
        return true;
    }

    if (c.eqi(cmd, "TYPE")) {
        var sess = c.openSession(srv, cl, now);
        try out.simple(c.GarnetApi.valueType(&sess, args[1]).name());
        return true;
    }

    if (c.eqi(cmd, "KEYS")) {
        const keys = try collectKeys(srv, db, now, args[1], null);
        defer srv.gpa.free(keys);
        try out.arrayLen(keys.len);
        for (keys) |k| try out.bulk(k);
        return true;
    }

    if (c.eqi(cmd, "SCAN")) {
        const cursor = util.parseUint(args[1]) catch {
            try out.err("ERR invalid cursor");
            return true;
        };
        var pattern: []const u8 = "*";
        var type_filter: ?[]const u8 = null;
        var count: usize = 10;
        var i: usize = 2;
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
            } else if (c.eqi(args[i], "TYPE") and i + 1 < args.len) {
                i += 1;
                type_filter = args[i];
            } else {
                try c.syntaxErr(out);
                return true;
            }
        }
        const keys = try collectKeys(srv, db, now, pattern, type_filter);
        defer srv.gpa.free(keys);
        const start: usize = @intCast(cursor);
        if (start >= keys.len) {
            try out.arrayLen(2);
            try out.bulk("0");
            try out.arrayLen(0);
            return true;
        }
        const end = @min(keys.len, start + count);
        const next: u64 = if (end >= keys.len) 0 else @intCast(end);
        var cbuf: [24]u8 = undefined;
        const cs = std.fmt.bufPrint(&cbuf, "{d}", .{next}) catch unreachable;
        try out.arrayLen(2);
        try out.bulk(cs);
        try out.arrayLen(end - start);
        for (keys[start..end]) |k| try out.bulk(k);
        return true;
    }

    if (c.eqi(cmd, "RANDOMKEY")) {
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(srv.gpa);
        for (db.shards) |*shard| {
            var it = shard.entries.iterator();
            while (it.next()) |e| {
                if (!e.value_ptr.isExpired(now)) try list.append(srv.gpa, e.key_ptr.*);
            }
        }
        if (list.items.len == 0) {
            try out.nil();
        } else {
            const idx = c.randomBelow(srv, list.items.len);
            try out.bulk(list.items[idx]);
        }
        return true;
    }

    if (c.eqi(cmd, "RENAME") or c.eqi(cmd, "RENAMENX")) {
        const src = args[1];
        const dst = args[2];
        const nx = c.eqi(cmd, "RENAMENX");
        if (db.getEntry(src, now) == null) {
            try out.err("ERR no such key");
            return true;
        }
        if (std.mem.eql(u8, src, dst)) {
            if (nx) try out.int(0) else try out.ok();
            return true;
        }
        if (db.getEntry(dst, now) != null and nx) {
            try out.int(0);
            return true;
        }
        {
            var moved = db.takeEntry(src).?;
            errdefer moved.deinit(srv.gpa);
            try db.putEntry(dst, moved);
        }
        db.bumpVersion(src);
        db.bumpVersion(dst);
        if (nx) try out.int(1) else try out.ok();
        return true;
    }

    if (c.eqi(cmd, "COPY")) {
        const src = args[1];
        const dst = args[2];
        var dest_db_idx: usize = cl.db;
        var replace = false;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            if (c.eqi(args[i], "DB") and i + 1 < args.len) {
                i += 1;
                const n = util.parseInt(args[i]) catch {
                    try c.integerErr(out);
                    return true;
                };
                if (n < 0 or n >= @as(i64, @intCast(srv.store.dbCount()))) {
                    try out.err("ERR DB index is out of range");
                    return true;
                }
                dest_db_idx = @intCast(n);
            } else if (c.eqi(args[i], "REPLACE")) {
                replace = true;
            } else {
                try c.syntaxErr(out);
                return true;
            }
        }
        if (dest_db_idx == cl.db and std.mem.eql(u8, src, dst)) {
            try out.err("ERR source and destination objects are the same");
            return true;
        }
        const src_entry = db.getEntry(src, now) orelse {
            try out.int(0);
            return true;
        };
        const dest_db = srv.store.db(@intCast(dest_db_idx));
        if (!replace and dest_db.getEntry(dst, now) != null) {
            try out.int(0);
            return true;
        }
        var cloned = try src_entry.value.clone(srv.gpa);
        errdefer cloned.deinit(srv.gpa);
        try dest_db.putEntry(dst, .{ .value = cloned, .expire_at = src_entry.expire_at });
        dest_db.bumpVersion(dst);
        try out.int(1);
        return true;
    }

    if (c.eqi(cmd, "MOVE")) {
        const key = args[1];
        const n = util.parseInt(args[2]) catch {
            try c.integerErr(out);
            return true;
        };
        if (n < 0 or n >= @as(i64, @intCast(srv.store.dbCount()))) {
            try out.err("ERR DB index is out of range");
            return true;
        }
        if (n == @as(i64, cl.db)) {
            try out.err("ERR source and destination objects are the same");
            return true;
        }
        const dest_db = srv.store.db(@intCast(n));
        const src_entry = db.getEntry(key, now) orelse {
            try out.int(0);
            return true;
        };
        _ = src_entry;
        if (dest_db.getEntry(key, now) != null) {
            try out.int(0);
            return true;
        }
        {
            var moved = db.takeEntry(key).?;
            errdefer moved.deinit(srv.gpa);
            try dest_db.putEntry(key, moved);
        }
        db.bumpVersion(key);
        dest_db.bumpVersion(key);
        try out.int(1);
        return true;
    }

    if (c.eqi(cmd, "EXPIRE") or c.eqi(cmd, "PEXPIRE") or c.eqi(cmd, "EXPIREAT") or c.eqi(cmd, "PEXPIREAT")) {
        try expireGeneric(srv, cl, cmd, args, out);
        return true;
    }

    if (c.eqi(cmd, "TTL") or c.eqi(cmd, "PTTL")) {
        const e = db.getEntry(args[1], now) orelse {
            try out.int(-2);
            return true;
        };
        const exp = e.expire_at orelse {
            try out.int(-1);
            return true;
        };
        const remaining = exp - now;
        if (c.eqi(cmd, "PTTL")) {
            try out.int(remaining);
        } else {
            try out.int(@divTrunc(remaining + 500, 1000));
        }
        return true;
    }

    if (c.eqi(cmd, "EXPIRETIME") or c.eqi(cmd, "PEXPIRETIME")) {
        const e = db.getEntry(args[1], now) orelse {
            try out.int(-2);
            return true;
        };
        const exp = e.expire_at orelse {
            try out.int(-1);
            return true;
        };
        if (c.eqi(cmd, "PEXPIRETIME")) {
            try out.int(exp);
        } else {
            try out.int(@divTrunc(exp, 1000));
        }
        return true;
    }

    if (c.eqi(cmd, "PERSIST")) {
        if (db.getEntry(args[1], now)) |e| {
            if (e.expire_at != null) {
                e.expire_at = null;
                db.bumpVersion(args[1]);
                try out.int(1);
            } else try out.int(0);
        } else try out.int(0);
        return true;
    }

    if (c.eqi(cmd, "DBSIZE")) {
        try out.int(@intCast(db.liveCount(now)));
        return true;
    }

    if (c.eqi(cmd, "FLUSHDB")) {
        if (args.len > 1 and !c.eqi(args[1], "ASYNC") and !c.eqi(args[1], "SYNC")) {
            try c.syntaxErr(out);
            return true;
        }
        _ = db.clear();
        try out.ok();
        return true;
    }

    if (c.eqi(cmd, "FLUSHALL")) {
        if (args.len > 1 and !c.eqi(args[1], "ASYNC") and !c.eqi(args[1], "SYNC")) {
            try c.syntaxErr(out);
            return true;
        }
        _ = srv.store.flushAll();
        try out.ok();
        return true;
    }

    if (c.eqi(cmd, "SELECT")) {
        const n = util.parseInt(args[1]) catch {
            try out.err("ERR value is not an integer or out of range");
            return true;
        };
        if (n < 0 or n >= @as(i64, @intCast(srv.store.dbCount()))) {
            try out.err("ERR DB index is out of range");
            return true;
        }
        cl.meta_mu.lockUncancelable(srv.io);
        cl.db = @intCast(n);
        cl.meta_mu.unlock(srv.io);
        try out.ok();
        return true;
    }

    return false;
}
