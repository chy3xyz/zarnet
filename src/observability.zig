//! Latency histogram bucket math and observability sidecar serialization.
//!
//! The histogram bounds mirror Redis 7 LATENCY HISTOGRAM buckets. Sidecar
//! files use a small length-prefixed binary format so arguments may contain
//! arbitrary bytes; decoders keep the valid prefix and stop cleanly at a
//! truncated or corrupt tail instead of failing.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Counter stripes per command bucket. Writers choose a stripe from the
/// client id so concurrent connections rarely contend on the same counter.
pub const latency_stripes: usize = 16;

/// Latency histogram bucket upper bounds in microseconds.
pub const bucket_bounds_us = [_]u64{
    1,     2,     4,     8,      16,     33,     66,
    132,   264,   528,   1056,   2112,   4224,   8448,
    16896, 33792, 67584, 135168, 270336, 540672, 1081344,
};
pub const bucket_count: usize = bucket_bounds_us.len;

/// Maximum samples retained per latency event (matches Redis LATENCY_TS_LEN).
pub const latency_samples_max: usize = 160;

pub const slowlog_magic = "ZNSLOW01";
pub const latency_magic = "ZNLAT001";

/// Returns the bucket index for a non-negative duration in microseconds.
/// Zero-microsecond durations map to the smallest bucket; values above the
/// last upper bound map to the last bucket.
pub fn bucketIndexFor(us: u64) usize {
    for (bucket_bounds_us, 0..) |upper, i| {
        if (us <= upper) return i;
    }
    return bucket_count - 1;
}

pub fn bucketUpperUs(index: usize) u64 {
    std.debug.assert(index < bucket_count);
    return bucket_bounds_us[index];
}

/// Convert exact per-bucket counts into cumulative counts (prefix sums).
pub fn cumulativeCounts(exact_counts: []const u64, cumulative_out: []u64) void {
    std.debug.assert(exact_counts.len == bucket_count);
    std.debug.assert(cumulative_out.len == bucket_count);
    var running: u64 = 0;
    for (exact_counts, 0..) |count, i| {
        running += count;
        cumulative_out[i] = running;
    }
}

/// Number of buckets with a non-zero exact count. Empty buckets are omitted
/// from LATENCY HISTOGRAM replies.
pub fn nonEmptyBucketCount(exact_counts: []const u64) usize {
    var n: usize = 0;
    for (exact_counts) |count| {
        if (count != 0) n += 1;
    }
    return n;
}

// ---------------------------------------------------------------------------
// Sidecar serialization: SLOWLOG
// ---------------------------------------------------------------------------

pub const SlowlogEntryView = struct {
    id: u64,
    unix_sec: i64,
    duration_us: i64,
    args: []const []const u8,
    client_addr: []const u8,
    client_name: []const u8,
};

pub const SlowlogEntryOwned = struct {
    id: u64,
    unix_sec: i64,
    duration_us: i64,
    args: [][]u8,
    client_addr: []u8,
    client_name: []u8,

    pub fn deinit(self: *SlowlogEntryOwned, alloc: Allocator) void {
        for (self.args) |a| alloc.free(a);
        alloc.free(self.args);
        alloc.free(self.client_addr);
        alloc.free(self.client_name);
        self.* = undefined;
    }
};

pub const SlowlogState = struct {
    next_id: u64 = 0,
    entries: []SlowlogEntryOwned,

    pub fn deinit(self: *SlowlogState, alloc: Allocator) void {
        for (self.entries) |*e| e.deinit(alloc);
        alloc.free(self.entries);
        self.* = undefined;
    }
};

const EncodeError = Allocator.Error || error{StateTooLarge};

fn appendU32(buf: *std.ArrayList(u8), alloc: Allocator, value: u32) EncodeError!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try buf.appendSlice(alloc, &bytes);
}

fn appendU64(buf: *std.ArrayList(u8), alloc: Allocator, value: u64) EncodeError!void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    try buf.appendSlice(alloc, &bytes);
}

fn appendI64(buf: *std.ArrayList(u8), alloc: Allocator, value: i64) EncodeError!void {
    try appendU64(buf, alloc, @bitCast(value));
}

fn appendBytes(buf: *std.ArrayList(u8), alloc: Allocator, bytes: []const u8) EncodeError!void {
    if (bytes.len > std.math.maxInt(u32)) return error.StateTooLarge;
    try appendU32(buf, alloc, @intCast(bytes.len));
    try buf.appendSlice(alloc, bytes);
}

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn remaining(self: *const Cursor) usize {
        return self.data.len - self.pos;
    }

    fn readU32(self: *Cursor) ?u32 {
        if (self.remaining() < 4) return null;
        const value = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return value;
    }

    fn readU64(self: *Cursor) ?u64 {
        if (self.remaining() < 8) return null;
        const value = std.mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return value;
    }

    fn readI64(self: *Cursor) ?i64 {
        const value = self.readU64() orelse return null;
        return @bitCast(value);
    }

    fn readBytes(self: *Cursor) ?[]const u8 {
        const len = self.readU32() orelse return null;
        if (len > self.remaining()) return null;
        const start = self.pos;
        self.pos += len;
        return self.data[start..self.pos];
    }
};

pub fn encodeSlowlog(alloc: Allocator, next_id: u64, entries: []const SlowlogEntryView) EncodeError![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, slowlog_magic);
    try appendU64(&buf, alloc, next_id);
    for (entries) |entry| {
        try appendU64(&buf, alloc, entry.id);
        try appendI64(&buf, alloc, entry.unix_sec);
        try appendI64(&buf, alloc, entry.duration_us);
        try appendBytes(&buf, alloc, entry.client_addr);
        try appendBytes(&buf, alloc, entry.client_name);
        if (entry.args.len > std.math.maxInt(u32)) return error.StateTooLarge;
        try appendU32(&buf, alloc, @intCast(entry.args.len));
        for (entry.args) |arg| try appendBytes(&buf, alloc, arg);
    }
    return try buf.toOwnedSlice(alloc);
}

fn decodeSlowlogEntry(alloc: Allocator, cur: *Cursor) Allocator.Error!?SlowlogEntryOwned {
    const id = cur.readU64() orelse return null;
    const unix_sec = cur.readI64() orelse return null;
    const duration_us = cur.readI64() orelse return null;
    const addr_raw = cur.readBytes() orelse return null;
    const name_raw = cur.readBytes() orelse return null;
    const argc_u32 = cur.readU32() orelse return null;
    const argc: usize = argc_u32;
    // Every argument needs at least a 4-byte length prefix.
    if (argc > cur.remaining() / 4) return null;

    var args: std.ArrayList([]u8) = .empty;
    errdefer {
        for (args.items) |a| alloc.free(a);
        args.deinit(alloc);
    }
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        const raw = cur.readBytes() orelse {
            for (args.items) |a| alloc.free(a);
            args.deinit(alloc);
            return null;
        };
        const copy = try alloc.dupe(u8, raw);
        errdefer alloc.free(copy);
        try args.append(alloc, copy);
    }
    const addr_copy = try alloc.dupe(u8, addr_raw);
    errdefer alloc.free(addr_copy);
    const name_copy = try alloc.dupe(u8, name_raw);
    errdefer alloc.free(name_copy);
    const owned_args = try args.toOwnedSlice(alloc);
    return SlowlogEntryOwned{
        .id = id,
        .unix_sec = unix_sec,
        .duration_us = duration_us,
        .args = owned_args,
        .client_addr = addr_copy,
        .client_name = name_copy,
    };
}

pub fn decodeSlowlog(alloc: Allocator, data: []const u8) Allocator.Error!SlowlogState {
    var list: std.ArrayList(SlowlogEntryOwned) = .empty;
    errdefer {
        for (list.items) |*e| e.deinit(alloc);
        list.deinit(alloc);
    }
    if (data.len < slowlog_magic.len + 8 or !std.mem.eql(u8, data[0..slowlog_magic.len], slowlog_magic)) {
        return .{ .next_id = 0, .entries = try list.toOwnedSlice(alloc) };
    }
    var cur: Cursor = .{ .data = data, .pos = slowlog_magic.len };
    const next_id = cur.readU64() orelse 0;
    while (true) {
        const maybe_entry = try decodeSlowlogEntry(alloc, &cur);
        const entry = maybe_entry orelse break;
        list.append(alloc, entry) catch |err| {
            var owned = entry;
            owned.deinit(alloc);
            return err;
        };
    }
    return .{ .next_id = next_id, .entries = try list.toOwnedSlice(alloc) };
}

// ---------------------------------------------------------------------------
// Sidecar serialization: LATENCY
// ---------------------------------------------------------------------------

pub const LatencySample = struct {
    timestamp_s: i64,
    latency_ms: i64,
};

pub const LatencyEventView = struct {
    name: []const u8,
    samples: []const LatencySample,
    last_ts: i64 = 0,
    last_latency_ms: i64 = 0,
    max_latency_ms: i64 = 0,
};

pub const LatencyEventOwned = struct {
    name: []u8,
    samples: []LatencySample,
    last_ts: i64 = 0,
    last_latency_ms: i64 = 0,
    max_latency_ms: i64 = 0,

    pub fn deinit(self: *LatencyEventOwned, alloc: Allocator) void {
        alloc.free(self.name);
        alloc.free(self.samples);
        self.* = undefined;
    }
};

pub const LatencyState = struct {
    events: []LatencyEventOwned,

    pub fn deinit(self: *LatencyState, alloc: Allocator) void {
        for (self.events) |*e| e.deinit(alloc);
        alloc.free(self.events);
        self.* = undefined;
    }
};

pub fn encodeLatency(alloc: Allocator, events: []const LatencyEventView) EncodeError![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, latency_magic);
    for (events) |event| {
        try appendBytes(&buf, alloc, event.name);
        try appendI64(&buf, alloc, event.last_ts);
        try appendI64(&buf, alloc, event.last_latency_ms);
        try appendI64(&buf, alloc, event.max_latency_ms);
        if (event.samples.len > latency_samples_max) return error.StateTooLarge;
        try appendU32(&buf, alloc, @intCast(event.samples.len));
        for (event.samples) |sample| {
            try appendI64(&buf, alloc, sample.timestamp_s);
            try appendI64(&buf, alloc, sample.latency_ms);
        }
    }
    return try buf.toOwnedSlice(alloc);
}

fn decodeLatencyEvent(alloc: Allocator, cur: *Cursor) Allocator.Error!?LatencyEventOwned {
    const name_raw = cur.readBytes() orelse return null;
    const last_ts = cur.readI64() orelse return null;
    const last_latency_ms = cur.readI64() orelse return null;
    const max_latency_ms = cur.readI64() orelse return null;
    const sample_count_u32 = cur.readU32() orelse return null;
    const sample_count: usize = sample_count_u32;
    if (sample_count > latency_samples_max) return null;
    if (sample_count > cur.remaining() / 16) return null;

    const samples = try alloc.alloc(LatencySample, sample_count);
    var initialized: usize = 0;
    errdefer alloc.free(samples);
    while (initialized < sample_count) : (initialized += 1) {
        const ts = cur.readI64() orelse {
            alloc.free(samples);
            return null;
        };
        const latency_ms = cur.readI64() orelse {
            alloc.free(samples);
            return null;
        };
        samples[initialized] = .{ .timestamp_s = ts, .latency_ms = latency_ms };
    }
    const name_copy = try alloc.dupe(u8, name_raw);
    errdefer alloc.free(name_copy);
    return LatencyEventOwned{
        .name = name_copy,
        .samples = samples,
        .last_ts = last_ts,
        .last_latency_ms = last_latency_ms,
        .max_latency_ms = max_latency_ms,
    };
}

pub fn decodeLatency(alloc: Allocator, data: []const u8) Allocator.Error!LatencyState {
    var list: std.ArrayList(LatencyEventOwned) = .empty;
    errdefer {
        for (list.items) |*e| e.deinit(alloc);
        list.deinit(alloc);
    }
    if (data.len < latency_magic.len or !std.mem.eql(u8, data[0..latency_magic.len], latency_magic)) {
        return .{ .events = try list.toOwnedSlice(alloc) };
    }
    var cur: Cursor = .{ .data = data, .pos = latency_magic.len };
    while (true) {
        const maybe_event = try decodeLatencyEvent(alloc, &cur);
        const event = maybe_event orelse break;
        list.append(alloc, event) catch |err| {
            var owned = event;
            owned.deinit(alloc);
            return err;
        };
    }
    return .{ .events = try list.toOwnedSlice(alloc) };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "latency histogram bucket boundaries" {
    try std.testing.expectEqual(@as(usize, 0), bucketIndexFor(0));
    try std.testing.expectEqual(@as(usize, 0), bucketIndexFor(1));
    try std.testing.expectEqual(@as(usize, 1), bucketIndexFor(2));
    try std.testing.expectEqual(@as(usize, 2), bucketIndexFor(3));
    try std.testing.expectEqual(@as(usize, 2), bucketIndexFor(4));
    try std.testing.expectEqual(@as(usize, 4), bucketIndexFor(16));
    try std.testing.expectEqual(@as(usize, 5), bucketIndexFor(17));
    try std.testing.expectEqual(@as(usize, 5), bucketIndexFor(33));
    try std.testing.expectEqual(@as(usize, 6), bucketIndexFor(34));
    try std.testing.expectEqual(bucket_count - 1, bucketIndexFor(1_000_000));
    try std.testing.expectEqual(bucket_count - 1, bucketIndexFor(std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(u64, 1), bucketUpperUs(0));
    try std.testing.expectEqual(@as(u64, 2), bucketUpperUs(1));
    try std.testing.expectEqual(@as(u64, 1_081_344), bucketUpperUs(bucket_count - 1));
}

test "cumulative latency histogram helpers" {
    var exact: [bucket_count]u64 = @splat(0);
    exact[0] = 2;
    exact[3] = 1;
    exact[bucket_count - 1] = 4;
    var cumulative: [bucket_count]u64 = undefined;
    cumulativeCounts(&exact, &cumulative);
    try std.testing.expectEqual(@as(u64, 2), cumulative[0]);
    try std.testing.expectEqual(@as(u64, 2), cumulative[2]);
    try std.testing.expectEqual(@as(u64, 3), cumulative[3]);
    try std.testing.expectEqual(@as(u64, 3), cumulative[bucket_count - 2]);
    try std.testing.expectEqual(@as(u64, 7), cumulative[bucket_count - 1]);
    try std.testing.expectEqual(@as(usize, 3), nonEmptyBucketCount(&exact));
}

test "slowlog sidecar empty, roundtrip, truncation and corruption" {
    const alloc = std.testing.allocator;

    const empty = try encodeSlowlog(alloc, 42, &.{});
    defer alloc.free(empty);
    var empty_state = try decodeSlowlog(alloc, empty);
    defer empty_state.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 42), empty_state.next_id);
    try std.testing.expectEqual(@as(usize, 0), empty_state.entries.len);

    const args0 = [_][]const u8{ "SET", "key", "value" };
    const args1 = [_][]const u8{"GET"};
    const no_args = [_][]const u8{};
    const views = [_]SlowlogEntryView{
        .{ .id = 0, .unix_sec = 1_700_000_000, .duration_us = 12_345, .args = &args0, .client_addr = "127.0.0.1:0", .client_name = "conn-1" },
        .{ .id = 7, .unix_sec = -5, .duration_us = 999, .args = &args1, .client_addr = "127.0.0.1:0", .client_name = "" },
        .{ .id = 8, .unix_sec = 5, .duration_us = 0, .args = &no_args, .client_addr = "", .client_name = "x" },
    };
    const encoded = try encodeSlowlog(alloc, 9, &views);
    defer alloc.free(encoded);
    var decoded = try decodeSlowlog(alloc, encoded);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 9), decoded.next_id);
    try std.testing.expectEqual(views.len, decoded.entries.len);
    for (views, decoded.entries) |view, entry| {
        try std.testing.expectEqual(view.id, entry.id);
        try std.testing.expectEqual(view.unix_sec, entry.unix_sec);
        try std.testing.expectEqual(view.duration_us, entry.duration_us);
        try std.testing.expectEqualStrings(view.client_addr, entry.client_addr);
        try std.testing.expectEqualStrings(view.client_name, entry.client_name);
        try std.testing.expectEqual(view.args.len, entry.args.len);
        for (view.args, entry.args) |a, b| try std.testing.expectEqualStrings(a, b);
    }

    // Truncating at every byte must keep only a valid prefix and never crash.
    var cut: usize = 0;
    while (cut < encoded.len) : (cut += 1) {
        var partial = try decodeSlowlog(alloc, encoded[0..cut]);
        defer partial.deinit(alloc);
        try std.testing.expect(partial.entries.len <= views.len);
        for (partial.entries, 0..) |entry, idx| {
            try std.testing.expectEqual(views[idx].id, entry.id);
        }
    }

    // Corrupt header magic decodes as an empty state.
    const corrupt_header = try alloc.dupe(u8, encoded);
    defer alloc.free(corrupt_header);
    corrupt_header[0] = 'X';
    var bad_header = try decodeSlowlog(alloc, corrupt_header);
    defer bad_header.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), bad_header.entries.len);

    // Single-byte corruption at every offset must not crash or leak.
    var pos: usize = 0;
    while (pos < encoded.len) : (pos += 1) {
        const mutated = try alloc.dupe(u8, encoded);
        defer alloc.free(mutated);
        mutated[pos] ^= 0xff;
        var state = try decodeSlowlog(alloc, mutated);
        defer state.deinit(alloc);
        try std.testing.expect(state.entries.len <= views.len);
    }

    // Truncated header still returns an empty state.
    var short_state = try decodeSlowlog(alloc, slowlog_magic);
    defer short_state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), short_state.entries.len);
}

test "latency sidecar empty, roundtrip, truncation and corruption" {
    const alloc = std.testing.allocator;

    const empty = try encodeLatency(alloc, &.{});
    defer alloc.free(empty);
    var empty_state = try decodeLatency(alloc, empty);
    defer empty_state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), empty_state.events.len);

    const samples0 = [_]LatencySample{
        .{ .timestamp_s = 1_700_000_000, .latency_ms = 5 },
        .{ .timestamp_s = 1_700_000_001, .latency_ms = 12 },
    };
    const no_samples = [_]LatencySample{};
    const views = [_]LatencyEventView{
        .{ .name = "fast-command", .samples = &samples0, .last_ts = 1_700_000_001, .last_latency_ms = 12, .max_latency_ms = 15 },
        .{ .name = "command", .samples = &no_samples, .last_ts = 0, .last_latency_ms = 0, .max_latency_ms = 0 },
    };
    const encoded = try encodeLatency(alloc, &views);
    defer alloc.free(encoded);
    var decoded = try decodeLatency(alloc, encoded);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(views.len, decoded.events.len);
    for (views, decoded.events) |view, event| {
        try std.testing.expectEqualStrings(view.name, event.name);
        try std.testing.expectEqual(view.last_ts, event.last_ts);
        try std.testing.expectEqual(view.last_latency_ms, event.last_latency_ms);
        try std.testing.expectEqual(view.max_latency_ms, event.max_latency_ms);
        try std.testing.expectEqual(view.samples.len, event.samples.len);
        for (view.samples, event.samples) |a, b| {
            try std.testing.expectEqual(a.timestamp_s, b.timestamp_s);
            try std.testing.expectEqual(a.latency_ms, b.latency_ms);
        }
    }

    var cut: usize = 0;
    while (cut < encoded.len) : (cut += 1) {
        var partial = try decodeLatency(alloc, encoded[0..cut]);
        defer partial.deinit(alloc);
        try std.testing.expect(partial.events.len <= views.len);
        for (partial.events, 0..) |event, idx| {
            try std.testing.expectEqualStrings(views[idx].name, event.name);
        }
    }

    const corrupt_header = try alloc.dupe(u8, encoded);
    defer alloc.free(corrupt_header);
    corrupt_header[0] = 'X';
    var bad_header = try decodeLatency(alloc, corrupt_header);
    defer bad_header.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), bad_header.events.len);

    var pos: usize = 0;
    while (pos < encoded.len) : (pos += 1) {
        const mutated = try alloc.dupe(u8, encoded);
        defer alloc.free(mutated);
        mutated[pos] ^= 0xff;
        var state = try decodeLatency(alloc, mutated);
        defer state.deinit(alloc);
        try std.testing.expect(state.events.len <= views.len);
    }

    var short_state = try decodeLatency(alloc, latency_magic);
    defer short_state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), short_state.events.len);
}
