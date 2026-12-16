//! The editor's cell width: measuring styled text and cutting a line at a
//! cell boundary.

const std = @import("std");
const Allocator = std.mem.Allocator;
const expectEqualSlices = std.testing.expectEqualSlices;

const cluster = @import("../unicode_width/cluster.zig");
const vt = @import("../util/terminal/ansi.zig");

/// The pieces of a line as the drawing walks them: one display unit
/// at a time, and one byte at a time for bytes that make no codepoint at all.
///
/// The editor's buffer can hold bytes that are not UTF-8 — a terminal sending
/// Latin-1, or a character read in pieces and joined wrong — and a buffer that
/// holds one is still a buffer the user is typing into. `Utf8View` refuses
/// such bytes outright, and a refusal here was a refusal to draw: one bad byte
/// ended the session. So the walk degrades instead — a byte of a sequence that
/// does not decode is a piece of its own, and the drawing counts such a byte
/// as one cell, wide enough to see and narrow enough to hide nothing after it.
pub fn pieces(buf: []const u8) Pieces {
    return .{ .buf = buf };
}

pub const Pieces = struct {
    buf: []const u8,
    at: usize = 0,

    pub const Piece = struct {
        bytes: []const u8,
        /// First scalar, or null for an invalid byte.
        scalar: ?u21,
        cells: usize,
        control: bool,
    };

    pub fn next(self: *Pieces) ?Piece {
        if (self.at == self.buf.len) return null;
        const start = self.at;
        const first = cluster.decodeAt(self.buf, start);
        const unit = cluster.at(self.buf, start);
        self.at += unit.len;
        return .{
            .bytes = self.buf[start..self.at],
            .scalar = if (first.valid) first.value else null,
            .cells = if (unit.control) 0 else unit.width,
            .control = unit.control,
        };
    }

    fn styled(self: *Pieces) ?Piece {
        while (self.at < self.buf.len and self.buf[self.at] == 0x1b)
            self.at = vt.skipAnsiEscape(self.buf, self.at);
        return self.next();
    }
};

pub fn width(s: []const u8) usize {
    var result: usize = 0;

    var iter = pieces(s);
    while (iter.styled()) |piece| {
        if (piece.control) return 0;
        result += piece.cells;
    }

    return result;
}

/// The byte offset just past the part of `buf` that fits in `cells`, counted
/// the way `width` counts cells: an SGR sequence between ESC and its `m` takes
/// none.
///
/// A line being edited is cut at a cell. Mapping every character of the line to
/// its byte offset for that cut was an allocation the length of the line on
/// every keystroke; this is one pass and none.
pub fn fitEnd(buf: []const u8, cells: usize) usize {
    var used: usize = 0;
    var iter = pieces(buf);
    while (iter.styled()) |piece| {
        if (piece.control) return 0;
        used += piece.cells;
        if (used > cells) return iter.at - piece.bytes.len;
    }
    return buf.len;
}

/// The byte offset from which the rest of `buf` fits in `cells`, `total` being
/// how wide all of it is.
pub fn fitStart(buf: []const u8, cells: usize, total: usize) usize {
    const limit = total -| cells;
    var used: usize = 0;
    var iter = pieces(buf);
    while (used < limit) {
        const piece = iter.styled() orelse break;
        if (piece.control) return 0;
        used += piece.cells;
    }
    return iter.at;
}

test "a cell of the line is a byte offset, and an escape sequence takes none" {
    // ASCII: one cell, one byte.
    try std.testing.expectEqual(@as(usize, 0), fitEnd("abc", 0));
    try std.testing.expectEqual(@as(usize, 1), fitEnd("abc", 1));
    try std.testing.expectEqual(@as(usize, 2), fitEnd("abc", 2));
    try std.testing.expectEqual(@as(usize, 3), fitEnd("abc", 3));
    // A two-cell character that does not fit is left out whole.
    try std.testing.expectEqual(@as(usize, 3), fitEnd("你好", 3));
    try std.testing.expectEqual(@as(usize, 0), fitEnd("你好", 1));
    // Colours take no cells, at either end of the line.
    try std.testing.expectEqual(@as(usize, 5), fitEnd("\x1b[1mab", 1));
    try std.testing.expectEqual(@as(usize, 6), fitEnd("ab\x1b[0m", 2));
    try std.testing.expectEqual(@as(usize, 0), fitEnd("a\tb", 1));

    // The other end: where the part that fits stops starting.
    try std.testing.expectEqual(@as(usize, 3), fitStart("你好", 3, 4));
    try std.testing.expectEqual(@as(usize, 1), fitStart("abc", 2, 3));
    try std.testing.expectEqual(@as(usize, 0), fitStart("abc", 3, 3));
    try std.testing.expectEqual(@as(usize, 0), fitStart("\x1b[1mab", 2, 2));
    // A line that has to be cut is cut inside its text, after the colours.
    try std.testing.expectEqual(@as(usize, 5), fitStart("\x1b[1mab", 1, 2));
}

test "bytes that make no character are one cell each and never stop the drawing" {
    // A Latin-1 byte or a sequence cut short arrives as it arrived: shown and
    // counted, not refused. The cut still lands on a byte boundary before it.
    try std.testing.expectEqual(@as(usize, 2), fitEnd("a\xffb", 2));
    try std.testing.expectEqual(@as(usize, 1), fitEnd("\xe4", 1));
    try std.testing.expectEqual(@as(usize, 2), fitStart("a\xffb", 1, 3));

    // The walk is what the drawing counts with: one whole character is one
    // piece even when its bytes arrive in the middle of other bytes.
    var iter = pieces("a\xe4\xbd\xa0\xff");
    const ascii = iter.next() orelse unreachable;
    try std.testing.expectEqual(@as(?u21, 'a'), ascii.scalar);
    const whole = iter.next() orelse unreachable;
    try std.testing.expectEqualSlices(u8, "\xe4\xbd\xa0", whole.bytes);
    try std.testing.expectEqual(@as(?u21, '你'), whole.scalar);
    const lone = iter.next() orelse unreachable;
    try std.testing.expectEqual(@as(?u21, null), lone.scalar);
    try std.testing.expectEqualSlices(u8, "\xff", lone.bytes);
    try std.testing.expect(iter.next() == null);
}

test "editor clips both ends at emoji boundaries" {
    const mixed = "a👩🏽‍💻⚠️🇨🇳";
    try std.testing.expectEqual(7, width(mixed));
    try std.testing.expectEqual(1, fitEnd(mixed, 2));
    try std.testing.expectEqual("a👩🏽‍💻".len, fitEnd(mixed, 4));
    try std.testing.expectEqual("a👩🏽‍💻⚠️".len, fitStart(mixed, 3, 7));
    try std.testing.expectEqual(mixed.len, fitStart(mixed, 1, 7));
}

test "editor measures colored multilingual prompts" {
    try std.testing.expectEqual(@as(usize, 6), width("\x1b[1;32m❯\x1b[0m 中文"));
    try std.testing.expectEqual(@as(usize, 1), width("e\u{301}"));
    try std.testing.expectEqual(@as(usize, 2), width("😀"));
    try std.testing.expectEqual(@as(usize, 0), width(""));
}

test "a byte that makes no character counts for one, and a control width is refused" {
    // Not UTF-8 at all is still something the terminal shows — one cell per
    // byte — but a control character has no width to promise, and a line with
    // one has none.
    try std.testing.expectEqual(@as(usize, 1), width("\xff"));
    try std.testing.expectEqual(@as(usize, 0), width("abc\t"));
}
