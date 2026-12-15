//! Command dispatch pipeline: validation, authentication, pub/sub mode gates,
//! MULTI/EXEC transactions, WATCH checks, handler chaining, statistics and AOF.

const std = @import("std");
const server = @import("server.zig");
const resp = @import("resp.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");
const cmd_string = @import("cmd_string.zig");
const cmd_key = @import("cmd_key.zig");
const cmd_list = @import("cmd_list.zig");
const cmd_hash = @import("cmd_hash.zig");
const cmd_set = @import("cmd_set.zig");
const cmd_zset = @import("cmd_zset.zig");
const cmd_pubsub = @import("cmd_pubsub.zig");
const cmd_server = @import("cmd_server.zig");

const Server = server.Server;
const Client = server.Client;
const Out = resp.Out;
const Allocator = std.mem.Allocator;

pub fn dispatchLocked(srv: *Server, cl: *Client, args: []const []const u8, out: *Out) void {
    const start_len = out.buf.items.len;
    dispatchInner(srv, cl, args, out, false) catch |err| {
        out.buf.shrinkRetainingCapacity(start_len);
        out.errFmt("ERR internal error: {s}", .{@errorName(err)}) catch {};
    };
}

fn dupArgs(alloc: Allocator, args: []const []const u8) ![][]u8 {
    const owned = try alloc.alloc([]u8, args.len);
    var initialized: usize = 0;
    errdefer {
        for (owned[0..initialized]) |a| alloc.free(a);
        alloc.free(owned);
    }
    for (args, 0..) |a, i| {
        owned[i] = try alloc.dupe(u8, a);
        initialized += 1;
    }
    return owned;
}

fn freeArgs(alloc: Allocator, args: [][]u8) void {
    for (args) |a| alloc.free(a);
    alloc.free(args);
}

fn clearMultiQueue(srv: *Server, cl: *Client) void {
    for (cl.multi_queue.items) |q| freeArgs(srv.gpa, q.args);
    cl.multi_queue.clearRetainingCapacity();
}

fn clearWatched(srv: *Server, cl: *Client) void {
    for (cl.watched.items) |w| srv.gpa.free(w.key);
    cl.watched.clearRetainingCapacity();
}

fn eq(cmd: []const u8, comptime name: []const u8) bool {
    return std.mem.eql(u8, cmd, name);
}

fn isAllowedInPubSub(cmd: []const u8) bool {
    return eq(cmd, "SUBSCRIBE") or eq(cmd, "UNSUBSCRIBE") or eq(cmd, "PSUBSCRIBE") or
        eq(cmd, "PUNSUBSCRIBE") or eq(cmd, "PING") or eq(cmd, "QUIT") or eq(cmd, "RESET");
}

fn notQueued(cmd: []const u8) bool {
    return eq(cmd, "MULTI") or eq(cmd, "EXEC") or eq(cmd, "DISCARD") or
        eq(cmd, "WATCH") or eq(cmd, "RESET") or eq(cmd, "QUIT");
}

fn dispatchHandlers(srv: *Server, cl: *Client, cmd: []const u8, args: []const []const u8, out: *Out) !bool {
    if (try cmd_string.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_key.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_list.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_hash.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_set.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_zset.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_pubsub.dispatch(srv, cl, cmd, args, out)) return true;
    if (try cmd_server.dispatch(srv, cl, cmd, args, out)) return true;
    return false;
}

fn setLastCmd(srv: *Server, cl: *Client, raw: []const u8) void {
    const copy = srv.gpa.dupe(u8, raw) catch return;
    if (cl.last_cmd) |old| srv.gpa.free(old);
    cl.last_cmd = copy;
}

fn dispatchInner(srv: *Server, cl: *Client, args: []const []const u8, out: *Out, from_exec: bool) !void {
    if (args.len == 0) return;
    const raw_cmd = args[0];
    var name_buf: [64]u8 = undefined;
    var cmd: []const u8 = raw_cmd;
    if (raw_cmd.len <= name_buf.len) {
        for (raw_cmd, 0..) |ch, i| name_buf[i] = std.ascii.toUpper(ch);
        cmd = name_buf[0..raw_cmd.len];
    }

    const spec = (if (cmd.len <= name_buf.len) specs.find(cmd) else null) orelse {
        if (cl.in_multi and !from_exec) cl.multi_error = true;
        try out.errFmt("ERR unknown command '{s}', with args beginning with: ", .{raw_cmd});
        return;
    };

    const argc: i32 = @intCast(args.len);
    const arity_ok = if (spec.arity > 0) argc == spec.arity else argc >= -spec.arity;
    if (!arity_ok) {
        if (cl.in_multi and !from_exec) cl.multi_error = true;
        try out.errFmt("ERR wrong number of arguments for '{s}' command", .{raw_cmd});
        return;
    }

    if (!cl.authed and !(eq(cmd, "AUTH") or eq(cmd, "HELLO") or eq(cmd, "QUIT") or eq(cmd, "RESET"))) {
        try out.err("NOAUTH Authentication required.");
        return;
    }

    if (cl.isInPubSub() and cl.proto < 3 and !isAllowedInPubSub(cmd)) {
        try out.errFmt("ERR Can't execute '{s}': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context", .{raw_cmd});
        return;
    }

    if (cl.in_multi and !from_exec and !notQueued(cmd)) {
        const owned = try dupArgs(srv.gpa, args);
        errdefer freeArgs(srv.gpa, owned);
        try cl.multi_queue.append(srv.gpa, .{ .args = owned });
        setLastCmd(srv, cl, raw_cmd);
        try out.simple("QUEUED");
        return;
    }

    // ---- transaction control ----
    if (eq(cmd, "MULTI")) {
        setLastCmd(srv, cl, raw_cmd);
        if (cl.in_multi) {
            try out.err("ERR MULTI calls can not be nested");
            return;
        }
        cl.in_multi = true;
        cl.multi_error = false;
        try out.ok();
        srv.commands_processed += 1;
        return;
    }

    if (eq(cmd, "DISCARD")) {
        setLastCmd(srv, cl, raw_cmd);
        if (!cl.in_multi) {
            try out.err("ERR DISCARD without MULTI");
            return;
        }
        clearMultiQueue(srv, cl);
        clearWatched(srv, cl);
        cl.in_multi = false;
        cl.multi_error = false;
        try out.ok();
        srv.commands_processed += 1;
        return;
    }

    if (eq(cmd, "EXEC")) {
        setLastCmd(srv, cl, raw_cmd);
        if (!cl.in_multi) {
            try out.err("ERR EXEC without MULTI");
            return;
        }
        if (cl.multi_error) {
            clearMultiQueue(srv, cl);
            clearWatched(srv, cl);
            cl.in_multi = false;
            cl.multi_error = false;
            try out.err("EXECABORT Transaction discarded because of previous errors.");
            return;
        }
        // Check WATCHed keys.
        const now = Server.nowMs(srv.io);
        var aborted = false;
        for (cl.watched.items) |w| {
            const db = srv.store.db(w.db);
            if (db.watchVersion(w.key, now) != w.version) {
                aborted = true;
                break;
            }
        }
        if (aborted) {
            clearMultiQueue(srv, cl);
            clearWatched(srv, cl);
            cl.in_multi = false;
            cl.multi_error = false;
            try out.nilArray();
            srv.commands_processed += 1;
            return;
        }
        clearWatched(srv, cl);
        cl.in_multi = false;
        cl.multi_error = false;
        var queue = cl.multi_queue;
        cl.multi_queue = .empty;
        defer {
            for (queue.items) |q| freeArgs(srv.gpa, q.args);
            queue.deinit(srv.gpa);
        }
        try out.arrayLen(queue.items.len);
        for (queue.items) |q| {
            const nested_start = out.buf.items.len;
            dispatchInner(srv, cl, q.args, out, true) catch |err| {
                out.buf.shrinkRetainingCapacity(nested_start);
                out.errFmt("ERR internal error: {s}", .{@errorName(err)}) catch {};
            };
        }
        return;
    }

    if (eq(cmd, "WATCH")) {
        setLastCmd(srv, cl, raw_cmd);
        if (cl.in_multi) {
            try out.err("ERR WATCH inside MULTI is not allowed");
            return;
        }
        const now = Server.nowMs(srv.io);
        for (args[1..]) |key| {
            const db = srv.store.db(cl.db);
            const key_copy = try srv.gpa.dupe(u8, key);
            errdefer srv.gpa.free(key_copy);
            try cl.watched.append(srv.gpa, .{
                .db = cl.db,
                .key = key_copy,
                .version = db.watchVersion(key, now),
            });
        }
        try out.ok();
        srv.commands_processed += 1;
        return;
    }

    if (eq(cmd, "UNWATCH")) {
        setLastCmd(srv, cl, raw_cmd);
        clearWatched(srv, cl);
        try out.ok();
        srv.commands_processed += 1;
        return;
    }

    // ---- regular command execution ----
    const started = out.buf.items.len;
    const handled = try dispatchHandlers(srv, cl, cmd, args, out);
    if (!handled) {
        try out.errFmt("ERR unknown command '{s}'", .{raw_cmd});
        return;
    }
    setLastCmd(srv, cl, raw_cmd);
    srv.commands_processed += 1;

    if (spec.isWrite() and !spec.manual_aof) {
        const produced = out.buf.items[started..];
        if (produced.len == 0 or produced[0] != '-') {
            srv.aofLog(cl.db, args);
        }
    }
}
