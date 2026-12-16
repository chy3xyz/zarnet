//! Incremental zero-copy RESP request parser.
//!
//! Multibulk argument slices point into the caller-provided input buffer and
//! stay valid until that buffer is mutated or compacted. Inline commands are
//! tokenized with Redis quoting rules and allocate their unescaped tokens from
//! alloc, so their lifetime is the allocator lifetime.
//!
//! Parsing is done in two passes: the first validates the complete frame and
//! computes its length without allocating; only a complete request allocates
//! the argument-slice array. Incomplete input returns a byte hint when the
//! declared payload length is known.

const std = @import("std");
const Allocator = std.mem.Allocator;
const util = @import("../util.zig");

pub const max_bulk_len: usize = 512 * 1024 * 1024;
pub const max_array_len: usize = 1_048_576;
pub const max_header_line: usize = 64 * 1024;
/// Upper bound for one request frame accepted by the connection buffer.
/// Matches Redis client-query-buffer-limit default (1 GiB), which also allows
/// frames containing several large (up to 512 MiB) bulk arguments.
pub const max_frame_len: usize = 1024 * 1024 * 1024;

pub const ParseError = error{OutOfMemory};

pub const Command = struct {
    args: []const []const u8,
    consumed: usize,
};

pub const NeedMore = struct {
    /// Total frame length needed relative to the start of data, when the
    /// declared payload length is known; 0 otherwise. Advisory only: the
    /// connection loop grows the buffer from received bytes, not from this.
    hint: usize = 0,
    /// Leading complete blank lines that can be discarded before reading more.
    consumed: usize = 0,
};

pub const Result = union(enum) {
    need_more: NeedMore,
    command: Command,
    protocol_error,
};

pub fn parse(alloc: Allocator, data: []const u8) ParseError!Result {
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse {
            if (data.len - pos > max_header_line) return .protocol_error;
            return .{ .need_more = .{ .consumed = pos } };
        };
        var line = data[pos..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        const next_pos = nl + 1;
        if (line.len == 0) {
            pos = next_pos;
            continue;
        }
        if (line[0] == '*') {
            return try parseMultibulk(alloc, data, line, next_pos, pos);
        }
        const tokens = try util.splitInline(alloc, line);
        if (tokens.len == 0) {
            pos = next_pos;
            continue;
        }
        return .{ .command = .{ .args = tokens, .consumed = next_pos } };
    }
    return .{ .need_more = .{ .consumed = pos } };
}

fn parseMultibulk(
    alloc: Allocator,
    data: []const u8,
    header: []const u8,
    start: usize,
    frame_start: usize,
) ParseError!Result {
    const count = parseSigned(header[1..]) orelse return .protocol_error;
    if (count <= 0) return .{ .command = .{ .args = &.{}, .consumed = start } };
    if (count > max_array_len) return .protocol_error;
    const n: usize = @intCast(count);

    // Pass 1: validate structure and compute the frame boundary.
    var cur = start;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const elem_nl = std.mem.indexOfScalarPos(u8, data, cur, '\n') orelse {
            if (data.len - cur > max_header_line) return .protocol_error;
            return .{ .need_more = .{ .consumed = frame_start } };
        };
        var hdr = data[cur..elem_nl];
        if (hdr.len > 0 and hdr[hdr.len - 1] == '\r') hdr = hdr[0 .. hdr.len - 1];
        if (hdr.len == 0 or hdr[0] != '$') return .protocol_error;
        const blen_signed = parseSigned(hdr[1..]) orelse return .protocol_error;
        if (blen_signed < 0 or blen_signed > max_bulk_len) return .protocol_error;
        const blen: usize = @intCast(blen_signed);
        cur = elem_nl + 1;
        const need = std.math.add(usize, blen, 2) catch return .protocol_error;
        const remaining = data.len - cur;
        if (remaining < need) {
            const total = std.math.add(usize, cur, need) catch return .protocol_error;
            return .{ .need_more = .{ .hint = total, .consumed = frame_start } };
        }
        if (data[cur + blen] != '\r' or data[cur + blen + 1] != '\n') return .protocol_error;
        cur += need;
    }

    // Pass 2: build zero-copy slices into data. Every header was validated
    // above and data is immutable, so the optionals cannot fail here.
    const args = try alloc.alloc([]const u8, n);
    var fill = start;
    i = 0;
    while (i < n) : (i += 1) {
        const elem_nl = std.mem.indexOfScalarPos(u8, data, fill, '\n').?;
        var hdr = data[fill..elem_nl];
        if (hdr.len > 0 and hdr[hdr.len - 1] == '\r') hdr = hdr[0 .. hdr.len - 1];
        const blen: usize = @intCast(parseSigned(hdr[1..]).?);
        fill = elem_nl + 1;
        args[i] = data[fill .. fill + blen];
        fill += blen + 2;
    }
    return .{ .command = .{ .args = args, .consumed = fill } };
}

/// Strict signed decimal parser for RESP length lines. Rejects whitespace,
/// empty input and overflow.
fn parseSigned(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var i: usize = 0;
    var negative = false;
    if (s[0] == '-') {
        negative = true;
        i = 1;
    } else if (s[0] == '+') {
        i = 1;
    }
    if (i >= s.len) return null;
    var value: i64 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') return null;
        const digit: i64 = c - '0';
        value = std.math.mul(i64, value, 10) catch return null;
        value = std.math.add(i64, value, digit) catch return null;
    }
    return if (negative) -value else value;
}

fn expectCommand(res: Result) !Command {
    return switch (res) {
        .command => |cmd| cmd,
        else => error.TestUnexpectedResult,
    };
}

test "parse multibulk is zero copy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const input = "*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n";
    const cmd = try expectCommand(try parse(alloc, input));
    try std.testing.expectEqual(input.len, cmd.consumed);
    try std.testing.expectEqual(@as(usize, 3), cmd.args.len);
    try std.testing.expectEqualStrings("SET", cmd.args[0]);
    try std.testing.expectEqualStrings("foo", cmd.args[1]);
    try std.testing.expectEqualStrings("bar", cmd.args[2]);

    const foo_pos = std.mem.indexOf(u8, input, "foo").?;
    const bar_pos = std.mem.indexOf(u8, input, "bar").?;
    try std.testing.expectEqual(@intFromPtr(input.ptr + foo_pos), @intFromPtr(cmd.args[1].ptr));
    try std.testing.expectEqual(@intFromPtr(input.ptr + bar_pos), @intFromPtr(cmd.args[2].ptr));
}

test "parse reports need_more for every split point" {
    const input = "*2\r\n$3\r\nGET\r\n$5\r\nhello\r\n";
    var k: usize = 0;
    while (k < input.len) : (k += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const res = try parse(arena_state.allocator(), input[0..k]);
        switch (res) {
            .need_more => |nm| {
                try std.testing.expectEqual(@as(usize, 0), nm.consumed);
                if (nm.hint != 0) {
                    // Hints point to the end of the current element payload,
                    // so they exceed the bytes seen and never exceed the frame.
                    try std.testing.expect(nm.hint > k);
                    try std.testing.expect(nm.hint <= input.len);
                }
            },
            else => return error.TestUnexpectedResult,
        }
    }
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const cmd = try expectCommand(try parse(arena_state.allocator(), input));
    try std.testing.expectEqual(input.len, cmd.consumed);
}

test "parse pipelined commands with remainder" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const c1 = "*1\r\n$4\r\nPING\r\n";
    const c2 = "*2\r\n$3\r\nGET\r\n$1\r\nk\r\n";
    const all = c1 ++ c2;
    const first = try expectCommand(try parse(alloc, all));
    try std.testing.expectEqual(c1.len, first.consumed);
    try std.testing.expectEqualStrings("PING", first.args[0]);
    const second = try expectCommand(try parse(alloc, all[first.consumed..]));
    try std.testing.expectEqual(c2.len, second.consumed);
    try std.testing.expectEqualStrings("GET", second.args[0]);
    try std.testing.expectEqualStrings("k", second.args[1]);

    // A complete command followed by a truncated one still yields the first.
    const partial = c1 ++ c2[0..7];
    const first2 = try expectCommand(try parse(alloc, partial));
    try std.testing.expectEqual(c1.len, first2.consumed);
    const rest = try parse(alloc, partial[first2.consumed..]);
    try std.testing.expect(rest == .need_more);
}

test "parse reports consumable leading blank lines on need_more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    switch (try parse(alloc, "\r\n\r\nGET")) {
        .need_more => |nm| {
            try std.testing.expectEqual(@as(usize, 4), nm.consumed);
            try std.testing.expectEqual(@as(usize, 0), nm.hint);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try parse(alloc, "\r\n*1\r\n")) {
        .need_more => |nm| {
            // Leading blank lines are dropped; the frame start stays buffered.
            try std.testing.expectEqual(@as(usize, 2), nm.consumed);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try parse(alloc, "\r\n\r\n")) {
        .need_more => |nm| try std.testing.expectEqual(@as(usize, 4), nm.consumed),
        else => return error.TestUnexpectedResult,
    }
}

test "parse inline commands and blank lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const input = "\r\n\n  SET \"a b\" c  \r\n";
    const cmd = try expectCommand(try parse(alloc, input));
    try std.testing.expectEqual(input.len, cmd.consumed);
    try std.testing.expectEqual(@as(usize, 3), cmd.args.len);
    try std.testing.expectEqualStrings("SET", cmd.args[0]);
    try std.testing.expectEqualStrings("a b", cmd.args[1]);
    try std.testing.expectEqualStrings("c", cmd.args[2]);

    switch (try parse(alloc, "GET k")) {
        .need_more => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parse empty arrays and protocol errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const empty0 = try expectCommand(try parse(alloc, "*0\r\n"));
    try std.testing.expectEqual(@as(usize, 0), empty0.args.len);
    try std.testing.expectEqual(@as(usize, 4), empty0.consumed);

    const empty_neg = try expectCommand(try parse(alloc, "*-1\r\n"));
    try std.testing.expectEqual(@as(usize, 0), empty_neg.args.len);
    try std.testing.expectEqual(@as(usize, 5), empty_neg.consumed);

    try std.testing.expect((try parse(alloc, "*x\r\n")) == .protocol_error);
    try std.testing.expect((try parse(alloc, "*1\r\n:1\r\nx\r\n")) == .protocol_error);
    try std.testing.expect((try parse(alloc, "*1\r\n$-1\r\n")) == .protocol_error);
    try std.testing.expect((try parse(alloc, "*1048577\r\n")) == .protocol_error);
    try std.testing.expect((try parse(alloc, "*1\r\n$536870913\r\n")) == .protocol_error);
    try std.testing.expect((try parse(alloc, "*1\r\n$1\r\nxX\r\n")) == .protocol_error);
    try std.testing.expect((try parse(alloc, "*2\r\n$1\r\na\r\n:1\r\nb\r\n")) == .protocol_error);
}

test "parse rejects oversized header lines" {
    const alloc = std.testing.allocator;
    const garbage = try alloc.alloc(u8, max_header_line + 1);
    defer alloc.free(garbage);
    @memset(garbage, 'a');
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect((try parse(arena_state.allocator(), garbage)) == .protocol_error);
}
