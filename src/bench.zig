const std = @import("std");
const vec = @import("vec.zig");
const index = @import("index.zig");
const knn = @import("knn.zig");
const json = @import("json.zig");

pub const knn_stats = true;

const Entry = struct { q: vec.Vec, expected_approved: bool };

const Options = struct {
    seeds: []const usize = &.{1},
    budgets: []const usize = &.{knn.DEFAULT_REPAIR_BLOCK_BUDGET},
    reps: usize = 5,
    brute: bool = false,
    fuzz: usize = 0,
    nprobe: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.skip();
    const idx_path = it.next() orelse "index.bin";
    const data_path = it.next() orelse "test-data.json";
    var opt = Options{};
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--brute")) {
            opt.brute = true;
        } else if (std.mem.eql(u8, arg, "--nprobe")) {
            opt.nprobe = true;
        } else if (std.mem.eql(u8, arg, "--sweep")) {
            opt.seeds = &.{ 1, 2, 3, 4 };
            opt.budgets = &.{ 1 << 30, 4096, 1024, 256 };
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            opt.seeds = try gpa.dupe(usize, &.{try std.fmt.parseInt(usize, arg[7..], 10)});
        } else if (std.mem.startsWith(u8, arg, "--budget=")) {
            opt.budgets = try gpa.dupe(usize, &.{try std.fmt.parseInt(usize, arg[9..], 10)});
        } else if (std.mem.startsWith(u8, arg, "--reps=")) {
            opt.reps = @max(1, try std.fmt.parseInt(usize, arg[7..], 10));
        } else if (std.mem.startsWith(u8, arg, "--fuzz=")) {
            opt.fuzz = try std.fmt.parseInt(usize, arg[7..], 10);
        } else return error.UnknownArgument;
    }

    const bytes = try std.Io.Dir.cwd().readFileAllocOptions(io, idx_path, gpa, .limited(1 << 31), .@"64", null);
    var idx = try index.Index.load(bytes);
    try idx.build(gpa);
    std.debug.print("index: n={d} k={d} blocks={d} leaf_bounds={d}\n", .{ idx.n, idx.k, idx.blocks.len, idx.leaves.len });

    const data = try std.Io.Dir.cwd().readFileAlloc(io, data_path, gpa, .limited(1 << 31));
    defer gpa.free(data);
    var entries = std.ArrayList(Entry).empty;
    defer entries.deinit(gpa);
    try parseTestData(data, &entries, gpa);
    const count = entries.items.len;
    std.debug.print("parsed {d} test entries\n", .{count});
    if (count == 0) return;

    if (opt.nprobe) {
        std.debug.print("\n{s:>7} {s:>6} {s:>6} {s:>10}\n", .{ "nprobe", "FP", "FN", "det_score" });
        for ([_]usize{ 1, 2, 4, 8, 16, 32 }) |nprobe| {
            var fp: usize = 0;
            var fn_: usize = 0;
            for (entries.items) |*e| {
                const approved = knn.search(&idx, &e.q, nprobe).fraudCount() < 3;
                if (approved != e.expected_approved) {
                    if (approved) fn_ += 1 else fp += 1;
                }
            }
            std.debug.print("{d:>7} {d:>6} {d:>6} {d:>10.1}\n", .{ nprobe, fp, fn_, detectionScore(fp, fn_, 0, count) });
        }
    }

    const best = try gpa.alloc(u64, count);
    defer gpa.free(best);
    std.debug.print("\n{s:>5} {s:>7} {s:>5} {s:>5} {s:>9} {s:>8} {s:>8} {s:>8} {s:>8}  {s}\n", .{ "seed", "budget", "FP", "FN", "det_score", "mean_us", "p50_us", "p99_us", "max_us", "decisions" });
    for (opt.seeds) |seed| {
        for (opt.budgets) |budget| {
            knn.repair_block_budget = budget;
            @memset(best, std.math.maxInt(u64));
            var fp: usize = 0;
            var fn_: usize = 0;
            var checksum = std.hash.Wyhash.init(0);
            for (0..opt.reps) |rep| {
                knn.stats = .{};
                for (entries.items, best) |*e, *slot| {
                    const t0 = std.Io.Clock.now(.awake, io);
                    const frauds = knn.classify(&idx, &e.q, seed);
                    const t1 = std.Io.Clock.now(.awake, io);
                    slot.* = @min(slot.*, @as(u64, @intCast(t1.nanoseconds - t0.nanoseconds)));
                    if (rep != 0) continue;
                    checksum.update(&.{frauds});
                    const approved = frauds < 3;
                    if (approved != e.expected_approved) {
                        if (approved) fn_ += 1 else fp += 1;
                    }
                }
            }
            var total: u64 = 0;
            for (best) |ns| total += ns;
            std.mem.sort(u64, best, {}, std.sort.asc(u64));
            std.debug.print("{d:>5} {d:>7} {d:>5} {d:>5} {d:>9.1} {d:>8.2} {d:>8.2} {d:>8.2} {d:>8.2}  {x}\n", .{
                seed,
                budget,
                fp,
                fn_,
                detectionScore(fp, fn_, 0, count),
                us(total) / fl(count),
                us(best[count / 2]),
                us(best[count * 99 / 100]),
                us(best[count - 1]),
                checksum.final(),
            });
            const s = knn.stats;
            const q = fl(s.queries);
            std.debug.print("      per query: centroid_blocks={d:.1} leaf_bounds={d:.1} seed_blocks={d:.1} sweeps={d:.3} box_bounds={d:.1} repair_clusters={d:.3} repair_blocks={d:.2} flips={d:.4} truncated={d} max_repair_blocks={d}\n", .{
                fl(s.centroid_blocks) / q, fl(s.leaf_bounds) / q, fl(s.seed_blocks) / q,
                fl(s.sweeps) / q,          fl(s.box_bounds) / q,  fl(s.repair_clusters) / q,
                fl(s.repair_blocks) / q,   fl(s.flips) / q,       s.truncated,
                s.max_repair_blocks,
            });
        }
    }
    knn.repair_block_budget = knn.DEFAULT_REPAIR_BLOCK_BUDGET;
    const seed = opt.seeds[0];

    if (opt.brute) {
        var label_mismatch: usize = 0;
        var classify_mismatch: usize = 0;
        for (entries.items) |*e| {
            const approved = knn.searchBrute(&idx, &e.q).fraudCount() < 3;
            label_mismatch += @intFromBool(approved != e.expected_approved);
            classify_mismatch += @intFromBool(approved != (knn.classify(&idx, &e.q, seed) < 3));
        }
        std.debug.print("\nbrute force over {d} entries: {d} differ from official labels, {d} differ from classify(seed={d})\n", .{ count, label_mismatch, classify_mismatch, seed });
    }

    if (opt.fuzz != 0) {
        var prng = std.Random.DefaultPrng.init(0xF00D);
        const rng = prng.random();
        var mismatch: usize = 0;
        var denied: usize = 0;
        knn.stats = .{};
        for (0..opt.fuzz) |_| {
            var q = entries.items[rng.intRangeLessThan(usize, 0, count)].q;
            for (0..vec.DIM) |d| {
                if (d >= 9 and d <= 11) {
                    if (rng.intRangeLessThan(u8, 0, 8) == 0) q[d] = 10000 - q[d];
                } else if (q[d] != vec.SENTINEL) {
                    const step: i32 = switch (rng.intRangeLessThan(u8, 0, 4)) {
                        0 => 0,
                        1 => rng.intRangeAtMost(i32, -50, 50),
                        2 => rng.intRangeAtMost(i32, -1500, 1500),
                        else => rng.intRangeAtMost(i32, -10000, 10000),
                    };
                    q[d] = @intCast(std.math.clamp(@as(i32, q[d]) + step, 0, 10000));
                }
            }
            if (rng.intRangeLessThan(u8, 0, 8) == 0) {
                const absent = q[5] == vec.SENTINEL;
                q[5] = if (absent) rng.intRangeAtMost(i16, 0, 10000) else vec.SENTINEL;
                q[6] = if (absent) rng.intRangeAtMost(i16, 0, 10000) else vec.SENTINEL;
            }
            const expected = knn.searchBrute(&idx, &q).fraudCount() >= 3;
            denied += @intFromBool(expected);
            mismatch += @intFromBool(expected != (knn.classify(&idx, &q, seed) >= 3));
        }
        std.debug.print("\nfuzz: {d} perturbed queries ({d} fraud by brute force), {d} differ from classify(seed={d}), truncated={d} max_repair_blocks={d}\n", .{ opt.fuzz, denied, mismatch, seed, knn.stats.truncated, knn.stats.max_repair_blocks });
    }
}

fn fl(x: u64) f64 {
    return @floatFromInt(x);
}

fn us(ns: u64) f64 {
    return fl(ns) / 1000.0;
}

fn detectionScore(fp: usize, fn_: usize, errs: usize, n: usize) f64 {
    const E: f64 = @floatFromInt(fp * 1 + fn_ * 3 + errs * 5);
    const failures: f64 = @floatFromInt(fp + fn_ + errs);
    const nf: f64 = @floatFromInt(n);
    if (failures / nf > 0.15) return -3000;
    const eps = @max(E / nf, 0.001);
    return 1000.0 * std.math.log10(1.0 / eps) - 300.0 * std.math.log10(1.0 + E);
}

fn parseTestData(data: []const u8, out: *std.ArrayList(Entry), gpa: std.mem.Allocator) !void {
    var p: usize = 0;
    while (std.mem.indexOfPos(u8, data, p, "\"request\":")) |rk| {
        const obj_start = std.mem.indexOfScalarPos(u8, data, rk, '{') orelse break;
        var depth: usize = 0;
        var i = obj_start;
        var obj_end = obj_start;
        while (i < data.len) : (i += 1) {
            switch (data[i]) {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) {
                        obj_end = i + 1;
                        break;
                    }
                },
                else => {},
            }
        }
        const req = data[obj_start..obj_end];

        const ek = std.mem.indexOfPos(u8, data, obj_end, "\"expected_approved\":") orelse break;
        const after = ek + "\"expected_approved\":".len;
        const approved = data[after] == 't';

        const q = json.parseToVector(req) catch {
            p = obj_end;
            continue;
        };
        try out.append(gpa, .{ .q = q, .expected_approved = approved });
        p = obj_end;
    }
}
