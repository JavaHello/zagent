//! Terminal display units, not a general-purpose Unicode grapheme segmenter.
//! Keep selectors, combining marks and emoji sequences with their base so a
//! column cut and a width measurement always see the same unit.
const std = @import("std");
const wcwidth = @import("wcwidth.zig").wcwidth;

pub const Codepoint = struct {
    value: u21,
    len: usize,
    valid: bool,
};

/// Invalid UTF-8 consumes one byte and one cell.
pub fn decodeAt(bytes: []const u8, index: usize) Codepoint {
    const byte = bytes[index];
    if (byte < 0x80) return .{ .value = byte, .len = 1, .valid = true };
    const bad: Codepoint = .{ .value = byte, .len = 1, .valid = false };
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return bad;
    if (index + len > bytes.len) return bad;
    const value = std.unicode.utf8Decode(bytes[index..][0..len]) catch return bad;
    return .{ .value = value, .len = len, .valid = true };
}

pub const Cluster = struct {
    len: usize,
    width: usize,
    control: bool = false,
};

fn regional(c: u21) bool {
    return c >= 0x1f1e6 and c <= 0x1f1ff;
}

fn key(c: u21) bool {
    return c == '#' or c == '*' or (c >= '0' and c <= '9');
}

// Only emoji-capable symbols change presentation with VS16. In particular,
// neither a stray selector after Latin text nor a ZWJ in a script widens it.
fn emoji(c: u21) bool {
    return switch (c) {
        0xa9, 0xae, 0x203c, 0x2049, 0x2122, 0x2139, 0x2194...0x2199, 0x21a9, 0x21aa, 0x231a, 0x231b, 0x2328, 0x23cf, 0x23e9...0x23f3, 0x23f8...0x23fa, 0x24c2, 0x25aa, 0x25ab, 0x25b6, 0x25c0, 0x25fb...0x25fe, 0x2600...0x2604, 0x260e, 0x2611, 0x2614, 0x2615, 0x2618, 0x261d, 0x2620, 0x2622, 0x2623, 0x2626, 0x262a, 0x262e, 0x262f, 0x2638...0x263a, 0x2640, 0x2642, 0x2648...0x2653, 0x265f, 0x2660, 0x2663, 0x2665, 0x2666, 0x2668, 0x267b, 0x267e, 0x267f, 0x2692...0x2697, 0x2699, 0x269b, 0x269c, 0x26a0, 0x26a1, 0x26a7, 0x26aa, 0x26ab, 0x26b0, 0x26b1, 0x26bd, 0x26be, 0x26c4, 0x26c5, 0x26c8, 0x26ce, 0x26cf, 0x26d1, 0x26d3, 0x26d4, 0x26e9, 0x26ea, 0x26f0...0x26f5, 0x26f7...0x26fa, 0x26fd, 0x2702, 0x2705, 0x2708...0x270d, 0x270f, 0x2712, 0x2714, 0x2716, 0x271d, 0x2721, 0x2728, 0x2733, 0x2734, 0x2744, 0x2747, 0x274c, 0x274e, 0x2753...0x2755, 0x2757, 0x2763, 0x2764, 0x2795...0x2797, 0x27a1, 0x27b0, 0x27bf, 0x2934, 0x2935, 0x2b05...0x2b07, 0x2b1b, 0x2b1c, 0x2b50, 0x2b55, 0x3030, 0x303d, 0x3297, 0x3299, 0x1f004, 0x1f0cf, 0x1f170, 0x1f171, 0x1f17e, 0x1f17f, 0x1f18e, 0x1f191...0x1f19a, 0x1f201, 0x1f202, 0x1f21a, 0x1f22f, 0x1f232...0x1f23a, 0x1f250, 0x1f251, 0x1f300...0x1f6ff, 0x1f7e0...0x1f7eb, 0x1f7f0, 0x1f90c...0x1f9ff, 0x1fa70...0x1faff => true,
        else => false,
    };
}

/// The final unit may span many scalars. Restart at the last ASCII base
/// (or the start), so even runs of regional indicators pair from the left.
pub fn lastStart(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    var i = bytes.len - 1;
    while (i > 0 and bytes[i] >= 0x80) i -= 1;
    while (true) {
        const end = i + at(bytes, i).len;
        if (end == bytes.len) return i;
        i = end;
    }
}

/// Read one display unit starting at a byte boundary. Controls are kept
/// separate so callers can apply their own policy for tabs, newlines and ESC.
pub fn at(bytes: []const u8, index: usize) Cluster {
    const first = decodeAt(bytes, index);
    if (!first.valid) return .{ .len = 1, .width = 1 };
    const w = wcwidth(first.value);
    if (w < 0) return .{ .len = first.len, .width = 1, .control = true };
    var cells: usize = @intCast(w);
    var base = first.value;
    var i = index + first.len;
    while (i < bytes.len and bytes[i] >= 0x80) {
        const cp = decodeAt(bytes, i);
        if (!cp.valid) break;
        const c = cp.value;
        if (c == 0xfe0f) {
            if (emoji(base) or key(base)) cells = 2;
        } else if (c == 0x20e3 and key(base)) {
            cells = 2;
        } else if (regional(c) and regional(base) and i == index + first.len) {
            cells = 2;
        } else if (c >= 0x1f3fb and c <= 0x1f3ff and emoji(base)) {
            cells = 2;
        } else if (c == 0x200d and emoji(base) and i + cp.len < bytes.len) {
            const joined = decodeAt(bytes, i + cp.len);
            if (joined.valid and emoji(joined.value)) {
                base = joined.value;
                cells = 2;
                i += joined.len;
            }
        } else if (wcwidth(c) != 0) break;
        i += cp.len;
    }
    return .{ .len = i - index, .width = cells };
}
