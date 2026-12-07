//! Text helpers that are about bytes rather than about a terminal.
//!
//! Sanitising what came from outside this program lives in `terminal/`, split by
//! what it does: `terminal/ansi.zig` recognises the escape sequences a terminal
//! acts on, `terminal/sanitize.zig` walks text and drops or escapes what must not
//! be printed, and `terminal/normalize.zig` keeps what a screen ended up showing
//! of a line redrawn in place.

/// The longest prefix of `source` at most `max` bytes long that ends on a
/// UTF-8 character boundary: a character the cut would land inside is dropped
/// whole rather than written half. Text shorter than `max` is returned as it
/// is, so a caller cutting nothing gets its bytes unchanged.
pub fn truncateUtf8(source: []const u8, max: usize) []const u8 {
    return source[0..boundaryAt(source, max)];
}

/// `index` backed up to the byte the character it falls inside starts at:
/// `index` itself when it already names a boundary, and `source.len` when it
/// stands past the text, which is no cut at all. Walking back over the
/// continuation bytes finds the start without revalidating what came before
/// the cut, which would cost the square of it.
pub fn boundaryAt(source: []const u8, index: usize) usize {
    var end = @min(index, source.len);
    while (end > 0 and end < source.len and (source[end] & 0xc0) == 0x80) : (end -= 1) {}
    return end;
}

/// Compile-time byte repetition, used for terminal fixtures and rule glyphs.
pub fn repeat(comptime bytes: []const u8, comptime count: usize) *const [bytes.len * count]u8 {
    @setEvalBranchQuota(10 * count + 1000);
    const repeated = comptime blk: {
        var out: [bytes.len * count]u8 = undefined;
        for (0..count) |i| @memcpy(out[i * bytes.len ..][0..bytes.len], bytes);
        break :blk out;
    };
    return &repeated;
}

test "repeat builds the bytes at compile time" {
    try @import("std").testing.expectEqualStrings("ababab", repeat("ab", 3));
}

test "a cut leaves a character whole" {
    const std = @import("std");
    const text = "ab\u{00e9}cd"; // 'é' is two bytes
    try std.testing.expectEqualStrings("ab", truncateUtf8(text, 3));
    try std.testing.expectEqualStrings("ab\u{00e9}", truncateUtf8(text, 4));
    try std.testing.expectEqualStrings(text, truncateUtf8(text, 16));
    try std.testing.expectEqualStrings("", truncateUtf8(text, 0));

    // Two bytes of a three-byte character sit right at the limit, so the cut
    // walks back over them instead of splitting the character.
    var split: [8]u8 = undefined;
    @memset(split[0..5], 'a');
    @memcpy(split[5..][0..3], "\u{4f60}");
    try std.testing.expectEqual(@as(usize, 5), truncateUtf8(&split, 7).len);
    try std.testing.expectEqual(@as(usize, 5), truncateUtf8(&split, 6).len);
    try std.testing.expectEqual(@as(usize, 8), truncateUtf8(&split, 8).len);
}

test "boundaryAt walks back to where the character began" {
    const std = @import("std");
    try std.testing.expectEqual(@as(usize, 0), boundaryAt("", 0));
    // An index past the text stands past every character and is no cut.
    try std.testing.expectEqual(@as(usize, 2), boundaryAt("ab", 9));
    // Inside a three-byte character, every index walks back to its first byte.
    try std.testing.expectEqual(@as(usize, 2), boundaryAt("ab\u{4f60}", 2));
    try std.testing.expectEqual(@as(usize, 2), boundaryAt("ab\u{4f60}", 3));
    try std.testing.expectEqual(@as(usize, 2), boundaryAt("ab\u{4f60}", 4));
    try std.testing.expectEqual(@as(usize, 5), boundaryAt("ab\u{4f60}", 5));
}
