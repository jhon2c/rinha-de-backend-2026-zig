const std = @import("std");
const vec = @import("vec.zig");
const index = @import("index.zig");

pub const Vec = vec.Vec;
pub const Index = index.Index;
pub const Top5 = vec.Top5;
const Top3 = vec.Top3;
const Block = vec.Block;
const Query = vec.Query;
const Group = index.Group;

pub const MAX_NPROBE: usize = 256;
pub const MAX_SEED: usize = 16;
const CAND_LIMIT: usize = 2048;

pub const DEFAULT_REPAIR_BLOCK_BUDGET: usize = 16384;
pub var repair_block_budget: usize = DEFAULT_REPAIR_BLOCK_BUDGET;

pub const Stats = struct {
    queries: u64 = 0,
    centroid_blocks: u64 = 0,
    leaf_bounds: u64 = 0,
    seed_blocks: u64 = 0,
    sweeps: u64 = 0,
    box_bounds: u64 = 0,
    repair_clusters: u64 = 0,
    repair_blocks: u64 = 0,
    flips: u64 = 0,
    truncated: u64 = 0,
    max_repair_blocks: u64 = 0,
};

const stats_enabled = @hasDecl(@import("root"), "knn_stats");
pub var stats: Stats = .{};

inline fn tally(comptime field: []const u8, n: usize) void {
    if (stats_enabled) @field(stats, field) += n;
}

const CACHE_LINE: usize = 64;
const PREFETCH = std.builtin.PrefetchOptions{ .rw = .read, .locality = 3, .cache = .data };

inline fn prefetchBytes(ptr: [*]const u8, len: usize) void {
    var off: usize = 0;
    while (off < len) : (off += CACHE_LINE) @prefetch(ptr + off, PREFETCH);
}

inline fn leafKey(lb: i32, start: usize, len: usize) u64 {
    return vec.makeKey(lb, @intCast((start << 3) | (len - 1)));
}

inline fn leafStart(key: u64) usize {
    return @as(u32, @truncate(key)) >> 3;
}

inline fn leafLen(key: u64) usize {
    return (key & 7) + 1;
}

inline fn prefetchLeaf(idx: *const Index, key: u64) void {
    prefetchBytes(@ptrCast(&idx.blocks[leafStart(key)]), leafLen(key) * @sizeOf(Block));
}

inline fn prefetchBounds(idx: *const Index, c: u32) void {
    const first = idx.leaf_off[c];
    const count: usize = @min(idx.leaf_off[c + 1] - first, 2);
    if (count != 0) prefetchBytes(@ptrCast(&idx.leaves[first]), count * @sizeOf(vec.Bounds8));
}

fn sortKeys(keys: []u64) void {
    if (keys.len <= 24) {
        std.sort.insertion(u64, keys, {}, std.sort.asc(u64));
    } else {
        std.sort.pdq(u64, keys, {}, std.sort.asc(u64));
    }
}

inline fn scanRange(blocks: []const Block, qp: *const Query, start: usize, end: usize, top: *Top5) void {
    for (blocks[start..end]) |*block| {
        const d8 = vec.dist8(block, qp);
        var mask = vec.withinMask(d8, top.worstDist());
        while (mask != 0) {
            const lane: usize = @ctz(mask);
            mask &= mask - 1;
            const id = block.id[lane];
            if (id == vec.PAD_ID) continue;
            top.consider(vec.makeKey(@as([vec.BLOCK]i32, d8)[lane], id));
        }
    }
}

fn collectLeaves(idx: *const Index, qp: *const Query, c: u32, classes: u2, limit: i32, out: *[index.max_leaves]u64) usize {
    const start: usize = idx.block_off[c];
    const end: usize = idx.block_off[c + 1];
    var n: usize = 0;
    for (idx.leaves[idx.leaf_off[c]..idx.leaf_off[c + 1]], 0..) |*bounds, i| {
        const has = (if (classes & 1 != 0) bounds.has[0] else 0) | (if (classes & 2 != 0) bounds.has[1] else 0);
        if (has == 0) continue;
        tally("leaf_bounds", 1);
        const lb = vec.lowerBound8(bounds, qp);
        var mask = vec.withinMask(lb, limit) & has;
        while (mask != 0) {
            const lane: usize = @ctz(mask);
            mask &= mask - 1;
            const first = start + (i * vec.BLOCK + lane) * index.leaf_blocks;
            out[n] = leafKey(@as([vec.BLOCK]i32, lb)[lane], first, @min(index.leaf_blocks, end - first));
            n += 1;
        }
    }
    return n;
}

fn scanCluster(idx: *const Index, qp: *const Query, c: u32, top: *Top5) void {
    var keys: [index.max_leaves]u64 = undefined;
    var n = collectLeaves(idx, qp, c, 3, top.worstDist(), &keys);
    if (n == 0) return;
    if (top.key[vec.K - 1] == vec.EMPTY_KEY) {
        // Seed the cutoff with the nearest leaf. Leaf keys include their
        // block offset, so only this exact leaf is excluded on distance ties.
        const nearest = std.mem.min(u64, keys[0..n]);
        tally("seed_blocks", leafLen(nearest));
        scanRange(idx.blocks, qp, leafStart(nearest), leafStart(nearest) + leafLen(nearest), top);
        const worst = top.worstDist();
        var kept: usize = 0;
        for (keys[0..n]) |key| {
            keys[kept] = key;
            kept += @intFromBool(key != nearest and vec.keyDist(key) <= worst);
        }
        n = kept;
    }
    // Keep spatial order. The cutoff can only shrink as we scan.
    for (keys[0..n], 0..) |key, i| {
        if (i + 1 < n and vec.keyDist(keys[i + 1]) <= top.worstDist()) prefetchLeaf(idx, keys[i + 1]);
        if (vec.keyDist(key) > top.worstDist()) continue;
        tally("seed_blocks", leafLen(key));
        scanRange(idx.blocks, qp, leafStart(key), leafStart(key) + leafLen(key), top);
    }
}

fn selectClusters(blocks: []const Block, qp: *const Query, out: []u64) usize {
    tally("centroid_blocks", blocks.len);
    if (out.len == 1) {
        out[0] = vec.nearestKey(blocks, qp);
        return @intFromBool(out[0] != vec.EMPTY_KEY);
    }
    @memset(out, vec.EMPTY_KEY);
    const last = out.len - 1;
    for (blocks) |*block| {
        const d8 = vec.dist8(block, qp);
        var mask = vec.withinMask(d8, vec.keyDist(out[last]));
        while (mask != 0) {
            const lane: usize = @ctz(mask);
            mask &= mask - 1;
            const id = block.id[lane];
            if (id == vec.PAD_ID) continue;
            const key = vec.makeKey(@as([vec.BLOCK]i32, d8)[lane], id);
            if (key >= out[last]) continue;
            var j = last;
            while (j > 0 and out[j - 1] > key) : (j -= 1) out[j] = out[j - 1];
            out[j] = key;
        }
    }
    var found: usize = 0;
    for (out) |key| found += @intFromBool(key != vec.EMPTY_KEY);
    return found;
}

inline fn classBound(limit: u64, best: *const Top3) i32 {
    return vec.keyDist(@min(limit, best.key[2]));
}

fn scanClass(idx: *const Index, qp: *const Query, c: u32, class: u1, limit: u64, best: *Top3, budget: *usize) void {
    var keys: [index.max_leaves]u64 = undefined;
    const n = collectLeaves(idx, qp, c, @as(u2, 1) << class, classBound(limit, best), &keys);
    if (n != 0) prefetchLeaf(idx, keys[0]);
    for (keys[0..n], 0..) |leaf, i| {
        if (i + 1 < n) prefetchLeaf(idx, keys[i + 1]);
        if (vec.keyDist(leaf) > classBound(limit, best)) continue;
        if (budget.* < leafLen(leaf)) {
            budget.* = 0;
            return;
        }
        budget.* -= leafLen(leaf);
        tally("repair_blocks", leafLen(leaf));
        for (idx.blocks[leafStart(leaf)..][0..leafLen(leaf)]) |*block| {
            const d8 = vec.dist8(block, qp);
            var mask = vec.withinMask(d8, classBound(limit, best));
            while (mask != 0) {
                const lane: usize = @ctz(mask);
                mask &= mask - 1;
                const id = block.id[lane];
                if (id == vec.PAD_ID or id & 1 != class) continue;
                const key = vec.makeKey(@as([vec.BLOCK]i32, d8)[lane], id);
                if (key < limit) best.consider(key);
            }
        }
    }
}

fn refineClass(
    idx: *const Index,
    qp: *const Query,
    own: *const Group,
    seeds: []const u64,
    class: u1,
    limit: u64,
    best: *Top3,
    budget: *usize,
) void {
    const need = 3 - best.below(limit);
    const reach = vec.keyDist(limit);
    const group = if (own.ids.len != 0 and reach < index.category_gap_sq) own else &idx.all;
    var cand: [CAND_LIMIT]u64 = undefined;
    var n: usize = 0;
    var available: u32 = 0;
    tally("sweeps", 1);
    for (group.regions, 0..) |*region, r| {
        const occupied = region.has[class];
        if (occupied == 0) continue;
        tally("box_bounds", 1);
        var near = vec.withinMask(vec.lowerBound8(region, qp), reach) & occupied;
        while (near != 0) {
            const i = r * vec.BLOCK + @ctz(near);
            near &= near - 1;
            const box = &group.boxes[i];
            tally("box_bounds", 1);
            const lb = vec.lowerBound8(box, qp);
            var mask = vec.withinMask(lb, reach) & box.has[class];
            next: while (mask != 0) {
                const lane: usize = @ctz(mask);
                mask &= mask - 1;
                const c = group.ids[i * vec.BLOCK + lane];
                for (seeds) |seed| {
                    if (@as(u32, @truncate(seed)) == c) continue :next;
                }
                available += box.count[class][lane];
                if (n == CAND_LIMIT) {
                    tally("truncated", 1);
                    continue;
                }
                cand[n] = vec.makeKey(@as([vec.BLOCK]i32, lb)[lane], c);
                n += 1;
            }
        }
    }
    if (available < need) return;
    sortKeys(cand[0..n]);
    prefetchBounds(idx, @truncate(cand[0]));
    for (cand[0..n], 0..) |key, i| {
        if (vec.keyDist(key) > classBound(limit, best)) break;
        if (budget.* == 0) {
            tally("truncated", 1);
            break;
        }
        if (i + 1 < n) prefetchBounds(idx, @truncate(cand[i + 1]));
        const c: u32 = @truncate(key);
        tally("repair_clusters", 1);
        scanClass(idx, qp, c, class, limit, best, budget);
    }
}

pub fn classify(idx: *const Index, q: *const Vec, nseed: usize) u8 {
    const qp = vec.packQuery(q);
    const own: *const Group = if (index.category(q)) |key| &idx.groups[key] else &Group{};
    var seed_buf: [MAX_SEED]u64 = undefined;
    const want = @max(1, @min(nseed, MAX_SEED));
    const from = if (own.ids.len >= want) own else &idx.all;
    const seeds = seed_buf[0..selectClusters(from.centroids, &qp, seed_buf[0..want])];
    tally("queries", 1);

    for (seeds) |seed| prefetchBounds(idx, @truncate(seed));
    var top = Top5{};
    for (seeds) |seed| scanCluster(idx, &qp, @truncate(seed), &top);

    const frauds = top.fraudCount();
    const winner: u1 = @intFromBool(frauds >= 3);
    const other = ~winner;
    var best = [2]Top3{ .{}, .{} };
    for (top.key) |key| {
        if (key != vec.EMPTY_KEY) best[key & 1].consider(key);
    }
    var budget = repair_block_budget;
    const limit = best[winner].key[2];
    defer if (stats_enabled) {
        stats.max_repair_blocks = @max(stats.max_repair_blocks, repair_block_budget - budget);
    };
    refineClass(idx, &qp, own, seeds, other, limit, &best[other], &budget);
    if (best[other].key[2] >= limit) return frauds;

    tally("flips", 1);
    const challenger = best[other].key[2];
    refineClass(idx, &qp, own, seeds, winner, challenger, &best[winner], &budget);
    if (best[winner].key[2] < challenger) return frauds;
    return if (other == 1) 3 else 2;
}

pub fn search(idx: *const Index, q: *const Vec, nprobe: usize) Top5 {
    const qp = vec.packQuery(q);
    var probe_buf: [MAX_NPROBE]u64 = undefined;
    const want = @max(1, @min(nprobe, MAX_NPROBE));
    const probes = probe_buf[0..selectClusters(idx.all.centroids, &qp, probe_buf[0..want])];
    var top = Top5{};
    for (probes) |probe| scanCluster(idx, &qp, @truncate(probe), &top);
    return top;
}

pub fn searchBrute(idx: *const Index, q: *const Vec) Top5 {
    var top = Top5{};
    scanRange(idx.blocks, &vec.packQuery(q), 0, idx.blocks.len, &top);
    return top;
}

const TestIndex = struct {
    idx: Index,

    fn init(gpa: std.mem.Allocator, rng: std.Random, k: usize, n: usize, grid: i16) !TestIndex {
        const vectors = try gpa.alloc(Vec, n);
        const labels = try gpa.alloc(u8, n);
        const orig = try gpa.alloc(u32, n);
        const assign = try gpa.alloc(u32, n);
        const offsets = try gpa.alloc(u32, k + 1);
        @memset(offsets, 0);
        for (assign) |*a| {
            a.* = rng.intRangeLessThan(u32, 0, @intCast(k));
            offsets[a.* + 1] += 1;
        }
        for (1..k + 1) |c| offsets[c] += offsets[c - 1];
        const cursor = try gpa.dupe(u32, offsets[0..k]);
        for (assign, 0..) |a, i| {
            const slot = cursor[a];
            cursor[a] += 1;
            vectors[slot] = randomVec(rng, grid);
            labels[slot] = rng.intRangeAtMost(u8, 0, 1);
            orig[slot] = @intCast(n - 1 - i);
        }
        const centroids = try gpa.alloc(Vec, k);
        for (centroids) |*c| c.* = randomVec(rng, grid);
        const packed_index = try index.packClusters(gpa, offsets, vectors, labels, orig);
        var idx = Index{
            .n = n,
            .k = k,
            .n_pad = packed_index.blocks.len * vec.BLOCK,
            .centroids = centroids,
            .block_off = packed_index.block_off,
            .blocks = packed_index.blocks,
        };
        try idx.build(gpa);
        return .{ .idx = idx };
    }
};

fn randomVec(rng: std.Random, grid: i16) Vec {
    var v: Vec = @splat(0);
    for (0..vec.DIM) |d| v[d] = rng.intRangeAtMost(i16, 0, grid) * @divTrunc(10000, grid);
    if (rng.boolean()) {
        v[5] = vec.SENTINEL;
        v[6] = vec.SENTINEL;
    }
    for (9..12) |d| v[d] = if (rng.boolean()) 10000 else 0;
    return v;
}

test "classify matches the brute-force decision, including distance ties" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const rng = prng.random();
    const saved = repair_block_budget;
    defer repair_block_budget = saved;
    repair_block_budget = std.math.maxInt(usize);

    for ([_]i16{ 2, 5, 100 }) |grid| {
        for ([_]usize{ 1, 7, 40 }) |k| {
            const t = try TestIndex.init(gpa, rng, k, 3000, grid);
            try std.testing.expect(t.idx.groups[0].ids.len != 0);
            for (0..300) |_| {
                const query = randomVec(rng, grid);
                const expected = searchBrute(&t.idx, &query).fraudCount() >= 3;
                for ([_]usize{ 1, 2, 5 }) |nseed| {
                    try std.testing.expectEqual(expected, classify(&t.idx, &query, nseed) >= 3);
                }
            }
        }
    }
}

test "search with every cluster probed equals brute force" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    const t = try TestIndex.init(gpa, rng, 12, 2000, 4);
    for (0..200) |_| {
        const query = randomVec(rng, 4);
        try std.testing.expectEqual(searchBrute(&t.idx, &query), search(&t.idx, &query, 12));
    }
}

test "tiny index with fewer than five references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var prng = std.Random.DefaultPrng.init(3);
    const rng = prng.random();
    const t = try TestIndex.init(gpa, rng, 4, 4, 3);
    for (0..50) |_| {
        const query = randomVec(rng, 3);
        const expected = searchBrute(&t.idx, &query).fraudCount() >= 3;
        try std.testing.expectEqual(expected, classify(&t.idx, &query, 2) >= 3);
    }
}
