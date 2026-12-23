const std = @import("std");
const vec = @import("vec.zig");

pub const ParseError = error{Malformed};

const TS_LEN: usize = 19;

pub fn parseToVector(body: []const u8) ParseError!vec.Vec {
    var cur: usize = 0;

    if (std.mem.startsWith(u8, body, "{\"id\":\"")) {
        cur = std.mem.indexOfScalarPos(u8, body, 7, '"') orelse return error.Malformed;
    }
    try skip(body, &cur, "\",\"transaction\":{\"amount\":", "\"amount\":");
    const amount = try number(body, &cur);
    try skip(body, &cur, ",\"installments\":", "\"installments\":");
    const installments = try number(body, &cur);
    try skip(body, &cur, ",\"requested_at\":\"", "\"requested_at\":\"");
    const req_ts = try string(body, &cur);
    try skip(body, &cur, "},\"customer\":{\"avg_amount\":", "\"avg_amount\":");
    const avg_amount = try number(body, &cur);
    try skip(body, &cur, ",\"tx_count_24h\":", "\"tx_count_24h\":");
    const tx_count = try number(body, &cur);
    try skip(body, &cur, ",\"known_merchants\":", "\"known_merchants\":");
    const known = try array(body, &cur);
    try skip(body, &cur, "},\"merchant\":{\"id\":\"", "\"id\":\"");
    const merch_id = try string(body, &cur);
    try skip(body, &cur, ",\"mcc\":\"", "\"mcc\":\"");
    const mcc = try string(body, &cur);
    try skip(body, &cur, ",\"avg_amount\":", "\"avg_amount\":");
    const merch_avg = try number(body, &cur);
    try skip(body, &cur, "},\"terminal\":{\"is_online\":", "\"is_online\":");
    const is_online = try boolean(body, &cur);
    try skip(body, &cur, ",\"card_present\":", "\"card_present\":");
    const card_present = try boolean(body, &cur);
    try skip(body, &cur, ",\"km_from_home\":", "\"km_from_home\":");
    const km_home = try number(body, &cur);
    try skip(body, &cur, "},\"last_transaction\":", "\"last_transaction\":");

    if (req_ts.len < TS_LEN) return error.Malformed;
    var has_last = false;
    var minutes: f64 = 0;
    var last_km: f64 = 0;
    if (cur < body.len and body[cur] != 'n') {
        try skip(body, &cur, "{\"timestamp\":\"", "\"timestamp\":\"");
        const last_ts = try string(body, &cur);
        if (last_ts.len < TS_LEN) return error.Malformed;
        try skip(body, &cur, ",\"km_from_current\":", "\"km_from_current\":");
        last_km = try number(body, &cur);
        const dt = vec.tsToEpoch(req_ts) - vec.tsToEpoch(last_ts);
        minutes = @as(f64, @floatFromInt(dt)) / 60.0;
        has_last = true;
    }

    return vec.buildVector(.{
        .amount = amount,
        .installments = installments,
        .hour = @intCast(digits2(req_ts[11..13])),
        .dow = vec.dayOfWeek(
            @intCast(digits2(req_ts[0..2]) * 100 + digits2(req_ts[2..4])),
            @intCast(digits2(req_ts[5..7])),
            @intCast(digits2(req_ts[8..10])),
        ),
        .has_last = has_last,
        .minutes = minutes,
        .last_km = last_km,
        .km_home = km_home,
        .tx_count_24h = tx_count,
        .is_online = is_online,
        .card_present = card_present,
        .unknown_merchant = !contains(known, merch_id),
        .mcc_risk = vec.mccRisk(mcc),
        .avg_amount = avg_amount,
        .merch_avg = merch_avg,
    });
}

inline fn skip(body: []const u8, cur: *usize, comptime glue: []const u8, comptime key: []const u8) ParseError!void {
    const rest = body[cur.*..];
    if (rest.len >= glue.len and std.mem.eql(u8, rest[0..glue.len], glue)) {
        cur.* += glue.len;
        return;
    }
    cur.* = (std.mem.indexOfPos(u8, body, cur.*, key) orelse return error.Malformed) + key.len;
}

const pow10 = blk: {
    var table: [16]f64 = undefined;
    var p: f64 = 1;
    for (&table) |*slot| {
        slot.* = p;
        p *= 10;
    }
    break :blk table;
};

fn isDelimiter(c: u8) bool {
    return c == ',' or c == '}' or c == ']';
}

fn number(body: []const u8, cur: *usize) ParseError!f64 {
    const start = cur.*;
    var i = start;
    const negative = i < body.len and body[i] == '-';
    if (negative) i += 1;
    const first = i;
    var mantissa: u64 = 0;
    while (i < body.len and body[i] -% '0' < 10) : (i += 1) mantissa = mantissa *% 10 +% (body[i] - '0');
    const point = i < body.len and body[i] == '.';
    var decimals: usize = 0;
    if (point) {
        i += 1;
        const fraction = i;
        while (i < body.len and body[i] -% '0' < 10) : (i += 1) mantissa = mantissa *% 10 +% (body[i] - '0');
        decimals = i - fraction;
    }
    const digits = i - first - @intFromBool(point);
    if (digits == 0 or digits > 15 or (point and decimals == 0) or (i < body.len and !isDelimiter(body[i]))) {
        while (i < body.len and !isDelimiter(body[i])) i += 1;
        cur.* = i;
        return std.fmt.parseFloat(f64, body[start..i]) catch return error.Malformed;
    }
    cur.* = i;
    const value = @as(f64, @floatFromInt(mantissa)) / pow10[decimals];
    return if (negative) -value else value;
}

fn string(body: []const u8, cur: *usize) ParseError![]const u8 {
    const start = cur.*;
    const end = std.mem.indexOfScalarPos(u8, body, start, '"') orelse return error.Malformed;
    cur.* = end + 1;
    return body[start..end];
}

fn boolean(body: []const u8, cur: *usize) ParseError!bool {
    const i = cur.*;
    if (i >= body.len) return error.Malformed;
    const value = body[i] == 't';
    cur.* = i + (if (value) @as(usize, 4) else 5);
    return value;
}

fn array(body: []const u8, cur: *usize) ParseError![]const u8 {
    const start = cur.*;
    if (start >= body.len or body[start] != '[') return error.Malformed;
    const end = std.mem.indexOfScalarPos(u8, body, start, ']') orelse return error.Malformed;
    cur.* = end + 1;
    return body[start..end];
}

fn contains(list: []const u8, id: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, list, i, '"')) |open| {
        const close = std.mem.indexOfScalarPos(u8, list, open + 1, '"') orelse return false;
        if (std.mem.eql(u8, list[open + 1 .. close], id)) return true;
        i = close + 1;
    }
    return false;
}

fn digits2(s: *const [2]u8) u32 {
    return @as(u32, s[0] -% '0') * 10 + (s[1] -% '0');
}

test "parse legit example payload" {
    const body =
        \\{"id":"tx-1329056812","transaction":{"amount":41.12,"installments":2,"requested_at":"2026-03-11T18:45:53Z"},"customer":{"avg_amount":82.24,"tx_count_24h":3,"known_merchants":["MERC-003","MERC-016"]},"merchant":{"id":"MERC-016","mcc":"5411","avg_amount":60.25},"terminal":{"is_online":false,"card_present":true,"km_from_home":29.2331036248},"last_transaction":null}
    ;
    const v = try parseToVector(body);
    try std.testing.expectEqual(@as(i16, 41), v[0]);
    try std.testing.expectEqual(@as(i16, 1667), v[1]);
    try std.testing.expectEqual(@as(i16, 500), v[2]);
    try std.testing.expectEqual(vec.SENTINEL, v[5]);
    try std.testing.expectEqual(@as(i16, 0), v[11]);
    try std.testing.expectEqual(@as(i16, 1500), v[12]);
}

test "parse with last_transaction + unknown merchant" {
    const body =
        \\{"id":"tx-1","transaction":{"amount":384.88,"installments":3,"requested_at":"2026-03-11T20:23:35Z"},"customer":{"avg_amount":769.76,"tx_count_24h":3,"known_merchants":["MERC-009","MERC-001"]},"merchant":{"id":"MERC-077","mcc":"7995","avg_amount":298.95},"terminal":{"is_online":true,"card_present":false,"km_from_home":13.71},"last_transaction":{"timestamp":"2026-03-11T14:58:35Z","km_from_current":18.86}}
    ;
    const v = try parseToVector(body);
    try std.testing.expectEqual(@as(i16, 10000), v[9]);
    try std.testing.expectEqual(@as(i16, 0), v[10]);
    try std.testing.expectEqual(@as(i16, 10000), v[11]);
    try std.testing.expectEqual(@as(i16, 8500), v[12]);
    try std.testing.expectEqual(@as(i16, 2257), v[5]);
}

test "spaced, reordered-envelope and exponent payloads take the slow path to the same vector" {
    const compact =
        \\{"id":"tx-1","transaction":{"amount":384.88,"installments":3,"requested_at":"2026-03-11T20:23:35Z"},"customer":{"avg_amount":769.76,"tx_count_24h":3,"known_merchants":["MERC-009","MERC-001"]},"merchant":{"id":"MERC-077","mcc":"7995","avg_amount":298.95},"terminal":{"is_online":true,"card_present":false,"km_from_home":13.71},"last_transaction":{"timestamp":"2026-03-11T14:58:35Z","km_from_current":18.86}}
    ;
    const loose =
        \\{"transaction":{"amount":3.8488e2,"installments":3,"requested_at":"2026-03-11T20:23:35Z"}, "customer":{"avg_amount":769.76,"tx_count_24h":3,"known_merchants":["MERC-009", "MERC-001"]}, "merchant":{"id":"MERC-077","mcc":"7995","avg_amount":298.950000000000000000},"terminal":{"is_online":true,"card_present":false,"km_from_home":13.71}, "last_transaction":{"timestamp":"2026-03-11T14:58:35Z","km_from_current":18.86}}
    ;
    try std.testing.expectEqual(try parseToVector(compact), try parseToVector(loose));
}

test "fast decimal parsing is bit-identical to std.fmt.parseFloat" {
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    var buf: [32]u8 = undefined;
    for (0..20000) |_| {
        var len = (try std.fmt.bufPrint(&buf, "{d}", .{rng.intRangeAtMost(u32, 0, 99999)})).len;
        const decimals = rng.intRangeAtMost(u8, 0, 10);
        if (decimals != 0) {
            buf[len] = '.';
            len += 1;
            for (0..decimals) |_| {
                buf[len] = '0' + rng.intRangeAtMost(u8, 0, 9);
                len += 1;
            }
        }
        buf[len] = ',';
        const text = buf[0 .. len + 1];
        var cur: usize = 0;
        const fast = try number(text, &cur);
        try std.testing.expectEqual(text.len - 1, cur);
        const reference = try std.fmt.parseFloat(f64, text[0 .. text.len - 1]);
        try std.testing.expectEqual(@as(u64, @bitCast(reference)), @as(u64, @bitCast(fast)));
    }
}

test "truncated timestamps are rejected" {
    const body =
        \\{"id":"tx-1","transaction":{"amount":1,"installments":1,"requested_at":"2026-03"},"customer":{"avg_amount":1,"tx_count_24h":1,"known_merchants":[]},"merchant":{"id":"M","mcc":"5411","avg_amount":1},"terminal":{"is_online":false,"card_present":true,"km_from_home":1},"last_transaction":null}
    ;
    try std.testing.expectError(error.Malformed, parseToVector(body));
}
