//! Pub/Sub commands.

const std = @import("std");
const c = @import("cmd_common.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;

pub fn dispatch(srv: *Server, cl: *Client, cmd: []const u8, args: []const []const u8, out: *Out) !bool {
    if (c.eqi(cmd, "SUBSCRIBE")) {
        for (args[1..]) |channel| {
            _ = try srv.pubsubSubscribe(cl, channel);
            try out.arrayLen(3);
            try out.bulk("subscribe");
            try out.bulk(channel);
            try out.int(@intCast(cl.subCount()));
        }
        return true;
    }

    if (c.eqi(cmd, "PSUBSCRIBE")) {
        for (args[1..]) |pattern| {
            _ = try srv.pubsubPsubscribe(cl, pattern);
            try out.arrayLen(3);
            try out.bulk("psubscribe");
            try out.bulk(pattern);
            try out.int(@intCast(cl.subCount()));
        }
        return true;
    }

    if (c.eqi(cmd, "UNSUBSCRIBE")) {
        if (args.len == 1) {
            if (cl.sub_channels.items.len == 0) {
                try out.arrayLen(3);
                try out.bulk("unsubscribe");
                try out.nil();
                try out.int(@intCast(cl.subCount()));
                return true;
            }
            while (cl.sub_channels.items.len > 0) {
                const name = try srv.gpa.dupe(u8, cl.sub_channels.items[0]);
                defer srv.gpa.free(name);
                _ = srv.pubsubUnsubscribe(cl, name);
                try out.arrayLen(3);
                try out.bulk("unsubscribe");
                try out.bulk(name);
                try out.int(@intCast(cl.subCount()));
            }
        } else {
            for (args[1..]) |channel| {
                _ = srv.pubsubUnsubscribe(cl, channel);
                try out.arrayLen(3);
                try out.bulk("unsubscribe");
                try out.bulk(channel);
                try out.int(@intCast(cl.subCount()));
            }
        }
        return true;
    }

    if (c.eqi(cmd, "PUNSUBSCRIBE")) {
        if (args.len == 1) {
            if (cl.sub_patterns.items.len == 0) {
                try out.arrayLen(3);
                try out.bulk("punsubscribe");
                try out.nil();
                try out.int(@intCast(cl.subCount()));
                return true;
            }
            while (cl.sub_patterns.items.len > 0) {
                const name = try srv.gpa.dupe(u8, cl.sub_patterns.items[0]);
                defer srv.gpa.free(name);
                _ = srv.pubsubPunsubscribe(cl, name);
                try out.arrayLen(3);
                try out.bulk("punsubscribe");
                try out.bulk(name);
                try out.int(@intCast(cl.subCount()));
            }
        } else {
            for (args[1..]) |pattern| {
                _ = srv.pubsubPunsubscribe(cl, pattern);
                try out.arrayLen(3);
                try out.bulk("punsubscribe");
                try out.bulk(pattern);
                try out.int(@intCast(cl.subCount()));
            }
        }
        return true;
    }

    if (c.eqi(cmd, "PUBLISH")) {
        const receivers = srv.pubsubPublish(args[1], args[2]);
        try out.int(@intCast(receivers));
        return true;
    }

    if (c.eqi(cmd, "PUBSUB")) {
        if (args.len < 2) {
            try out.err("ERR wrong number of arguments for 'pubsub' command");
            return true;
        }
        if (c.eqi(args[1], "CHANNELS")) {
            const pattern: []const u8 = if (args.len >= 3) args[2] else "*";
            if (args.len > 3) {
                try c.syntaxErr(out);
                return true;
            }
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(srv.gpa);
            var it = srv.pubsub_channels.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.items.len == 0) continue;
                if (pattern.len != 1 or pattern[0] != '*') {
                    if (!util.globMatch(pattern, e.key_ptr.*)) continue;
                }
                try names.append(srv.gpa, e.key_ptr.*);
            }
            try out.arrayLen(names.items.len);
            for (names.items) |n| try out.bulk(n);
            return true;
        }
        if (c.eqi(args[1], "NUMSUB")) {
            try out.arrayLen((args.len - 2) * 2);
            for (args[2..]) |channel| {
                try out.bulk(channel);
                var n: i64 = 0;
                if (srv.pubsub_channels.getPtr(channel)) |list| n = @intCast(list.items.len);
                try out.int(n);
            }
            return true;
        }
        if (c.eqi(args[1], "NUMPAT")) {
            if (args.len != 2) {
                try c.syntaxErr(out);
                return true;
            }
            try out.int(@intCast(srv.pubsub_patterns.count()));
            return true;
        }
        try out.err("ERR Unknown PUBSUB subcommand or wrong number of arguments for the given subcommand");
        return true;
    }

    return false;
}
