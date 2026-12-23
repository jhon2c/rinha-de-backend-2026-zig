const std = @import("std");
const vec = @import("vec.zig");

pub const Vec = vec.Vec;
pub const Block = vec.Block;
pub const Bounds8 = vec.Bounds8;
pub const MAGIC: u32 = 0x52494E48;
pub const VERSION: u32 = 5;
pub const MAX_K: usize = 16384;

pub const Header = extern struct {
    magic: u32 = MAGIC,
    version: u32 = VERSION,
    n: u32,
    k: u32,
    dim: u32 = vec.DIM,
    lanes: u32 = vec.LANES,
    n_pad: u32,
    _reserved: [36]u8 = [_]u8{0} ** 36,
};

comptime {
    std.debug.assert(@sizeOf(Header) == 64);
}

inline fn align64(x: usize) usize {
    return (x + 63) & ~@as(usize, 63);
}

const SectionOffsets = struct {
    centroids: usize,
    block_off: usize,
    blocks: usize,
    total: usize,
};

fn layout(n_pad: usize, k: usize) SectionOffsets {
    var o: usize = align64(@sizeOf(Header));
    const centroids = o;
    o = align64(o + k * @sizeOf(Vec));
    const block_off = o;
    o = align64(o + (k + 1) * @sizeOf(u32));
    const blocks = o;
    o = align64(o + (n_pad / vec.BLOCK) * @sizeOf(Block));
    return .{ .centroids = centroids, .block_off = block_off, .blocks = blocks, .total = o };
}

pub const category_gap_sq: i32 = 10000 * 10000;
pub const categories: usize = 16;

pub fn category(v: *const Vec) ?u4 {
    if (v[5] < 0 and v[5] != vec.SENTINEL) return null;
    var key: u4 = @intFromBool(v[5] == vec.SENTINEL);
    inline for (9..12) |d| {
        if (v[d] != 0 and v[d] != 10000) return null;
        key = (key << 1) | @as(u4, @intFromBool(v[d] != 0));
    }
    return key;
}

pub const leaf_blocks: usize = 4;
pub const max_leaves: usize = 1024;

pub const PAD_VEC: Vec = blk: {
    var v: Vec = [_]i16{0} ** vec.LANES;
    for (0..vec.DIM) |d| v[d] = if (d == 5 or d == 6) 0 else 11000;
    break :blk v;
};

pub const Group = struct {
    ids: []const u32 = &.{},
    centroids: []const Block = &.{},
    boxes: []const Bounds8 = &.{},
    regions: []const Bounds8 = &.{},
};

const ClusterStats = struct {
    mn: Vec,
    mx: Vec,
    count: [2]usize,
    cats: u16,
};

pub const Index = struct {
    n: usize,
    k: usize,
    n_pad: usize,
    centroids: []const Vec,
    block_off: []const u32,
    blocks: []const Block,

    leaf_off: []const u32 = &.{},
    leaves: []const Bounds8 = &.{},
    all: Group = .{},
    groups: [categories]Group = @splat(.{}),

    pub fn load(bytes: []align(64) const u8) !Index {
        if (bytes.len < @sizeOf(Header)) return error.IndexTooSmall;
        const hdr: *const Header = @ptrCast(bytes.ptr);
        if (hdr.magic != MAGIC) return error.BadMagic;
        if (hdr.version != VERSION) return error.BadVersion;
        if (hdr.dim != vec.DIM or hdr.lanes != vec.LANES) return error.DimMismatch;
        if (hdr.k == 0 or hdr.k > MAX_K or hdr.n_pad % vec.BLOCK != 0) return error.BadShape;
        const o = layout(hdr.n_pad, hdr.k);
        if (bytes.len < o.total) return error.IndexTruncated;
        return .{
            .n = hdr.n,
            .k = hdr.k,
            .n_pad = hdr.n_pad,
            .centroids = sliceOf(Vec, bytes, o.centroids, hdr.k),
            .block_off = sliceOf(u32, bytes, o.block_off, hdr.k + 1),
            .blocks = sliceOf(Block, bytes, o.blocks, hdr.n_pad / vec.BLOCK),
        };
    }

    pub fn build(self: *Index, gpa: std.mem.Allocator) !void {
        const k = self.k;
        const leaf_off = try gpa.alloc(u32, k + 1);
        leaf_off[0] = 0;
        for (0..k) |c| {
            const nleaves = (self.block_off[c + 1] - self.block_off[c] + leaf_blocks - 1) / leaf_blocks;
            if (nleaves > max_leaves) return error.ClusterTooLarge;
            leaf_off[c + 1] = leaf_off[c] + @as(u32, @intCast((nleaves + vec.BLOCK - 1) / vec.BLOCK));
        }
        const leaves = try gpa.alloc(Bounds8, leaf_off[k]);
        @memset(std.mem.sliceAsBytes(leaves), 0);
        const stats = try gpa.alloc(ClusterStats, k);
        defer gpa.free(stats);

        const V = @Vector(vec.LANES, i16);
        var categorized = true;
        var filled: usize = 0;
        for (stats, 0..) |*cluster, c| {
            var cmn: V = @splat(std.math.maxInt(i16));
            var cmx: V = @splat(std.math.minInt(i16));
            cluster.count = .{ 0, 0 };
            cluster.cats = 0;
            var b: usize = self.block_off[c];
            const end: usize = self.block_off[c + 1];
            var leaf: usize = 0;
            while (b < end) : (leaf += 1) {
                const next = @min(b + leaf_blocks, end);
                var mn: V = @splat(std.math.maxInt(i16));
                var mx: V = @splat(std.math.minInt(i16));
                var count = [2]usize{ 0, 0 };
                for (self.blocks[b..next]) |*block| {
                    for (block.id, 0..) |id, lane| {
                        if (id == vec.PAD_ID) continue;
                        const v = vec.unpackLane(block, lane);
                        if (category(&v)) |key| {
                            cluster.cats |= @as(u16, 1) << key;
                        } else categorized = false;
                        mn = @min(mn, @as(V, v));
                        mx = @max(mx, @as(V, v));
                        count[id & 1] += 1;
                    }
                }
                b = next;
                if (count[0] + count[1] == 0) continue;
                leaves[leaf_off[c] + leaf / vec.BLOCK].set(leaf % vec.BLOCK, &@as(Vec, mn), &@as(Vec, mx), count[0], count[1]);
                cmn = @min(cmn, mn);
                cmx = @max(cmx, mx);
                cluster.count[0] += count[0];
                cluster.count[1] += count[1];
            }
            cluster.mn = cmn;
            cluster.mx = cmx;
            if (cluster.count[0] + cluster.count[1] != 0) filled += 1;
        }
        self.leaf_off = leaf_off;
        self.leaves = leaves;

        const ids = try gpa.alloc(u32, filled);
        var n: usize = 0;
        for (stats, 0..) |*cluster, c| {
            if (cluster.count[0] + cluster.count[1] == 0) continue;
            ids[n] = @intCast(c);
            n += 1;
        }
        self.all = try makeGroup(gpa, self.centroids, stats, ids);
        if (!categorized) return;
        for (&self.groups, 0..) |*group, key| {
            const bit = @as(u16, 1) << @intCast(key);
            var count: usize = 0;
            for (stats) |*cluster| count += @intFromBool(cluster.cats & bit != 0);
            if (count == 0) continue;
            const members = try gpa.alloc(u32, count);
            n = 0;
            for (stats, 0..) |*cluster, c| {
                if (cluster.cats & bit == 0) continue;
                members[n] = @intCast(c);
                n += 1;
            }
            group.* = try makeGroup(gpa, self.centroids, stats, members);
        }
    }
};

fn makeGroup(gpa: std.mem.Allocator, centroids: []const Vec, stats: []const ClusterStats, ids: []u32) !Group {
    sortSpatially(ids, centroids);
    const nblocks = (ids.len + vec.BLOCK - 1) / vec.BLOCK;
    const blocks = try gpa.alloc(Block, nblocks);
    const boxes = try gpa.alloc(Bounds8, nblocks);
    const regions = try gpa.alloc(Bounds8, (nblocks + vec.BLOCK - 1) / vec.BLOCK);
    @memset(std.mem.sliceAsBytes(boxes), 0);
    @memset(std.mem.sliceAsBytes(regions), 0);
    const V = @Vector(vec.LANES, i16);
    for (blocks, boxes, 0..) |*block, *box, b| {
        var batch: [vec.BLOCK]Vec = @splat(PAD_VEC);
        var batch_ids: [vec.BLOCK]u32 = @splat(vec.PAD_ID);
        var mn: V = @splat(std.math.maxInt(i16));
        var mx: V = @splat(std.math.minInt(i16));
        var count = [2]usize{ 0, 0 };
        for (0..vec.BLOCK) |lane| {
            const i = b * vec.BLOCK + lane;
            if (i >= ids.len) break;
            const c = ids[i];
            batch[lane] = centroids[c];
            batch_ids[lane] = c;
            box.set(lane, &stats[c].mn, &stats[c].mx, stats[c].count[0], stats[c].count[1]);
            mn = @min(mn, @as(V, stats[c].mn));
            mx = @max(mx, @as(V, stats[c].mx));
            count[0] += stats[c].count[0];
            count[1] += stats[c].count[1];
        }
        block.* = vec.packBlock(&batch, &batch_ids);
        regions[b / vec.BLOCK].set(b % vec.BLOCK, &@as(Vec, mn), &@as(Vec, mx), count[0], count[1]);
    }
    return .{ .ids = ids, .centroids = blocks, .boxes = boxes, .regions = regions };
}

fn sortSpatially(ids: []u32, centroids: []const Vec) void {
    if (ids.len <= vec.BLOCK) return;
    var sums: @Vector(vec.LANES, f64) = @splat(0);
    var squares: @Vector(vec.LANES, f64) = @splat(0);
    for (ids) |id| {
        const v: @Vector(vec.LANES, f64) = @floatFromInt(@as(@Vector(vec.LANES, i16), centroids[id]));
        sums += v;
        squares += v * v;
    }
    const count: @Vector(vec.LANES, f64) = @splat(@floatFromInt(ids.len));
    const spread: [vec.LANES]f64 = squares * count - sums * sums;
    var axis: usize = 0;
    for (1..vec.DIM) |d| {
        if (spread[d] > spread[axis]) axis = d;
    }
    const Order = struct {
        centroids: []const Vec,
        axis: usize,

        fn less(self: @This(), a: u32, b: u32) bool {
            const x = self.centroids[a][self.axis];
            const y = self.centroids[b][self.axis];
            return x < y or (x == y and a < b);
        }
    };
    std.mem.sortUnstable(u32, ids, Order{ .centroids = centroids, .axis = axis }, Order.less);
    const mid = ((ids.len + vec.BLOCK - 1) / (2 * vec.BLOCK)) * vec.BLOCK;
    sortSpatially(ids[0..mid], centroids);
    sortSpatially(ids[mid..], centroids);
}

fn sliceOf(comptime T: type, bytes: []align(64) const u8, off: usize, count: usize) []const T {
    const ptr: [*]const T = @ptrCast(@alignCast(bytes.ptr + off));
    return ptr[0..count];
}

pub fn write(
    w: *std.Io.Writer,
    n: usize,
    k: usize,
    centroids: []const Vec,
    block_off: []const u32,
    blocks: []const Block,
) !void {
    std.debug.assert(centroids.len == k);
    std.debug.assert(block_off.len == k + 1);
    std.debug.assert(blocks.len == block_off[k]);

    const n_pad = blocks.len * vec.BLOCK;
    const o = layout(n_pad, k);
    const hdr = Header{ .n = @intCast(n), .k = @intCast(k), .n_pad = @intCast(n_pad) };

    var cur: usize = 0;
    cur = try emit(w, cur, o.centroids, std.mem.asBytes(&hdr));
    cur = try emit(w, cur, o.block_off, std.mem.sliceAsBytes(centroids));
    cur = try emit(w, cur, o.blocks, std.mem.sliceAsBytes(block_off));
    cur = try emit(w, cur, o.total, std.mem.sliceAsBytes(blocks));
    std.debug.assert(cur == o.total);
}

fn emit(w: *std.Io.Writer, cur: usize, next: usize, bytes: []const u8) !usize {
    try w.writeAll(bytes);
    var pad = next - (cur + bytes.len);
    const zeros = [_]u8{0} ** 64;
    while (pad > 0) {
        const chunk = @min(pad, zeros.len);
        try w.writeAll(zeros[0..chunk]);
        pad -= chunk;
    }
    return next;
}

pub const Packed = struct {
    block_off: []u32,
    blocks: []Block,

    pub fn deinit(self: *Packed, gpa: std.mem.Allocator) void {
        gpa.free(self.block_off);
        gpa.free(self.blocks);
    }
};

pub fn packClusters(
    gpa: std.mem.Allocator,
    cluster_off: []const u32,
    vectors: []const Vec,
    labels: []const u8,
    orig: []const u32,
) !Packed {
    const k = cluster_off.len - 1;
    const block_off = try gpa.alloc(u32, k + 1);
    errdefer gpa.free(block_off);
    block_off[0] = 0;
    for (0..k) |c| {
        const size = cluster_off[c + 1] - cluster_off[c];
        block_off[c + 1] = block_off[c] + @as(u32, @intCast((size + vec.BLOCK - 1) / vec.BLOCK));
    }
    const blocks = try gpa.alloc(Block, block_off[k]);
    for (0..k) |c| {
        var src: usize = cluster_off[c];
        const end: usize = cluster_off[c + 1];
        for (blocks[block_off[c]..block_off[c + 1]]) |*block| {
            var batch: [vec.BLOCK]Vec = @splat(PAD_VEC);
            var ids: [vec.BLOCK]u32 = @splat(vec.PAD_ID);
            for (0..vec.BLOCK) |lane| {
                if (src == end) break;
                batch[lane] = vectors[src];
                ids[lane] = vec.refId(orig[src], labels[src]);
                src += 1;
            }
            block.* = vec.packBlock(&batch, &ids);
        }
    }
    return .{ .block_off = block_off, .blocks = blocks };
}

test "layout round-trips through load and build derives bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var centroids: [8]Vec = @splat(@splat(0));
    for (&centroids, 0..) |*c, i| c[0] = @intCast(i);
    const cluster_off = [_]u32{ 0, 3, 3, 3, 3, 3, 3, 3, 3 };
    var vectors: [3]Vec = @splat(@splat(0));
    for (&vectors, 0..) |*v, i| v[0] = @intCast(i + 1);
    const labels = [_]u8{ 1, 0, 1 };
    const orig = [_]u32{ 10, 11, 12 };

    const packed_index = try packClusters(gpa, &cluster_off, &vectors, &labels, &orig);
    var buf: std.Io.Writer.Allocating = .init(gpa);
    try write(&buf.writer, 3, 8, &centroids, packed_index.block_off, packed_index.blocks);
    const bytes = buf.written();
    try std.testing.expectEqual(layout(8, 8).total, bytes.len);
    const aligned = try gpa.alignedAlloc(u8, .@"64", bytes.len);
    @memcpy(aligned, bytes);

    var idx = try Index.load(aligned);
    try idx.build(gpa);
    try std.testing.expectEqual(@as(usize, 3), idx.n);
    try std.testing.expectEqual(@as(usize, 8), idx.n_pad);
    try std.testing.expectEqual(@as(u32, 1), idx.block_off[1]);
    try std.testing.expectEqual(@as(i16, 1), vec.unpackLane(&idx.blocks[0], 0)[0]);
    try std.testing.expectEqual(vec.refId(10, 1), idx.blocks[0].id[0]);
    try std.testing.expectEqual(vec.PAD_ID, idx.blocks[0].id[3]);
    try std.testing.expectEqual(@as(usize, 1), idx.all.ids.len);
    try std.testing.expectEqual(@as(usize, 1), idx.groups[0].ids.len);
    try std.testing.expectEqual(@as(u8, 1), idx.leaves[0].count[0][0]);
    try std.testing.expectEqual(@as(u8, 2), idx.leaves[0].count[1][0]);
    const lo: [2 * vec.BLOCK]i16 = idx.all.boxes[0].mn[0];
    const hi: [2 * vec.BLOCK]i16 = idx.all.boxes[0].mx[0];
    try std.testing.expectEqual(@as(i16, 1), lo[0]);
    try std.testing.expectEqual(@as(i16, 3), hi[0]);
}
