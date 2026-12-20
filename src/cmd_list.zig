//! List commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

const ReadOutcome = enum { found, missing, wrong_type };

/// Snapshot a list through GarnetApi. On .found the caller owns out and must
/// release it with out.deinit(allocator).
fn readList(
    srv: *Server,
    sess: *const c.StorageSession,
    key: []const u8,
    out: *c.ListOutput,
) !ReadOutcome {
    switch (try c.GarnetApi.readList(sess, srv.gpa, key, out)) {
        .found => return .found,
        .not_found => return .missing,
        .wrong_type => return .wrong_type,
        else => unreachable,
    }
}

fn handlePush(
    sess: *const c.StorageSession,
    id: CommandId,
    args: []const []const u8,
    out: *Out,
) !void {
    const left = id == .LPUSH or id == .LPUSHX;
    const only_existing = id == .LPUSHX or id == .RPUSHX;
    const outcome = try c.GarnetApi.listPush(sess, args[1], args[2..], left, only_existing);
    switch (outcome.status) {
        .created, .updated, .unchanged => try out.int(@intCast(outcome.len)),
        .missing => try out.int(0),
        .wrong_type => try c.wrongType(out),
    }
}

fn handlePop(
    srv: *Server,
    sess: *const c.StorageSession,
    id: CommandId,
    args: []const []const u8,
    out: *Out,
) !void {
    const left = id == .LPOP;
    if (args.len > 3) {
        try out.errFmt("ERR wrong number of arguments for '{s}' command", .{if (left) "lpop" else "rpop"});
        return;
    }
    var count: ?usize = null;
    if (args.len == 3) {
        const n = util.parseInt(args[2]) catch {
            try c.integerErr(out);
            return;
        };
        if (n < 0) {
            try out.err("ERR value is out of range, must be positive");
            return;
        }
        count = @intCast(n);
    }
    var lout = c.ListOutput{};
    switch (try c.GarnetApi.listPop(sess, srv.gpa, args[1], left, count, &lout)) {
        .not_found => {
            if (count != null) try out.nilArray() else try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    defer lout.deinit(srv.gpa);

    if (count != null) {
        try out.arrayLen(lout.items.len);
        for (lout.items) |item| try out.bulk(item);
    } else if (lout.items.len == 0) {
        try out.nil();
    } else {
        try out.bulk(lout.items[0]);
    }
}

fn handleLen(sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    var len: usize = 0;
    switch (c.GarnetApi.listLen(sess, args[1], &len)) {
        .found => try out.int(@intCast(len)),
        .not_found => try out.int(0),
        .wrong_type => try c.wrongType(out),
        else => unreachable,
    }
}

fn handleRange(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const start = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const stop = util.parseInt(args[3]) catch {
        try c.integerErr(out);
        return;
    };
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, args[1], &lout)) {
        .missing => try out.arrayLen(0),
        .wrong_type => try c.wrongType(out),
        .found => {
            defer lout.deinit(srv.gpa);
            const r = util.normalizeRange(start, stop, lout.items.len);
            if (r.empty) {
                try out.arrayLen(0);
            } else {
                try out.arrayLen(r.stop - r.start + 1);
                for (lout.items[r.start .. r.stop + 1]) |item| try out.bulk(item);
            }
        },
    }
}

fn handleIndex(sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const idx = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    var value: ?[]const u8 = null;
    switch (c.GarnetApi.listIndex(sess, args[1], idx, &value)) {
        .not_found => try out.nil(),
        .wrong_type => try c.wrongType(out),
        .found => {
            if (value) |v| {
                try out.bulk(v);
            } else {
                try out.nil();
            }
        },
        else => unreachable,
    }
}

fn handleSet(sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const idx = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    switch (try c.GarnetApi.listSet(sess, args[1], idx, args[3])) {
        .updated => try out.ok(),
        .not_found => try out.err("ERR no such key"),
        .out_of_range => try out.err("ERR index out of range"),
        .wrong_type => try c.wrongType(out),
    }
}

fn handleRem(sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const count = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const outcome = c.GarnetApi.listRem(sess, args[1], args[3], count);
    switch (outcome.status) {
        .updated, .unchanged => try out.int(@intCast(outcome.removed)),
        .not_found => try out.int(0),
        .wrong_type => try c.wrongType(out),
    }
}

fn handleTrim(sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const start = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const stop = util.parseInt(args[3]) catch {
        try c.integerErr(out);
        return;
    };
    switch (c.GarnetApi.listTrim(sess, args[1], start, stop)) {
        .not_found, .updated, .deleted => try out.ok(),
        .wrong_type => try c.wrongType(out),
        else => unreachable,
    }
}

fn handlePos(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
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
                return;
            };
            if (rank == 0) {
                try out.err("ERR RANK can't be zero: use 1 to start from the first match, 2 from the second ... or use negative to start from the end of the list");
                return;
            }
        } else if (c.eqi(args[i], "COUNT") and i + 1 < args.len) {
            i += 1;
            const n = util.parseInt(args[i]) catch {
                try c.integerErr(out);
                return;
            };
            if (n < 0) {
                try out.err("ERR COUNT can't be negative");
                return;
            }
            count = @intCast(n);
        } else if (c.eqi(args[i], "MAXLEN") and i + 1 < args.len) {
            i += 1;
            const n = util.parseInt(args[i]) catch {
                try c.integerErr(out);
                return;
            };
            if (n < 0) {
                try out.err("ERR MAXLEN can't be negative");
                return;
            }
            maxlen = @intCast(n);
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            if (count != null) try out.arrayLen(0) else try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer lout.deinit(srv.gpa);

    var results: std.ArrayList(usize) = .empty;
    defer results.deinit(srv.gpa);
    const n = lout.items.len;
    const want = if (rank > 0) rank else -rank;
    var matched: i64 = 0;
    var scanned: usize = 0;
    var step: usize = if (rank > 0) 0 else n;
    const forward = rank > 0;
    while (if (forward) step < n else step > 0) {
        if (maxlen != 0 and scanned >= maxlen) break;
        const idx = if (forward) step else step - 1;
        if (std.mem.eql(u8, lout.items[idx], target)) {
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
}

fn handleMove(
    srv: *Server,
    sess: *const c.StorageSession,
    id: CommandId,
    args: []const []const u8,
    out: *Out,
) !void {
    const src: []const u8 = args[1];
    var dst: []const u8 = args[2];
    var from_left = false;
    var to_left = true;
    if (id == .LMOVE) {
        if (args.len != 5) {
            try c.syntaxErr(out);
            return;
        }
        dst = args[2];
        if (c.eqi(args[3], "LEFT")) {
            from_left = true;
        } else if (c.eqi(args[3], "RIGHT")) {
            from_left = false;
        } else {
            try c.syntaxErr(out);
            return;
        }
        if (c.eqi(args[4], "LEFT")) {
            to_left = true;
        } else if (c.eqi(args[4], "RIGHT")) {
            to_left = false;
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    var item: ?[]u8 = null;
    switch (try c.GarnetApi.listMove(sess, srv.gpa, src, dst, from_left, to_left, &item)) {
        .moved, .no_op => {
            const owned = item.?;
            defer srv.gpa.free(owned);
            defer item = null;
            try out.bulk(owned);
        },
        .not_found => try out.nil(),
        .wrong_type => try c.wrongType(out),
    }
}

fn handleInsert(sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const key = args[1];
    const before = if (c.eqi(args[2], "BEFORE")) true else if (c.eqi(args[2], "AFTER")) false else {
        try c.syntaxErr(out);
        return;
    };
    const outcome = try c.GarnetApi.listInsert(sess, key, before, args[3], args[4]);
    switch (outcome.status) {
        .inserted => try out.int(@intCast(outcome.len)),
        .pivot_not_found => try out.int(-1),
        .not_found => try out.int(0),
        .wrong_type => try c.wrongType(out),
    }
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    var sess = c.openSession(srv, cl, c.nowMs(srv));
    switch (id) {
        .LPUSH, .RPUSH, .LPUSHX, .RPUSHX => try handlePush(&sess, id, args, out),
        .LPOP, .RPOP => try handlePop(srv, &sess, id, args, out),
        .LLEN => try handleLen(&sess, args, out),
        .LRANGE => try handleRange(srv, &sess, args, out),
        .LINDEX => try handleIndex(&sess, args, out),
        .LSET => try handleSet(&sess, args, out),
        .LREM => try handleRem(&sess, args, out),
        .LTRIM => try handleTrim(&sess, args, out),
        .LPOS => try handlePos(srv, &sess, args, out),
        .LMOVE, .RPOPLPUSH => try handleMove(srv, &sess, id, args, out),
        .LINSERT => try handleInsert(&sess, args, out),
        else => return false,
    }
    return true;
}
