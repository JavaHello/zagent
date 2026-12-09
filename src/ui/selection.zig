//! SGR mouse parsing and terminal-cell to transcript selection mapping.
const std = @import("std");
const term = @import("term.zig");
const vt = @import("../util/terminal/ansi.zig");

/// One SGR mouse report with its button code taken apart. xterm's encoding
/// packs everything into that one number: the low two bits are the button
/// (0 left, 1 middle, 2 right, 3 none), and the bits above say what happened
/// and what was held — 4 Shift, 8 Alt, 16 Ctrl, 32 motion, 64 wheel. Every
/// terminal that reports the mouse speaks this, so the keys a selection cares
/// about are read from it rather than guessed at.
pub const Mouse = struct {
    button: usize,
    x: usize,
    y: usize,
    release: bool,
    motion: bool,
    wheel: bool,
    shift: bool,
    alt: bool,
    ctrl: bool,
};
pub fn parse(report: []const u8) ?Mouse {
    if (report.len < 6) return null;
    const last = report[report.len - 1];
    if (last != 'M' and last != 'm') return null;
    var parts = std.mem.splitScalar(u8, report[0 .. report.len - 1], ';');
    const code = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    const x = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null or x == 0 or y == 0) return null;
    return .{
        .button = code & 3,
        .x = x,
        .y = y,
        .release = last == 'm',
        .motion = code & 32 != 0,
        .wheel = code & 64 != 0,
        .shift = code & 4 != 0,
        .alt = code & 8 != 0,
        .ctrl = code & 16 != 0,
    };
}

/// Offset at a cell; `after` includes the glyph under the pointer.
pub fn offset(bytes: []const u8, cell: usize, after: bool) usize {
    var i: usize = 0;
    var col: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = vt.skipAnsiEscape(bytes, i);
            continue;
        }
        if (bytes[i] == '\n' or bytes[i] == '\r') return i;
        const cp = term.decodeAt(bytes, i);
        const width = term.codepointWidth(cp);
        if (width > 0 and col + width > cell) {
            if (!after) return i;
            i += cp.len;
            while (i < bytes.len and bytes[i] != 0x1b) {
                const next = term.decodeAt(bytes, i);
                if (term.codepointWidth(next) != 0) break;
                i += next.len;
            }
            return i;
        }
        col += width;
        i += cp.len;
    }
    return i;
}

/// The text of a selection as the screen showed it: styling and control
/// characters are dropped and nothing else is. A copy is what was rendered —
/// the renderer keeps glyphs out of the gutter (see `render.zig`), so there is
/// no decoration to take back out here and none to mangle a diagram with.
pub fn plain(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = vt.skipAnsiEscape(bytes, i);
            continue;
        }
        const cp = term.decodeAt(bytes, i);
        if (cp.valid and (cp.value >= 32 or cp.value == '\n' or cp.value == '\t'))
            try out.appendSlice(a, bytes[i..][0..cp.len]);
        i += cp.len;
    }
    return out.toOwnedSlice(a);
}

test "mouse reports validate coordinates and distinguish drag and release" {
    const drag = parse("32;10;20M").?;
    try std.testing.expectEqual(@as(usize, 0), drag.button);
    try std.testing.expect(drag.motion);
    try std.testing.expect(parse("0;10;20m").?.release);
    for ([_][]const u8{ "0;0;1M", "0;1;2;3M", "0;1;2X", "bad" }) |s|
        try std.testing.expect(parse(s) == null);
}

test "the button code carries its modifiers apart from the button" {
    // 32 motion + 4 Shift, and the button bits still say left.
    const held = parse("36;10;20M").?;
    try std.testing.expectEqual(@as(usize, 0), held.button);
    try std.testing.expect(held.shift and held.motion);
    try std.testing.expect(parse("4;10;20M").?.shift);
    try std.testing.expect(parse("8;10;20M").?.alt);
    try std.testing.expect(parse("16;10;20M").?.ctrl);
    try std.testing.expect(parse("64;10;20M").?.wheel);
    try std.testing.expect(!parse("0;10;20M").?.shift);
}

test "selection uses cells, preserves Unicode, and removes styling" {
    // The é is decomposed on purpose: its combining mark has a width of zero,
    // which is what the cell mapping has to step over without splitting.
    const s = "\x1b[31m\u{4f60}e\u{301}\u{597d}\x1b[0m\n";
    const start = offset(s, 1, false);
    const end = offset(s, 2, true);
    const p = try plain(std.testing.allocator, s[start..end]);
    defer std.testing.allocator.free(p);
    try std.testing.expectEqualStrings("\u{4f60}e\u{301}", p);
    try std.testing.expectEqual(@as(usize, 3), try std.unicode.utf8CountCodepoints(p));
}

test "a copy is the rendered text, line for line and space for space" {
    // A code line as the renderer draws it — blank gutter, code with its own
    // indentation — copies exactly as it stood on the screen.
    const drawn = "    code\n        indented\n";
    const p = try plain(std.testing.allocator, drawn);
    defer std.testing.allocator.free(p);
    try std.testing.expectEqualStrings("    code\n        indented\n", p);
}
