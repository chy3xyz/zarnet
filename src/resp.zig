//! RESP2 / RESP3 wire protocol: request parser and reply encoder.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_bulk_len: usize = 512 * 1024 * 1024;

/// Accumulates RESP-encoded replies in memory. The connection loop sends the
/// finished buffer to the client, which keeps command execution decoupled from
/// socket I/O and makes MULTI/EXEC trivial to assemble.
pub const Out = struct {
    alloc: Allocator,
    buf: std.ArrayList(u8) = .empty,
    proto: u8 = 2,

    pub fn init(alloc: Allocator, proto: u8) Out {
        return .{ .alloc = alloc, .proto = proto };
    }

    pub fn deinit(self: *Out) void {
        self.buf.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn clear(self: *Out) void {
        self.buf.clearRetainingCapacity();
    }

    pub fn bytes(self: *const Out) []const u8 {
        return self.buf.items;
    }

    fn add(self: *Out, s: []const u8) !void {
        try self.buf.appendSlice(self.alloc, s);
    }

    pub fn raw(self: *Out, s: []const u8) !void {
        try self.add(s);
    }

    pub fn simple(self: *Out, s: []const u8) !void {
        try self.add("+");
        try self.add(s);
        try self.add("\r\n");
    }

    pub fn ok(self: *Out) !void {
        try self.simple("OK");
    }

    pub fn err(self: *Out, msg: []const u8) !void {
        try self.add("-");
        try self.add(msg);
        try self.add("\r\n");
    }

    pub fn errFmt(self: *Out, comptime fmt: []const u8, args: anytype) !void {
        try self.add("-");
        try self.buf.print(self.alloc, fmt, args);
        try self.add("\r\n");
    }

    pub fn int(self: *Out, n: i64) !void {
        try self.buf.print(self.alloc, ":{d}\r\n", .{n});
    }

    pub fn bulk(self: *Out, s: []const u8) !void {
        try self.buf.print(self.alloc, "${d}\r\n", .{s.len});
        try self.add(s);
        try self.add("\r\n");
    }

    pub fn bulkFmt(self: *Out, comptime fmt: []const u8, args: anytype) !void {
        var tmp: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, fmt, args) catch return error.OutOfMemory;
        try self.bulk(s);
    }

    pub fn nil(self: *Out) !void {
        if (self.proto >= 3) {
            try self.add("_\r\n");
        } else {
            try self.add("$-1\r\n");
        }
    }

    pub fn nilArray(self: *Out) !void {
        if (self.proto >= 3) {
            try self.add("_\r\n");
        } else {
            try self.add("*-1\r\n");
        }
    }

    pub fn arrayLen(self: *Out, n: usize) !void {
        try self.buf.print(self.alloc, "*{d}\r\n", .{n});
    }

    pub fn mapLen(self: *Out, n: usize) !void {
        if (self.proto >= 3) {
            try self.buf.print(self.alloc, "%{d}\r\n", .{n});
        } else {
            try self.buf.print(self.alloc, "*{d}\r\n", .{n * 2});
        }
    }

    pub fn double(self: *Out, value: f64) !void {
        if (self.proto >= 3) {
            var tmp: [64]u8 = undefined;
            const s = @import("util.zig").formatFloat(&tmp, value);
            try self.buf.print(self.alloc, ",{s}\r\n", .{s});
        } else {
            var tmp: [64]u8 = undefined;
            const s = @import("util.zig").formatFloat(&tmp, value);
            try self.bulk(s);
        }
    }
};

/// Encode a command as a RESP array of bulk strings (used by the AOF).
pub fn encodeCommand(alloc: Allocator, args: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.print(alloc, "*{d}\r\n", .{args.len});
    for (args) |a| {
        try buf.print(alloc, "${d}\r\n", .{a.len});
        try buf.appendSlice(alloc, a);
        try buf.appendSlice(alloc, "\r\n");
    }
    return try buf.toOwnedSlice(alloc);
}

fn parseCount(s: []const u8) error{ProtocolError}!i64 {
    if (s.len == 0) return error.ProtocolError;
    return std.fmt.parseInt(i64, s, 10) catch error.ProtocolError;
}

/// Reads one request from a buffered stream reader. Returned argument slices
/// are allocated from `arena` (bulk payloads) and stay valid until the arena is
/// reset. Returns null on a clean EOF.
pub fn readRequest(reader: *std.Io.Reader, arena: Allocator) !?[][]const u8 {
    while (true) {
        const raw_line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\n') line = line[0 .. line.len - 1];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len == 0) continue;

        if (line[0] == '*') {
            const count = try parseCount(line[1..]);
            if (count <= 0) return &.{};
            if (count > 1_048_576) return error.ProtocolError;
            const args = try arena.alloc([]const u8, @intCast(count));
            for (args) |*slot| {
                const hdr_raw = try reader.takeDelimiterInclusive('\n');
                var hdr = hdr_raw;
                if (hdr.len > 0 and hdr[hdr.len - 1] == '\n') hdr = hdr[0 .. hdr.len - 1];
                if (hdr.len > 0 and hdr[hdr.len - 1] == '\r') hdr = hdr[0 .. hdr.len - 1];
                if (hdr.len == 0 or hdr[0] != '$') return error.ProtocolError;
                const blen = try parseCount(hdr[1..]);
                if (blen < 0 or blen > max_bulk_len) return error.ProtocolError;
                const len: usize = @intCast(blen);
                const data = try arena.alloc(u8, len);
                if (len > 0) try reader.readSliceAll(data);
                var crlf: [2]u8 = undefined;
                try reader.readSliceAll(&crlf);
                if (crlf[0] != '\r' or crlf[1] != '\n') return error.ProtocolError;
                slot.* = data;
            }
            return args;
        }

        // Inline command: split with Redis quoting rules. The line slice points
        // into the reader buffer, splitInline copies tokens into the arena.
        const tokens = try @import("util.zig").splitInline(arena, line);
        if (tokens.len == 0) continue;
        return tokens;
    }
}

test "encodeCommand produces RESP array" {
    const alloc = std.testing.allocator;
    const encoded = try encodeCommand(alloc, &.{ "SET", "k", "v" });
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings("*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n", encoded);
}

test "Out encodes RESP2 and RESP3 nulls" {
    const alloc = std.testing.allocator;
    var out = Out.init(alloc, 2);
    defer out.deinit();
    try out.nil();
    try out.int(5);
    try out.arrayLen(2);
    try out.bulk("hi");
    try out.simple("OK");
    try std.testing.expectEqualStrings("$-1\r\n:5\r\n*2\r\n$2\r\nhi\r\n+OK\r\n", out.bytes());

    var out3 = Out.init(alloc, 3);
    defer out3.deinit();
    try out3.nil();
    try out3.mapLen(1);
    try std.testing.expectEqualStrings("_\r\n%1\r\n", out3.bytes());
}
