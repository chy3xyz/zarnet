//! String commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const store = @import("store.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const Allocator = c.Allocator;

fn storeString(srv: *Server, db: *store.Database, key: []const u8, value: []const u8, expire_at: ?i64) !void {
    const copy = try srv.gpa.dupe(u8, value);
    errdefer srv.gpa.free(copy);
    try db.putEntry(key, .{ .value = .{ .string = copy }, .expire_at = expire_at });
    db.bumpVersion(key);
}

fn replaceString(srv: *Server, db: *store.Database, key: []const u8, entry: *store.Entry, new_value: []const u8) !void {
    const copy = try srv.gpa.dupe(u8, new_value);
    srv.gpa.free(entry.value.string);
    entry.value.string = copy;
    db.bumpVersion(key);
}

fn logSet(srv: *Server, cl: *Client, key: []const u8, value: []const u8, expire_at: ?i64, orig_args: []const []const u8) void {
    if (expire_at) |t| {
        srv.aofLog(cl.db, &.{ "SET", key, value });
        var buf: [24]u8 = undefined;
        const ts = std.fmt.bufPrint(&buf, "{d}", .{t}) catch return;
        srv.aofLog(cl.db, &.{ "PEXPIREAT", key, ts });
    } else {
        srv.aofLog(cl.db, orig_args);
    }
}

pub fn dispatch(srv: *Server, cl: *Client, cmd: []const u8, args: []const []const u8, out: *Out) !bool {
    const db = c.dbOf(srv, cl);
    const now = c.nowMs(srv);

    if (c.eqi(cmd, "GET")) {
        if (db.getEntry(args[1], now)) |e| {
            switch (e.value) {
                .string => |s| try out.bulk(s),
                else => try c.wrongType(out),
            }
        } else try out.nil();
        return true;
    }

    if (c.eqi(cmd, "SET")) {
        const key = args[1];
        const value = args[2];
        var nx = false;
        var xx = false;
        var get = false;
        var keepttl = false;
        var expire_at: ?i64 = null;
        var i: usize = 3;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (c.eqi(opt, "NX")) {
                nx = true;
            } else if (c.eqi(opt, "XX")) {
                xx = true;
            } else if (c.eqi(opt, "GET")) {
                get = true;
            } else if (c.eqi(opt, "KEEPTTL")) {
                keepttl = true;
            } else if (c.eqi(opt, "EX") or c.eqi(opt, "PX") or c.eqi(opt, "EXAT") or c.eqi(opt, "PXAT")) {
                if (i + 1 >= args.len) {
                    try c.syntaxErr(out);
                    return true;
                }
                i += 1;
                const as_sec = c.eqi(opt, "EX") or c.eqi(opt, "EXAT");
                const is_rel = c.eqi(opt, "EX") or c.eqi(opt, "PX");
                if (expire_at != null) {
                    try c.syntaxErr(out);
                    return true;
                }
                if (is_rel) {
                    expire_at = c.parseTtlMs(args[i], as_sec, now) catch |err| switch (err) {
                        error.InvalidTtl => {
                            try out.err("ERR invalid expire time in 'set' command");
                            return true;
                        },
                        error.InvalidInteger => {
                            try c.integerErr(out);
                            return true;
                        },
                        error.Overflow => {
                            try out.err("ERR invalid expire time in 'set' command");
                            return true;
                        },
                    };
                } else {
                    expire_at = c.parseAbsMs(args[i], as_sec) catch |err| switch (err) {
                        error.InvalidInteger => {
                            try c.integerErr(out);
                            return true;
                        },
                        error.Overflow => {
                            try out.err("ERR invalid expire time in 'set' command");
                            return true;
                        },
                    };
                }
            } else {
                try c.syntaxErr(out);
                return true;
            }
        }
        if (nx and xx) {
            try c.syntaxErr(out);
            return true;
        }
        const existing = db.getEntry(key, now);
        var old_copy: ?[]u8 = null;
        defer if (old_copy) |o| srv.gpa.free(o);
        if (get) {
            if (existing) |e| {
                switch (e.value) {
                    .string => |s| old_copy = try srv.gpa.dupe(u8, s),
                    else => {
                        try c.wrongType(out);
                        return true;
                    },
                }
            }
        }
        const exists = existing != null;
        if ((nx and exists) or (xx and !exists)) {
            if (get and old_copy != null) {
                try out.bulk(old_copy.?);
            } else try out.nil();
            return true;
        }
        var final_expire = expire_at;
        if (final_expire == null and keepttl and existing != null) {
            final_expire = existing.?.expire_at;
        }
        try storeString(srv, db, key, value, final_expire);
        logSet(srv, cl, key, value, expire_at, args);
        if (get) {
            if (old_copy) |o| try out.bulk(o) else try out.nil();
        } else try out.ok();
        return true;
    }

    if (c.eqi(cmd, "SETNX")) {
        if (db.getEntry(args[1], now) != null) {
            try out.int(0);
            return true;
        }
        try storeString(srv, db, args[1], args[2], null);
        try out.int(1);
        return true;
    }

    if (c.eqi(cmd, "SETEX") or c.eqi(cmd, "PSETEX")) {
        const as_sec = c.eqi(cmd, "SETEX");
        const expire_at = c.parseTtlMs(args[2], as_sec, now) catch |err| switch (err) {
            error.InvalidTtl, error.Overflow => {
                try out.errFmt("ERR invalid expire time in '{s}' command", .{if (as_sec) "setex" else "psetex"});
                return true;
            },
            error.InvalidInteger => {
                try c.integerErr(out);
                return true;
            },
        };
        try storeString(srv, db, args[1], args[3], expire_at);
        logSet(srv, cl, args[1], args[3], expire_at, args);
        try out.ok();
        return true;
    }

    if (c.eqi(cmd, "GETSET")) {
        var old_copy: ?[]u8 = null;
        defer if (old_copy) |o| srv.gpa.free(o);
        if (db.getEntry(args[1], now)) |e| {
            switch (e.value) {
                .string => |s| old_copy = try srv.gpa.dupe(u8, s),
                else => {
                    try c.wrongType(out);
                    return true;
                },
            }
        }
        try storeString(srv, db, args[1], args[2], null);
        if (old_copy) |o| try out.bulk(o) else try out.nil();
        return true;
    }

    if (c.eqi(cmd, "GETDEL")) {
        if (db.getEntry(args[1], now)) |e| {
            switch (e.value) {
                .string => |s| {
                    const copy = try srv.gpa.dupe(u8, s);
                    defer srv.gpa.free(copy);
                    _ = db.remove(args[1]);
                    db.bumpVersion(args[1]);
                    try out.bulk(copy);
                },
                else => try c.wrongType(out),
            }
        } else try out.nil();
        return true;
    }

    if (c.eqi(cmd, "GETEX")) {
        const key = args[1];
        var mode: enum { none, expire_at, persist } = .none;
        var exp_at: i64 = 0;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (c.eqi(opt, "PERSIST")) {
                if (mode != .none) {
                    try c.syntaxErr(out);
                    return true;
                }
                mode = .persist;
            } else if (c.eqi(opt, "EX") or c.eqi(opt, "PX") or c.eqi(opt, "EXAT") or c.eqi(opt, "PXAT")) {
                if (mode != .none or i + 1 >= args.len) {
                    try c.syntaxErr(out);
                    return true;
                }
                i += 1;
                const as_sec = c.eqi(opt, "EX") or c.eqi(opt, "EXAT");
                const is_rel = c.eqi(opt, "EX") or c.eqi(opt, "PX");
                if (is_rel) {
                    exp_at = c.parseTtlMs(args[i], as_sec, now) catch |err| switch (err) {
                        error.InvalidTtl, error.Overflow => {
                            try out.err("ERR invalid expire time in 'getex' command");
                            return true;
                        },
                        error.InvalidInteger => {
                            try c.integerErr(out);
                            return true;
                        },
                    };
                } else {
                    exp_at = c.parseAbsMs(args[i], as_sec) catch |err| switch (err) {
                        error.InvalidInteger => {
                            try c.integerErr(out);
                            return true;
                        },
                        error.Overflow => {
                            try out.err("ERR invalid expire time in 'getex' command");
                            return true;
                        },
                    };
                }
                mode = .expire_at;
            } else {
                try c.syntaxErr(out);
                return true;
            }
        }
        const e = db.getEntry(key, now) orelse {
            try out.nil();
            return true;
        };
        switch (e.value) {
            .string => |s| {
                const copy = try srv.gpa.dupe(u8, s);
                defer srv.gpa.free(copy);
                try out.bulk(copy);
            },
            else => {
                try c.wrongType(out);
                return true;
            },
        }
        switch (mode) {
            .none => {},
            .persist => {
                if (e.expire_at != null) {
                    e.expire_at = null;
                    db.bumpVersion(key);
                    srv.aofLog(cl.db, &.{ "PERSIST", key });
                }
            },
            .expire_at => {
                if (exp_at <= now) {
                    _ = db.remove(key);
                    db.bumpVersion(key);
                } else {
                    e.expire_at = exp_at;
                    db.bumpVersion(key);
                }
                var buf: [24]u8 = undefined;
                const ts = std.fmt.bufPrint(&buf, "{d}", .{exp_at}) catch return true;
                srv.aofLog(cl.db, &.{ "PEXPIREAT", key, ts });
            },
        }
        return true;
    }

    if (c.eqi(cmd, "MGET")) {
        try out.arrayLen(args.len - 1);
        for (args[1..]) |key| {
            if (db.getEntry(key, now)) |e| {
                switch (e.value) {
                    .string => |s| try out.bulk(s),
                    else => try out.nil(),
                }
            } else try out.nil();
        }
        return true;
    }

    if (c.eqi(cmd, "MSET") or c.eqi(cmd, "MSETNX")) {
        if ((args.len - 1) % 2 != 0) {
            try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (c.eqi(cmd, "MSET")) "mset" else "msetnx"});
            return true;
        }
        const nx = c.eqi(cmd, "MSETNX");
        if (nx) {
            var i: usize = 1;
            while (i < args.len) : (i += 2) {
                if (db.getEntry(args[i], now) != null) {
                    try out.int(0);
                    return true;
                }
            }
        }
        var i: usize = 1;
        while (i < args.len) : (i += 2) {
            try storeString(srv, db, args[i], args[i + 1], null);
        }
        if (nx) try out.int(1) else try out.ok();
        return true;
    }

    if (c.eqi(cmd, "APPEND")) {
        const key = args[1];
        const value = args[2];
        if (db.getEntry(key, now)) |e| {
            switch (e.value) {
                .string => |*s| {
                    const new_len = s.len + value.len;
                    const buf = try srv.gpa.alloc(u8, new_len);
                    @memcpy(buf[0..s.len], s.*);
                    @memcpy(buf[s.len..], value);
                    srv.gpa.free(s.*);
                    s.* = buf;
                    db.bumpVersion(key);
                    try out.int(@intCast(new_len));
                },
                else => try c.wrongType(out),
            }
        } else {
            try storeString(srv, db, key, value, null);
            try out.int(@intCast(value.len));
        }
        return true;
    }

    if (c.eqi(cmd, "STRLEN")) {
        if (db.getEntry(args[1], now)) |e| {
            switch (e.value) {
                .string => |s| try out.int(@intCast(s.len)),
                else => try c.wrongType(out),
            }
        } else try out.int(0);
        return true;
    }

    if (c.eqi(cmd, "GETRANGE") or c.eqi(cmd, "SUBSTR")) {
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
                .string => |s| {
                    const r = util.normalizeRange(start, stop, s.len);
                    if (r.empty) try out.bulk("") else try out.bulk(s[r.start .. r.stop + 1]);
                },
                else => try c.wrongType(out),
            }
        } else try out.bulk("");
        return true;
    }

    if (c.eqi(cmd, "SETRANGE")) {
        const key = args[1];
        const offset_u = util.parseUint(args[2]) catch {
            try c.integerErr(out);
            return true;
        };
        const value = args[3];
        if (offset_u > resp_max) {
            try out.err("ERR offset is out of range");
            return true;
        }
        const offset: usize = @intCast(offset_u);
        const needed = std.math.add(usize, offset, value.len) catch {
            try out.err("ERR string exceeds maximum allowed size (proto-max-bulk-len)");
            return true;
        };
        if (needed > resp_max) {
            try out.err("ERR string exceeds maximum allowed size (proto-max-bulk-len)");
            return true;
        }
        const existing = db.getEntry(key, now);
        if (existing) |e| {
            switch (e.value) {
                .string => |*s| {
                    if (value.len == 0) {
                        try out.int(@intCast(s.len));
                        return true;
                    }
                    if (offset + value.len <= s.len) {
                        @memcpy(s.*[offset .. offset + value.len], value);
                        db.bumpVersion(key);
                        try out.int(@intCast(s.len));
                        return true;
                    }
                    const new_len = @max(s.len, needed);
                    const buf = try srv.gpa.alloc(u8, new_len);
                    @memset(buf, 0);
                    @memcpy(buf[0..s.len], s.*);
                    @memcpy(buf[offset .. offset + value.len], value);
                    srv.gpa.free(s.*);
                    s.* = buf;
                    db.bumpVersion(key);
                    try out.int(@intCast(new_len));
                },
                else => try c.wrongType(out),
            }
        } else {
            if (value.len == 0) {
                try out.int(0);
                return true;
            }
            const buf = try srv.gpa.alloc(u8, needed);
            @memset(buf, 0);
            @memcpy(buf[offset .. offset + value.len], value);
            errdefer srv.gpa.free(buf);
            try db.putEntry(key, .{ .value = .{ .string = buf } });
            db.bumpVersion(key);
            try out.int(@intCast(needed));
        }
        return true;
    }

    if (c.eqi(cmd, "INCR") or c.eqi(cmd, "DECR") or c.eqi(cmd, "INCRBY") or c.eqi(cmd, "DECRBY")) {
        var delta: i64 = 1;
        if (c.eqi(cmd, "DECR")) {
            delta = -1;
        } else if (c.eqi(cmd, "INCRBY") or c.eqi(cmd, "DECRBY")) {
            delta = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            if (c.eqi(cmd, "DECRBY")) {
                delta = std.math.negate(delta) catch {
                    try out.err("ERR increment or decrement would overflow");
                    return true;
                };
            }
        }
        const key = args[1];
        var cur: i64 = 0;
        if (db.getEntry(key, now)) |e| {
            switch (e.value) {
                .string => |s| {
                    cur = util.parseInt(s) catch {
                        try c.integerErr(out);
                        return true;
                    };
                },
                else => {
                    try c.wrongType(out);
                    return true;
                },
            }
        }
        const next = std.math.add(i64, cur, delta) catch {
            try out.err("ERR increment or decrement would overflow");
            return true;
        };
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{next}) catch unreachable;
        if (db.getEntry(key, now)) |e| {
            try replaceString(srv, db, key, e, s);
        } else {
            try storeString(srv, db, key, s, null);
        }
        try out.int(next);
        return true;
    }

    if (c.eqi(cmd, "INCRBYFLOAT")) {
        const inc = util.parseFloat(args[2]) catch {
            try c.floatErr(out);
            return true;
        };
        if (!c.isFinite(inc)) {
            try out.err("ERR increment would produce NaN or Infinity");
            return true;
        }
        const key = args[1];
        var cur: f64 = 0;
        if (db.getEntry(key, now)) |e| {
            switch (e.value) {
                .string => |s| {
                    cur = util.parseFloat(s) catch {
                        try c.floatErr(out);
                        return true;
                    };
                },
                else => {
                    try c.wrongType(out);
                    return true;
                },
            }
        }
        const next = cur + inc;
        if (!c.isFinite(next)) {
            try out.err("ERR increment would produce NaN or Infinity");
            return true;
        }
        var buf: [64]u8 = undefined;
        const s = util.formatFloat(&buf, next);
        if (db.getEntry(key, now)) |e| {
            try replaceString(srv, db, key, e, s);
        } else {
            try storeString(srv, db, key, s, null);
        }
        try out.bulk(s);
        return true;
    }

    if (c.eqi(cmd, "SETBIT")) {
        const key = args[1];
        const off_u = util.parseUint(args[2]) catch {
            try out.err("ERR bit offset is not an integer or out of range");
            return true;
        };
        const bitval = util.parseInt(args[3]) catch {
            try out.err("ERR bit is not an integer or out of range");
            return true;
        };
        if (bitval != 0 and bitval != 1) {
            try out.err("ERR bit is not an integer or out of range");
            return true;
        }
        if (off_u > 4 * 1024 * 1024 * 1024) {
            try out.err("ERR bit offset is not an integer or out of range");
            return true;
        }
        const offset: usize = @intCast(off_u);
        const byte_idx = offset / 8;
        const shift: u3 = @intCast(7 - (offset % 8));
        var old_bit: i64 = 0;
        if (db.getEntry(key, now)) |e| {
            switch (e.value) {
                .string => |*s| {
                    if (byte_idx < s.len) {
                        old_bit = if ((s.*[byte_idx] >> shift) & 1 != 0) 1 else 0;
                        if (bitval == 1) s.*[byte_idx] |= (@as(u8, 1) << shift) else s.*[byte_idx] &= ~(@as(u8, 1) << shift);
                    } else {
                        const new_len = byte_idx + 1;
                        const buf = try srv.gpa.alloc(u8, new_len);
                        @memset(buf, 0);
                        @memcpy(buf[0..s.len], s.*);
                        if (bitval == 1) buf[byte_idx] |= (@as(u8, 1) << shift);
                        srv.gpa.free(s.*);
                        s.* = buf;
                    }
                    db.bumpVersion(key);
                },
                else => {
                    try c.wrongType(out);
                    return true;
                },
            }
        } else {
            const new_len = byte_idx + 1;
            const buf = try srv.gpa.alloc(u8, new_len);
            @memset(buf, 0);
            if (bitval == 1) buf[byte_idx] |= (@as(u8, 1) << shift);
            errdefer srv.gpa.free(buf);
            try db.putEntry(key, .{ .value = .{ .string = buf } });
            db.bumpVersion(key);
        }
        try out.int(old_bit);
        return true;
    }

    if (c.eqi(cmd, "GETBIT")) {
        const off_u = util.parseUint(args[2]) catch {
            try out.err("ERR bit offset is not an integer or out of range");
            return true;
        };
        if (db.getEntry(args[1], now)) |e| {
            switch (e.value) {
                .string => |s| {
                    const offset: usize = @intCast(off_u);
                    const byte_idx = offset / 8;
                    const shift: u3 = @intCast(7 - (offset % 8));
                    if (byte_idx < s.len and ((s[byte_idx] >> shift) & 1 != 0)) {
                        try out.int(1);
                    } else try out.int(0);
                },
                else => try c.wrongType(out),
            }
        } else try out.int(0);
        return true;
    }

    if (c.eqi(cmd, "BITCOUNT")) {
        const e = db.getEntry(args[1], now);
        if (e) |ent| {
            switch (ent.value) {
                .string => |s| {
                    var start: i64 = 0;
                    var stop: i64 = @as(i64, @intCast(s.len)) - 1;
                    var bit_mode = false;
                    if (args.len >= 4) {
                        start = util.parseInt(args[2]) catch {
                            try c.integerErr(out);
                            return true;
                        };
                        stop = util.parseInt(args[3]) catch {
                            try c.integerErr(out);
                            return true;
                        };
                        if (args.len >= 5) {
                            if (c.eqi(args[4], "BIT")) {
                                bit_mode = true;
                            } else if (c.eqi(args[4], "BYTE")) {
                                bit_mode = false;
                            } else {
                                try c.syntaxErr(out);
                                return true;
                            }
                        }
                    } else if (args.len == 3) {
                        try c.syntaxErr(out);
                        return true;
                    }
                    var count: i64 = 0;
                    if (bit_mode) {
                        const total_bits = s.len * 8;
                        const r = util.normalizeRange(start, stop, total_bits);
                        if (!r.empty) {
                            var bi = r.start;
                            while (bi <= r.stop) : (bi += 1) {
                                const byte_idx = bi / 8;
                                const shift: u3 = @intCast(7 - (bi % 8));
                                if ((s[byte_idx] >> shift) & 1 != 0) count += 1;
                            }
                        }
                    } else {
                        const r = util.normalizeRange(start, stop, s.len);
                        if (!r.empty) {
                            for (s[r.start .. r.stop + 1]) |byte| count += @popCount(byte);
                        }
                    }
                    try out.int(count);
                },
                else => try c.wrongType(out),
            }
        } else try out.int(0);
        return true;
    }

    return false;
}

const resp_max: usize = 512 * 1024 * 1024;
