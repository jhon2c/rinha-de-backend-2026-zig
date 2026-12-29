const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const vec = @import("vec.zig");
const index = @import("index.zig");
const knn = @import("knn.zig");
const json = @import("json.zig");
const http = @import("http.zig");
const fdpass = @import("fdpass.zig");

const TCP_NODELAY = 1;
const TCP_QUICKACK = 12;

const EPIOCSPARAMS: u32 = 0x400c8a01;
const EpollParams = extern struct {
    busy_poll_usecs: u64,
    busy_poll_budget: u16,
    prefer_busy_poll: u8,
    pad: u8 = 0,
};

var g_index: index.Index = undefined;
var g_seed: usize = 1;
var g_busy_us: u32 = 50;
var g_epoll_timeout_us: i64 = 1000;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.skip();
    const idx_path = it.next() orelse "index.bin";
    const listen = it.next() orelse "8080";
    if (it.next()) |s| g_seed = try std.fmt.parseInt(usize, s, 10);
    var workers: usize = 96;
    if (it.next()) |s| workers = try std.fmt.parseInt(usize, s, 10);
    if (it.next()) |s| g_busy_us = try std.fmt.parseInt(u32, s, 10);
    if (it.next()) |s| g_epoll_timeout_us = try std.fmt.parseInt(i64, s, 10);

    g_index = try loadIndex(io, idx_path);
    _ = linux.mlockall(.{ .CURRENT = true, .FUTURE = true });
    warmupQueries(io, 900);

    ignoreSigpipe();

    if (listen.len > 0 and listen[0] == '/') {
        std.debug.print("server: n={d} k={d} seed={d} mode=epoll ctrl={s}\n", .{ g_index.n, g_index.k, g_seed, listen });
        try runEpoll(gpa, listen);
    } else {
        const port = try std.fmt.parseInt(u16, listen, 10);
        std.debug.print("server: n={d} k={d} seed={d} mode=tcp port={d} workers={d}\n", .{ g_index.n, g_index.k, g_seed, port, workers });
        const lfd = try listenSocket(port);
        const MAX_WORKERS = 512;
        var threads: [MAX_WORKERS]std.Thread = undefined;
        const total = @max(1, @min(workers, MAX_WORKERS));
        for (0..total - 1) |i| {
            threads[i] = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, worker, .{lfd}) catch break;
        }
        worker(lfd);
    }
}

const HUGE_PAGE: usize = 2 << 20;
const DERIVED_RESERVE: usize = 16 << 20;

fn loadIndex(io: std.Io, path: []const u8) !index.Index {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size: usize = @intCast((try file.stat(io)).size);
    const data_len = std.mem.alignForward(usize, size, 64);
    const want = std.mem.alignForward(usize, data_len + data_len / 4 + DERIVED_RESERVE, HUGE_PAGE);
    const mapping = try posix.mmap(
        null,
        want + HUGE_PAGE,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    const skew = std.mem.alignForward(usize, @intFromPtr(mapping.ptr), HUGE_PAGE) - @intFromPtr(mapping.ptr);
    if (skew != 0) posix.munmap(@alignCast(mapping[0..skew]));
    posix.munmap(@alignCast(mapping[skew + want ..]));
    const region: []align(HUGE_PAGE) u8 = @alignCast(mapping[skew..][0..want]);
    _ = linux.madvise(region.ptr, region.len, linux.MADV.HUGEPAGE);

    var off: usize = 0;
    while (off < size) {
        const r = linux.read(file.handle, region.ptr + off, size - off);
        switch (linux.errno(r)) {
            .SUCCESS => {
                if (r == 0) return error.IndexTruncated;
                off += r;
            },
            .INTR => continue,
            else => return error.IndexRead,
        }
    }
    _ = linux.fadvise(file.handle, 0, 0, linux.POSIX_FADV.DONTNEED);

    var idx = try index.Index.load(region[0..size]);
    var derived = std.heap.FixedBufferAllocator.init(region[data_len..]);
    try idx.build(derived.allocator());
    const used = std.mem.alignForward(usize, data_len + derived.end_index, std.heap.pageSize());
    if (used < region.len) posix.munmap(@alignCast(region[used..]));
    return idx;
}

fn ignoreSigpipe() void {
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler.handler = linux.SIG.IGN;
    _ = linux.sigaction(linux.SIG.PIPE, &act, null);
}

const CONN_CAP: usize = 512;
const MAX_FD: usize = 65536;
const CONN_BUF: usize = 16 * 1024;
const EPOLL_EVENTS: usize = 1024;

const Conn = struct { buf: [CONN_BUF]u8 = undefined, len: usize = 0, fd: i32 = -1 };

var g_conns: []Conn = undefined;
var g_fd_slot: [MAX_FD]i32 = undefined;
var g_is_ctrl: [MAX_FD]bool = undefined;
var g_free: [CONN_CAP]u16 = undefined;
var g_nfree: usize = 0;
var g_ep: i32 = -1;

fn runEpoll(gpa: std.mem.Allocator, ctrl_path: [:0]const u8) !void {
    g_conns = try gpa.alloc(Conn, CONN_CAP);
    for (0..MAX_FD) |i| {
        g_fd_slot[i] = -1;
        g_is_ctrl[i] = false;
    }
    for (0..CONN_CAP) |i| g_free[CONN_CAP - 1 - i] = @intCast(i);
    g_nfree = CONN_CAP;

    const ufd = try fdpass.listenUnixSeqpacket(ctrl_path, true);
    const ep_u = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (linux.errno(ep_u) != .SUCCESS) return error.Epoll;
    g_ep = @intCast(ep_u);
    if (g_busy_us > 0) {
        var epp = EpollParams{ .busy_poll_usecs = g_busy_us, .busy_poll_budget = 8, .prefer_busy_poll = 1 };
        _ = linux.ioctl(g_ep, EPIOCSPARAMS, @intFromPtr(&epp));
    }
    epollAdd(ufd, linux.EPOLL.IN);

    var events: [EPOLL_EVENTS]linux.epoll_event = undefined;
    const ts = linux.timespec{ .sec = @divTrunc(g_epoll_timeout_us, 1_000_000), .nsec = @mod(g_epoll_timeout_us, 1_000_000) * 1000 };
    // epoll_wait takes milliseconds. Round up so sub-ms waits never become busy polls.
    const timeout_ms: i32 = @intCast(std.math.clamp(@divTrunc(g_epoll_timeout_us +| 999, 1000), 0, std.math.maxInt(i32)));
    var use_pwait2 = true;
    while (true) {
        const n = if (use_pwait2)
            linux.syscall6(.epoll_pwait2, @as(usize, @bitCast(@as(isize, g_ep))), @intFromPtr(&events), events.len, @intFromPtr(&ts), 0, 8)
        else
            linux.epoll_wait(g_ep, &events, events.len, timeout_ms);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            .NOSYS => {
                if (!use_pwait2) return error.Epoll;
                use_pwait2 = false;
                continue;
            },
            else => return error.Epoll,
        }
        for (events[0..n]) |ev| {
            const fd = ev.data.fd;
            if (fd == ufd) {
                acceptCtrl(ufd);
            } else if (fd >= 0 and @as(usize, @intCast(fd)) < MAX_FD and g_is_ctrl[@intCast(fd)]) {
                drainCtrl(fd);
            } else {
                handleClient(fd);
            }
        }
    }
}

fn epollAdd(fd: i32, mask: u32) void {
    var ev = linux.epoll_event{ .events = mask, .data = .{ .fd = fd } };
    _ = linux.epoll_ctl(g_ep, linux.EPOLL.CTL_ADD, fd, &ev);
}

fn epollDel(fd: i32) void {
    _ = linux.epoll_ctl(g_ep, linux.EPOLL.CTL_DEL, fd, null);
}

fn acceptCtrl(ufd: i32) void {
    while (true) {
        const c = linux.accept4(ufd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
        if (linux.errno(c) != .SUCCESS) return;
        const cfd: i32 = @intCast(c);
        if (@as(usize, @intCast(cfd)) >= MAX_FD) {
            _ = linux.close(cfd);
            continue;
        }
        g_is_ctrl[@intCast(cfd)] = true;
        epollAdd(cfd, linux.EPOLL.IN);
    }
}

fn drainCtrl(ctrl_fd: i32) void {
    var prefix: [fdpass.MAX_PREFIX]u8 = undefined;
    while (true) {
        switch (fdpass.recvFdWithBytes(ctrl_fd, &prefix)) {
            .again => return,
            .closed => {
                epollDel(ctrl_fd);
                _ = linux.close(ctrl_fd);
                g_is_ctrl[@intCast(ctrl_fd)] = false;
                return;
            },
            .msg => |msg| openClient(msg.fd, prefix[0..msg.len]),
        }
    }
}

fn openClient(fd: i32, prefix: []const u8) void {
    if (fd < 0 or @as(usize, @intCast(fd)) >= MAX_FD or g_nfree == 0) {
        _ = linux.close(fd);
        return;
    }
    setNonBlock(fd);
    g_nfree -= 1;
    const slot = g_free[g_nfree];
    g_conns[slot] = .{ .fd = fd, .len = 0 };
    if (prefix.len > 0) {
        const n = @min(prefix.len, g_conns[slot].buf.len);
        @memcpy(g_conns[slot].buf[0..n], prefix[0..n]);
        g_conns[slot].len = n;
    }
    g_fd_slot[@intCast(fd)] = slot;
    epollAdd(fd, linux.EPOLL.IN);
    if (prefix.len > 0) handleClient(fd);
}

fn closeClient(fd: i32) void {
    epollDel(fd);
    _ = linux.close(fd);
    const slot = g_fd_slot[@intCast(fd)];
    if (slot >= 0) {
        g_free[g_nfree] = @intCast(slot);
        g_nfree += 1;
        g_fd_slot[@intCast(fd)] = -1;
    }
}

fn handleClient(fd: i32) void {
    if (fd < 0 or @as(usize, @intCast(fd)) >= MAX_FD) return;
    const slot = g_fd_slot[@intCast(fd)];
    if (slot < 0) return;
    const conn = &g_conns[@intCast(slot)];

    if (conn.len < conn.buf.len) {
        read_once: while (true) {
            const r = linux.read(fd, conn.buf[conn.len..].ptr, conn.buf.len - conn.len);
            switch (linux.errno(r)) {
                .SUCCESS => {
                    if (r == 0) return closeClient(fd);
                    conn.len += r;
                    break :read_once;
                },
                .AGAIN => break :read_once,
                .INTR => continue,
                else => return closeClient(fd),
            }
        }
    }

    var off: usize = 0;
    while (off < conn.len) {
        const view = conn.buf[off..conn.len];
        const head = http.parse(view) orelse break;
        const total = head.len + head.body_len;
        if (view.len < total) break;

        const resp = route(head, view[head.len..total]);
        if (!writeAllFd(fd, resp)) return closeClient(fd);
        off += total;
        if (!head.keep_alive) return closeClient(fd);
    }

    if (off > 0) {
        const rem = conn.len - off;
        if (rem > 0) std.mem.copyForwards(u8, conn.buf[0..rem], conn.buf[off..conn.len]);
        conn.len = rem;
    } else if (conn.len == conn.buf.len) {
        return closeClient(fd);
    }
}

fn writeAllFd(fd: i32, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const w = linux.write(fd, data.ptr + off, data.len - off);
        switch (linux.errno(w)) {
            .SUCCESS => off += w,
            .AGAIN, .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn setNonBlock(fd: i32) void {
    const one: u32 = 1;
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, TCP_NODELAY, @ptrCast(&one), 4);
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, TCP_QUICKACK, @ptrCast(&one), 4);

    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    _ = linux.fcntl(fd, linux.F.SETFL, @as(usize, @intCast(fl)) | linux.SOCK.NONBLOCK);
}

fn warmupQueries(io: std.Io, ms: i64) void {
    const t0 = std.Io.Clock.now(.awake, io);
    const limit_ns: i128 = @as(i128, ms) * 1_000_000;
    var rng: u64 = 0x9E3779B97F4A7C15;
    var n: usize = 0;
    var sink: usize = 0;
    while (true) {
        n += 1;
        if (n & 255 == 0) {
            const now = std.Io.Clock.now(.awake, io);
            if (now.nanoseconds - t0.nanoseconds > limit_ns) break;
        }
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        const block = &g_index.blocks[@intCast((rng >> 24) % g_index.blocks.len)];
        const lane: usize = @intCast((rng >> 8) & 7);
        if (block.id[lane] == vec.PAD_ID) continue;
        var qv = vec.unpackLane(block, lane);
        for ([_]usize{ 0, 2, 7 }, 0..) |d, i| {
            const jitter = @as(i32, @intCast((rng >> @intCast(32 + 9 * i)) & 511)) - 256;
            qv[d] = @intCast(std.math.clamp(@as(i32, qv[d]) + jitter, 0, 10000));
        }
        if (rng & 1 != 0 and qv[5] != vec.SENTINEL) qv[5] = 10000;
        sink +%= knn.classify(&g_index, &qv, g_seed);
    }
    std.mem.doNotOptimizeAway(sink);
}

fn listenSocket(port: u16) !i32 {
    const s = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    if (linux.errno(s) != .SUCCESS) return error.Socket;
    const fd: i32 = @intCast(s);

    const one: u32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&one), 4);

    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS)
        return error.Bind;
    if (linux.errno(linux.listen(fd, 1024)) != .SUCCESS) return error.Listen;
    return fd;
}

fn worker(lfd: i32) void {
    while (true) {
        const c = linux.accept4(lfd, null, null, 0);
        if (linux.errno(c) != .SUCCESS) continue;
        const cfd: i32 = @intCast(c);
        const one: u32 = 1;
        _ = linux.setsockopt(cfd, linux.IPPROTO.TCP, TCP_NODELAY, @ptrCast(&one), 4);
        _ = linux.setsockopt(cfd, linux.IPPROTO.TCP, TCP_QUICKACK, @ptrCast(&one), 4);
        handleConn(cfd);
        _ = linux.close(cfd);
    }
}

fn readSome(fd: i32, buf: []u8) usize {
    while (true) {
        const r = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(r)) {
            .SUCCESS => return r,
            .INTR => continue,
            else => return 0,
        }
    }
}

fn writeAll(fd: i32, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const w = linux.write(fd, data.ptr + off, data.len - off);
        switch (linux.errno(w)) {
            .SUCCESS => off += w,
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn handleConn(cfd: i32) void {
    var buf: [16 * 1024]u8 = undefined;
    var len: usize = 0;

    while (true) {
        var head = if (len == 0) null else http.parse(buf[0..len]);
        while (head == null or len < head.?.len + head.?.body_len) {
            if (len == buf.len) return;
            const r = readSome(cfd, buf[len..]);
            if (r == 0) return;
            len += r;
            if (head == null) head = http.parse(buf[0..len]);
        }
        const total = head.?.len + head.?.body_len;

        const resp = route(head.?, buf[head.?.len..total]);
        if (!writeAll(cfd, resp)) return;

        const leftover = len - total;
        if (leftover > 0) std.mem.copyForwards(u8, buf[0..leftover], buf[total..len]);
        len = leftover;

        if (!head.?.keep_alive) return;
    }
}

fn route(head: http.Head, body: []const u8) []const u8 {
    if (!head.is_post) return ready_response;
    const q = json.parseToVector(body) catch return responses[0];
    return responses[knn.classify(&g_index, &q, g_seed)];
}

const responses = blk: {
    var arr: [6][]const u8 = undefined;
    const scores = [_][]const u8{ "0.0", "0.2", "0.4", "0.6", "0.8", "1.0" };
    for (0..6) |n| {
        const score = scores[n];
        const approved = if (n < 3) "true" else "false";
        const body = "{\"approved\":" ++ approved ++ ",\"fraud_score\":" ++ score ++ "}";
        arr[n] = std.fmt.comptimePrint(
            "HTTP/1.1 200 OK\r\ncontent-type:application/json\r\ncontent-length:{d}\r\n\r\n{s}",
            .{ body.len, body },
        );
    }
    break :blk arr;
};

const ready_response = "HTTP/1.1 200 OK\r\ncontent-length:0\r\n\r\n";
