//! Connection, server administration and introspection commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;
const Allocator = c.Allocator;

fn processId() i64 {
    const builtin = @import("builtin");
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .macos => @intCast(std.c.getpid()),
        else => 0,
    };
}

fn upperCopy(buf: []u8, s: []const u8) []const u8 {
    if (s.len > buf.len) return s;
    for (s, 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    return buf[0..s.len];
}

fn percentEncode(alloc: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (s) |ch| {
        if (ch <= 32 or ch == '%' or ch >= 127) {
            try out.print(alloc, "%{X:0>2}", .{ch});
        } else {
            try out.append(alloc, ch);
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn writeCommandInfo(out: *Out, spec: *const specs.Spec) !void {
    try out.arrayLen(6);
    try out.bulk(spec.name);
    try out.int(spec.arity);
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, spec.flags, ' ');
    while (it.next()) |_| count += 1;
    try out.arrayLen(count);
    var it2 = std.mem.tokenizeScalar(u8, spec.flags, ' ');
    while (it2.next()) |flag| try out.simple(flag);
    try out.int(0);
    try out.int(0);
    try out.int(0);
}

fn infoAppend(buf: *std.ArrayList(u8), alloc: Allocator, srv: *Server, cl: *Client, section_filter: ?[]const u8) !void {
    const now = c.nowMs(srv);
    const uptime_ms = now - srv.start_ms;
    const uptime_s = @divFloor(uptime_ms, 1000);
    const want = struct {
        fn f(filter: ?[]const u8, name: []const u8) bool {
            const flt = filter orelse return true;
            if (c.eqi(flt, "all") or c.eqi(flt, "default") or c.eqi(flt, "everything")) return true;
            return c.eqi(flt, name);
        }
    }.f;
    if (want(section_filter, "Server")) {
        try buf.print(alloc, "# Server\r\n", .{});
        try buf.print(alloc, "redis_version:7.2.0\r\n", .{});
        try buf.print(alloc, "zarnet_version:0.1.0\r\n", .{});
        try buf.print(alloc, "redis_mode:standalone\r\n", .{});
        try buf.print(alloc, "arch_bits:{d}\r\n", .{@bitSizeOf(usize)});
        try buf.print(alloc, "process_id:{d}\r\n", .{processId()});
        try buf.print(alloc, "tcp_port:{d}\r\n", .{srv.cfg.port});
        try buf.print(alloc, "uptime_in_seconds:{d}\r\n", .{uptime_s});
        try buf.print(alloc, "uptime_in_days:{d}\r\n", .{@divFloor(uptime_s, 86400)});
        try buf.print(alloc, "os:Zig {s}\r\n", .{@tagName(@import("builtin").os.tag)});
    }
    if (want(section_filter, "Clients")) {
        try buf.print(alloc, "# Clients\r\n", .{});
        try buf.print(alloc, "connected_clients:{d}\r\n", .{srv.clientCount()});
        try buf.print(alloc, "blocked_clients:0\r\n", .{});
    }
    if (want(section_filter, "Memory")) {
        try buf.print(alloc, "# Memory\r\n", .{});
        try buf.print(alloc, "used_memory:0\r\n", .{});
        try buf.print(alloc, "maxmemory:0\r\n", .{});
        try buf.print(alloc, "maxmemory_policy:noeviction\r\n", .{});
    }
    if (want(section_filter, "Persistence")) {
        try buf.print(alloc, "# Persistence\r\n", .{});
        try buf.print(alloc, "loading:0\r\n", .{});
        try buf.print(alloc, "rdb_changes_since_last_save:0\r\n", .{});
        try buf.print(alloc, "rdb_bgsave_in_progress:0\r\n", .{});
        try buf.print(alloc, "rdb_last_save_time:{d}\r\n", .{@divFloor(srv.lastsave_ms.load(.monotonic), 1000)});
        try buf.print(alloc, "aof_enabled:{d}\r\n", .{if (srv.cfg.appendonly) @as(u8, 1) else @as(u8, 0)});
        try buf.print(alloc, "aof_rewrite_in_progress:0\r\n", .{});
        try buf.print(alloc, "aof_last_bgrewrite_status:ok\r\n", .{});
        try buf.print(alloc, "aof_last_write_status:ok\r\n", .{});
    }
    if (want(section_filter, "Stats")) {
        try buf.print(alloc, "# Stats\r\n", .{});
        try buf.print(alloc, "total_connections_received:{d}\r\n", .{srv.connections_received.load(.monotonic)});
        try buf.print(alloc, "total_commands_processed:{d}\r\n", .{srv.commands_processed.load(.monotonic)});
        try buf.print(alloc, "expired_keys:{d}\r\n", .{srv.expired_keys.load(.monotonic)});
        try buf.print(alloc, "keyspace_hits:{d}\r\n", .{srv.keyspace_hits.load(.monotonic)});
        try buf.print(alloc, "keyspace_misses:{d}\r\n", .{srv.keyspace_misses.load(.monotonic)});
        try buf.print(alloc, "network_input_bytes:{d}\r\n", .{srv.network_input_bytes.load(.monotonic)});
        try buf.print(alloc, "network_output_bytes:{d}\r\n", .{srv.network_output_bytes.load(.monotonic)});
        try buf.print(alloc, "slow_client_disconnects:{d}\r\n", .{srv.slow_client_disconnects.load(.monotonic)});
        try buf.print(alloc, "rejected_connections:0\r\n", .{});
        try buf.print(alloc, "pubsub_channels:{d}\r\n", .{srv.pubsubChannelCount()});
        try buf.print(alloc, "pubsub_patterns:{d}\r\n", .{srv.pubsubPatternCount()});
    }
    if (want(section_filter, "Replication")) {
        try buf.print(alloc, "# Replication\r\n", .{});
        try buf.print(alloc, "role:master\r\n", .{});
        try buf.print(alloc, "connected_slaves:0\r\n", .{});
        try buf.print(alloc, "master_repl_offset:0\r\n", .{});
    }
    if (want(section_filter, "CPU")) {
        try buf.print(alloc, "# CPU\r\n", .{});
        try buf.print(alloc, "used_cpu_sys:0.000000\r\n", .{});
        try buf.print(alloc, "used_cpu_user:0.000000\r\n", .{});
    }
    if (want(section_filter, "Keyspace")) {
        try buf.print(alloc, "# Keyspace\r\n", .{});
        var sess = c.openSession(srv, cl, now);
        const api = c.GarnetApi;
        var idx: usize = 0;
        while (idx < api.dbCount(&sess)) : (idx += 1) {
            var st: c.DbStats = .{};
            if (api.dbStats(&sess, @intCast(idx), &st) != .found) continue;
            if (st.keys == 0) continue;
            try buf.print(alloc, "db{d}:keys={d},expires={d},avg_ttl=0\r\n", .{ idx, st.keys, st.expires });
        }
    }
}

fn configGetPair(srv: *Server, alloc: Allocator, key: []const u8) !?[]u8 {
    if (c.eqi(key, "port")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.cfg.port});
    if (c.eqi(key, "bind")) return try alloc.dupe(u8, srv.cfg.bind);
    if (c.eqi(key, "dir")) return try alloc.dupe(u8, srv.cfg.dir);
    if (c.eqi(key, "databases")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.cfg.databases});
    if (c.eqi(key, "appendonly")) return try alloc.dupe(u8, if (srv.cfg.appendonly) "yes" else "no");
    if (c.eqi(key, "appendfilename")) return try alloc.dupe(u8, srv.cfg.appendfilename);
    if (c.eqi(key, "client-output-buffer-limit-hard")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.cfg.client_output_buffer_hard_limit});
    if (c.eqi(key, "client-output-buffer-limit-soft")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.cfg.client_output_buffer_soft_limit});
    if (c.eqi(key, "client-output-buffer-limit-soft-seconds")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.cfg.client_output_buffer_soft_seconds});
    if (c.eqi(key, "requirepass")) return try srv.requirepassValue(alloc);
    if (c.eqi(key, "maxmemory")) return try alloc.dupe(u8, "0");
    if (c.eqi(key, "maxmemory-policy")) return try alloc.dupe(u8, "noeviction");
    if (c.eqi(key, "timeout")) return try alloc.dupe(u8, "0");
    if (c.eqi(key, "save")) return try alloc.dupe(u8, "");
    if (c.eqi(key, "appendfsync")) return try alloc.dupe(u8, "everysec");
    if (c.eqi(key, "slowlog-log-slower-than")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.getSlowlogLogSlowerThan()});
    if (c.eqi(key, "slowlog-max-len")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.getSlowlogMaxLen()});
    if (c.eqi(key, "latency-monitor-threshold")) return try std.fmt.allocPrint(alloc, "{d}", .{srv.getLatencyMonitorThreshold()});
    if (c.eqi(key, "latency-tracking")) return try alloc.dupe(u8, if (srv.getLatencyTracking()) "yes" else "no");
    return null;
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    switch (id) {
        .PING => {
            if (args.len > 2) {
                try out.err("ERR wrong number of arguments for 'ping' command");
                return true;
            }
            if (cl.isInPubSub() and cl.proto < 3) {
                try out.arrayLen(2);
                try out.bulk("pong");
                try out.bulk(if (args.len == 2) args[1] else "");
                return true;
            }
            if (args.len == 2) try out.bulk(args[1]) else try out.simple("PONG");
            return true;
        },

        .ECHO => {
            try out.bulk(args[1]);
            return true;
        },

        .QUIT => {
            try out.ok();
            cl.closing = true;
            return true;
        },

        .AUTH => {
            const pass = if (args.len == 2) args[1] else blk: {
                if (!c.eqi(args[1], "default")) {
                    try out.err("WRONGPASS invalid username-password pair or user is disabled.");
                    return true;
                }
                break :blk args[2];
            };
            if (args.len > 3) {
                try out.err("ERR wrong number of arguments for 'auth' command");
                return true;
            }
            switch (srv.checkPassword(pass)) {
                .ok => {
                    cl.meta_mu.lockUncancelable(srv.io);
                    cl.authed = true;
                    cl.meta_mu.unlock(srv.io);
                    try out.ok();
                },
                .not_configured => try out.err("ERR AUTH <password> called without any password configured for the default user. Are you sure your configuration is correct?"),
                .wrong => try out.err("WRONGPASS invalid username-password pair or user is disabled."),
            }
            return true;
        },

        .HELLO => {
            var new_proto: u8 = cl.proto;
            var auth_user: ?[]const u8 = null;
            var auth_pass: ?[]const u8 = null;
            var setname: ?[]const u8 = null;
            var i: usize = 1;
            if (i < args.len) {
                const p = util.parseInt(args[i]) catch {
                    try out.err("NOPROTO unsupported protocol version");
                    return true;
                };
                if (p != 2 and p != 3) {
                    try out.err("NOPROTO unsupported protocol version");
                    return true;
                }
                new_proto = @intCast(p);
                i += 1;
            }
            while (i < args.len) {
                if (c.eqi(args[i], "AUTH") and i + 2 < args.len) {
                    auth_user = args[i + 1];
                    auth_pass = args[i + 2];
                    i += 3;
                } else if (c.eqi(args[i], "SETNAME") and i + 1 < args.len) {
                    setname = args[i + 1];
                    i += 2;
                } else {
                    try out.errFmt("ERR Syntax error in HELLO option '{s}'", .{args[i]});
                    return true;
                }
            }
            if (auth_pass) |ap| {
                const user_ok = if (auth_user) |u| c.eqi(u, "default") else true;
                if (!user_ok or srv.checkPassword(ap) != .ok) {
                    try out.err("WRONGPASS invalid username-password pair or user is disabled.");
                    return true;
                }
                cl.meta_mu.lockUncancelable(srv.io);
                cl.authed = true;
                cl.meta_mu.unlock(srv.io);
            }
            if (!cl.authed) {
                try out.err("NOAUTH HELLO must be called with the client already authenticated, otherwise the AUTH <user> <pass> option can be used to authenticate the client and select the RESP protocol version at the same time");
                return true;
            }
            var name_copy: ?[]u8 = null;
            if (setname) |n| name_copy = try srv.gpa.dupe(u8, n);
            cl.meta_mu.lockUncancelable(srv.io);
            if (name_copy) |copy| {
                if (cl.name) |old| srv.gpa.free(old);
                cl.name = copy;
            }
            cl.proto = new_proto;
            cl.meta_mu.unlock(srv.io);
            out.proto = new_proto;
            try out.mapLen(7);
            try out.bulk("server");
            try out.bulk("redis");
            try out.bulk("version");
            try out.bulk("7.2.0");
            try out.bulk("proto");
            try out.int(new_proto);
            try out.bulk("id");
            try out.int(@intCast(cl.id));
            try out.bulk("mode");
            try out.bulk("standalone");
            try out.bulk("role");
            try out.bulk("master");
            try out.bulk("modules");
            try out.arrayLen(0);
            return true;
        },

        .RESET => {
            // Lock order: drop subscriptions first under pubsub_mu, then clear
            // client metadata under meta_mu; never hold meta_mu while locking
            // pubsub_mu.
            srv.pubsubClearClient(cl);
            const authed_after_reset = !srv.requiresAuth();
            cl.meta_mu.lockUncancelable(srv.io);
            // Discard transaction state.
            for (cl.multi_queue.items) |q| {
                for (q.args) |a| srv.gpa.free(a);
                srv.gpa.free(q.args);
            }
            cl.multi_queue.clearRetainingCapacity();
            cl.in_multi = false;
            cl.multi_error = false;
            for (cl.watched.items) |w| srv.gpa.free(w.key);
            cl.watched.clearRetainingCapacity();
            if (cl.name) |n| {
                srv.gpa.free(n);
                cl.name = null;
            }
            cl.db = 0;
            cl.proto = 2;
            cl.authed = authed_after_reset;
            cl.meta_mu.unlock(srv.io);
            try out.simple("RESET");
            return true;
        },

        .CLIENT => {
            const sub = args[1];
            if (c.eqi(sub, "SETNAME") and args.len == 3) {
                const copy = try srv.gpa.dupe(u8, args[2]);
                cl.meta_mu.lockUncancelable(srv.io);
                if (cl.name) |old| srv.gpa.free(old);
                cl.name = copy;
                cl.meta_mu.unlock(srv.io);
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "GETNAME") and args.len == 2) {
                if (cl.name) |n| try out.bulk(n) else try out.nil();
                return true;
            }
            if (c.eqi(sub, "ID") and args.len == 2) {
                try out.int(@intCast(cl.id));
                return true;
            }
            if (c.eqi(sub, "INFO") and args.len == 2) {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(srv.gpa);
                try buf.print(srv.gpa, "id={d} addr=127.0.0.1:0 name={s} db={d} sub={d} psub={d} multi={d} resp={d} cmd={s} lib-name= lib-ver=\n", .{
                    cl.id,
                    cl.name orelse "",
                    cl.db,
                    cl.sub_channels.items.len,
                    cl.sub_patterns.items.len,
                    if (cl.in_multi) @as(i64, @intCast(cl.multi_queue.items.len)) else @as(i64, -1),
                    cl.proto,
                    cl.last_cmd orelse "",
                });
                try out.bulk(buf.items);
                return true;
            }
            if (c.eqi(sub, "LIST")) {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(srv.gpa);
                const now = c.nowMs(srv);
                srv.clients_mu.lockUncancelable(srv.io);
                defer srv.clients_mu.unlock(srv.io);
                for (srv.clients.items) |other| {
                    // Snapshot subscription counts under pubsub_mu first; then hold
                    // the target's meta_mu while formatting so name/last_cmd
                    // slices cannot be freed concurrently.
                    srv.pubsub_mu.lockUncancelable(srv.io);
                    const sub_n = other.sub_channels.items.len;
                    const psub_n = other.sub_patterns.items.len;
                    srv.pubsub_mu.unlock(srv.io);
                    other.meta_mu.lockUncancelable(srv.io);
                    const res = buf.print(srv.gpa, "id={d} addr=127.0.0.1:0 name={s} db={d} sub={d} psub={d} multi={d} resp={d} age={d} cmd={s}\n", .{
                        other.id,
                        other.name orelse "",
                        other.db,
                        sub_n,
                        psub_n,
                        if (other.in_multi) @as(i64, @intCast(other.multi_queue.items.len)) else @as(i64, -1),
                        other.proto,
                        @divFloor(now - other.connected_at_ms, 1000),
                        other.last_cmd orelse "",
                    });
                    other.meta_mu.unlock(srv.io);
                    try res;
                }
                try out.bulk(buf.items);
                return true;
            }
            if (c.eqi(sub, "SETINFO") and args.len == 4) {
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "MAINT_NOTIFICATIONS") and args.len >= 3) {
                // Redis 8 client maintenance notifications: accepted as a no-op.
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "GETREDIR") and args.len == 2) {
                try out.int(-1);
                return true;
            }
            if ((c.eqi(sub, "NO-EVICT") or c.eqi(sub, "NO-TOUCH")) and args.len == 3) {
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "REPLY") and args.len == 3) {
                if (c.eqi(args[2], "ON")) {
                    try out.ok();
                } else if (c.eqi(args[2], "OFF")) {
                    // Not supported precisely; still report OK without suppressing.
                    try out.ok();
                } else try c.syntaxErr(out);
                return true;
            }
            try out.errFmt("ERR Unknown CLIENT subcommand or wrong number of arguments for '{s}'", .{sub});
            return true;
        },

        .CONFIG => {
            const sub = args[1];
            if (c.eqi(sub, "GET") and args.len >= 3) {
                const patterns = args[2..];
                const ConfigPair = struct { key: []const u8, value: []u8 };
                var pairs: std.ArrayList(ConfigPair) = .empty;
                defer {
                    for (pairs.items) |p| srv.gpa.free(p.value);
                    pairs.deinit(srv.gpa);
                }
                const all_keys = [_][]const u8{ "port", "bind", "dir", "databases", "appendonly", "appendfilename", "client-output-buffer-limit-hard", "client-output-buffer-limit-soft", "client-output-buffer-limit-soft-seconds", "requirepass", "maxmemory", "maxmemory-policy", "timeout", "save", "appendfsync", "slowlog-log-slower-than", "slowlog-max-len", "latency-monitor-threshold", "latency-tracking" };
                for (all_keys) |k| {
                    var matched = false;
                    for (patterns) |p| {
                        if (util.globMatch(p, k)) {
                            matched = true;
                            break;
                        }
                    }
                    if (!matched) continue;
                    if (try configGetPair(srv, srv.gpa, k)) |v| {
                        try pairs.append(srv.gpa, .{ .key = k, .value = v });
                    }
                }
                try out.mapLen(pairs.items.len);
                for (pairs.items) |p| {
                    try out.bulk(p.key);
                    try out.bulk(p.value);
                }
                return true;
            }
            if (c.eqi(sub, "SET") and args.len == 4) {
                const param = args[2];
                const value = args[3];
                if (c.eqi(param, "requirepass")) {
                    try srv.setRequirepass(value);
                    try out.ok();
                    return true;
                }
                if (c.eqi(param, "slowlog-log-slower-than")) {
                    const v = util.parseInt(value) catch {
                        try out.errFmt("ERR Invalid argument '{s}' for CONFIG SET '{s}'", .{ value, param });
                        return true;
                    };
                    srv.setSlowlogLogSlowerThan(v);
                    try out.ok();
                    return true;
                }
                if (c.eqi(param, "slowlog-max-len")) {
                    const v = util.parseInt(value) catch {
                        try out.errFmt("ERR Invalid argument '{s}' for CONFIG SET '{s}'", .{ value, param });
                        return true;
                    };
                    if (v < 0) {
                        try out.errFmt("ERR Invalid argument '{s}' for CONFIG SET '{s}': must be a non-negative integer", .{ value, param });
                        return true;
                    }
                    srv.setSlowlogMaxLen(@intCast(v));
                    try out.ok();
                    return true;
                }
                if (c.eqi(param, "latency-monitor-threshold")) {
                    const v = util.parseInt(value) catch {
                        try out.errFmt("ERR Invalid argument '{s}' for CONFIG SET '{s}'", .{ value, param });
                        return true;
                    };
                    if (v < 0) {
                        try out.errFmt("ERR Invalid argument '{s}' for CONFIG SET '{s}': must be a non-negative integer", .{ value, param });
                        return true;
                    }
                    srv.setLatencyMonitorThreshold(v);
                    try out.ok();
                    return true;
                }
                if (c.eqi(param, "latency-tracking")) {
                    if (c.eqi(value, "yes") or c.eqi(value, "1") or c.eqi(value, "true")) {
                        srv.setLatencyTracking(true);
                    } else if (c.eqi(value, "no") or c.eqi(value, "0") or c.eqi(value, "false")) {
                        srv.setLatencyTracking(false);
                    } else {
                        try out.errFmt("ERR Invalid argument '{s}' for CONFIG SET '{s}'", .{ value, param });
                        return true;
                    }
                    try out.ok();
                    return true;
                }
                if (c.eqi(param, "maxmemory") or c.eqi(param, "timeout") or c.eqi(param, "save") or c.eqi(param, "appendfsync") or c.eqi(param, "maxmemory-policy")) {
                    try out.ok();
                    return true;
                }
                try out.errFmt("ERR Unsupported CONFIG parameter: {s}", .{param});
                return true;
            }
            if (c.eqi(sub, "RESETSTAT") and args.len == 2) {
                srv.commands_processed.store(0, .monotonic);
                srv.connections_received.store(0, .monotonic);
                srv.keyspace_hits.store(0, .monotonic);
                srv.keyspace_misses.store(0, .monotonic);
                srv.expired_keys.store(0, .monotonic);
                srv.network_input_bytes.store(0, .monotonic);
                srv.network_output_bytes.store(0, .monotonic);
                srv.slow_client_disconnects.store(0, .monotonic);
                srv.clearLatencyHistogram();
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "REWRITE") and args.len == 2) {
                try out.ok();
                return true;
            }
            try out.errFmt("ERR Unknown CONFIG subcommand or wrong number of arguments for '{s}'", .{sub});
            return true;
        },

        .INFO => {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(srv.gpa);
            const filter: ?[]const u8 = if (args.len >= 2) args[1] else null;
            try infoAppend(&buf, srv.gpa, srv, cl, filter);
            try out.bulk(buf.items);
            return true;
        },

        .COMMAND => {
            if (args.len >= 2) {
                const sub = args[1];
                if (c.eqi(sub, "COUNT") and args.len == 2) {
                    try out.int(@intCast(specs.count()));
                    return true;
                }
                if (c.eqi(sub, "LIST") and args.len == 2) {
                    try out.arrayLen(specs.count());
                    for (specs.specs) |s| try out.bulk(s.name);
                    return true;
                }
                if (c.eqi(sub, "INFO")) {
                    try out.arrayLen(args.len - 2);
                    for (args[2..]) |name| {
                        var buf: [64]u8 = undefined;
                        const up = upperCopy(&buf, name);
                        if (specs.find(up)) |s| {
                            try writeCommandInfo(out, s);
                        } else try out.nilArray();
                    }
                    return true;
                }
                if (c.eqi(sub, "DOCS")) {
                    try out.mapLen(0);
                    return true;
                }
                if (c.eqi(sub, "GETKEYS") and args.len >= 3) {
                    var cbuf: [64]u8 = undefined;
                    const cname = upperCopy(&cbuf, args[2]);
                    const cr = specs.lookup(cname) orelse {
                        try out.err("ERR Invalid command specified");
                        return true;
                    };
                    const cargs = args[2..];
                    const cargc: i32 = @intCast(cargs.len);
                    const arity_ok = if (cr.spec.arity > 0) cargc == cr.spec.arity else cargc >= -cr.spec.arity;
                    if (!arity_ok) {
                        try out.err("ERR Invalid number of arguments specified for command");
                        return true;
                    }
                    const keys = cr.spec.extractKeys(srv.gpa, cargs) catch |err| switch (err) {
                        error.NoKeyArguments => {
                            try out.err("ERR The command has no key arguments");
                            return true;
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    defer srv.gpa.free(keys);
                    try out.arrayLen(keys.len);
                    for (keys) |k| try out.bulk(k);
                    return true;
                }
                try out.errFmt("ERR Unknown COMMAND subcommand '{s}'", .{sub});
                return true;
            }
            try out.arrayLen(specs.count());
            for (&specs.specs) |*s| try writeCommandInfo(out, s);
            return true;
        },

        .TIME => {
            const now = c.nowMs(srv);
            const secs = @divFloor(now, 1000);
            const micros = @mod(now, 1000) * 1000;
            try out.arrayLen(2);
            try out.bulkFmt("{d}", .{secs});
            try out.bulkFmt("{d}", .{micros});
            return true;
        },

        .SAVE => {
            srv.lastsave_ms.store(c.nowMs(srv), .monotonic);
            try out.ok();
            return true;
        },

        .BGSAVE => {
            srv.lastsave_ms.store(c.nowMs(srv), .monotonic);
            try out.simple("Background saving started");
            return true;
        },

        .LASTSAVE => {
            try out.int(@divFloor(srv.lastsave_ms.load(.monotonic), 1000));
            return true;
        },

        .SHUTDOWN => {
            if (args.len >= 2 and c.eqi(args[1], "ABORT")) {
                try out.err("ERR No shutdown in progress");
                return true;
            }
            cl.shutdown = true;
            try out.ok();
            return true;
        },

        .DEBUG => {
            try out.ok();
            return true;
        },

        .MEMORY => {
            const sub = args[1];
            if (c.eqi(sub, "USAGE") and args.len >= 3) {
                var sess = c.openSession(srv, cl, c.nowMs(srv));
                var info: c.KeyInfo = .{};
                if (c.GarnetApi.keyInfo(&sess, args[2], &info) != .found) {
                    try out.nil();
                    return true;
                }
                try out.int(@intCast(info.memory_bytes));
                return true;
            }
            if (c.eqi(sub, "DOCTOR")) {
                try out.bulk("Sam, I have no memory problems");
                return true;
            }
            if (c.eqi(sub, "PURGE")) {
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "STATS")) {
                try out.mapLen(0);
                return true;
            }
            try out.errFmt("ERR Unknown MEMORY subcommand '{s}'", .{sub});
            return true;
        },

        .OBJECT => {
            const sub = args[1];
            if ((c.eqi(sub, "ENCODING") or c.eqi(sub, "REFCOUNT") or c.eqi(sub, "IDLETIME") or c.eqi(sub, "FREQ")) and args.len == 3) {
                var sess = c.openSession(srv, cl, c.nowMs(srv));
                var info: c.KeyInfo = .{};
                if (c.GarnetApi.keyInfo(&sess, args[2], &info) != .found) {
                    try out.err("ERR no such key");
                    return true;
                }
                if (c.eqi(sub, "ENCODING")) {
                    const enc = switch (info.value_type) {
                        .string => "raw",
                        .list => "quicklist",
                        .set => "hashtable",
                        .hash => "hashtable",
                        .zset => "skiplist",
                        .none => unreachable,
                    };
                    try out.bulk(enc);
                } else try out.int(1);
                return true;
            }
            try out.errFmt("ERR Unknown OBJECT subcommand '{s}'", .{sub});
            return true;
        },

        .ROLE => {
            try out.arrayLen(3);
            try out.bulk("master");
            try out.int(0);
            try out.arrayLen(0);
            return true;
        },

        .WAIT => {
            try out.int(0);
            return true;
        },

        .LOLWUT => {
            try out.bulk("Zarnet 0.1.0 (Zig rewrite of Garnet)");
            return true;
        },

        .SLOWLOG => {
            const sub = args[1];
            if (c.eqi(sub, "GET") and args.len <= 3) {
                var count: i64 = 10;
                if (args.len == 3) {
                    count = util.parseInt(args[2]) catch {
                        try c.integerErr(out);
                        return true;
                    };
                }
                srv.slowlog_mu.lockUncancelable(srv.io);
                defer srv.slowlog_mu.unlock(srv.io);
                const total = srv.slowlog.items.len;
                var limit: usize = total;
                if (count >= 0) {
                    limit = if (count > @as(i64, @intCast(total))) total else @intCast(count);
                }
                try out.arrayLen(limit);
                var i: usize = 0;
                while (i < limit) : (i += 1) {
                    const e = srv.slowlog.items[total - 1 - i];
                    try out.arrayLen(6);
                    try out.int(@intCast(e.id));
                    try out.int(e.unix_sec);
                    try out.int(e.duration_us);
                    try out.arrayLen(e.args.len);
                    for (e.args) |a| try out.bulk(a);
                    try out.bulk(e.client_addr);
                    try out.bulk(e.client_name);
                }
                return true;
            }
            if (c.eqi(sub, "LEN") and args.len == 2) {
                srv.slowlog_mu.lockUncancelable(srv.io);
                defer srv.slowlog_mu.unlock(srv.io);
                try out.int(@intCast(srv.slowlog.items.len));
                return true;
            }
            if (c.eqi(sub, "RESET") and args.len == 2) {
                srv.slowlogClear();
                try out.ok();
                return true;
            }
            if (c.eqi(sub, "HELP") and args.len == 2) {
                const lines = [_][]const u8{
                    "SLOWLOG GET [count] -- Return top entries from the slowlog",
                    "SLOWLOG LEN -- Return the length of the slowlog",
                    "SLOWLOG RESET -- Reset the slowlog",
                    "SLOWLOG HELP -- Show this help",
                };
                try out.arrayLen(lines.len);
                for (lines) |l| try out.bulk(l);
                return true;
            }
            try out.errFmt("ERR Unknown SLOWLOG subcommand or wrong number of arguments for '{s}'", .{sub});
            return true;
        },

        .LATENCY => {
            const sub = args[1];
            if (c.eqi(sub, "HISTOGRAM")) {
                try srv.writeLatencyHistogram(out, args[2..]);
                return true;
            }
            if (c.eqi(sub, "LATEST") and args.len == 2) {
                srv.latency_mu.lockUncancelable(srv.io);
                defer srv.latency_mu.unlock(srv.io);
                try out.arrayLen(srv.latency_events.count());
                var it = srv.latency_events.iterator();
                while (it.next()) |e| {
                    const ev = e.value_ptr.*;
                    try out.arrayLen(4);
                    try out.bulk(ev.name);
                    try out.int(ev.last_ts);
                    try out.int(ev.last_latency_ms);
                    try out.int(ev.max_latency_ms);
                }
                return true;
            }
            if (c.eqi(sub, "HISTORY") and args.len == 3) {
                srv.latency_mu.lockUncancelable(srv.io);
                defer srv.latency_mu.unlock(srv.io);
                if (srv.latency_events.get(args[2])) |ev| {
                    try out.arrayLen(ev.samples.items.len);
                    for (ev.samples.items) |s| {
                        try out.arrayLen(2);
                        try out.int(s.timestamp_s);
                        try out.int(s.latency_ms);
                    }
                } else try out.arrayLen(0);
                return true;
            }
            if (c.eqi(sub, "RESET")) {
                const reset_count = if (args.len == 2)
                    srv.latencyClear()
                else
                    srv.latencyClearNames(args[2..]);
                try out.int(reset_count);
                return true;
            }
            if (c.eqi(sub, "HELP") and args.len == 2) {
                const lines = [_][]const u8{
                    "LATENCY HISTOGRAM [command ...] -- Return a cumulative distribution of latencies in the format of a histogram",
                    "LATENCY LATEST -- Return the latest latency samples for all events",
                    "LATENCY HISTORY <event> -- Return time-latency samples for an event",
                    "LATENCY RESET [event ...] -- Reset latency data for one or all events",
                    "LATENCY HELP -- Show this help",
                };
                try out.arrayLen(lines.len);
                for (lines) |l| try out.bulk(l);
                return true;
            }
            try out.errFmt("ERR Unknown LATENCY subcommand or wrong number of arguments for '{s}'", .{sub});
            return true;
        },
        else => return false,
    }
}
