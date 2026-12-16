//! How many terminal cells one codepoint occupies: a binary search over the
//! tables below, with a hand-kept list for what the tables do not say.

const std = @import("std");
const testing = std.testing;

const zero_width_cf = @import("manual.zig").zero_width_cf;
const wide_eastasian = @import("table_wide.zig").wide_eastasian;
const zero_width = @import("table_zero.zig").zero_width;

/// A simple binary search in a list containing lower and upper bounds
fn tableBisearch(ucs: u21, table: []const [2]u21) bool {
    var lbound: usize = 0;
    var ubound: usize = table.len - 1;

    // Out of entire table bounds
    if (ucs < table[lbound][0] or ucs > table[ubound][1]) {
        return false;
    }

    // Search table
    while (ubound >= lbound) {
        const mid = (lbound + ubound) / 2;
        if (ucs > table[mid][1]) {
            lbound = mid + 1;
        } else if (ucs < table[mid][0]) {
            ubound = mid - 1;
        } else {
            return true;
        }
    }

    return false;
}

/// A simple binary search for a simple ordered list
fn listBisearch(ucs: u21, list: []const u21) bool {
    var lbound: usize = 0;
    var ubound: usize = list.len - 1;

    // Out of entire table bounds
    if (ucs < list[lbound] or ucs > list[ubound]) {
        return false;
    }

    // Search table
    while (ubound >= lbound) {
        const mid = (lbound + ubound) / 2;
        if (ucs > list[mid]) {
            lbound = mid + 1;
        } else if (ucs < list[mid]) {
            ubound = mid - 1;
        } else {
            return true;
        }
    }

    return false;
}

/// Given one unicode character, return its printable length on a terminal.
///
/// The wcwidth() function returns 0 if the wc argument has no printable effect
/// on a terminal (such as NUL '\0'), -1 if wc is not printable, or has an
/// indeterminate effect on the terminal, such as a control character.
/// Otherwise, the number of column positions the character occupies on a
/// graphic terminal (1 or 2) is returned.
///
/// The following have a column width of -1:
///
///     - C0 control characters (U+001 through U+01F).
///
///     - C1 control characters and DEL (U+07F through U+0A0).
///
/// The following have a column width of 0:
///
///     - Non-spacing and enclosing combining characters (general
///       category code Mn or Me in the Unicode database).
///
///     - NULL (U+0000, 0).
///
///     - COMBINING GRAPHEME JOINER (U+034F).
///
///     - ZERO WIDTH SPACE (U+200B) through
///       RIGHT-TO-LEFT MARK (U+200F).
///
///     - LINE SEPERATOR (U+2028) and
///       PARAGRAPH SEPERATOR (U+2029).
///
///     - LEFT-TO-RIGHT EMBEDDING (U+202A) through
///       RIGHT-TO-LEFT OVERRIDE (U+202E).
///
///     - WORD JOINER (U+2060) through
///       INVISIBLE SEPARATOR (U+2063).
///
/// The following have a column width of 1:
///
///     - SOFT HYPHEN (U+00AD) has a column width of 1.
///
///     - All remaining characters (including all printable
///       ISO 8859-1 and WGL4 characters, Unicode control characters,
///       etc.) have a column width of 1.
///
/// The following have a column width of 2:
///
///     - Spacing characters in the East Asian Wide (W) or East Asian
///       Full-width (F) category as defined in Unicode Technical
///       Report #11 have a column width of 2.
pub fn wcwidth(wc: u21) isize {
    // ASCII fast path: the manual list holds only NUL below 0x80, the zero
    // table starts at U+0300 and the wide table at U+1100, so no lookup can
    // change the answer here. Same order as the paths below: NUL before the
    // control range it would otherwise fall into.
    if (wc < 0x80) {
        if (wc == 0) return 0;
        if (wc < 0x20 or wc >= 0x7f) return -1;
        return 1;
    }

    // Emoji tag sequences (subdivision flags) and supplementary selectors.
    if ((wc >= 0xe0020 and wc <= 0xe007f) or (wc >= 0xe0100 and wc <= 0xe01ef)) return 0;
    // Emoji presentation additions since the bundled East Asian width table.
    switch (wc) {
        0x1f6dc...0x1f6df, 0x1f7f0, 0x1f979, 0x1f9cc, 0x1fa75...0x1fa77, 0x1fa7b...0x1fa7c, 0x1fa87...0x1fa89, 0x1fa8f, 0x1faa9...0x1faaf, 0x1fab7...0x1fabf, 0x1fac3...0x1fac6, 0x1face...0x1facf, 0x1fad7...0x1fadc, 0x1fadf...0x1fae9, 0x1faf0...0x1faf8 => return 2,
        else => {},
    }

    // Manual list
    if (listBisearch(wc, &zero_width_cf)) {
        return 0;
    }

    // C0/C1 control characters
    if (wc < 32 or 0x07F <= wc and wc < 0x0A0) {
        return -1;
    }

    // combining characters with zero width
    if (tableBisearch(wc, &zero_width)) {
        return 0;
    }

    // double width
    if (tableBisearch(wc, &wide_eastasian)) {
        return 2;
    } else {
        return 1;
    }
}

test "terminal widths cover controls combining marks CJK and emoji" {
    const cases = .{
        .{ @as(u21, 0), @as(isize, 0) },
        .{ @as(u21, '\n'), @as(isize, -1) },
        .{ @as(u21, 0x01), @as(isize, -1) },
        .{ @as(u21, 0x7e), @as(isize, 1) },
        .{ @as(u21, 0x7f), @as(isize, -1) },
        .{ @as(u21, 0x9f), @as(isize, -1) },
        .{ @as(u21, 'A'), @as(isize, 1) },
        .{ @as(u21, ' '), @as(isize, 1) },
        .{ @as(u21, 0x301), @as(isize, 0) },
        .{ @as(u21, 0x200d), @as(isize, 0) },
        .{ @as(u21, '中'), @as(isize, 2) },
        .{ @as(u21, 0x1f600), @as(isize, 2) },
    };
    inline for (cases) |case| try testing.expectEqual(case[1], wcwidth(case[0]));
}

test "width tables have ordered nonoverlapping valid ranges" {
    inline for (.{ &zero_width, &wide_eastasian }) |table| {
        for (table, 0..) |range, i| {
            try testing.expect(range[0] <= range[1]);
            if (i > 0) try testing.expect(table[i - 1][1] < range[0]);
            try testing.expect(tableBisearch(range[0], table));
            try testing.expect(tableBisearch(range[1], table));
        }
    }
    for (zero_width_cf, 0..) |cp, i| {
        if (i > 0) try testing.expect(zero_width_cf[i - 1] < cp);
        try testing.expect(listBisearch(cp, &zero_width_cf));
    }
}
