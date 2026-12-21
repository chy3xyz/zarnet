//! Geo commands backed by sorted sets (GEOADD/GEODIST/GEOHASH/GEOPOS/GEOSEARCH/GEORADIUS).
//!
//! Geospatial data is stored in ordinary sorted sets exactly like Redis: the
//! member score is a 52-bit geohash integer (26 bits per axis, interleaved),
//! exactly representable in an f64. Coordinates are encoded/decoded with the
//! same latitude bounds Redis uses (-85.05112878..85.05112878).

const std = @import("std");
const c = @import("cmd_common.zig");
const specs = @import("specs.zig");
const util = @import("util.zig");

const Server = c.Server;
const Client = c.Client;
const Out = c.Out;
const CommandId = specs.CommandId;
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Geohash constants and pure helpers
// ---------------------------------------------------------------------------

const geo_lat_min: f64 = -85.05112878;
const geo_lat_max: f64 = 85.05112878;
const geo_lon_min: f64 = -180.0;
const geo_lon_max: f64 = 180.0;
const geo_step_bits: u6 = 26;
const geo_scale: f64 = 67108864.0; // 1 << 26
const geo_hash_mask: u64 = (@as(u64, 1) << 52) - 1;
const earth_radius_m: f64 = 6372797.560856;
const geoalpha = "0123456789bcdefghjkmnpqrstuvwxyz";

const LonLat = struct {
    lon: f64,
    lat: f64,
};

/// Interleave 26 latitude bits into even positions and 26 longitude bits into
/// odd positions (bit 0 lat LSB, bit 1 lon LSB, ..., bit 51 lon MSB). This
/// matches Redis' interleave64 ordering so scores are interoperable.
fn interleaveBits(lat: u64, lon: u64) u64 {
    var bits: u64 = 0;
    var i: u6 = 0;
    while (i < geo_step_bits) : (i += 1) {
        const shift: u6 = i * 2;
        bits |= ((lat >> i) & 1) << shift;
        bits |= ((lon >> i) & 1) << (shift + 1);
    }
    return bits;
}

fn deinterleaveBits(bits: u64) struct { lat: u32, lon: u32 } {
    var lat: u32 = 0;
    var lon: u32 = 0;
    var i: u6 = 0;
    while (i < geo_step_bits) : (i += 1) {
        const shift: u6 = i * 2;
        const bit_shift: u5 = @intCast(i);
        lat |= @as(u32, @intCast((bits >> shift) & 1)) << bit_shift;
        lon |= @as(u32, @intCast((bits >> (shift + 1)) & 1)) << bit_shift;
    }
    return .{ .lat = lat, .lon = lon };
}

fn encodeGeoRange(lon: f64, lat: f64, lon_min: f64, lon_max: f64, lat_min: f64, lat_max: f64) u64 {
    var lon_off = (lon - lon_min) / (lon_max - lon_min) * geo_scale;
    var lat_off = (lat - lat_min) / (lat_max - lat_min) * geo_scale;
    if (!(lon_off >= 0.0)) lon_off = 0.0;
    if (!(lat_off >= 0.0)) lat_off = 0.0;
    const max_off = geo_scale - 1.0;
    if (lon_off > max_off) lon_off = max_off;
    if (lat_off > max_off) lat_off = max_off;
    const lon_i: u64 = @intFromFloat(lon_off);
    const lat_i: u64 = @intFromFloat(lat_off);
    return interleaveBits(lat_i, lon_i);
}

/// Encode a WGS84 coordinate to the 52-bit internal geohash score.
fn geohashBits(lon: f64, lat: f64) u64 {
    return encodeGeoRange(lon, lat, geo_lon_min, geo_lon_max, geo_lat_min, geo_lat_max);
}

/// Decode a 52-bit internal geohash score to the center coordinate of its cell.
fn decodeCoord(bits: u64) LonLat {
    const parts = deinterleaveBits(bits & geo_hash_mask);
    const lat_span = geo_lat_max - geo_lat_min;
    const lon_span = geo_lon_max - geo_lon_min;
    const lat = geo_lat_min + ((@as(f64, @floatFromInt(parts.lat)) + 0.5) / geo_scale) * lat_span;
    const lon = geo_lon_min + ((@as(f64, @floatFromInt(parts.lon)) + 0.5) / geo_scale) * lon_span;
    return .{ .lon = lon, .lat = lat };
}

/// Convert a stored score to a geohash bit pattern; returns null for scores
/// that cannot represent a valid (non-negative, in-range) 64-bit value.
fn scoreToBits(score: f64) ?u64 {
    if (!c.isFinite(score) or score < 0.0 or score >= 18446744073709551616.0) return null;
    return @intFromFloat(score);
}

fn scoreToHashInt(score: f64) i64 {
    if (!c.isFinite(score) or score < 0.0 or score >= 9223372036854775808.0) return 0;
    return @intFromFloat(score);
}

fn degToRad(deg: f64) f64 {
    return deg * (std.math.pi / 180.0);
}

/// Haversine distance in meters using Redis' earth radius.
fn haversineDistance(lon1: f64, lat1: f64, lon2: f64, lat2: f64) f64 {
    const lat1r = degToRad(lat1);
    const lat2r = degToRad(lat2);
    const v = @sin(degToRad(lon2 - lon1) / 2.0);
    const u = @sin((lat2r - lat1r) / 2.0);
    var a = u * u + @cos(lat1r) * @cos(lat2r) * v * v;
    if (a < 0.0) a = 0.0;
    if (a > 1.0) a = 1.0;
    return 2.0 * earth_radius_m * std.math.asin(@sqrt(a));
}

/// Encode lon/lat into an 11-character geohash string, matching Redis'
/// GEOHASH output (lat -90..90, lon -180..180, 52-bit hash, 3 padding bits).
fn geohashString(lon: f64, lat: f64, buf: *[11]u8) void {
    const bits = encodeGeoRange(lon, lat, -180.0, 180.0, -90.0, 90.0);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const shift: u6 = @intCast(52 - (i + 1) * 5);
        const idx: usize = @intCast((bits >> shift) & 0x1f);
        buf[i] = geoalpha[idx];
    }
    // Redis emits 11 characters for a 52-bit hash and pads the final character
    // with zeros; its documented output always ends with '0'.
    buf[10] = '0';
}

fn unitMeters(s: []const u8) ?f64 {
    if (c.eqi(s, "m")) return 1.0;
    if (c.eqi(s, "km")) return 1000.0;
    if (c.eqi(s, "ft")) return 0.3048;
    if (c.eqi(s, "mi")) return 1609.34;
    return null;
}

fn parseUnitArg(s: []const u8, out: *Out) !?f64 {
    if (unitMeters(s)) |u| return u;
    try out.err("ERR unsupported unit provided. please use M, KM, FT, MI");
    return null;
}

fn fmtFixed4(buf: []u8, value: f64) []const u8 {
    var v = value;
    if (!(v >= 0.0)) v = 0.0;
    var scaled_f = @round(v * 10000.0);
    if (scaled_f > 9.0e15) scaled_f = 9.0e15;
    const scaled: u64 = @intFromFloat(scaled_f);
    return std.fmt.bufPrint(buf, "{d}.{d:0>4}", .{ scaled / 10000, scaled % 10000 }) catch "0.0000";
}

fn fmtFixed6(buf: []u8, value: f64) []const u8 {
    const v = value;
    var scaled_f = @round(v * 1000000.0);
    if (scaled_f < 0.0) scaled_f = -scaled_f;
    if (scaled_f > 9.0e15) scaled_f = 9.0e15;
    const scaled: u64 = @intFromFloat(scaled_f);
    const sign: []const u8 = if (v < 0.0) "-" else "";
    return std.fmt.bufPrint(buf, "{s}{d}.{d:0>6}", .{ sign, scaled / 1000000, scaled % 1000000 }) catch "0.000000";
}

fn fmtCoord(buf: []u8, value: f64) []const u8 {
    const v: f64 = if (value == 0.0) 0.0 else value;
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "0";
}

fn parseLongLat(lon_s: []const u8, lat_s: []const u8, out: *Out) !?LonLat {
    const lon = util.parseFloat(lon_s) catch {
        try c.floatErr(out);
        return null;
    };
    const lat = util.parseFloat(lat_s) catch {
        try c.floatErr(out);
        return null;
    };
    if (!(lon >= geo_lon_min and lon <= geo_lon_max) or
        !(lat >= geo_lat_min and lat <= geo_lat_max))
    {
        var b1: [64]u8 = undefined;
        var b2: [64]u8 = undefined;
        try out.errFmt("ERR invalid longitude,latitude pair {s},{s}", .{
            fmtFixed6(&b1, lon),
            fmtFixed6(&b2, lat),
        });
        return null;
    }
    return .{ .lon = lon, .lat = lat };
}

fn parseRadius(s: []const u8, out: *Out) !?f64 {
    const v = util.parseFloat(s) catch {
        try c.floatErr(out);
        return null;
    };
    if (!c.isFinite(v)) {
        try c.floatErr(out);
        return null;
    }
    if (v < 0.0) {
        try out.err("ERR radius cannot be negative");
        return null;
    }
    return v;
}

fn parseBoxDim(s: []const u8, out: *Out) !?f64 {
    const v = util.parseFloat(s) catch {
        try c.floatErr(out);
        return null;
    };
    if (!c.isFinite(v)) {
        try c.floatErr(out);
        return null;
    }
    if (v < 0.0) {
        try out.err("ERR height or width cannot be negative");
        return null;
    }
    return v;
}

// ---------------------------------------------------------------------------
// GarnetApi-backed zset helpers
// ---------------------------------------------------------------------------

const ZRead = enum { found, missing, wrong_type };

/// Collect all live entries of a GEO sorted set into borrowed pairs via the
/// page API. Member slices stay valid while the shard lock is held; no
/// member bytes are copied and the caller only owns the list buffer.
fn collectGeoEntries(
    srv: *Server,
    sess: *const c.StorageSession,
    key: []const u8,
    list: *std.ArrayList(c.ZSetEntry),
) !ZRead {
    var buf: [64]c.ZSetEntry = undefined;
    var cur: u64 = 0;
    while (true) {
        var page = c.ZSetPage{};
        switch (c.GarnetApi.zsetEntriesPage(sess, key, cur, buf[0..], &page)) {
            .found => {},
            .not_found => return .missing,
            .wrong_type => return .wrong_type,
            else => unreachable,
        }
        for (page.entries) |entry| try list.append(srv.gpa, entry);
        cur = page.next_cursor;
        if (cur == 0) break;
    }
    return .found;
}

// ---------------------------------------------------------------------------
// Query parsing and evaluation
// ---------------------------------------------------------------------------

const ShapeKind = enum { radius, box };

const Shape = struct {
    kind: ShapeKind = .radius,
    radius_m: f64 = 0.0,
    width_m: f64 = 0.0,
    height_m: f64 = 0.0,
    unit_m: f64 = 1.0,
};

const SortOrder = enum { none, asc, desc };

const QueryOptions = struct {
    withcoord: bool = false,
    withdist: bool = false,
    withhash: bool = false,
    count: ?usize = null,
    any: bool = false,
    sort: SortOrder = .none,
    store_key: ?[]const u8 = null,
    storedist: bool = false,
};

const FromKind = enum { member, lonlat };

const FromSource = struct {
    kind: FromKind,
    member: []const u8 = "",
    lonlat: LonLat = .{ .lon = 0.0, .lat = 0.0 },
};

const ParsedSearch = struct {
    from: FromSource,
    shape: Shape,
    opts: QueryOptions,
};

const ResultItem = struct {
    member: []const u8,
    score: f64,
    dist_m: f64,
    lon: f64,
    lat: f64,
};

fn parseCountOption(args: []const []const u8, idx: *usize, opts: *QueryOptions, out: *Out) !bool {
    if (idx.* + 1 >= args.len) {
        try c.syntaxErr(out);
        return false;
    }
    const raw = util.parseInt(args[idx.* + 1]) catch {
        try c.integerErr(out);
        return false;
    };
    if (raw <= 0) {
        try out.err("ERR COUNT must be > 0");
        return false;
    }
    opts.count = @intCast(raw);
    idx.* += 2;
    if (idx.* < args.len and c.eqi(args[idx.*], "ANY")) {
        opts.any = true;
        idx.* += 1;
    }
    return true;
}

/// Parse GEOSEARCH / GEOSEARCHSTORE options starting at args[start].
fn parseSearchArgs(args: []const []const u8, start: usize, is_store: bool, out: *Out) !?ParsedSearch {
    var p: ParsedSearch = .{
        .from = .{ .kind = .member },
        .shape = .{},
        .opts = .{},
    };
    var has_from = false;
    var has_by = false;
    var i: usize = start;
    while (i < args.len) {
        const tok = args[i];
        if (c.eqi(tok, "FROMMEMBER")) {
            if (has_from or i + 1 >= args.len) {
                try c.syntaxErr(out);
                return null;
            }
            p.from = .{ .kind = .member, .member = args[i + 1] };
            has_from = true;
            i += 2;
        } else if (c.eqi(tok, "FROMLONLAT")) {
            if (has_from or i + 2 >= args.len) {
                try c.syntaxErr(out);
                return null;
            }
            const ll = (try parseLongLat(args[i + 1], args[i + 2], out)) orelse return null;
            p.from = .{ .kind = .lonlat, .lonlat = ll };
            has_from = true;
            i += 3;
        } else if (c.eqi(tok, "BYRADIUS")) {
            if (has_by or i + 2 >= args.len) {
                try c.syntaxErr(out);
                return null;
            }
            const r = (try parseRadius(args[i + 1], out)) orelse return null;
            const unit_m = (try parseUnitArg(args[i + 2], out)) orelse return null;
            p.shape = .{ .kind = .radius, .radius_m = r * unit_m, .unit_m = unit_m };
            has_by = true;
            i += 3;
        } else if (c.eqi(tok, "BYBOX")) {
            if (has_by or i + 3 >= args.len) {
                try c.syntaxErr(out);
                return null;
            }
            const w = (try parseBoxDim(args[i + 1], out)) orelse return null;
            const h = (try parseBoxDim(args[i + 2], out)) orelse return null;
            const unit_m = (try parseUnitArg(args[i + 3], out)) orelse return null;
            p.shape = .{
                .kind = .box,
                .width_m = w * unit_m,
                .height_m = h * unit_m,
                .unit_m = unit_m,
            };
            has_by = true;
            i += 4;
        } else if (c.eqi(tok, "WITHCOORD")) {
            if (is_store) {
                try c.syntaxErr(out);
                return null;
            }
            p.opts.withcoord = true;
            i += 1;
        } else if (c.eqi(tok, "WITHDIST")) {
            if (is_store) {
                try c.syntaxErr(out);
                return null;
            }
            p.opts.withdist = true;
            i += 1;
        } else if (c.eqi(tok, "WITHHASH")) {
            if (is_store) {
                try c.syntaxErr(out);
                return null;
            }
            p.opts.withhash = true;
            i += 1;
        } else if (c.eqi(tok, "ASC")) {
            p.opts.sort = .asc;
            i += 1;
        } else if (c.eqi(tok, "DESC")) {
            p.opts.sort = .desc;
            i += 1;
        } else if (c.eqi(tok, "COUNT")) {
            if (!try parseCountOption(args, &i, &p.opts, out)) return null;
        } else if (is_store and c.eqi(tok, "STOREDIST")) {
            p.opts.storedist = true;
            i += 1;
        } else {
            try c.syntaxErr(out);
            return null;
        }
    }
    if (!has_from or !has_by) {
        try c.syntaxErr(out);
        return null;
    }
    return p;
}

/// Parse GEORADIUS / GEORADIUSBYMEMBER options starting at args[start].
fn parseRadiusOptions(
    args: []const []const u8,
    start: usize,
    allow_store: bool,
    opts: *QueryOptions,
    out: *Out,
) !bool {
    var i: usize = start;
    while (i < args.len) {
        const tok = args[i];
        if (c.eqi(tok, "WITHCOORD")) {
            opts.withcoord = true;
            i += 1;
        } else if (c.eqi(tok, "WITHDIST")) {
            opts.withdist = true;
            i += 1;
        } else if (c.eqi(tok, "WITHHASH")) {
            opts.withhash = true;
            i += 1;
        } else if (c.eqi(tok, "ASC")) {
            opts.sort = .asc;
            i += 1;
        } else if (c.eqi(tok, "DESC")) {
            opts.sort = .desc;
            i += 1;
        } else if (c.eqi(tok, "COUNT")) {
            if (!try parseCountOption(args, &i, opts, out)) return false;
        } else if (c.eqi(tok, "STORE")) {
            if (!allow_store or i + 1 >= args.len or opts.store_key != null) {
                try c.syntaxErr(out);
                return false;
            }
            opts.store_key = args[i + 1];
            opts.storedist = false;
            i += 2;
        } else if (c.eqi(tok, "STOREDIST")) {
            if (!allow_store or i + 1 >= args.len or opts.store_key != null) {
                try c.syntaxErr(out);
                return false;
            }
            opts.store_key = args[i + 1];
            opts.storedist = true;
            i += 2;
        } else {
            try c.syntaxErr(out);
            return false;
        }
    }
    if (opts.store_key != null and (opts.withcoord or opts.withdist or opts.withhash)) {
        try out.err("ERR STORE option in GEORADIUS is not compatible with WITHCOORD, WITHDIST and WITHHASH options");
        return false;
    }
    return true;
}

fn collectMatches(
    alloc: Allocator,
    entries: []const c.ZSetEntry,
    center_lon: f64,
    center_lat: f64,
    shape: Shape,
) ![]ResultItem {
    var list: std.ArrayList(ResultItem) = .empty;
    errdefer list.deinit(alloc);
    for (entries) |entry| {
        const score = entry.score;
        const bits = scoreToBits(score) orelse continue;
        const coord = decodeCoord(bits);
        const dist_m = haversineDistance(center_lon, center_lat, coord.lon, coord.lat);
        const inside = switch (shape.kind) {
            .radius => dist_m <= shape.radius_m,
            .box => blk: {
                const lat_dist = haversineDistance(center_lon, center_lat, center_lon, coord.lat);
                if (lat_dist > shape.height_m / 2.0) break :blk false;
                const lon_dist = haversineDistance(center_lon, coord.lat, coord.lon, coord.lat);
                break :blk lon_dist <= shape.width_m / 2.0;
            },
        };
        if (!inside) continue;
        try list.append(alloc, .{
            .member = entry.member,
            .score = score,
            .dist_m = dist_m,
            .lon = coord.lon,
            .lat = coord.lat,
        });
    }
    return try list.toOwnedSlice(alloc);
}

fn itemLessAsc(_: void, a: ResultItem, b: ResultItem) bool {
    if (a.dist_m < b.dist_m) return true;
    if (a.dist_m > b.dist_m) return false;
    return std.mem.order(u8, a.member, b.member) == .lt;
}

fn itemLessDesc(_: void, a: ResultItem, b: ResultItem) bool {
    if (a.dist_m > b.dist_m) return true;
    if (a.dist_m < b.dist_m) return false;
    return std.mem.order(u8, a.member, b.member) == .lt;
}

/// Sort results and apply COUNT. Default order is distance ascending (also
/// used when COUNT is present without an explicit sort/ANY, as required).
fn sortAndLimit(items: []ResultItem, opts: QueryOptions) []ResultItem {
    if (opts.sort == .desc) {
        std.mem.sort(ResultItem, items, {}, itemLessDesc);
    } else {
        std.mem.sort(ResultItem, items, {}, itemLessAsc);
    }
    if (opts.count) |cnt| {
        if (cnt < items.len) return items[0..cnt];
    }
    return items;
}

fn emitSearchResults(out: *Out, items: []const ResultItem, opts: QueryOptions, unit_m: f64) !void {
    const with_any = opts.withcoord or opts.withdist or opts.withhash;
    try out.arrayLen(items.len);
    if (!with_any) {
        for (items) |item| try out.bulk(item.member);
        return;
    }
    var dbuf: [64]u8 = undefined;
    var cbuf: [64]u8 = undefined;
    for (items) |item| {
        var fields: usize = 1;
        if (opts.withdist) fields += 1;
        if (opts.withhash) fields += 1;
        if (opts.withcoord) fields += 1;
        try out.arrayLen(fields);
        try out.bulk(item.member);
        if (opts.withdist) {
            const d = if (unit_m > 0.0) item.dist_m / unit_m else item.dist_m;
            try out.bulk(fmtFixed4(&dbuf, d));
        }
        if (opts.withhash) {
            try out.int(scoreToHashInt(item.score));
        }
        if (opts.withcoord) {
            try out.arrayLen(2);
            try out.bulk(fmtCoord(&cbuf, item.lon));
            try out.bulk(fmtCoord(&cbuf, item.lat));
        }
    }
}

/// Replace destination with a zset built from items through GarnetApi (empty
/// items delete the destination). Handles dest == source safely because item
/// members borrow locked live storage and zsetReplaceEntries copies missing
/// members before removing stale ones.
fn writeStoreDestination(
    srv: *Server,
    sess: *const c.StorageSession,
    dest: []const u8,
    items: []const ResultItem,
    storedist: bool,
    unit_m: f64,
) !void {
    if (items.len == 0) {
        _ = try c.GarnetApi.zsetReplaceEntries(sess, dest, &[_]c.ZSetEntry{});
        return;
    }
    const entries = try srv.gpa.alloc(c.ZSetEntry, items.len);
    defer srv.gpa.free(entries);
    for (items, 0..) |item, idx| {
        const score = if (storedist) item.dist_m / unit_m else item.score;
        entries[idx] = .{ .member = item.member, .score = score };
    }
    _ = try c.GarnetApi.zsetReplaceEntries(sess, dest, entries);
}

// ---------------------------------------------------------------------------
// Command handlers
// ---------------------------------------------------------------------------

fn handleGeoAdd(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const key = args[1];
    var nx = false;
    var xx = false;
    var ch = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (c.eqi(args[i], "NX")) {
            nx = true;
        } else if (c.eqi(args[i], "XX")) {
            xx = true;
        } else if (c.eqi(args[i], "CH")) {
            ch = true;
        } else break;
    }
    if (nx and xx) {
        try c.syntaxErr(out);
        return;
    }
    const rem = args.len - i;
    if (rem == 0 or rem % 3 != 0) {
        try c.syntaxErr(out);
        return;
    }
    // Check the key type first so WRONGTYPE is reported before coordinate
    // validation, matching the previous command ordering.
    var existed = false;
    var key_len: usize = 0;
    switch (c.GarnetApi.zsetLen(sess, key, &key_len)) {
        .not_found => {},
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => existed = true,
        else => unreachable,
    }

    // Validate and compute all coordinates before building the write set.
    const ParsedTriple = struct { member: []const u8, score: f64 };
    var parsed: std.ArrayList(ParsedTriple) = .empty;
    defer parsed.deinit(srv.gpa);
    var j = i;
    while (j < args.len) : (j += 3) {
        const ll = (try parseLongLat(args[j], args[j + 1], out)) orelse return;
        const bits = geohashBits(ll.lon, ll.lat);
        try parsed.append(srv.gpa, .{ .member = args[j + 2], .score = @floatFromInt(bits) });
    }

    // Apply triples in order against the pre-command key plus earlier triples
    // in this command (matching the previous working-copy semantics).
    var pending = std.StringHashMap(f64).init(srv.gpa);
    defer pending.deinit();
    var computed: std.ArrayList(c.ZSetEntry) = .empty;
    defer computed.deinit(srv.gpa);
    var added: i64 = 0;
    var changed: i64 = 0;
    for (parsed.items) |p| {
        var cur: ?f64 = pending.get(p.member);
        if (cur == null and existed) {
            switch (c.GarnetApi.zsetScore(sess, key, p.member, &cur)) {
                .found => {},
                .not_found => cur = null,
                .wrong_type => {
                    try c.wrongType(out);
                    return;
                },
                else => unreachable,
            }
        }
        if (cur) |old| {
            if (nx) continue;
            if (old == p.score) continue;
            try pending.put(p.member, p.score);
            try computed.append(srv.gpa, .{ .member = p.member, .score = p.score });
            changed += 1;
        } else {
            if (xx) continue;
            try pending.put(p.member, p.score);
            try computed.append(srv.gpa, .{ .member = p.member, .score = p.score });
            added += 1;
            changed += 1;
        }
    }
    if (computed.items.len > 0) {
        const outcome = try c.GarnetApi.zsetAddEntries(sess, key, computed.items);
        if (outcome.status == .wrong_type) {
            try c.wrongType(out);
            return;
        }
    }
    if (ch) try out.int(changed) else try out.int(added);
}

fn handleGeoDist(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    if (args.len > 5) {
        try c.syntaxErr(out);
        return;
    }
    var unit_m: f64 = 1.0;
    if (args.len == 5) {
        unit_m = (try parseUnitArg(args[4], out)) orelse return;
    }
    var s1_opt: ?f64 = null;
    switch (c.GarnetApi.zsetScore(sess, args[1], args[2], &s1_opt)) {
        .not_found => {
            try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    const s1 = s1_opt orelse {
        try out.nil();
        return;
    };
    var s2_opt: ?f64 = null;
    switch (c.GarnetApi.zsetScore(sess, args[1], args[3], &s2_opt)) {
        .not_found => {
            try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    const s2 = s2_opt orelse {
        try out.nil();
        return;
    };
    const b1 = scoreToBits(s1) orelse {
        try out.nil();
        return;
    };
    const b2 = scoreToBits(s2) orelse {
        try out.nil();
        return;
    };
    const c1 = decodeCoord(b1);
    const c2 = decodeCoord(b2);
    const dist_m = haversineDistance(c1.lon, c1.lat, c2.lon, c2.lat);
    var buf: [64]u8 = undefined;
    try out.bulk(fmtFixed4(&buf, dist_m / unit_m));
}

fn handleGeoHash(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    const key = args[1];
    const n = args.len - 2;
    var total: usize = 0;
    switch (c.GarnetApi.zsetLen(sess, key, &total)) {
        .not_found => {
            try out.arrayLen(n);
            var k: usize = 0;
            while (k < n) : (k += 1) try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    try out.arrayLen(n);
    var buf: [11]u8 = undefined;
    for (args[2..]) |member| {
        var s_opt: ?f64 = null;
        switch (c.GarnetApi.zsetScore(sess, key, member, &s_opt)) {
            .found => {},
            .not_found, .wrong_type => unreachable,
            else => unreachable,
        }
        const s = s_opt orelse {
            try out.nil();
            continue;
        };
        const bits = scoreToBits(s) orelse {
            try out.nil();
            continue;
        };
        const coord = decodeCoord(bits);
        geohashString(coord.lon, coord.lat, &buf);
        try out.bulk(&buf);
    }
}

fn handleGeoPos(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    _ = srv;
    const key = args[1];
    const n = args.len - 2;
    var total: usize = 0;
    switch (c.GarnetApi.zsetLen(sess, key, &total)) {
        .not_found => {
            try out.arrayLen(n);
            var k: usize = 0;
            while (k < n) : (k += 1) try out.nil();
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
        else => unreachable,
    }
    try out.arrayLen(n);
    var buf: [64]u8 = undefined;
    for (args[2..]) |member| {
        var s_opt: ?f64 = null;
        switch (c.GarnetApi.zsetScore(sess, key, member, &s_opt)) {
            .found => {},
            .not_found, .wrong_type => unreachable,
            else => unreachable,
        }
        const s = s_opt orelse {
            try out.nil();
            continue;
        };
        const bits = scoreToBits(s) orelse {
            try out.nil();
            continue;
        };
        const coord = decodeCoord(bits);
        try out.arrayLen(2);
        try out.bulk(fmtCoord(&buf, coord.lon));
        try out.bulk(fmtCoord(&buf, coord.lat));
    }
}

fn handleGeoSearch(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const parsed = (try parseSearchArgs(args, 2, false, out)) orelse return;
    const key = args[1];
    var center: LonLat = undefined;
    if (parsed.from.kind == .member) {
        var score_opt: ?f64 = null;
        switch (c.GarnetApi.zsetScore(sess, key, parsed.from.member, &score_opt)) {
            .not_found => {
                try out.arrayLen(0);
                return;
            },
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            .found => {},
            else => unreachable,
        }
        const s = score_opt orelse {
            try out.arrayLen(0);
            return;
        };
        const bits = scoreToBits(s) orelse {
            try out.arrayLen(0);
            return;
        };
        center = decodeCoord(bits);
    } else {
        center = parsed.from.lonlat;
    }
    var entries: std.ArrayList(c.ZSetEntry) = .empty;
    defer entries.deinit(srv.gpa);
    switch (try collectGeoEntries(srv, sess, key, &entries)) {
        .missing => {
            try out.arrayLen(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    const items = try collectMatches(srv.gpa, entries.items, center.lon, center.lat, parsed.shape);
    defer srv.gpa.free(items);
    const selected = sortAndLimit(items, parsed.opts);
    try emitSearchResults(out, selected, parsed.opts, parsed.shape.unit_m);
}

fn handleGeoSearchStore(srv: *Server, sess: *const c.StorageSession, args: []const []const u8, out: *Out) !void {
    const dest = args[1];
    const source = args[2];
    const parsed = (try parseSearchArgs(args, 3, true, out)) orelse return;
    var center: LonLat = undefined;
    if (parsed.from.kind == .member) {
        var score_opt: ?f64 = null;
        switch (c.GarnetApi.zsetScore(sess, source, parsed.from.member, &score_opt)) {
            .not_found => {
                try writeStoreDestination(srv, sess, dest, &[_]ResultItem{}, parsed.opts.storedist, parsed.shape.unit_m);
                try out.int(0);
                return;
            },
            .wrong_type => {
                try c.wrongType(out);
                return;
            },
            .found => {},
            else => unreachable,
        }
        const s = score_opt orelse {
            try writeStoreDestination(srv, sess, dest, &[_]ResultItem{}, parsed.opts.storedist, parsed.shape.unit_m);
            try out.int(0);
            return;
        };
        const bits = scoreToBits(s) orelse {
            try writeStoreDestination(srv, sess, dest, &[_]ResultItem{}, parsed.opts.storedist, parsed.shape.unit_m);
            try out.int(0);
            return;
        };
        center = decodeCoord(bits);
    } else {
        center = parsed.from.lonlat;
    }
    var entries: std.ArrayList(c.ZSetEntry) = .empty;
    defer entries.deinit(srv.gpa);
    switch (try collectGeoEntries(srv, sess, source, &entries)) {
        .missing => {
            try writeStoreDestination(srv, sess, dest, &[_]ResultItem{}, parsed.opts.storedist, parsed.shape.unit_m);
            try out.int(0);
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    const items = try collectMatches(srv.gpa, entries.items, center.lon, center.lat, parsed.shape);
    defer srv.gpa.free(items);
    const selected = sortAndLimit(items, parsed.opts);
    try writeStoreDestination(srv, sess, dest, selected, parsed.opts.storedist, parsed.shape.unit_m);
    try out.int(@intCast(selected.len));
}

fn handleGeoRadius(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
    allow_store: bool,
) !void {
    const key = args[1];
    const center = (try parseLongLat(args[2], args[3], out)) orelse return;
    const radius = (try parseRadius(args[4], out)) orelse return;
    const unit_m = (try parseUnitArg(args[5], out)) orelse return;
    var opts: QueryOptions = .{};
    if (!try parseRadiusOptions(args, 6, allow_store, &opts, out)) return;
    const shape: Shape = .{ .kind = .radius, .radius_m = radius * unit_m, .unit_m = unit_m };
    var entries: std.ArrayList(c.ZSetEntry) = .empty;
    defer entries.deinit(srv.gpa);
    switch (try collectGeoEntries(srv, sess, key, &entries)) {
        .missing => {
            if (opts.store_key) |dest| {
                try writeStoreDestination(srv, sess, dest, &[_]ResultItem{}, opts.storedist, unit_m);
                try out.int(0);
            } else {
                try out.arrayLen(0);
            }
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    const items = try collectMatches(srv.gpa, entries.items, center.lon, center.lat, shape);
    defer srv.gpa.free(items);
    const selected = sortAndLimit(items, opts);
    if (opts.store_key) |dest| {
        try writeStoreDestination(srv, sess, dest, selected, opts.storedist, unit_m);
        try out.int(@intCast(selected.len));
    } else {
        try emitSearchResults(out, selected, opts, unit_m);
    }
}

fn handleGeoRadiusByMember(
    srv: *Server,
    sess: *const c.StorageSession,
    args: []const []const u8,
    out: *Out,
    allow_store: bool,
) !void {
    const key = args[1];
    const member = args[2];
    const radius = (try parseRadius(args[3], out)) orelse return;
    const unit_m = (try parseUnitArg(args[4], out)) orelse return;
    var opts: QueryOptions = .{};
    if (!try parseRadiusOptions(args, 5, allow_store, &opts, out)) return;
    const shape: Shape = .{ .kind = .radius, .radius_m = radius * unit_m, .unit_m = unit_m };
    var entries: std.ArrayList(c.ZSetEntry) = .empty;
    defer entries.deinit(srv.gpa);
    switch (try collectGeoEntries(srv, sess, key, &entries)) {
        .missing => {
            if (opts.store_key) |dest| {
                try writeStoreDestination(srv, sess, dest, &[_]ResultItem{}, opts.storedist, unit_m);
                try out.int(0);
            } else {
                try out.arrayLen(0);
            }
            return;
        },
        .wrong_type => {
            try c.wrongType(out);
            return;
        },
        .found => {},
    }
    var s_opt: ?f64 = null;
    switch (c.GarnetApi.zsetScore(sess, key, member, &s_opt)) {
        .found => {},
        .not_found, .wrong_type => unreachable,
        else => unreachable,
    }
    const s = s_opt orelse {
        try out.err("ERR could not decode requested zset member");
        return;
    };
    const bits = scoreToBits(s) orelse {
        try out.err("ERR could not decode requested zset member");
        return;
    };
    const center = decodeCoord(bits);
    const items = try collectMatches(srv.gpa, entries.items, center.lon, center.lat, shape);
    defer srv.gpa.free(items);
    const selected = sortAndLimit(items, opts);
    if (opts.store_key) |dest| {
        try writeStoreDestination(srv, sess, dest, selected, opts.storedist, unit_m);
        try out.int(@intCast(selected.len));
    } else {
        try emitSearchResults(out, selected, opts, unit_m);
    }
}

pub fn dispatch(srv: *Server, cl: *Client, id: CommandId, args: []const []const u8, out: *Out) !bool {
    var sess = c.openSession(srv, cl, c.nowMs(srv));
    switch (id) {
        .GEOADD => try handleGeoAdd(srv, &sess, args, out),
        .GEODIST => try handleGeoDist(srv, &sess, args, out),
        .GEOHASH => try handleGeoHash(srv, &sess, args, out),
        .GEOPOS => try handleGeoPos(srv, &sess, args, out),
        .GEOSEARCH => try handleGeoSearch(srv, &sess, args, out),
        .GEOSEARCHSTORE => try handleGeoSearchStore(srv, &sess, args, out),
        .GEORADIUS => try handleGeoRadius(srv, &sess, args, out, true),
        .GEORADIUS_RO => try handleGeoRadius(srv, &sess, args, out, false),
        .GEORADIUSBYMEMBER => try handleGeoRadiusByMember(srv, &sess, args, out, true),
        .GEORADIUSBYMEMBER_RO => try handleGeoRadiusByMember(srv, &sess, args, out, false),
        else => return false,
    }
    return true;
}

// ---------------------------------------------------------------------------
// Tests for pure helpers
// ---------------------------------------------------------------------------

test "geohash encode matches Redis score and decode roundtrips" {
    const bits = geohashBits(13.361389, 38.115556);
    try std.testing.expectEqual(@as(u64, 3479099956230698), bits);
    const c1 = decodeCoord(bits);
    try std.testing.expectApproxEqAbs(@as(f64, 13.361389), c1.lon, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f64, 38.115556), c1.lat, 1e-5);
    // Re-encoding the cell center is stable and recovers the same score.
    try std.testing.expectEqual(bits, geohashBits(c1.lon, c1.lat));
}

test "geohash decode error is sub-meter" {
    // Random-ish test coordinates across the valid range.
    const points = [_]LonLat{
        .{ .lon = 0.0, .lat = 0.0 },
        .{ .lon = -122.4194, .lat = 37.7749 },
        .{ .lon = 151.2093, .lat = -33.8688 },
        .{ .lon = 180.0, .lat = 85.05112878 },
        .{ .lon = -180.0, .lat = -85.05112878 },
    };
    for (points) |p| {
        const bits = geohashBits(p.lon, p.lat);
        const back = decodeCoord(bits);
        const err_m = haversineDistance(p.lon, p.lat, back.lon, back.lat);
        try std.testing.expect(err_m < 1.0);
    }
}

test "haversine known distance Palermo to Catania" {
    const palermo = decodeCoord(geohashBits(13.361389, 38.115556));
    const catania = decodeCoord(geohashBits(15.087269, 37.502669));
    const d = haversineDistance(palermo.lon, palermo.lat, catania.lon, catania.lat);
    // Redis GEODIST reports 166274.1516 meters.
    try std.testing.expectApproxEqAbs(@as(f64, 166274.1516), d, 1.0);
}

test "unit conversion" {
    try std.testing.expectEqual(@as(?f64, 1.0), unitMeters("m"));
    try std.testing.expectEqual(@as(?f64, 1.0), unitMeters("M"));
    try std.testing.expectEqual(@as(?f64, 1000.0), unitMeters("km"));
    try std.testing.expectEqual(@as(?f64, 1000.0), unitMeters("KM"));
    try std.testing.expectEqual(@as(?f64, 0.3048), unitMeters("ft"));
    try std.testing.expectEqual(@as(?f64, 1609.34), unitMeters("mi"));
    try std.testing.expect(unitMeters("yard") == null);
}

test "geohash string is 11 chars and matches Redis example" {
    const palermo = decodeCoord(geohashBits(13.361389, 38.115556));
    var buf: [11]u8 = undefined;
    geohashString(palermo.lon, palermo.lat, &buf);
    try std.testing.expectEqualStrings("sqc8b49rny0", &buf);
    for (buf) |ch| {
        try std.testing.expect(std.mem.indexOfScalar(u8, geoalpha, ch) != null);
    }
}

test "fixed formatting helpers" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("166274.1516", fmtFixed4(&buf, 166274.1516));
    try std.testing.expectEqualStrings("0.0000", fmtFixed4(&buf, 0.0));
    try std.testing.expectEqualStrings("-12.500000", fmtFixed6(&buf, -12.5));
    try std.testing.expectEqualStrings("200.000000", fmtFixed6(&buf, 200.0));
}
