const std = @import("std");
const builtin = @import("builtin");

pub const DIM: usize = 14;
pub const LANES: usize = 16;
pub const K: usize = 5;
pub const SCALE: f64 = 10000.0;
pub const SENTINEL: i16 = -10000;

pub const MAX_AMOUNT: f64 = 10000;
pub const MAX_INSTALLMENTS: f64 = 12;
pub const AMOUNT_VS_AVG_RATIO: f64 = 10;
pub const MAX_MINUTES: f64 = 1440;
pub const MAX_KM: f64 = 1000;
pub const MAX_TX_COUNT_24H: f64 = 20;
pub const MAX_MERCHANT_AVG: f64 = 10000;

pub const Vec = [LANES]i16;

pub const Fields = struct {
    amount: f64,
    installments: f64,
    hour: u8,
    dow: u8,
    has_last: bool,
    minutes: f64,
    last_km: f64,
    km_home: f64,
    tx_count_24h: f64,
    is_online: bool,
    card_present: bool,
    unknown_merchant: bool,
    mcc_risk: f64,
    avg_amount: f64,
    merch_avg: f64,
};

fn clamp01(v: f64) f64 {
    return if (v < 0) 0 else if (v > 1) 1 else v;
}

fn q(v: f64) i16 {
    return @intFromFloat(@round(clamp01(v) * SCALE));
}

pub fn buildVector(f: Fields) Vec {
    var out: Vec = @splat(0);
    out[0] = q(f.amount / MAX_AMOUNT);
    out[1] = q(f.installments / MAX_INSTALLMENTS);
    out[2] = q((f.amount / f.avg_amount) / AMOUNT_VS_AVG_RATIO);
    out[3] = q(@as(f64, @floatFromInt(f.hour)) / 23.0);
    out[4] = q(@as(f64, @floatFromInt(f.dow)) / 6.0);
    if (f.has_last) {
        out[5] = q(f.minutes / MAX_MINUTES);
        out[6] = q(f.last_km / MAX_KM);
    } else {
        out[5] = SENTINEL;
        out[6] = SENTINEL;
    }
    out[7] = q(f.km_home / MAX_KM);
    out[8] = q(f.tx_count_24h / MAX_TX_COUNT_24H);
    out[9] = if (f.is_online) SCALE_I else 0;
    out[10] = if (f.card_present) SCALE_I else 0;
    out[11] = if (f.unknown_merchant) SCALE_I else 0;
    out[12] = q(f.mcc_risk);
    out[13] = q(f.merch_avg / MAX_MERCHANT_AVG);
    return out;
}

const SCALE_I: i16 = 10000;

pub fn mccRisk(code: []const u8) f64 {
    if (code.len != 4) return 0.5;
    return switch (std.mem.readInt(u32, code[0..4], .big)) {
        std.mem.readInt(u32, "5411", .big) => 0.15,
        std.mem.readInt(u32, "5812", .big) => 0.30,
        std.mem.readInt(u32, "5912", .big) => 0.20,
        std.mem.readInt(u32, "5944", .big) => 0.45,
        std.mem.readInt(u32, "7801", .big) => 0.80,
        std.mem.readInt(u32, "7802", .big) => 0.75,
        std.mem.readInt(u32, "7995", .big) => 0.85,
        std.mem.readInt(u32, "4511", .big) => 0.35,
        std.mem.readInt(u32, "5311", .big) => 0.25,
        std.mem.readInt(u32, "5999", .big) => 0.50,
        else => 0.5,
    };
}

pub fn dayOfWeek(year: i32, month: u8, day: u8) u8 {
    const t = [_]i32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    var y = year;
    if (month < 3) y -= 1;
    const m: usize = @intCast(month - 1);
    const dow = @mod(y + @divTrunc(y, 4) - @divTrunc(y, 100) + @divTrunc(y, 400) + t[m] + @as(i32, day), 7);
    return @intCast(@mod(dow + 6, 7));
}

pub fn tsToEpoch(s: []const u8) i64 {
    const y = parseInt(s[0..4]);
    const mo = parseInt(s[5..7]);
    const d = parseInt(s[8..10]);
    const h = parseInt(s[11..13]);
    const mi = parseInt(s[14..16]);
    const se = parseInt(s[17..19]);
    return daysFromCivil(y, @intCast(mo), @intCast(d)) * 86400 +
        @as(i64, h) * 3600 + @as(i64, mi) * 60 + @as(i64, se);
}

fn parseInt(s: []const u8) i64 {
    var v: i64 = 0;
    for (s) |c| v = v * 10 + (c - '0');
    return v;
}

fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    var y = y_in;
    if (m <= 2) y -= 1;
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const doy = @divTrunc((153 * (if (m > 2) m - 3 else m + 9) + 2), 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub inline fn madd(d: I16x16) I32x8 {
    if (comptime use_asm) {
        return asm ("vpmaddwd %[in], %[in], %[out]"
            : [out] "=x" (-> I32x8),
            : [in] "x" (d),
        );
    }
    const w: @Vector(2 * BLOCK, i32) = d;
    const sq = w *% w;
    const even = @shuffle(i32, sq, undefined, [BLOCK]i32{ 0, 2, 4, 6, 8, 10, 12, 14 });
    const odd = @shuffle(i32, sq, undefined, [BLOCK]i32{ 1, 3, 5, 7, 9, 11, 13, 15 });
    return even +% odd;
}

pub inline fn sqdist(a: *const Vec, b: *const Vec) i64 {
    const va: I16x16 = a.*;
    const vb: I16x16 = b.*;
    return @reduce(.Add, madd(va -% vb));
}

pub const BLOCK: usize = 8;
pub const PAIRS: usize = 7;
pub const I32x8 = @Vector(BLOCK, i32);
pub const I16x16 = @Vector(2 * BLOCK, i16);
pub const Query = [PAIRS]I32x8;

pub const PAD_ID: u32 = 0xFFFFFFFF;
pub const EMPTY_KEY: u64 = std.math.maxInt(u64);
pub const MAX_DIST: i32 = std.math.maxInt(i32);

pub const Block = extern struct {
    pair: [PAIRS][2 * BLOCK]i16 align(64),
    id: [BLOCK]u32,
};

pub const Bounds8 = extern struct {
    mn: [PAIRS][2 * BLOCK]i16 align(64),
    mx: [PAIRS][2 * BLOCK]i16,
    count: [2][BLOCK]u8,
    has: [2]u8,

    pub fn set(self: *Bounds8, lane: usize, mn: *const Vec, mx: *const Vec, legit: usize, frauds: usize) void {
        inline for (0..PAIRS) |p| {
            self.mn[p][2 * lane] = mn[2 * p];
            self.mn[p][2 * lane + 1] = mn[2 * p + 1];
            self.mx[p][2 * lane] = mx[2 * p];
            self.mx[p][2 * lane + 1] = mx[2 * p + 1];
        }
        const bit = @as(u8, 1) << @intCast(lane);
        self.count[0][lane] = @intCast(@min(legit, 255));
        self.count[1][lane] = @intCast(@min(frauds, 255));
        if (legit != 0) self.has[0] |= bit;
        if (frauds != 0) self.has[1] |= bit;
    }
};

comptime {
    std.debug.assert(@sizeOf(Block) == 256);
    std.debug.assert(@sizeOf(Bounds8) == 512);
}

const has_avx2 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
const use_asm = has_avx2 and builtin.mode != .debug;

pub inline fn refId(orig: u32, label: u8) u32 {
    return (orig << 1) | label;
}

pub inline fn makeKey(dist: i32, id: u32) u64 {
    return (@as(u64, @as(u32, @bitCast(dist))) << 32) | id;
}

pub inline fn keyDist(key: u64) i32 {
    return @intCast(@min(key >> 32, MAX_DIST));
}

pub inline fn packQuery(query: *const Vec) Query {
    var qp: Query = undefined;
    inline for (0..PAIRS) |p| {
        const lo: u32 = @as(u16, @bitCast(query[2 * p]));
        const hi: u32 = @as(u16, @bitCast(query[2 * p + 1]));
        const word: i32 = @bitCast(lo | (hi << 16));
        qp[p] = @splat(word);
    }
    return qp;
}

pub inline fn dist8(block: *const Block, qp: *const Query) I32x8 {
    var acc: I32x8 = @splat(0);
    inline for (0..PAIRS) |p| {
        const diff: I16x16 = @as(I16x16, block.pair[p]) -% @as(I16x16, @bitCast(qp[p]));
        acc +%= madd(diff);
    }
    return acc;
}

// Track one winner per SIMD lane, reducing only once for the entire group.
pub fn nearestKey(blocks: []const Block, qp: *const Query) u64 {
    const Ids = @Vector(BLOCK, u32);
    const pad: Ids = @splat(PAD_ID);
    var distances: I32x8 = @splat(MAX_DIST);
    var ids = pad;
    for (blocks) |*block| {
        const candidates: Ids = block.id;
        const d = @select(i32, candidates == pad, @as(I32x8, @splat(MAX_DIST)), dist8(block, qp));
        const next = @select(u32, d == distances, @min(ids, candidates), candidates);
        ids = @select(u32, d <= distances, next, ids);
        distances = @min(d, distances);
    }
    const best = @reduce(.Min, distances);
    const id = @reduce(.Min, @select(u32, distances == @as(I32x8, @splat(best)), ids, pad));
    return if (id == PAD_ID) EMPTY_KEY else makeKey(best, id);
}

pub inline fn lowerBound8(bounds: *const Bounds8, qp: *const Query) I32x8 {
    var acc: I32x8 = @splat(0);
    const zero: I16x16 = @splat(0);
    inline for (0..PAIRS) |p| {
        const point: I16x16 = @bitCast(qp[p]);
        const mn: I16x16 = bounds.mn[p];
        const mx: I16x16 = bounds.mx[p];
        acc +%= madd(@max(mn -% point, point -% mx, zero));
    }
    return acc;
}

pub inline fn withinMask(d: I32x8, limit: i32) u8 {
    return @bitCast(d <= @as(I32x8, @splat(limit)));
}

pub inline fn unpackLane(block: *const Block, j: usize) Vec {
    var v: Vec = @splat(0);
    inline for (0..PAIRS) |p| {
        v[2 * p] = block.pair[p][2 * j];
        v[2 * p + 1] = block.pair[p][2 * j + 1];
    }
    return v;
}

pub fn packBlock(vecs: *const [BLOCK]Vec, ids: *const [BLOCK]u32) Block {
    var b: Block = undefined;
    inline for (0..PAIRS) |p| {
        for (0..BLOCK) |j| {
            b.pair[p][2 * j] = vecs[j][2 * p];
            b.pair[p][2 * j + 1] = vecs[j][2 * p + 1];
        }
    }
    b.id = ids.*;
    return b;
}

// Fixed-size compare/exchanges avoid a data-dependent shift for each insertion.
inline fn insertKey(comptime n: usize, keys: *[n]u64, key: u64) void {
    if (key >= keys[n - 1]) return;
    var carry = key;
    inline for (keys) |*slot| {
        const prev = slot.*;
        slot.* = @min(prev, carry);
        carry = @max(prev, carry);
    }
}

pub const Top5 = struct {
    key: [K]u64 = @splat(EMPTY_KEY),

    pub inline fn worstDist(self: *const Top5) i32 {
        return keyDist(self.key[K - 1]);
    }

    pub inline fn consider(self: *Top5, key: u64) void {
        insertKey(K, &self.key, key);
    }

    pub fn fraudCount(self: *const Top5) u8 {
        var n: u8 = 0;
        for (self.key) |key| n += @intCast(key & @intFromBool(key != EMPTY_KEY));
        return n;
    }
};

pub const Top3 = struct {
    key: [3]u64 = @splat(EMPTY_KEY),

    pub inline fn consider(self: *Top3, key: u64) void {
        insertKey(3, &self.key, key);
    }

    pub inline fn below(self: *const Top3, limit: u64) u32 {
        var n: u32 = 0;
        for (self.key) |key| n += @intFromBool(key < limit);
        return n;
    }
};

test "sqdist + Top5 tie-break by lower index" {
    var a: Vec = @splat(0);
    var b: Vec = @splat(0);
    a[0] = 10000;
    b[0] = 9997;
    try std.testing.expectEqual(@as(i64, 9), sqdist(&a, &b));

    var top = Top5{};
    top.consider(makeKey(100, refId(7, 1)));
    top.consider(makeKey(100, refId(3, 0)));
    top.consider(makeKey(50, refId(9, 1)));
    try std.testing.expectEqual(makeKey(50, refId(9, 1)), top.key[0]);
    try std.testing.expectEqual(makeKey(100, refId(3, 0)), top.key[1]);
    try std.testing.expectEqual(makeKey(100, refId(7, 1)), top.key[2]);
    try std.testing.expectEqual(@as(u8, 2), top.fraudCount());
    try std.testing.expectEqual(MAX_DIST, top.worstDist());
}

test "pack/unpack round-trips and dist8 matches sqdist" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rng = prng.random();
    var vecs: [BLOCK]Vec = undefined;
    var ids: [BLOCK]u32 = undefined;
    for (0..BLOCK) |j| {
        ids[j] = @intCast(j);
        for (0..LANES) |d| {
            vecs[j][d] = if (d < DIM) @intCast(rng.intRangeAtMost(i32, 0, 10000)) else 0;
        }
    }
    const blk = packBlock(&vecs, &ids);
    for (0..BLOCK) |j| {
        try std.testing.expectEqual(vecs[j], unpackLane(&blk, j));
    }

    var qv: Vec = @splat(0);
    for (0..DIM) |d| qv[d] = @intCast(rng.intRangeAtMost(i32, 0, 10000));
    const qp = packQuery(&qv);
    const d8: [BLOCK]i32 = dist8(&blk, &qp);
    for (0..BLOCK) |j| {
        try std.testing.expectEqual(sqdist(&qv, &vecs[j]), @as(i64, d8[j]));
    }
    try std.testing.expect((withinMask(d8, d8[0]) & 1) != 0);
}

test "lowerBound8 is zero inside the box and exact outside it" {
    var bounds = std.mem.zeroes(Bounds8);
    var mn: Vec = @splat(0);
    var mx: Vec = @splat(0);
    @memset(mn[0..DIM], 1000);
    @memset(mx[0..DIM], 2000);
    bounds.set(3, &mn, &mx, 2, 300);
    var inside: Vec = @splat(0);
    @memset(inside[0..DIM], 1500);
    var outside = inside;
    outside[0] = 500;
    outside[13] = 2400;
    const a: [BLOCK]i32 = lowerBound8(&bounds, &packQuery(&inside));
    const b: [BLOCK]i32 = lowerBound8(&bounds, &packQuery(&outside));
    try std.testing.expectEqual(@as(i32, 0), a[3]);
    try std.testing.expectEqual(@as(i32, 500 * 500 + 400 * 400), b[3]);
    try std.testing.expectEqual(@as(u8, 8), bounds.has[0]);
    try std.testing.expectEqual(@as(u8, 255), bounds.count[1][3]);
}

test "maximum normalized SIMD distance fits a signed lane" {
    var low: Vec = @splat(0);
    low[5] = SENTINEL;
    low[6] = SENTINEL;
    var high: Vec = @splat(0);
    @memset(high[0..DIM], SCALE_I);
    const ids: [BLOCK]u32 = @splat(0);
    const block = packBlock(&@as([BLOCK]Vec, @splat(high)), &ids);
    const distances: [BLOCK]i32 = dist8(&block, &packQuery(&low));
    for (distances) |d| try std.testing.expectEqual(@as(i32, 2_000_000_000), d);
    try std.testing.expectEqual(sqdist(&low, &high), distances[0]);
}

test "dayOfWeek matches generator" {
    try std.testing.expectEqual(@as(u8, 2), dayOfWeek(2026, 3, 11));
}

test "tsToEpoch diff in minutes" {
    const a = tsToEpoch("2026-03-11T20:23:35Z");
    const b = tsToEpoch("2026-03-11T14:58:35Z");
    try std.testing.expectEqual(@as(i64, 325 * 60), a - b);
}

test "quantize legit example vector" {
    const v = buildVector(.{
        .amount = 41.12,
        .installments = 2,
        .hour = 18,
        .dow = 2,
        .has_last = false,
        .minutes = 0,
        .last_km = 0,
        .km_home = 29.23,
        .tx_count_24h = 3,
        .is_online = false,
        .card_present = true,
        .unknown_merchant = false,
        .mcc_risk = 0.15,
        .avg_amount = 82.24,
        .merch_avg = 60.25,
    });
    try std.testing.expectEqual(@as(i16, 41), v[0]);
    try std.testing.expectEqual(@as(i16, 1667), v[1]);
    try std.testing.expectEqual(@as(i16, 500), v[2]);
    try std.testing.expectEqual(@as(i16, 7826), v[3]);
    try std.testing.expectEqual(@as(i16, 3333), v[4]);
    try std.testing.expectEqual(SENTINEL, v[5]);
    try std.testing.expectEqual(SENTINEL, v[6]);
    try std.testing.expectEqual(@as(i16, 292), v[7]);
    try std.testing.expectEqual(@as(i16, 1500), v[8]);
    try std.testing.expectEqual(@as(i16, 0), v[9]);
    try std.testing.expectEqual(@as(i16, 10000), v[10]);
    try std.testing.expectEqual(@as(i16, 0), v[11]);
    try std.testing.expectEqual(@as(i16, 1500), v[12]);
    try std.testing.expectEqual(@as(i16, 60), v[13]);
}

test "nearestKey skips padding and breaks ties within and across lanes by id" {
    const query = packQuery(&@as(Vec, @splat(0)));
    var points: [BLOCK]Vec = @splat(@splat(0));
    points[0][0] = 10;
    points[1][1] = 10;
    var ids: [BLOCK]u32 = @splat(PAD_ID);
    const empty = packBlock(&points, &ids);
    try std.testing.expectEqual(EMPTY_KEY, nearestKey(&.{}, &query));
    try std.testing.expectEqual(EMPTY_KEY, nearestKey(&.{empty}, &query));

    ids[0] = 10;
    ids[1] = 4;
    const first = packBlock(&points, &ids);
    ids[0] = 2;
    ids[1] = 7;
    const second = packBlock(&points, &ids);
    try std.testing.expectEqual(makeKey(100, 4), nearestKey(&.{first}, &query));
    try std.testing.expectEqual(makeKey(100, 2), nearestKey(&.{ first, second }, &query));
    try std.testing.expectEqual(makeKey(100, 2), nearestKey(&.{ second, first }, &query));
}

test "fixed-size rankings match sorted prefixes after every insertion" {
    var top3 = Top3{};
    var top5 = Top5{};
    var keys: [64]u64 = @splat(EMPTY_KEY);
    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    for (0..keys.len) |i| {
        const key = makeKey(rng.intRangeAtMost(i32, 0, 4), rng.intRangeAtMost(u32, 0, 15));
        top3.consider(key);
        top5.consider(key);
        keys[i] = key;
        std.mem.sort(u64, &keys, {}, std.sort.asc(u64));
        try std.testing.expectEqualSlices(u64, keys[0..3], &top3.key);
        try std.testing.expectEqualSlices(u64, keys[0..K], &top5.key);
    }
}
