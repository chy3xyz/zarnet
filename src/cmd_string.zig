//! String commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const util = @import("util.zig");
const specs = @import("specs.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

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

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const now = c.nowMs(srv);
    var sess = c.openSession(srv, cl, now);
    const api = c.GarnetApi;

    switch (id) {
        .GET => {
            var val: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &val)) {
                .found => try out.bulk(val.value),
                .not_found => try out.nil(),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .SET => {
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
            const exists = api.exists(&sess, key);
            var old_copy: ?[]u8 = null;
            defer if (old_copy) |o| srv.gpa.free(o);
            if (get and exists) {
                var old: c.StringOutput = .{};
                switch (api.readString(&sess, key, &old)) {
                    .found => old_copy = try srv.gpa.dupe(u8, old.value),
                    .not_found => {},
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
            }
            if ((nx and exists) or (xx and !exists)) {
                if (get and old_copy != null) {
                    try out.bulk(old_copy.?);
                } else try out.nil();
                return true;
            }
            var final_expire = expire_at;
            if (final_expire == null and keepttl and exists) {
                var info: c.KeyInfo = .{};
                if (api.keyInfo(&sess, key, &info) == .found) final_expire = info.expire_at_ms;
            }
            _ = try api.upsertString(&sess, key, .{ .value = value, .expire_at_ms = final_expire, .overwrite = true });
            logSet(srv, cl, key, value, expire_at, args);
            if (get) {
                if (old_copy) |o| try out.bulk(o) else try out.nil();
            } else try out.ok();
            return true;
        },

        .SETNX => {
            if (api.exists(&sess, args[1])) {
                try out.int(0);
                return true;
            }
            _ = try api.upsertString(&sess, args[1], .{ .value = args[2] });
            try out.int(1);
            return true;
        },

        .SETEX, .PSETEX => {
            const as_sec = id == .SETEX;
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
            _ = try api.upsertString(&sess, args[1], .{ .value = args[3], .expire_at_ms = expire_at, .overwrite = true });
            logSet(srv, cl, args[1], args[3], expire_at, args);
            try out.ok();
            return true;
        },

        .GETSET => {
            var old_copy: ?[]u8 = null;
            defer if (old_copy) |o| srv.gpa.free(o);
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &old)) {
                .found => old_copy = try srv.gpa.dupe(u8, old.value),
                .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            _ = try api.upsertString(&sess, args[1], .{ .value = args[2], .overwrite = true });
            if (old_copy) |o| try out.bulk(o) else try out.nil();
            return true;
        },

        .GETDEL => {
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &old)) {
                .found => {
                    const copy = try srv.gpa.dupe(u8, old.value);
                    defer srv.gpa.free(copy);
                    _ = api.delete(&sess, args[1]);
                    try out.bulk(copy);
                },
                .not_found => try out.nil(),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .GETEX => {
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
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, key, &old)) {
                .found => try out.bulk(old.value),
                .not_found => {
                    try out.nil();
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            switch (mode) {
                .none => {},
                .persist => {
                    if (old.expire_at_ms != null) {
                        _ = api.setExpireAt(&sess, key, null);
                        srv.aofLog(cl.db, &.{ "PERSIST", key });
                    }
                },
                .expire_at => {
                    if (exp_at <= now) {
                        _ = api.delete(&sess, key);
                    } else {
                        _ = api.setExpireAt(&sess, key, exp_at);
                    }
                    var buf: [24]u8 = undefined;
                    const ts = std.fmt.bufPrint(&buf, "{d}", .{exp_at}) catch return true;
                    srv.aofLog(cl.db, &.{ "PEXPIREAT", key, ts });
                },
            }
            return true;
        },

        .MGET => {
            try out.arrayLen(args.len - 1);
            for (args[1..]) |key| {
                var val: c.StringOutput = .{};
                switch (api.readString(&sess, key, &val)) {
                    .found => try out.bulk(val.value),
                    else => try out.nil(),
                }
            }
            return true;
        },

        .MSET, .MSETNX => {
            if ((args.len - 1) % 2 != 0) {
                try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (id == .MSET) "mset" else "msetnx"});
                return true;
            }
            const nx = id == .MSETNX;
            if (nx) {
                var i: usize = 1;
                while (i < args.len) : (i += 2) {
                    if (api.exists(&sess, args[i])) {
                        try out.int(0);
                        return true;
                    }
                }
            }
            var i: usize = 1;
            while (i < args.len) : (i += 2) {
                _ = try api.upsertString(&sess, args[i], .{ .value = args[i + 1], .overwrite = true });
            }
            if (nx) try out.int(1) else try out.ok();
            return true;
        },

        .APPEND => {
            const key = args[1];
            const value = args[2];
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, key, &old)) {
                .found => {
                    const new_len = old.value.len + value.len;
                    const buf = try srv.gpa.alloc(u8, new_len);
                    defer srv.gpa.free(buf);
                    @memcpy(buf[0..old.value.len], old.value);
                    @memcpy(buf[old.value.len..], value);
                    _ = try api.upsertString(&sess, key, .{ .value = buf, .expire_at_ms = old.expire_at_ms });
                    try out.int(@intCast(new_len));
                },
                .not_found => {
                    _ = try api.upsertString(&sess, key, .{ .value = value });
                    try out.int(@intCast(value.len));
                },
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .STRLEN => {
            var val: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &val)) {
                .found => try out.int(@intCast(val.value.len)),
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .GETRANGE, .SUBSTR => {
            const start = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            const stop = util.parseInt(args[3]) catch {
                try c.integerErr(out);
                return true;
            };
            var val: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &val)) {
                .found => {
                    const r = util.normalizeRange(start, stop, val.value.len);
                    if (r.empty) try out.bulk("") else try out.bulk(val.value[r.start .. r.stop + 1]);
                },
                .not_found => try out.bulk(""),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .SETRANGE => {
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
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, key, &old)) {
                .found => {
                    if (value.len == 0) {
                        try out.int(@intCast(old.value.len));
                        return true;
                    }
                    const new_len = @max(old.value.len, needed);
                    const buf = try srv.gpa.alloc(u8, new_len);
                    defer srv.gpa.free(buf);
                    @memset(buf, 0);
                    @memcpy(buf[0..old.value.len], old.value);
                    @memcpy(buf[offset .. offset + value.len], value);
                    _ = try api.upsertString(&sess, key, .{ .value = buf, .expire_at_ms = old.expire_at_ms });
                    try out.int(@intCast(new_len));
                },
                .not_found => {
                    if (value.len == 0) {
                        try out.int(0);
                        return true;
                    }
                    const buf = try srv.gpa.alloc(u8, needed);
                    defer srv.gpa.free(buf);
                    @memset(buf, 0);
                    @memcpy(buf[offset .. offset + value.len], value);
                    _ = try api.upsertString(&sess, key, .{ .value = buf });
                    try out.int(@intCast(needed));
                },
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .INCR, .DECR, .INCRBY, .DECRBY => {
            var delta: i64 = 1;
            switch (id) {
                .INCR => {},
                .DECR => delta = -1,
                .INCRBY, .DECRBY => {
                    delta = util.parseInt(args[2]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    if (id == .DECRBY) {
                        delta = std.math.negate(delta) catch {
                            try out.err("ERR increment or decrement would overflow");
                            return true;
                        };
                    }
                },
                else => unreachable,
            }
            var num: i64 = 0;
            switch (try api.incrementInt(&sess, args[1], delta, &num)) {
                .created, .updated => try out.int(num),
                .wrong_type => try c.wrongType(out),
                .invalid_value => try c.integerErr(out),
                .overflow => try out.err("ERR increment or decrement would overflow"),
                else => unreachable,
            }
            return true;
        },

        .INCRBYFLOAT => {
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
            var expire_at: ?i64 = null;
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, key, &old)) {
                .found => {
                    cur = util.parseFloat(old.value) catch {
                        try c.floatErr(out);
                        return true;
                    };
                    expire_at = old.expire_at_ms;
                },
                .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            const next = cur + inc;
            if (!c.isFinite(next)) {
                try out.err("ERR increment would produce NaN or Infinity");
                return true;
            }
            var buf: [64]u8 = undefined;
            const s = util.formatFloat(&buf, next);
            _ = try api.upsertString(&sess, key, .{ .value = s, .expire_at_ms = expire_at });
            try out.bulk(s);
            return true;
        },

        .SETBIT => {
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
            var old: c.StringOutput = .{};
            switch (api.readString(&sess, key, &old)) {
                .found => {
                    if (byte_idx < old.value.len) {
                        old_bit = if ((old.value[byte_idx] >> shift) & 1 != 0) 1 else 0;
                    }
                },
                .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            const new_len = @max(old.value.len, byte_idx + 1);
            const buf = try srv.gpa.alloc(u8, new_len);
            defer srv.gpa.free(buf);
            @memset(buf, 0);
            if (old.value.len > 0) @memcpy(buf[0..old.value.len], old.value);
            if (bitval == 1) buf[byte_idx] |= (@as(u8, 1) << shift) else buf[byte_idx] &= ~(@as(u8, 1) << shift);
            _ = try api.upsertString(&sess, key, .{ .value = buf, .expire_at_ms = old.expire_at_ms });
            try out.int(old_bit);
            return true;
        },

        .GETBIT => {
            const off_u = util.parseUint(args[2]) catch {
                try out.err("ERR bit offset is not an integer or out of range");
                return true;
            };
            var val: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &val)) {
                .found => {
                    const offset: usize = @intCast(off_u);
                    const byte_idx = offset / 8;
                    const shift: u3 = @intCast(7 - (offset % 8));
                    if (byte_idx < val.value.len and ((val.value[byte_idx] >> shift) & 1 != 0)) {
                        try out.int(1);
                    } else try out.int(0);
                },
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .BITCOUNT => {
            var val: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &val)) {
                .found => {
                    const s = val.value;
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
                .not_found => try out.int(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
            return true;
        },

        .BITOP => {
            const BOp = enum { and_op, or_op, xor_op, not_op };
            var op: ?BOp = null;
            if (c.eqi(args[1], "AND")) {
                op = .and_op;
            } else if (c.eqi(args[1], "OR")) {
                op = .or_op;
            } else if (c.eqi(args[1], "XOR")) {
                op = .xor_op;
            } else if (c.eqi(args[1], "NOT")) {
                op = .not_op;
            }
            if (op == null) {
                try c.syntaxErr(out);
                return true;
            }
            const operation = op.?;
            const dest_key = args[2];
            const sources = args[3..];
            if (operation == .not_op) {
                if (sources.len != 1) {
                    try out.err("ERR BITOP NOT must be called with a single source key.");
                    return true;
                }
                var val: c.StringOutput = .{};
                switch (api.readString(&sess, sources[0], &val)) {
                    .found => {
                        if (val.value.len == 0) {
                            _ = api.delete(&sess, dest_key);
                            try out.int(0);
                            return true;
                        }
                        const buf = try srv.gpa.alloc(u8, val.value.len);
                        defer srv.gpa.free(buf);
                        for (val.value, 0..) |b, i| buf[i] = ~b;
                        _ = try api.upsertString(&sess, dest_key, .{ .value = buf, .overwrite = true });
                        try out.int(@intCast(buf.len));
                    },
                    .not_found => {
                        _ = api.delete(&sess, dest_key);
                        try out.int(0);
                    },
                    .wrong_type => try c.wrongType(out),
                    else => unreachable,
                }
                return true;
            }
            var max_len: usize = 0;
            for (sources) |key| {
                var val: c.StringOutput = .{};
                switch (api.readString(&sess, key, &val)) {
                    .found => {
                        if (val.value.len > max_len) max_len = val.value.len;
                    },
                    .not_found => {},
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
            }
            if (max_len == 0) {
                _ = api.delete(&sess, dest_key);
                try out.int(0);
                return true;
            }
            const res = try srv.gpa.alloc(u8, max_len);
            defer srv.gpa.free(res);
            @memset(res, if (operation == .and_op) 0xFF else 0);
            for (sources) |key| {
                var val: c.StringOutput = .{};
                const src: []const u8 = switch (api.readString(&sess, key, &val)) {
                    .found => val.value,
                    .not_found => "",
                    .wrong_type => unreachable,
                    else => unreachable,
                };
                var i: usize = 0;
                while (i < max_len) : (i += 1) {
                    const b: u8 = if (i < src.len) src[i] else 0;
                    switch (operation) {
                        .and_op => res[i] &= b,
                        .or_op => res[i] |= b,
                        .xor_op => res[i] ^= b,
                        .not_op => unreachable,
                    }
                }
            }
            _ = try api.upsertString(&sess, dest_key, .{ .value = res, .overwrite = true });
            try out.int(@intCast(max_len));
            return true;
        },

        .BITPOS => {
            const bitval = util.parseInt(args[2]) catch {
                try c.integerErr(out);
                return true;
            };
            if (bitval != 0 and bitval != 1) {
                try out.err("ERR The bit argument must be 1 or 0.");
                return true;
            }
            const find_one = bitval == 1;
            var val: c.StringOutput = .{};
            switch (api.readString(&sess, args[1], &val)) {
                .found => {},
                .not_found => {
                    try out.int(if (find_one) -1 else 0);
                    return true;
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            const p = val.value;
            const strlen: i64 = @intCast(p.len);
            var start: i64 = 0;
            var end: i64 = 0;
            var end_given = false;
            var isbit = false;
            var totlen: i64 = strlen;
            if (args.len == 3) {
                start = 0;
                end = strlen - 1;
            } else if (args.len >= 4 and args.len <= 6) {
                start = util.parseInt(args[3]) catch {
                    try c.integerErr(out);
                    return true;
                };
                if (args.len == 6) {
                    if (c.eqi(args[5], "bit")) {
                        isbit = true;
                    } else if (c.eqi(args[5], "byte")) {
                        isbit = false;
                    } else {
                        try c.syntaxErr(out);
                        return true;
                    }
                }
                if (args.len >= 5) {
                    end = util.parseInt(args[4]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    end_given = true;
                } else {
                    if (isbit) end = (totlen << 3) + 7 else end = totlen - 1;
                }
                if (isbit) totlen <<= 3;
                if (start < 0) start += totlen;
                if (end < 0) end += totlen;
                if (start < 0) start = 0;
                if (end < 0) end = 0;
                if (end >= totlen) end = totlen - 1;
            } else {
                try c.syntaxErr(out);
                return true;
            }
            if (start > end) {
                try out.int(-1);
                return true;
            }
            const bit_start: u64 = if (isbit) @intCast(start) else @as(u64, @intCast(start)) * 8;
            const bit_end: u64 = if (isbit) @intCast(end) else @as(u64, @intCast(end)) * 8 + 7;
            var pos: u64 = bit_start;
            while (pos <= bit_end) : (pos += 1) {
                const byte_idx: usize = @intCast(pos >> 3);
                const shift: u3 = @intCast(7 - (pos & 7));
                const b = (p[byte_idx] >> shift) & 1;
                if ((b == 1) == find_one) {
                    try out.int(@intCast(pos));
                    return true;
                }
            }
            if (!find_one and !end_given) {
                try out.int(strlen * 8);
            } else {
                try out.int(-1);
            }
            return true;
        },

        .BITFIELD, .BITFIELD_RO => {
            const readonly = id == .BITFIELD_RO;
            var ops: std.ArrayList(BfOp) = .empty;
            defer ops.deinit(srv.gpa);
            var ow: BfOverflow = .wrap;
            var j: usize = 2;
            while (j < args.len) {
                const sub = args[j];
                const rem = args.len - j - 1;
                if (readonly and (c.eqi(sub, "set") or c.eqi(sub, "incrby") or c.eqi(sub, "overflow"))) {
                    try out.err("ERR BITFIELD_RO only supports the GET subcommand");
                    return true;
                }
                if (c.eqi(sub, "get") and rem >= 2) {
                    const ty = parseBitfieldType(args[j + 1]) orelse {
                        try out.err("ERR Invalid bitfield type. Use something like i16 u8. Note that u64 is not supported but i64 is.");
                        return true;
                    };
                    const off = parseBitfieldOffset(args[j + 2], ty.bits) orelse {
                        try out.err("ERR bit offset is not an integer or out of range");
                        return true;
                    };
                    try ops.append(srv.gpa, .{ .kind = .get, .sign = ty.sign, .bits = ty.bits, .offset = off, .value = 0, .overflow = ow });
                    j += 3;
                } else if (c.eqi(sub, "set") and rem >= 3) {
                    const ty = parseBitfieldType(args[j + 1]) orelse {
                        try out.err("ERR Invalid bitfield type. Use something like i16 u8. Note that u64 is not supported but i64 is.");
                        return true;
                    };
                    const off = parseBitfieldOffset(args[j + 2], ty.bits) orelse {
                        try out.err("ERR bit offset is not an integer or out of range");
                        return true;
                    };
                    const v = util.parseInt(args[j + 3]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    try ops.append(srv.gpa, .{ .kind = .set, .sign = ty.sign, .bits = ty.bits, .offset = off, .value = v, .overflow = ow });
                    j += 4;
                } else if (c.eqi(sub, "incrby") and rem >= 3) {
                    const ty = parseBitfieldType(args[j + 1]) orelse {
                        try out.err("ERR Invalid bitfield type. Use something like i16 u8. Note that u64 is not supported but i64 is.");
                        return true;
                    };
                    const off = parseBitfieldOffset(args[j + 2], ty.bits) orelse {
                        try out.err("ERR bit offset is not an integer or out of range");
                        return true;
                    };
                    const v = util.parseInt(args[j + 3]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                    try ops.append(srv.gpa, .{ .kind = .incrby, .sign = ty.sign, .bits = ty.bits, .offset = off, .value = v, .overflow = ow });
                    j += 4;
                } else if (c.eqi(sub, "overflow") and rem >= 1) {
                    const name = args[j + 1];
                    if (c.eqi(name, "wrap")) {
                        ow = .wrap;
                    } else if (c.eqi(name, "sat")) {
                        ow = .sat;
                    } else if (c.eqi(name, "fail")) {
                        ow = .fail;
                    } else {
                        try out.err("ERR Invalid OVERFLOW type specified");
                        return true;
                    }
                    j += 2;
                } else {
                    try c.syntaxErr(out);
                    return true;
                }
            }
            var old: c.StringOutput = .{};
            var old_found = false;
            switch (api.readString(&sess, args[1], &old)) {
                .found => old_found = true,
                .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }
            var results: std.ArrayList(?i64) = .empty;
            defer results.deinit(srv.gpa);
            var work: ?[]u8 = null;
            defer if (work) |w| srv.gpa.free(w);
            var work_len: usize = 0;
            var wrote_any = false;
            for (ops.items) |op| {
                var cur: ?[]const u8 = null;
                if (work) |w| {
                    cur = w[0..work_len];
                } else if (old_found) {
                    cur = old.value;
                }
                switch (op.kind) {
                    .get => {
                        const raw = bfGetBits(cur, op.offset, op.bits);
                        const val: i64 = if (op.sign) bfToSigned(raw, op.bits) else @intCast(raw);
                        try results.append(srv.gpa, val);
                    },
                    .set => {
                        const old_raw = bfGetBits(cur, op.offset, op.bits);
                        const old_val: i64 = if (op.sign) bfToSigned(old_raw, op.bits) else @intCast(old_raw);
                        const new_raw: u64 = if (op.sign) @bitCast(bfSignedWrap(@as(i128, op.value), op.bits)) else bfUnsignedWrap(@as(i128, op.value), op.bits);
                        try ensureBitfieldRoom(srv.gpa, &work, &work_len, old_found, old.value, op.offset, op.bits);
                        bfSetBits(work.?, op.offset, op.bits, new_raw);
                        wrote_any = true;
                        try results.append(srv.gpa, old_val);
                    },
                    .incrby => {
                        const old_raw = bfGetBits(cur, op.offset, op.bits);
                        var failed = false;
                        var new_raw: u64 = 0;
                        var new_val: i64 = 0;
                        if (op.sign) {
                            const old_val = bfToSigned(old_raw, op.bits);
                            if (bfSignedIncr(old_val, op.value, op.bits, op.overflow)) |nv| {
                                new_val = nv;
                                new_raw = @bitCast(nv);
                            } else {
                                failed = true;
                            }
                        } else {
                            if (bfUnsignedIncr(old_raw, op.value, op.bits, op.overflow)) |nu| {
                                new_val = @intCast(nu);
                                new_raw = nu;
                            } else {
                                failed = true;
                            }
                        }
                        if (failed) {
                            try results.append(srv.gpa, null);
                        } else {
                            try ensureBitfieldRoom(srv.gpa, &work, &work_len, old_found, old.value, op.offset, op.bits);
                            bfSetBits(work.?, op.offset, op.bits, new_raw);
                            wrote_any = true;
                            try results.append(srv.gpa, new_val);
                        }
                    },
                }
            }
            if (wrote_any) {
                _ = try api.upsertString(&sess, args[1], .{
                    .value = work.?,
                    .expire_at_ms = if (old_found) old.expire_at_ms else null,
                });
            }
            try out.arrayLen(results.items.len);
            for (results.items) |res| {
                if (res) |v| try out.int(v) else try out.nil();
            }
            return true;
        },

        else => return false,
    }
}

const BfOverflow = enum { wrap, sat, fail };
const BfOpKind = enum { get, set, incrby };
const BfOp = struct {
    kind: BfOpKind,
    sign: bool,
    bits: u8,
    offset: u64,
    value: i64,
    overflow: BfOverflow,
};
const BfType = struct { sign: bool, bits: u8 };

fn parseBitfieldType(s: []const u8) ?BfType {
    if (s.len < 2) return null;
    var sign: bool = undefined;
    if (s[0] == 'i') {
        sign = true;
    } else if (s[0] == 'u') {
        sign = false;
    } else {
        return null;
    }
    const digits = s[1..];
    if (digits[0] < '1' or digits[0] > '9') return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (n < 1) return null;
    if (sign) {
        if (n > 64) return null;
    } else {
        if (n > 63) return null;
    }
    return .{ .sign = sign, .bits = @intCast(n) };
}

fn parseBitfieldOffset(s: []const u8, width: u8) ?u64 {
    var digits = s;
    var hashed = false;
    if (s.len > 0 and s[0] == '#') {
        hashed = true;
        digits = s[1..];
    }
    const v = util.parseInt(digits) catch return null;
    if (v < 0) return null;
    var off: i128 = v;
    if (hashed) off *= @as(i128, width);
    const max_off: i128 = 4 * 1024 * 1024 * 1024;
    if (off > max_off) return null;
    return @intCast(off);
}

fn bfMask(bits: u8) u64 {
    if (bits >= 64) return ~@as(u64, 0);
    return (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
}

fn bfMask128(bits: u8) u128 {
    if (bits >= 64) return (@as(u128, 1) << 64) - 1;
    return (@as(u128, 1) << @as(u7, @intCast(bits))) - 1;
}

fn bfGetBits(buf: ?[]const u8, offset: u64, bits: u8) u64 {
    var value: u64 = 0;
    var i: u8 = 0;
    while (i < bits) : (i += 1) {
        const pos = offset + @as(u64, i);
        var bit: u64 = 0;
        if (buf) |b| {
            const byte_idx: usize = @intCast(pos >> 3);
            if (byte_idx < b.len) {
                const shift: u3 = @intCast(7 - (pos & 7));
                bit = (b[byte_idx] >> shift) & 1;
            }
        }
        value = (value << 1) | bit;
    }
    return value;
}

fn bfSetBits(buf: []u8, offset: u64, bits: u8, value: u64) void {
    var i: u8 = 0;
    while (i < bits) : (i += 1) {
        const pos = offset + @as(u64, i);
        const byte_idx: usize = @intCast(pos >> 3);
        const shift: u3 = @intCast(7 - (pos & 7));
        const src_shift: u6 = @intCast(bits - 1 - i);
        const bitval = (value >> src_shift) & 1;
        const mask: u8 = @as(u8, 1) << shift;
        if (bitval != 0) {
            buf[byte_idx] |= mask;
        } else {
            buf[byte_idx] &= ~mask;
        }
    }
}

fn bfToSigned(u: u64, bits: u8) i64 {
    if (bits >= 64) return @bitCast(u);
    const mask = bfMask(bits);
    const sign_mask: u64 = @as(u64, 1) << @as(u6, @intCast(bits - 1));
    if ((u & sign_mask) == 0) return @intCast(u & mask);
    return @bitCast((u & mask) | ~mask);
}

fn bfSignedWrap(sum: i128, bits: u8) i64 {
    const low: u64 = @intCast(@as(u128, @bitCast(sum)) & bfMask128(bits));
    return bfToSigned(low, bits);
}

fn bfUnsignedWrap(sum: i128, bits: u8) u64 {
    return @intCast(@as(u128, @bitCast(sum)) & bfMask128(bits));
}

fn bfSignedIncr(old: i64, incr: i64, bits: u8, ow: BfOverflow) ?i64 {
    const max_v: i64 = if (bits == 64) std.math.maxInt(i64) else (@as(i64, 1) << @as(u6, @intCast(bits - 1))) - 1;
    const min_v: i64 = -max_v - 1;
    const sum: i128 = @as(i128, old) + @as(i128, incr);
    if (sum > @as(i128, max_v)) {
        return switch (ow) {
            .wrap => bfSignedWrap(sum, bits),
            .sat => max_v,
            .fail => null,
        };
    }
    if (sum < @as(i128, min_v)) {
        return switch (ow) {
            .wrap => bfSignedWrap(sum, bits),
            .sat => min_v,
            .fail => null,
        };
    }
    return @intCast(sum);
}

fn bfUnsignedIncr(old: u64, incr: i64, bits: u8, ow: BfOverflow) ?u64 {
    const max_u: u64 = bfMask(bits);
    const sum: i128 = @as(i128, @intCast(old)) + @as(i128, incr);
    if (sum > @as(i128, @intCast(max_u))) {
        return switch (ow) {
            .wrap => bfUnsignedWrap(sum, bits),
            .sat => max_u,
            .fail => null,
        };
    }
    if (sum < 0) {
        return switch (ow) {
            .wrap => bfUnsignedWrap(sum, bits),
            .sat => 0,
            .fail => null,
        };
    }
    return @intCast(sum);
}

fn ensureBitfieldRoom(
    gpa: std.mem.Allocator,
    work: *?[]u8,
    work_len: *usize,
    old_found: bool,
    old_value: []const u8,
    offset: u64,
    bits: u8,
) !void {
    const end_bit = offset + @as(u64, bits) - 1;
    const needed: usize = @intCast((end_bit >> 3) + 1);
    if (work.* == null) {
        const base_len: usize = if (old_found) old_value.len else 0;
        const new_len = @max(needed, base_len);
        const nb = try gpa.alloc(u8, new_len);
        @memset(nb, 0);
        if (old_found and old_value.len > 0) @memcpy(nb[0..old_value.len], old_value);
        work.* = nb;
        work_len.* = new_len;
    } else if (needed > work_len.*) {
        const nb = try gpa.alloc(u8, needed);
        @memset(nb, 0);
        @memcpy(nb[0..work_len.*], work.*.?);
        gpa.free(work.*.?);
        work.* = nb;
        work_len.* = needed;
    }
}

const resp_max: usize = 512 * 1024 * 1024;

test "bitfield type and offset parsing bounds" {
    const t_i64 = parseBitfieldType("i64").?;
    try std.testing.expect(t_i64.sign and t_i64.bits == 64);
    const t_u63 = parseBitfieldType("u63").?;
    try std.testing.expect(!t_u63.sign and t_u63.bits == 63);
    try std.testing.expect(parseBitfieldType("u64") == null);
    try std.testing.expect(parseBitfieldType("i65") == null);
    try std.testing.expect(parseBitfieldType("u0") == null);
    try std.testing.expect(parseBitfieldType("x8") == null);
    try std.testing.expect(parseBitfieldType("u") == null);
    try std.testing.expect(parseBitfieldType("u08") == null);

    try std.testing.expectEqual(@as(?u64, 8), parseBitfieldOffset("#1", 8));
    try std.testing.expectEqual(@as(?u64, 64), parseBitfieldOffset("#8", 8));
    try std.testing.expect(parseBitfieldOffset("-1", 8) == null);
    try std.testing.expect(parseBitfieldOffset("#-1", 8) == null);
    // Max offset matches the existing SETBIT limit (2^32 bits = 512 MiB).
    try std.testing.expectEqual(@as(?u64, 4 * 1024 * 1024 * 1024), parseBitfieldOffset("4294967296", 1));
    try std.testing.expect(parseBitfieldOffset("4294967297", 1) == null);
    // '#' multiplication is checked before casting to u64.
    try std.testing.expect(parseBitfieldOffset("#4294967296", 8) == null);
}

test "bitfield packing and overflow modes" {
    var buf: [8]u8 = @splat(0);
    bfSetBits(&buf, 3, 13, 0x1abc);
    try std.testing.expectEqual(@as(u64, 0x1abc), bfGetBits(&buf, 3, 13) & 0x1fff);
    // Reading past the end yields zero bits; writing does not disturb neighbours.
    try std.testing.expectEqual(@as(u64, 0), bfGetBits(null, 0, 16));
    var raw: u64 = 0;
    var i: u8 = 0;
    while (i < 13) : (i += 1) raw = (raw << 1) | ((bfGetBits(&buf, 3, 13) >> @intCast(12 - i)) & 1);
    try std.testing.expectEqual(@as(u64, 0x1abc), raw);

    // Signed 8-bit wrap/sat/fail.
    try std.testing.expectEqual(@as(?i64, -128), bfSignedIncr(127, 1, 8, .wrap));
    try std.testing.expectEqual(@as(?i64, 127), bfSignedIncr(127, 1, 8, .sat));
    try std.testing.expectEqual(@as(?i64, null), bfSignedIncr(127, 1, 8, .fail));
    try std.testing.expectEqual(@as(?i64, -128), bfSignedIncr(-128, -1, 8, .sat));
    try std.testing.expectEqual(@as(?i64, 127), bfSignedIncr(-128, -1, 8, .wrap));
    // Unsigned 8-bit wrap/sat/fail (including subtraction below zero).
    try std.testing.expectEqual(@as(?u64, 0), bfUnsignedIncr(255, 1, 8, .wrap));
    try std.testing.expectEqual(@as(?u64, 255), bfUnsignedIncr(200, 100, 8, .sat));
    try std.testing.expectEqual(@as(?u64, null), bfUnsignedIncr(0, -1, 8, .fail));
    try std.testing.expectEqual(@as(?u64, 255), bfUnsignedIncr(0, -1, 8, .wrap));
    // 64-bit signed bounds do not overflow internally.
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), bfSignedIncr(std.math.maxInt(i64), 1, 64, .wrap));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), bfSignedIncr(std.math.maxInt(i64), 1, 64, .sat));
}
