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

/// Write a full list snapshot back through GarnetApi. Empty items delete the
/// key. New keys get no TTL; existing keys keep their original expiry.
fn writeList(
    sess: *const c.StorageSession,
    key: []const u8,
    existed: bool,
    expire_at_ms: ?i64,
    items: []const []const u8,
) !void {
    _ = try c.GarnetApi.upsertList(sess, key, .{
        .items = items,
        .expire_at_ms = if (existed) expire_at_ms else null,
        .overwrite = false,
    });
}

/// Copy a snapshot (or synthetic list) into a borrowed-slice work list that
/// keeps the exact order. Elements stay owned by the snapshot/arguments.
fn snapshotWork(
    srv: *Server,
    items: []const []const u8,
    extra: usize,
) !std.ArrayList([]const u8) {
    var work: std.ArrayList([]const u8) = .empty;
    errdefer work.deinit(srv.gpa);
    try work.ensureTotalCapacity(srv.gpa, items.len + extra);
    for (items) |item| work.appendAssumeCapacity(item);
    return work;
}

fn listsEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn handlePush(
    srv: *Server,
    sess: *const c.StorageSession,
    id: CommandId,
    args: []const []const u8,
    out: *Out,
) !void {
    const left = id == .LPUSH or id == .LPUSHX;
    const only_existing = id == .LPUSHX or id == .RPUSHX;
    const key = args[1];
    var lout = c.ListOutput{};
    var existed = false;
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            if (only_existing) {
                try out.int(0);
                return;
            }
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => existed = true,
    }
    defer lout.deinit(srv.gpa);

    var work = try snapshotWork(srv, lout.items, args.len - 2);
    defer work.deinit(srv.gpa);
    for (args[2..]) |elem| {
        if (left) {
            try work.insert(srv.gpa, 0, elem);
        } else {
            try work.append(srv.gpa, elem);
        }
    }
    try writeList(sess, key, existed, lout.expire_at_ms, work.items);
    try out.int(@intCast(work.items.len));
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
    const key = args[1];
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            if (count != null) try out.nilArray() else try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer lout.deinit(srv.gpa);

    var work = try snapshotWork(srv, lout.items, 0);
    defer work.deinit(srv.gpa);
    if (count) |n| {
        const take = @min(n, work.items.len);
        if (take == 0) {
            try out.arrayLen(0);
            return;
        }
        try out.arrayLen(take);
        var i: usize = 0;
        while (i < take) : (i += 1) {
            const item = if (left) work.orderedRemove(0) else work.pop().?;
            try out.bulk(item);
        }
        try writeList(sess, key, true, lout.expire_at_ms, work.items);
    } else {
        if (work.items.len == 0) {
            try out.nil();
            return;
        }
        const item = if (left) work.orderedRemove(0) else work.pop().?;
        try out.bulk(item);
        try writeList(sess, key, true, lout.expire_at_ms, work.items);
    }
}

fn handleLen(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, args[1], &lout)) {
        .missing => try out.int(0),
        .wrong_type => try c.wrongType(out),
        .found => {
            defer lout.deinit(srv.gpa);
            try out.int(@intCast(lout.items.len));
        },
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

fn handleIndex(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const idx_in = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, args[1], &lout)) {
        .missing => try out.nil(),
        .wrong_type => try c.wrongType(out),
        .found => {
            defer lout.deinit(srv.gpa);
            var idx = idx_in;
            if (idx < 0) idx += @as(i64, @intCast(lout.items.len));
            if (idx < 0 or idx >= @as(i64, @intCast(lout.items.len))) {
                try out.nil();
            } else {
                try out.bulk(lout.items[@intCast(idx)]);
            }
        },
    }
}

fn handleSet(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const idx_in = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const key = args[1];
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            try out.err("ERR no such key");
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer lout.deinit(srv.gpa);

    var idx = idx_in;
    if (idx < 0) idx += @as(i64, @intCast(lout.items.len));
    if (idx < 0 or idx >= @as(i64, @intCast(lout.items.len))) {
        try out.err("ERR index out of range");
        return;
    }
    var work = try snapshotWork(srv, lout.items, 0);
    defer work.deinit(srv.gpa);
    work.items[@intCast(idx)] = args[3];
    try writeList(sess, key, true, lout.expire_at_ms, work.items);
    try out.ok();
}

fn handleRem(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const count_in = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const key = args[1];
    const target = args[3];
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            try out.int(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer lout.deinit(srv.gpa);

    var work = try snapshotWork(srv, lout.items, 0);
    defer work.deinit(srv.gpa);
    var removed: i64 = 0;
    if (count_in >= 0) {
        var i: usize = 0;
        while (i < work.items.len) {
            if (std.mem.eql(u8, work.items[i], target)) {
                _ = work.orderedRemove(i);
                removed += 1;
                if (count_in > 0 and removed >= count_in) break;
            } else i += 1;
        }
    } else {
        var i: usize = work.items.len;
        const max_remove = -count_in;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, work.items[i], target)) {
                _ = work.orderedRemove(i);
                removed += 1;
                if (removed >= max_remove) break;
            }
        }
    }
    if (removed > 0) {
        try writeList(sess, key, true, lout.expire_at_ms, work.items);
    }
    try out.int(removed);
}

fn handleTrim(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const start = util.parseInt(args[2]) catch {
        try c.integerErr(out);
        return;
    };
    const stop = util.parseInt(args[3]) catch {
        try c.integerErr(out);
        return;
    };
    const key = args[1];
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            try out.ok();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer lout.deinit(srv.gpa);

    const r = util.normalizeRange(start, stop, lout.items.len);
    var work: std.ArrayList([]const u8) = .empty;
    defer work.deinit(srv.gpa);
    if (!r.empty) {
        try work.ensureTotalCapacity(srv.gpa, r.stop - r.start + 1);
        for (lout.items[r.start .. r.stop + 1]) |item| work.appendAssumeCapacity(item);
    }
    if (!listsEqual(lout.items, work.items)) {
        try writeList(sess, key, true, lout.expire_at_ms, work.items);
    }
    try out.ok();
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
    var sout = c.ListOutput{};
    switch (try readList(srv, sess, src, &sout)) {
        .missing => {
            try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer sout.deinit(srv.gpa);
    if (sout.items.len == 0) {
        try out.nil();
        return;
    }

    const same_key = std.mem.eql(u8, src, dst);
    var dout = c.ListOutput{};
    defer dout.deinit(srv.gpa);
    var dst_existed = false;
    if (!same_key) {
        // Validate the destination type before mutating the source.
        switch (try readList(srv, sess, dst, &dout)) {
            .missing => {},
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            .found => dst_existed = true,
        }
    }

    var src_work = try snapshotWork(srv, sout.items, 0);
    defer src_work.deinit(srv.gpa);
    if (same_key) {
        const item = if (from_left) src_work.orderedRemove(0) else src_work.pop().?;
        if (to_left) {
            try src_work.insert(srv.gpa, 0, item);
        } else {
            try src_work.append(srv.gpa, item);
        }
        try out.bulk(item);
        // Rotating a one-element list (or moving a side onto itself) leaves
        // the list unchanged; skip the write to avoid a needless version bump.
        if (!listsEqual(sout.items, src_work.items)) {
            try writeList(sess, src, true, sout.expire_at_ms, src_work.items);
        }
        return;
    }

    var dst_work = try snapshotWork(srv, dout.items, 1);
    defer dst_work.deinit(srv.gpa);
    const item = if (from_left) src_work.orderedRemove(0) else src_work.pop().?;
    if (to_left) {
        try dst_work.insert(srv.gpa, 0, item);
    } else {
        try dst_work.append(srv.gpa, item);
    }
    try out.bulk(item);
    try writeList(sess, src, true, sout.expire_at_ms, src_work.items);
    try writeList(sess, dst, dst_existed, dout.expire_at_ms, dst_work.items);
}

fn handleInsert(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const key = args[1];
    const before = if (c.eqi(args[2], "BEFORE")) true else if (c.eqi(args[2], "AFTER")) false else {
        try c.syntaxErr(out);
        return;
    };
    const pivot = args[3];
    const value = args[4];
    var lout = c.ListOutput{};
    switch (try readList(srv, sess, key, &lout)) {
        .missing => {
            try out.int(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    defer lout.deinit(srv.gpa);

    var found: ?usize = null;
    for (lout.items, 0..) |item, i| {
        if (std.mem.eql(u8, item, pivot)) {
            found = i;
            break;
        }
    }
    const at = found orelse {
        try out.int(-1);
        return;
    };
    var work = try snapshotWork(srv, lout.items, 1);
    defer work.deinit(srv.gpa);
    try work.insert(srv.gpa, if (before) at else at + 1, value);
    try writeList(sess, key, true, lout.expire_at_ms, work.items);
    try out.int(@intCast(work.items.len));
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    var sess = c.openSession(srv, cl, c.nowMs(srv));
    switch (id) {
        .LPUSH, .RPUSH, .LPUSHX, .RPUSHX => try handlePush(srv, &sess, id, args, out),
        .LPOP, .RPOP => try handlePop(srv, &sess, id, args, out),
        .LLEN => try handleLen(srv, &sess, args, out),
        .LRANGE => try handleRange(srv, &sess, args, out),
        .LINDEX => try handleIndex(srv, &sess, args, out),
        .LSET => try handleSet(srv, &sess, args, out),
        .LREM => try handleRem(srv, &sess, args, out),
        .LTRIM => try handleTrim(srv, &sess, args, out),
        .LPOS => try handlePos(srv, &sess, args, out),
        .LMOVE, .RPOPLPUSH => try handleMove(srv, &sess, id, args, out),
        .LINSERT => try handleInsert(srv, &sess, args, out),
        else => return false,
    }
    return true;
}
