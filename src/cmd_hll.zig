//! HyperLogLog commands (PFADD/PFCOUNT/PFMERGE).
//!
//! Deterministic Redis-style dense HLL stored as a plain string value:
//!   bytes 0..4   magic "HYLL"
//!   byte  4      encoding (0 = dense)
//!   bytes 5..8   unused
//!   bytes 8..16  cached cardinality (little-endian u64, informational)
//!   bytes 16..   16384 registers x 6 bits (little-endian bit packing)
//! Total length: 16 + 12288 = 12304 bytes.

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;

const header_len: usize = 16;
const reg_bits: usize = 6;
const p_bits: u6 = 14;
pub const m: usize = @as(usize, 1) << p_bits; // 16384 registers
const reg_bytes: usize = (m * reg_bits) / 8; // 12288 bytes
pub const hll_len: usize = header_len + reg_bytes; // 12304 bytes
const dense_encoding: u8 = 0;
const hash_seed: u64 = 0xadc83b19; // same default seed Redis uses
const max_rank: u8 = 51;

const invalid_hll_msg = "WRONGTYPE Key is not a valid HyperLogLog string value.";

// ---------------------------------------------------------------------------
// Pure HLL helpers
// ---------------------------------------------------------------------------

/// MurmurHash64A over an arbitrary byte slice. Deterministic across runs and
/// platforms (all loads/stores are explicit little-endian).
pub fn murmurHash64A(data: []const u8, seed: u64) u64 {
    const mm: u64 = 0xc6a4a7935bd1e995;
    const r: u6 = 47;

    var h: u64 = seed ^ (@as(u64, data.len) *% mm);
    const nblocks = data.len / 8;

    var i: usize = 0;
    while (i < nblocks) : (i += 1) {
        const off = i * 8;
        var k: u64 = @as(u64, data[off]) |
            (@as(u64, data[off + 1]) << 8) |
            (@as(u64, data[off + 2]) << 16) |
            (@as(u64, data[off + 3]) << 24) |
            (@as(u64, data[off + 4]) << 32) |
            (@as(u64, data[off + 5]) << 40) |
            (@as(u64, data[off + 6]) << 48) |
            (@as(u64, data[off + 7]) << 56);
        k *%= mm;
        k ^= k >> r;
        k *%= mm;
        h ^= k;
        h *%= mm;
    }

    const tail_off = nblocks * 8;
    const rem = data.len - tail_off;
    if (rem > 0) {
        var k: u64 = 0;
        var j: usize = rem;
        while (j > 0) {
            j -= 1;
            k |= @as(u64, data[tail_off + j]) << @intCast(j * 8);
        }
        h ^= k;
        h *%= mm;
    }

    h ^= h >> r;
    h *%= mm;
    h ^= h >> r;
    return h;
}

/// Read the 6-bit register at index `idx` (little-endian bit order: register
/// i occupies bits [i*6, i*6+6) where bit b lives at byte b/8, bit b%8).
pub fn regGet(regs: []const u8, idx: usize) u8 {
    const bit = idx * reg_bits;
    const byte = bit / 8;
    const shift: u4 = @intCast(bit % 8);
    var w: u16 = regs[byte];
    if (byte + 1 < regs.len) w |= @as(u16, regs[byte + 1]) << 8;
    return @intCast((w >> shift) & 0x3f);
}

/// Set the 6-bit register at index `idx` (same layout as `regGet`).
pub fn regSet(regs: []u8, idx: usize, value: u8) void {
    std.debug.assert(value <= 0x3f);
    const bit = idx * reg_bits;
    const byte = bit / 8;
    const shift: u4 = @intCast(bit % 8);
    var w: u16 = regs[byte];
    if (byte + 1 < regs.len) w |= @as(u16, regs[byte + 1]) << 8;
    const mask: u16 = @as(u16, 0x3f) << shift;
    w = (w & ~mask) | (@as(u16, value & 0x3f) << shift);
    regs[byte] = @intCast(w & 0xff);
    if (byte + 1 < regs.len) regs[byte + 1] = @intCast(w >> 8);
}

/// Compute the register index and rank (leading zero count + 1, range 1..51)
/// for one element. Low 14 hash bits select the register; the remaining high
/// 50 bits determine the rank.
pub fn hashElement(elem: []const u8) struct { index: usize, rank: u8 } {
    const h = murmurHash64A(elem, hash_seed);
    const index: usize = @intCast(h & (m - 1));
    const w = h >> p_bits; // 50 significant bits
    const lz: u8 = @intCast(@clz(w) - p_bits); // leading zeros in 50-bit value
    const rank: u8 = @min(lz + 1, max_rank);
    return .{ .index = index, .rank = rank };
}

/// Merge a single element into the register array; returns true if any
/// register changed.
pub fn addElement(regs: []u8, elem: []const u8) bool {
    const loc = hashElement(elem);
    const cur = regGet(regs, loc.index);
    if (loc.rank > cur) {
        regSet(regs, loc.index, loc.rank);
        return true;
    }
    return false;
}

/// Pointwise max merge of `src` into `dst`; returns true if `dst` changed.
pub fn mergeRegs(dst: []u8, src: []const u8) bool {
    var changed = false;
    var i: usize = 0;
    while (i < m) : (i += 1) {
        const v = regGet(src, i);
        if (v > regGet(dst, i)) {
            regSet(dst, i, v);
            changed = true;
        }
    }
    return changed;
}

/// Standard HyperLogLog cardinality estimate, rounded to the nearest integer.
pub fn estimate(regs: []const u8) i64 {
    var sum: f64 = 0;
    var zeros: usize = 0;
    var i: usize = 0;
    while (i < m) : (i += 1) {
        const r = regGet(regs, i);
        if (r == 0) zeros += 1;
        const denom: u64 = @as(u64, 1) << @intCast(r);
        sum += 1.0 / @as(f64, @floatFromInt(denom));
    }

    const m_f: f64 = @floatFromInt(m);
    const alpha: f64 = 0.7213 / (1.0 + 1.079 / m_f);
    var e: f64 = alpha * m_f * m_f / sum;
    if (e <= 2.5 * m_f and zeros > 0) {
        const zeros_f: f64 = @floatFromInt(zeros);
        e = m_f * @log(m_f / zeros_f);
    }
    if (!(e > 0)) return 0;
    const rounded = @round(e);
    const max_i64: f64 = @floatFromInt(std.math.maxInt(i64));
    if (!(rounded < max_i64)) return std.math.maxInt(i64);
    return @intFromFloat(rounded);
}

fn readLe64(buf: []const u8) u64 {
    var v: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        v |= @as(u64, buf[i]) << @intCast(i * 8);
    }
    return v;
}

fn writeLe64(buf: []u8, v: u64) void {
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        buf[i] = @intCast((v >> @intCast(i * 8)) & 0xff);
    }
}

fn initEmptyHll(buf: *[hll_len]u8) void {
    @memset(buf, 0);
    buf[0] = 'H';
    buf[1] = 'Y';
    buf[2] = 'L';
    buf[3] = 'L';
    buf[4] = dense_encoding;
}

fn isValidHll(s: []const u8) bool {
    if (s.len != hll_len) return false;
    if (!std.mem.eql(u8, s[0..4], "HYLL")) return false;
    return s[4] == dense_encoding;
}

fn setCachedCount(buf: []u8, regs: []const u8) void {
    const count: u64 = @intCast(@max(estimate(regs), 0));
    writeLe64(buf[8..16], count);
}

// ---------------------------------------------------------------------------
// Command dispatch
// ---------------------------------------------------------------------------

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    const api = c.GarnetApi;
    var sess = c.openSession(srv, cl, c.nowMs(srv));

    switch (id) {
        .PFADD => {
            const key = args[1];
            var old: c.StringOutput = .{};
            var buf: [hll_len]u8 = undefined;
            var existed = false;
            var old_expire: ?i64 = null;

            switch (api.readString(&sess, key, &old)) {
                .found => {
                    if (!isValidHll(old.value)) {
                        try out.err(invalid_hll_msg);
                        return true;
                    }
                    @memcpy(buf[0..], old.value);
                    existed = true;
                    old_expire = old.expire_at_ms;
                },
                .not_found => {
                    initEmptyHll(&buf);
                },
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }

            const regs = buf[header_len..];
            var changed = false;
            for (args[2..]) |elem| {
                if (addElement(regs, elem)) changed = true;
            }

            if (changed or !existed) {
                setCachedCount(&buf, regs);
                _ = try api.upsertString(&sess, key, .{
                    .value = &buf,
                    .expire_at_ms = old_expire,
                    .overwrite = true,
                });
                try out.int(1);
            } else {
                try out.int(0);
            }
            return true;
        },

        .PFCOUNT => {
            var merged: [reg_bytes]u8 = @splat(0);
            for (args[1..]) |key| {
                var val: c.StringOutput = .{};
                switch (api.readString(&sess, key, &val)) {
                    .found => {
                        if (!isValidHll(val.value)) {
                            try out.err(invalid_hll_msg);
                            return true;
                        }
                        _ = mergeRegs(&merged, val.value[header_len..]);
                    },
                    .not_found => {},
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
            }
            try out.int(estimate(&merged));
            return true;
        },

        .PFMERGE => {
            const dest = args[1];
            var merged: [reg_bytes]u8 = @splat(0);

            // Destination's own previous value participates when it exists and
            // must be a valid HLL (Redis rejects non-HLL strings and other
            // types rather than silently overwriting them).
            var dest_old: c.StringOutput = .{};
            var dest_expire: ?i64 = null;
            switch (api.readString(&sess, dest, &dest_old)) {
                .found => {
                    if (!isValidHll(dest_old.value)) {
                        try out.err(invalid_hll_msg);
                        return true;
                    }
                    dest_expire = dest_old.expire_at_ms;
                    _ = mergeRegs(&merged, dest_old.value[header_len..]);
                },
                .not_found => {},
                .wrong_type => {
                    try c.wrongType(out);
                    return true;
                },
                else => unreachable,
            }

            // Validate and merge every source key. Missing keys are empty.
            for (args[2..]) |key| {
                var src: c.StringOutput = .{};
                switch (api.readString(&sess, key, &src)) {
                    .found => {
                        if (!isValidHll(src.value)) {
                            try out.err(invalid_hll_msg);
                            return true;
                        }
                        _ = mergeRegs(&merged, src.value[header_len..]);
                    },
                    .not_found => {},
                    .wrong_type => {
                        try c.wrongType(out);
                        return true;
                    },
                    else => unreachable,
                }
            }

            var buf: [hll_len]u8 = undefined;
            initEmptyHll(&buf);
            @memcpy(buf[header_len..], &merged);
            setCachedCount(&buf, &merged);
            _ = try api.upsertString(&sess, dest, .{
                .value = &buf,
                .expire_at_ms = dest_expire,
                .overwrite = true,
            });
            try out.ok();
            return true;
        },

        else => return false,
    }
}

// ---------------------------------------------------------------------------
// Tests (pure functions, no server needed)
// ---------------------------------------------------------------------------

test "hll register get/set roundtrip and bit packing" {
    var regs: [reg_bytes]u8 = @splat(0);

    // Index 0 occupies low 6 bits of byte 0; index 1 occupies bits 6..11
    // (2 bits of byte 0 + low 4 bits of byte 1).
    regSet(&regs, 0, 1);
    regSet(&regs, 1, 0x3f);
    try std.testing.expectEqual(@as(u8, 0xC1), regs[0]);
    try std.testing.expectEqual(@as(u8, 0x0F), regs[1]);
    try std.testing.expectEqual(@as(u8, 1), regGet(&regs, 0));
    try std.testing.expectEqual(@as(u8, 0x3f), regGet(&regs, 1));
    try std.testing.expectEqual(@as(u8, 0), regGet(&regs, 2));

    // Overwriting a register does not disturb its neighbours.
    regSet(&regs, 0, 0x2a);
    try std.testing.expectEqual(@as(u8, 0x2a), regGet(&regs, 0));
    try std.testing.expectEqual(@as(u8, 0x3f), regGet(&regs, 1));

    // Sweep every register with distinct values and verify independence.
    var i: usize = 0;
    while (i < m) : (i += 1) {
        regSet(&regs, i, @intCast((i * 7 + 3) & 0x3f));
    }
    i = 0;
    while (i < m) : (i += 1) {
        try std.testing.expectEqual(@as(u8, @intCast((i * 7 + 3) & 0x3f)), regGet(&regs, i));
    }
}

test "hll murmur hash is deterministic and distinguishes inputs" {
    const a = murmurHash64A("hello", hash_seed);
    const b = murmurHash64A("hello", hash_seed);
    try std.testing.expectEqual(a, b);
    try std.testing.expect(a != murmurHash64A("hellp", hash_seed));
    try std.testing.expect(murmurHash64A("", hash_seed) != 0);
    try std.testing.expect(murmurHash64A("hello", 0) != a);

    // Exercise all tail lengths 0..15 for block/tail handling.
    var buf: [15]u8 = undefined;
    var i: usize = 0;
    while (i < buf.len) : (i += 1) buf[i] = @intCast('a' + i);
    i = 0;
    while (i <= buf.len) : (i += 1) {
        try std.testing.expectEqual(murmurHash64A(buf[0..i], 123), murmurHash64A(buf[0..i], 123));
    }

    const loc = hashElement("hello");
    try std.testing.expect(loc.index < m);
    try std.testing.expect(loc.rank >= 1 and loc.rank <= max_rank);
}

test "hll add is idempotent and estimate is accurate" {
    var regs: [reg_bytes]u8 = @splat(0);

    // Empty HLL estimates zero.
    try std.testing.expectEqual(@as(i64, 0), estimate(&regs));

    try std.testing.expect(addElement(&regs, "only-one"));
    try std.testing.expectEqual(@as(i64, 1), estimate(&regs));

    // Re-adding the same element never mutates registers.
    var copy: [reg_bytes]u8 = undefined;
    @memcpy(&copy, &regs);
    try std.testing.expect(!addElement(&regs, "only-one"));
    try std.testing.expectEqualSlices(u8, &copy, &regs);

    // 2000 distinct elements: linear counting is very accurate at this size.
    var tmp: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const s = try std.fmt.bufPrint(&tmp, "element:{d}", .{i});
        _ = addElement(&regs, s);
    }
    const est = estimate(&regs);
    try std.testing.expect(est >= 1900 and est <= 2100);
}

test "hll merge is pointwise max and estimates union" {
    var a: [reg_bytes]u8 = @splat(0);
    var b: [reg_bytes]u8 = @splat(0);

    var tmp: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const s1 = try std.fmt.bufPrint(&tmp, "a:{d}", .{i});
        _ = addElement(&a, s1);
        const s2 = try std.fmt.bufPrint(&tmp, "b:{d}", .{i});
        _ = addElement(&b, s2);
    }

    var merged: [reg_bytes]u8 = @splat(0);
    try std.testing.expect(mergeRegs(&merged, &a));
    // Merging the same source again is a no-op.
    try std.testing.expect(!mergeRegs(&merged, &a));
    try std.testing.expect(mergeRegs(&merged, &b));

    i = 0;
    while (i < m) : (i += 1) {
        const expect_v = @max(regGet(&a, i), regGet(&b, i));
        try std.testing.expectEqual(expect_v, regGet(&merged, i));
    }
    const est = estimate(&merged);
    try std.testing.expect(est >= 1900 and est <= 2100);
}

test "hll header layout and cached count" {
    var buf: [hll_len]u8 = undefined;
    initEmptyHll(&buf);
    try std.testing.expectEqualStrings("HYLL", buf[0..4]);
    try std.testing.expectEqual(@as(u8, 0), buf[4]);
    try std.testing.expect(!isValidHll(buf[0..15]));
    try std.testing.expect(isValidHll(&buf));

    var bad = buf;
    bad[0] = 'X';
    try std.testing.expect(!isValidHll(&bad));
    bad = buf;
    bad[4] = 1;
    try std.testing.expect(!isValidHll(&bad));

    const regs = buf[header_len..];
    _ = addElement(regs, "abc");
    setCachedCount(&buf, regs);
    try std.testing.expectEqual(@as(u64, 1), readLe64(buf[8..16]));
}
