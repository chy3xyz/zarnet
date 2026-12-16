//! RESP2 / RESP3 reply encoder and command encoder. Request parsing lives in
//! protocol/request.zig.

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
