//! Set commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

const ReadOutcome = enum { found, missing, wrong_type };

/// Snapshot a set through GarnetApi. On .found the caller owns out and must
/// release it with out.deinit(allocator).
fn readSet(
    srv: *Server,
    sess: *const c.StorageSession,
    key: []const u8,
    out: *c.SetOutput,
) !ReadOutcome {
    switch (try c.GarnetApi.readSet(sess, srv.gpa, key, out)) {
        .found => return .found,
        .not_found => return .missing,
        .wrong_type => return .wrong_type,
        else => unreachable,
    }
}

/// Membership test on a readSet snapshot (members are sorted lexicographically).
fn containsSorted(members: []const []const u8, target: []const u8) bool {
    var lo: usize = 0;
    var hi: usize = members.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const ord = std.mem.order(u8, members[mid], target);
        if (ord == .eq) return true;
        if (ord == .lt) lo = mid + 1 else hi = mid;
    }
    return false;
}

const SetOp = enum { inter, union_, diff };

const SetSnapshot = struct {
    out: c.SetOutput = .{},
    present: bool = false,
};

const SetOpResult = struct {
    snaps: []SetSnapshot,
    members: [][]const u8,

    fn deinit(self: *SetOpResult, alloc: c.Allocator) void {
        for (self.snaps) |*snap| snap.out.deinit(alloc);
        alloc.free(self.snaps);
        alloc.free(self.members);
        self.* = undefined;
    }
};

/// Compute a set operation from GarnetApi snapshots. Returns null when a
/// WRONGTYPE error was written. Result member slices are borrowed from the
/// returned snapshots and stay valid until the result is deinited.
fn computeSetOp(
    srv: *Server,
    sess: *const c.StorageSession,
    keys: []const []const u8,
    op: SetOp,
    out: *Out,
) !?SetOpResult {
    const snaps = try srv.gpa.alloc(SetSnapshot, keys.len);
    for (snaps) |*snap| snap.* = .{};
    var loaded: usize = 0;
    errdefer {
        for (snaps[0..loaded]) |*snap| snap.out.deinit(srv.gpa);
        srv.gpa.free(snaps);
    }
    for (keys, 0..) |key, i| {
        switch (try c.GarnetApi.readSet(sess, srv.gpa, key, &snaps[i].out)) {
            .found => {
                snaps[i].present = true;
                loaded = i + 1;
            },
            .not_found => {
                loaded = i + 1;
            },
            .wrong_type => {
                try c.wrongType(out);
                for (snaps[0..loaded]) |*snap| snap.out.deinit(srv.gpa);
                srv.gpa.free(snaps);
                return null;
            },
            else => unreachable,
        }
    }

    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(srv.gpa);
    switch (op) {
        .union_ => {
            var seen = std.StringHashMap(void).init(srv.gpa);
            defer seen.deinit();
            for (snaps) |*snap| {
                if (!snap.present) continue;
                for (snap.out.members) |member| {
                    const gop = try seen.getOrPut(member);
                    if (!gop.found_existing) {
                        gop.key_ptr.* = member;
                        try result.append(srv.gpa, member);
                    }
                }
            }
        },
        .inter => {
            if (snaps.len != 0 and snaps[0].present) {
                var all_present = true;
                for (snaps[1..]) |*snap| {
                    if (!snap.present) {
                        all_present = false;
                        break;
                    }
                }
                if (all_present) {
                    for (snaps[0].out.members) |member| {
                        var in_all = true;
                        for (snaps[1..]) |*snap| {
                            if (!containsSorted(snap.out.members, member)) {
                                in_all = false;
                                break;
                            }
                        }
                        if (in_all) try result.append(srv.gpa, member);
                    }
                }
            }
        },
        .diff => {
            if (snaps.len != 0 and snaps[0].present) {
                for (snaps[0].out.members) |member| {
                    var found_elsewhere = false;
                    for (snaps[1..]) |*snap| {
                        if (snap.present and containsSorted(snap.out.members, member)) {
                            found_elsewhere = true;
                            break;
                        }
                    }
                    if (!found_elsewhere) try result.append(srv.gpa, member);
                }
            }
        },
    }
    const owned = try result.toOwnedSlice(srv.gpa);
    return SetOpResult{ .snaps = snaps, .members = owned };
}

const StoreMode = enum { none, inter, union_, diff };

fn handleSetOp(
    srv: *Server,
    sess: *const c.StorageSession,
    id: CommandId,
    args: []const []const u8,
    out: *Out,
) !bool {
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

    var result = (try computeSetOp(srv, sess, args[keys_start..], op, out)) orelse return true;
    defer result.deinit(srv.gpa);

    if (mode == .none) {
        try out.arrayLen(result.members.len);
        for (result.members) |member| try out.bulk(member);
        return true;
    }
    // STORE variants overwrite any existing value, clear its TTL, and delete
    // the destination when the result is empty (upsertSet empty semantics).
    // dest == source is safe because result members are snapshot-owned copies.
    const dkey = dest.?;
    _ = try c.GarnetApi.upsertSet(sess, dkey, .{
        .members = result.members,
        .expire_at_ms = null,
        .overwrite = true,
    });
    try out.int(@intCast(result.members.len));
    return true;
}

fn handleAdd(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    const outcome = try c.GarnetApi.setAdd(sess, args[1], args[2..]);
    switch (outcome.status) {
        .created, .updated, .unchanged => try out.int(@intCast(outcome.added)),
        .wrong_type => try c.wrongType(out),
    }
}

fn handleRem(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    const outcome = c.GarnetApi.setRemove(sess, args[1], args[2..]);
    switch (outcome.status) {
        .deleted, .updated, .unchanged, .not_found => try out.int(@intCast(outcome.removed)),
        .wrong_type => try c.wrongType(out),
    }
}

fn handleMembers(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    const key = args[1];
    var total: usize = 0;
    switch (c.GarnetApi.setLen(sess, key, &total)) {
        .not_found => {
            try out.arrayLen(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    try out.arrayLen(total);
    var buf: [128][]const u8 = undefined;
    var cur: u64 = 0;
    while (true) {
        var page = c.SetMembersPage{};
        switch (c.GarnetApi.setMembersPage(sess, key, cur, buf[0..], &page)) {
            .found => {},
            else => unreachable,
        }
        for (page.members) |member| try out.bulk(member);
        cur = page.next_cursor;
        if (cur == 0) break;
    }
}

fn handleIsMember(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    var present = false;
    switch (c.GarnetApi.setIsMember(sess, args[1], args[2], &present)) {
        .found => try out.int(if (present) 1 else 0),
        .not_found => try out.int(0),
        .wrong_type => try c.wrongType(out),
        else => unreachable,
    }
}

fn handleMIsMember(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    var len: usize = 0;
    switch (c.GarnetApi.setLen(sess, args[1], &len)) {
        .not_found => {
            try out.arrayLen(args.len - 2);
            var i: usize = 2;
            while (i < args.len) : (i += 1) try out.int(0);
        },
        .wrong_type => try c.wrongType(out),
        .found => {
            try out.arrayLen(args.len - 2);
            for (args[2..]) |member| {
                var present = false;
                _ = c.GarnetApi.setIsMember(sess, args[1], member, &present);
                try out.int(if (present) 1 else 0);
            }
        },
        else => unreachable,
    }
}

fn handleCard(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    var len: usize = 0;
    switch (c.GarnetApi.setLen(sess, args[1], &len)) {
        .found => try out.int(@intCast(len)),
        .not_found => try out.int(0),
        .wrong_type => try c.wrongType(out),
        else => unreachable,
    }
}

fn handlePop(srv: *Server, sess: *const c.StorageSession, cl: *Client, args: []const []const u8, out: *Out) !void {
    if (args.len > 3) {
        try out.err("ERR wrong number of arguments for 'spop' command");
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
    var sout = c.SetOutput{};
    switch (try c.GarnetApi.setPopRandom(sess, srv.gpa, key, count, c.randomSeed(srv), &sout)) {
        .not_found => {
            if (count != null) try out.arrayLen(0) else try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    defer sout.deinit(srv.gpa);
    const members = sout.members;

    if (count != null) {
        if (members.len == 0) {
            try out.arrayLen(0);
            return;
        }
        try out.arrayLen(members.len);
        for (members) |member| try out.bulk(member);

        // Keep the manual AOF rewrite as SREM of the popped members.
        var log_args: std.ArrayList([]const u8) = .empty;
        defer log_args.deinit(srv.gpa);
        try log_args.ensureTotalCapacity(srv.gpa, members.len + 2);
        log_args.appendAssumeCapacity("SREM");
        log_args.appendAssumeCapacity(key);
        for (members) |member| log_args.appendAssumeCapacity(member);
        srv.aofLog(cl.db, log_args.items);
    } else {
        if (members.len == 0) {
            try out.nil();
            return;
        }
        const pick = members[0];
        try out.bulk(pick);
        srv.aofLog(cl.db, &.{ "SREM", key, pick });
    }
}

fn handleRandMember(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    if (args.len > 3) {
        try out.err("ERR wrong number of arguments for 'srandmember' command");
        return;
    }
    var count: ?i64 = null;
    if (args.len == 3) {
        count = util.parseInt(args[2]) catch {
            try c.integerErr(out);
            return;
        };
    }
    const key = args[1];
    if (count) |n| {
        var total: usize = 0;
        switch (c.GarnetApi.setLen(sess, key, &total)) {
            .not_found => {
                try out.arrayLen(0);
                return;
            },
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            .found => {},
            else => unreachable,
        }
        if (n >= 0) {
            const take = @min(@as(usize, @intCast(n)), total);
            if (take == 0) {
                try out.arrayLen(0);
                return;
            }
            const buf = try srv.gpa.alloc([]const u8, take);
            defer srv.gpa.free(buf);
            var got: usize = 0;
            switch (c.GarnetApi.setRandomDistinct(sess, key, take, c.randomSeed(srv), buf, &got)) {
                .found => {
                    try out.arrayLen(got);
                    for (buf[0..got]) |member| try out.bulk(member);
                },
                .not_found => try out.arrayLen(0),
                .wrong_type => try c.wrongType(out),
                else => unreachable,
            }
        } else {
            const take: usize = @intCast(@abs(@as(i128, n)));
            if (total == 0) {
                try out.arrayLen(0);
                return;
            }
            try out.arrayLen(take);
            var seed = c.randomSeed(srv);
            var i: usize = 0;
            while (i < take) : (i += 1) {
                var member: ?[]const u8 = null;
                switch (c.GarnetApi.setRandomMember(sess, key, seed, &member)) {
                    .found => {
                        if (member) |m| try out.bulk(m) else try out.nil();
                    },
                    .not_found, .wrong_type => try out.nil(),
                    else => unreachable,
                }
                seed +%= 0x9e3779b97f4a7c15;
            }
        }
    } else {
        var member: ?[]const u8 = null;
        switch (c.GarnetApi.setRandomMember(sess, key, c.randomSeed(srv), &member)) {
            .found => {
                if (member) |m| try out.bulk(m) else try out.nil();
            },
            .not_found => try out.nil(),
            .wrong_type => try c.wrongType(out),
            else => unreachable,
        }
    }
}

fn handleMove(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    switch (try c.GarnetApi.setMove(sess, args[1], args[2], args[3])) {
        .moved, .no_op => try out.int(1),
        .absent => try out.int(0),
        .wrong_type => try c.wrongType(out),
    }
}

fn handleInterCard(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const numkeys = util.parseInt(args[1]) catch {
        try c.integerErr(out);
        return;
    };
    if (numkeys <= 0 or @as(usize, @intCast(numkeys)) + 2 > args.len) {
        try out.err("ERR numkeys should be greater than 0");
        return;
    }
    const nk: usize = @intCast(numkeys);
    var limit: usize = 0;
    var i: usize = 2 + nk;
    while (i < args.len) : (i += 1) {
        if (c.eqi(args[i], "LIMIT") and i + 1 < args.len) {
            i += 1;
            const n = util.parseInt(args[i]) catch {
                try c.integerErr(out);
                return;
            };
            if (n < 0) {
                try out.err("ERR LIMIT can't be negative");
                return;
            }
            limit = @intCast(n);
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    var result = (try computeSetOp(srv, sess, args[2 .. 2 + nk], .inter, out)) orelse return;
    defer result.deinit(srv.gpa);
    var n = result.members.len;
    if (limit > 0 and n > limit) n = limit;
    try out.int(@intCast(n));
}

fn handleScan(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const cursor = util.parseUint(args[2]) catch {
        try out.err("ERR invalid cursor");
        return;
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
                return;
            };
            count = if (n <= 0) 10 else @intCast(n);
        } else {
            try c.syntaxErr(out);
            return;
        }
    }
    const key = args[1];
    var total: usize = 0;
    switch (c.GarnetApi.setLen(sess, key, &total)) {
        .not_found => {
            try out.arrayLen(2);
            try out.bulk("0");
            try out.arrayLen(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }

    var matched: std.ArrayList([]const u8) = .empty;
    defer matched.deinit(srv.gpa);
    var buf: [64][]const u8 = undefined;
    var cur: u64 = cursor;
    while (true) {
        const remaining = count - matched.items.len;
        const limit = @min(remaining, buf.len);
        var page = c.SetMembersPage{};
        switch (c.GarnetApi.setMembersPage(sess, key, cur, buf[0..limit], &page)) {
            .found => {},
            .not_found => {
                cur = 0;
                break;
            },
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            else => unreachable,
        }
        for (page.members) |member| {
            if (pattern.len != 1 or pattern[0] != '*') {
                if (!util.globMatch(pattern, member)) continue;
            }
            try matched.append(srv.gpa, member);
        }
        cur = page.next_cursor;
        if (cur == 0 or matched.items.len >= count) break;
    }
    var cbuf: [24]u8 = undefined;
    const cs = std.fmt.bufPrint(&cbuf, "{d}", .{cur}) catch unreachable;
    try out.arrayLen(2);
    try out.bulk(cs);
    try out.arrayLen(matched.items.len);
    for (matched.items) |member| try out.bulk(member);
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    var sess = c.openSession(srv, cl, c.nowMs(srv));
    switch (id) {
        .SINTER, .SUNION, .SDIFF, .SINTERSTORE, .SUNIONSTORE, .SDIFFSTORE => {
            return try handleSetOp(srv, &sess, id, args, out);
        },
        .SADD => try handleAdd(srv, &sess, args, out),
        .SREM => try handleRem(srv, &sess, args, out),
        .SMEMBERS => try handleMembers(srv, &sess, args, out),
        .SISMEMBER => try handleIsMember(srv, &sess, args, out),
        .SMISMEMBER => try handleMIsMember(srv, &sess, args, out),
        .SCARD => try handleCard(srv, &sess, args, out),
        .SPOP => try handlePop(srv, &sess, cl, args, out),
        .SRANDMEMBER => try handleRandMember(srv, &sess, args, out),
        .SMOVE => try handleMove(srv, &sess, args, out),
        .SINTERCARD => try handleInterCard(srv, &sess, args, out),
        .SSCAN => try handleScan(srv, &sess, args, out),
        else => return false,
    }
    return true;
}
