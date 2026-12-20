const std = @import("std");
const server = @import("server.zig");

const usage =
    \\Zarnet - a Garnet-inspired Redis-compatible server written in Zig 0.17.1
    \\
    \\Usage: zarnet [options]
    \\
    \\Options:
    \\  -p, --port <port>            TCP port to listen on (default: 6379)
    \\  -b, --bind <address>         Address to bind (default: 127.0.0.1)
    \\      --dir <path>             Working directory for AOF (default: .)
    \\      --appendonly <yes|no>    Enable append-only file persistence
    \\      --appendfilename <name>  AOF file name (default: appendonly.aof)
    \\      --requirepass <password> Require AUTH before commands
    \\      --databases <n>          Number of logical databases (default: 16)
    \\      --client-output-buffer-limit-hard <bytes>
    \\                                Max queued client output before disconnect (default: 67108864, 0 = unlimited)
    \\      --client-output-buffer-limit-soft <bytes>
    \\                                Soft output limit (default: 8388608, 0 = disabled)
    \\      --client-output-buffer-limit-soft-seconds <seconds>
    \\                                Time above soft limit before disconnect (default: 60)
    \\  -v, --version                Print version and exit
    \\  -h, --help                   Print this help and exit
    \\
;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn parseYesNo(s: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(s, "yes") or std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1")) return true;
    if (std.ascii.eqlIgnoreCase(s, "no") or std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0")) return false;
    return null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var cfg = server.Config{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            std.debug.print("zarnet 0.1.0 (Zig {s})\n", .{@import("builtin").zig_version_string});
            return;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.port = std.fmt.parseInt(u16, args[i], 10) catch fail("error: invalid port '{s}'", .{args[i]});
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bind")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.bind = args[i];
        } else if (std.mem.eql(u8, arg, "--dir")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.dir = args[i];
        } else if (std.mem.eql(u8, arg, "--appendonly")) {
            if (i + 1 < args.len and parseYesNo(args[i + 1]) != null) {
                i += 1;
                cfg.appendonly = parseYesNo(args[i]).?;
            } else {
                cfg.appendonly = true;
            }
        } else if (std.mem.eql(u8, arg, "--appendfilename")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.appendfilename = args[i];
        } else if (std.mem.eql(u8, arg, "--requirepass")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.requirepass = args[i];
        } else if (std.mem.eql(u8, arg, "--databases")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            const n = std.fmt.parseInt(usize, args[i], 10) catch fail("error: invalid databases '{s}'", .{args[i]});
            if (n == 0 or n > 1024) fail("error: databases must be between 1 and 1024", .{});
            cfg.databases = n;
        } else if (std.mem.eql(u8, arg, "--client-output-buffer-limit-hard")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.client_output_buffer_hard_limit = std.fmt.parseInt(usize, args[i], 10) catch fail("error: invalid client-output-buffer-limit-hard '{s}'", .{args[i]});
        } else if (std.mem.eql(u8, arg, "--client-output-buffer-limit-soft")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.client_output_buffer_soft_limit = std.fmt.parseInt(usize, args[i], 10) catch fail("error: invalid client-output-buffer-limit-soft '{s}'", .{args[i]});
        } else if (std.mem.eql(u8, arg, "--client-output-buffer-limit-soft-seconds")) {
            i += 1;
            if (i >= args.len) fail("error: missing value for {s}", .{arg});
            cfg.client_output_buffer_soft_seconds = std.fmt.parseInt(u32, args[i], 10) catch fail("error: invalid client-output-buffer-limit-soft-seconds '{s}'", .{args[i]});
        } else {
            fail("error: unknown option '{s}' (try --help)", .{arg});
        }
    }

    const srv = try server.Server.create(init.gpa, io, cfg);
    srv.openAndLoadAof() catch |err| {
        std.debug.print("zarnet: failed to open AOF in '{s}': {s}\n", .{ cfg.dir, @errorName(err) });
        std.process.exit(1);
    };
    srv.loadObservabilityState();

    const address = std.Io.net.IpAddress.parse(cfg.bind, cfg.port) catch |err| {
        std.debug.print("zarnet: invalid bind address '{s}': {s}\n", .{ cfg.bind, @errorName(err) });
        std.process.exit(1);
    };
    var listener = address.listen(io, .{ .reuse_address = true }) catch |err| {
        std.debug.print("zarnet: cannot listen on {s}:{d}: {s}\n", .{ cfg.bind, cfg.port, @errorName(err) });
        std.process.exit(1);
    };
    defer listener.deinit(io);

    std.debug.print("Zarnet 0.1.0 (Garnet rewritten in Zig {s}) listening on {s}:{d}\n", .{
        @import("builtin").zig_version_string,
        cfg.bind,
        cfg.port,
    });
    if (cfg.appendonly) {
        std.debug.print("Append-only file enabled: {s}/{s}\n", .{ cfg.dir, cfg.appendfilename });
    }

    while (true) {
        const stream = listener.accept(io) catch |err| {
            std.debug.print("zarnet: accept failed: {s}\n", .{@errorName(err)});
            continue;
        };
        const client = srv.addClient(stream) catch |err| {
            std.debug.print("zarnet: cannot register client: {s}\n", .{@errorName(err)});
            stream.close(io);
            continue;
        };
        const thread = std.Thread.spawn(.{}, server.Server.clientThread, .{client}) catch |err| {
            std.debug.print("zarnet: cannot spawn client thread: {s}\n", .{@errorName(err)});
            srv.cleanupClient(client);
            continue;
        };
        thread.detach();
    }
}
