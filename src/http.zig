const std = @import("std");

pub const Head = struct {
    len: usize,
    body_len: usize = 0,
    is_post: bool,
    keep_alive: bool = true,
};

pub fn parse(buf: []const u8) ?Head {
    var head = Head{ .len = 0, .is_post = std.mem.startsWith(u8, buf, "POST") };
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, buf, pos, '\n')) |end| {
        const line = buf[pos..end];
        pos = end + 1;
        if (line.len <= 1) {
            head.len = pos;
            if (!head.is_post) head.body_len = 0;
            return head;
        }
        if (line[0] | 0x20 != 'c') continue;
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            head.body_len = decimal(line["content-length:".len..]);
        } else if (std.ascii.startsWithIgnoreCase(line, "connection:")) {
            head.keep_alive = std.ascii.indexOfIgnoreCase(line, "close") == null;
        }
    }
    return null;
}

fn decimal(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    var value: usize = 0;
    while (i < text.len and text[i] -% '0' < 10) : (i += 1) value = value *% 10 +% (text[i] - '0');
    return value;
}

test "k6-style POST" {
    const req = "POST /fraud-score HTTP/1.1\r\nHost: localhost:9999\r\nUser-Agent: k6\r\nContent-Length: 434\r\nContent-Type: application/json\r\nAccept-Encoding: gzip\r\n\r\n{\"id\":";
    const head = parse(req).?;
    try std.testing.expect(head.is_post);
    try std.testing.expect(head.keep_alive);
    try std.testing.expectEqual(@as(usize, 434), head.body_len);
    try std.testing.expectEqualStrings("{\"id\":", req[head.len..]);
}

test "GET ignores content-length and honours connection close in any case" {
    const head = parse("GET /ready HTTP/1.1\r\ncontent-length:7\r\nCONNECTION:  Close\r\n\r\n").?;
    try std.testing.expect(!head.is_post);
    try std.testing.expect(!head.keep_alive);
    try std.testing.expectEqual(@as(usize, 0), head.body_len);
}

test "incomplete head" {
    try std.testing.expectEqual(@as(?Head, null), parse("POST /fraud-score HTTP/1.1\r\nContent-Length: 10\r\n"));
    try std.testing.expectEqual(@as(?Head, null), parse(""));
}

test "pipelined requests are split at the blank line" {
    const two = "GET /ready HTTP/1.1\r\n\r\nGET /ready HTTP/1.1\r\n\r\n";
    const head = parse(two).?;
    try std.testing.expectEqual(@as(usize, 23), head.len);
    try std.testing.expectEqual(@as(usize, 23), parse(two[head.len..]).?.len);
}
