//! Small pure helpers shared across Zarnet.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Redis-style glob matcher: `*`, `?`, `[abc]`, `[^a]`, `[a-z]` and
/// backslash escapes. Iterative for the star loop with recursion for the rest.
pub fn globMatch(pattern: []const u8, str: []const u8) bool {
    return globMatchInner(pattern, str, 0);
}

fn globMatchInner(pat: []const u8, str: []const u8, depth: usize) bool {
    if (depth > 512) return false;
    var p: usize = 0;
    var s: usize = 0;
    while (p < pat.len) {
        switch (pat[p]) {
            '*' => {
                // Collapse consecutive stars.
                while (p + 1 < pat.len and pat[p + 1] == '*') p += 1;
                if (p + 1 == pat.len) return true;
                var i = s;
                while (i <= str.len) : (i += 1) {
                    if (globMatchInner(pat[p + 1 ..], str[i..], depth + 1)) return true;
                }
                return false;
            },
            '?' => {
                if (s >= str.len) return false;
                p += 1;
                s += 1;
            },
            '[' => {
                if (s >= str.len) return false;
                var q = p + 1;
                var negate = false;
                if (q < pat.len and pat[q] == '^') {
                    negate = true;
                    q += 1;
                }
                var matched = false;
                var first = true;
                while (q < pat.len and (pat[q] != ']' or first)) {
                    first = false;
                    if (pat[q] == '\\' and q + 1 < pat.len) {
                        q += 1;
                        if (pat[q] == str[s]) matched = true;
                        q += 1;
                    } else if (q + 2 < pat.len and pat[q + 1] == '-' and pat[q + 2] != ']') {
                        const lo = pat[q];
                        const hi = pat[q + 2];
                        if (str[s] >= lo and str[s] <= hi) matched = true;
                        q += 3;
                    } else {
                        if (pat[q] == str[s]) matched = true;
                        q += 1;
                    }
                }
                if (q >= pat.len) {
                    // Unterminated class: treat '[' literally.
                    if (str[s] != '[') return false;
                    p += 1;
                    s += 1;
                    continue;
                }
                if (matched == negate) return false;
                p = q + 1;
                s += 1;
            },
            '\\' => {
                if (p + 1 < pat.len) p += 1;
                if (s >= str.len or pat[p] != str[s]) return false;
                p += 1;
                s += 1;
            },
            else => {
                if (s >= str.len or pat[p] != str[s]) return false;
                p += 1;
                s += 1;
            },
        }
    }
    return s == str.len;
}

/// Format an f64 the way Redis prints scores and INCRBYFLOAT results.
pub fn formatFloat(buf: []u8, value: f64) []const u8 {
    if (std.math.isNan(value)) return "nan";
    if (std.math.isPositiveInf(value)) return "inf";
    if (std.math.isNegativeInf(value)) return "-inf";
    var v = value;
    if (v == 0) v = 0; // normalize -0
    // Round to 12 decimal places to hide binary floating point noise the way
    // Redis' long-double formatting does.
    if (@abs(v) < 1e15 and @abs(v) > 1e-12) {
        const rounded = @round(v * 1e12) / 1e12;
        if (std.fmt.bufPrint(buf, "{d}", .{rounded})) |s| return s else |_| {}
    }
    if (std.fmt.bufPrint(buf, "{d}", .{v})) |s| return s else |_| {}
    return "0";
}

/// Parse a signed 64 bit integer; rejects leading/trailing garbage and empty input.
pub fn parseInt(s: []const u8) error{InvalidInteger}!i64 {
    if (s.len == 0) return error.InvalidInteger;
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    if (i == s.len) return error.InvalidInteger;
    // Reject leading whitespace or underscores that parseInt may accept in some versions.
    while (i < s.len) : (i += 1) {
        if (s[i] < '0' or s[i] > '9') return error.InvalidInteger;
    }
    return std.fmt.parseInt(i64, s, 10) catch error.InvalidInteger;
}

/// Parse an unsigned 64 bit integer (used for bit offsets and cursors).
pub fn parseUint(s: []const u8) error{InvalidInteger}!u64 {
    if (s.len == 0) return error.InvalidInteger;
    for (s) |c| {
        if (c < '0' or c > '9') return error.InvalidInteger;
    }
    return std.fmt.parseInt(u64, s, 10) catch error.InvalidInteger;
}

pub fn parseFloat(s: []const u8) error{InvalidFloat}!f64 {
    if (s.len == 0) return error.InvalidFloat;
    // Redis rejects NaN in most places.
    const aliases = [_][]const u8{ "inf", "+inf", "infinity", "+infinity", "-inf", "-infinity" };
    for (aliases) |a| {
        if (std.ascii.eqlIgnoreCase(s, a)) {
            if (s[0] == '-') return -std.math.inf(f64);
            return std.math.inf(f64);
        }
    }
    const v = std.fmt.parseFloat(f64, s) catch return error.InvalidFloat;
    if (std.math.isNan(v)) return error.InvalidFloat;
    return v;
}

/// Normalize a negative index into [0, len] semantics used by range commands.
pub fn normalizeRange(start_in: i64, stop_in: i64, len: usize) struct { start: usize, stop: usize, empty: bool } {
    const l: i64 = @intCast(len);
    var start = start_in;
    var stop = stop_in;
    if (start < 0) start += l;
    if (stop < 0) stop += l;
    if (start < 0) start = 0;
    if (stop >= l) stop = l - 1;
    if (len == 0 or start > stop or start >= l or stop < 0) {
        return .{ .start = 0, .stop = 0, .empty = true };
    }
    return .{ .start = @intCast(start), .stop = @intCast(stop), .empty = false };
}

/// Split a command line with Redis-style quoting (used for inline commands and config).
pub fn splitInline(alloc: Allocator, line: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len) break;
        var tok: std.ArrayList(u8) = .empty;
        errdefer tok.deinit(alloc);
        if (line[i] == '"' or line[i] == '\'') {
            const quote = line[i];
            i += 1;
            while (i < line.len and line[i] != quote) {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 1;
                    const c = line[i];
                    switch (c) {
                        'n' => try tok.append(alloc, '\n'),
                        'r' => try tok.append(alloc, '\r'),
                        't' => try tok.append(alloc, '\t'),
                        'b' => try tok.append(alloc, 8),
                        'a' => try tok.append(alloc, 7),
                        'x' => {
                            if (i + 2 < line.len) {
                                if (std.fmt.parseInt(u8, line[i + 1 .. i + 3], 16)) |byte| {
                                    try tok.append(alloc, byte);
                                    i += 2;
                                } else |_| try tok.append(alloc, c);
                            } else try tok.append(alloc, c);
                        },
                        else => try tok.append(alloc, c),
                    }
                    i += 1;
                } else {
                    try tok.append(alloc, line[i]);
                    i += 1;
                }
            }
            if (i < line.len) i += 1; // closing quote
        } else {
            while (i < line.len and line[i] != ' ' and line[i] != '\t') {
                try tok.append(alloc, line[i]);
                i += 1;
            }
        }
        try out.append(alloc, try tok.toOwnedSlice(alloc));
    }
    return try out.toOwnedSlice(alloc);
}

test "glob matching" {
    try std.testing.expect(globMatch("*", "anything"));
    try std.testing.expect(globMatch("h?llo", "hello"));
    try std.testing.expect(!globMatch("h?llo", "heello"));
    try std.testing.expect(globMatch("h*llo", "hllo"));
    try std.testing.expect(globMatch("h*llo", "heeeello"));
    try std.testing.expect(globMatch("h[ae]llo", "hello"));
    try std.testing.expect(!globMatch("h[ae]llo", "hillo"));
    try std.testing.expect(globMatch("h[^e]llo", "hallo"));
    try std.testing.expect(globMatch("h[a-c]llo", "hbllo"));
    try std.testing.expect(globMatch("key:*", "key:123"));
    try std.testing.expect(!globMatch("key:*", "other:123"));
}

test "integer parsing" {
    try std.testing.expectEqual(@as(i64, 42), try parseInt("42"));
    try std.testing.expectEqual(@as(i64, -7), try parseInt("-7"));
    try std.testing.expectError(error.InvalidInteger, parseInt(""));
    try std.testing.expectError(error.InvalidInteger, parseInt("12a"));
    try std.testing.expectError(error.InvalidInteger, parseInt(" 12"));
}

test "float formatting" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.5", formatFloat(&buf, 1.5));
    try std.testing.expectEqualStrings("0.3", formatFloat(&buf, 0.1 + 0.2));
    try std.testing.expectEqualStrings("42", formatFloat(&buf, 42.0));
}
