//! The editor's cell width: measuring styled text and cutting a line at a
//! cell boundary.

const std = @import("std");
const Allocator = std.mem.Allocator;
const expectEqualSlices = std.testing.expectEqualSlices;

const wcwidth = @import("../unicode_width/wcwidth.zig").wcwidth;

/// The pieces of a line as the drawing walks them: the bytes of one codepoint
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
        /// The bytes of one codepoint, or of one byte that makes none.
        bytes: []const u8,
        /// The codepoint the bytes are, or null when they are bytes that make
        /// none of their own.
        scalar: ?u21,
    };

    pub fn next(self: *Pieces) ?Piece {
        if (self.at == self.buf.len) return null;
        const rest = self.buf[self.at..];
        if (rest[0] < 0x80) {
            self.at += 1;
            return .{ .bytes = rest[0..1], .scalar = rest[0] };
        }
        // A sequence is one codepoint only when every byte of it is here and
        // together they decode; anything less is a byte shown as itself.
        if (std.unicode.utf8ByteSequenceLength(rest[0])) |len| {
            if (len <= rest.len) {
                if (std.unicode.utf8Decode(rest[0..len])) |scalar| {
                    self.at += len;
                    return .{ .bytes = rest[0..len], .scalar = scalar };
                } else |_| {}
            }
        } else |_| {}
        self.at += 1;
        return .{ .bytes = rest[0..1], .scalar = null };
    }
};

pub fn width(s: []const u8) usize {
    var result: usize = 0;

    var escape_seq = false;
    var iter = pieces(s);
    while (iter.next()) |piece| {
        if (escape_seq) {
            if (piece.bytes.len == 1 and piece.bytes[0] == 'm') {
                escape_seq = false;
            }
        } else if (piece.bytes.len == 1 and piece.bytes[0] == '\x1b') {
            escape_seq = true;
        } else if (piece.scalar) |codepoint| {
            const wcw = wcwidth(codepoint);
            if (wcw < 0) return 0;
            result += @intCast(wcw);
        } else {
            // A byte that makes no character still takes room on the
            // terminal — one cell — and must not measure as nothing.
            result += 1;
        }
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
    var escaped = false;
    var fit: usize = 0;
    var offset: usize = 0;
    var iter = pieces(buf);
    while (iter.next()) |cp| {
        // The character does not fit: the line is cut before it, so no cell of
        // a wide character is ever left dangling past the edge.
        if (used > cells) return fit;
        fit = offset;
        if (escaped) {
            if (cp.bytes.len == 1 and cp.bytes[0] == 'm') escaped = false;
        } else if (cp.bytes.len == 1 and cp.bytes[0] == '\x1b') {
            escaped = true;
        } else if (cp.scalar) |scalar| {
            const width_of = wcwidth(scalar);
            // A control character makes `width` call the whole line zero
            // cells wide, which is a line there is no cutting.
            if (width_of < 0) return 0;
            used += @intCast(width_of);
        } else {
            // A byte that makes no character is shown as one cell.
            used += 1;
        }
        offset += cp.bytes.len;
    }
    return if (used <= cells) buf.len else fit;
}

/// The byte offset from which the rest of `buf` fits in `cells`, `total` being
/// how wide all of it is.
pub fn fitStart(buf: []const u8, cells: usize, total: usize) usize {
    const limit = total -| cells;
    var used: usize = 0;
    var escaped = false;
    var offset: usize = 0;
    var iter = pieces(buf);
    while (iter.next()) |cp| {
        if (used >= limit) return offset;
        if (escaped) {
            if (cp.bytes.len == 1 and cp.bytes[0] == 'm') escaped = false;
        } else if (cp.bytes.len == 1 and cp.bytes[0] == '\x1b') {
            escaped = true;
        } else if (cp.scalar) |scalar| {
            const width_of = wcwidth(scalar);
            if (width_of < 0) return 0;
            used += @intCast(width_of);
        } else {
            // A byte that makes no character is shown as one cell.
            used += 1;
        }
        offset += cp.bytes.len;
    }
    return buf.len;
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
