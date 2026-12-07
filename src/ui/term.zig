//! Display width and terminal size.
//!
//! Width is measured in terminal cells, never bytes: this program is used with
//! CJK text, where one codepoint is two cells. Line wrapping that counts bytes
//! produces lines that overflow the terminal by a factor of two.

const std = @import("std");
const builtin = @import("builtin");
const wcwidth = @import("../unicode_width/wcwidth.zig").wcwidth;
const vt = @import("../util/terminal/ansi.zig");
const ansi = @import("../util/style.zig");

/// Used when the terminal size cannot be read, and on Windows.
pub const default_columns: usize = 80;
/// Wrapping narrower than this leaves no room for content once a prefix has
/// been written, so a bogus terminal size is clamped up to it.
pub const min_columns: usize = 24;
/// Tab stops, for callers that expand tabs into spaces.
pub const tab_width: usize = 4;

/// Whether the terminal's title stack holds a push of ours, so a restore is
/// owed. The exit and suspend code in `screen.zig` gives the terminal back on
/// paths no destructor runs on — a signal handler ends in `_exit` — and cannot
/// ask what `Title` did, so both sides share this one flag and the pop happens
/// exactly once, whether the session ends normally or on a signal.
var title_pushed = std.atomic.Value(bool).init(false);

/// Take on writing a push of the title: the first caller since the last pop.
/// A second push over the same title is never written, so a pop is always
/// waiting for every push no matter how the two owners interleave.
pub fn takeTitleSave() bool {
    return !title_pushed.swap(true, .acq_rel);
}

/// Take on writing the pop that matches a push, once.
pub fn takeTitleRestore() bool {
    return title_pushed.swap(false, .acq_rel);
}

/// Title updates use stderr so stdout remains suitable for pipes and files.
/// Save/restore uses the xterm title stack without reading terminal input.
pub const Title = struct {
    io: std.Io,
    enabled: bool,

    pub fn init(io: std.Io, supported: bool) Title {
        const self: Title = .{
            .io = io,
            .enabled = supported and (std.Io.File.stderr().isTty(io) catch false),
        };
        if (self.enabled and takeTitleSave()) std.Io.File.stderr().writeStreamingAll(io, ansi.SAVE_TITLE) catch {};
        self.update("ready", "");
        return self;
    }

    pub fn deinit(self: Title) void {
        if (self.enabled and takeTitleRestore()) std.Io.File.stderr().writeStreamingAll(self.io, ansi.RESTORE_TITLE) catch {};
    }

    pub fn update(self: Title, activity: []const u8, task: []const u8) void {
        if (!self.enabled) return;
        var buf: [768]u8 = undefined;
        const sequence = formatTitle(&buf, activity, task) catch return;
        std.Io.File.stderr().writeStreamingAll(self.io, sequence) catch {};
    }
};

/// A notification for the terminal to surface when a turn is over, for a user
/// who switched away while the work ran. No one OSC form is agreed on, so both
/// are written: OSC 9, which iTerm2 shows as a notification, and OSC 777,
/// urxvt's `notify` form, whose own title field names the app. A terminal that
/// understands neither ignores both. Like the title this goes to stderr, so
/// stdout stays clean for pipes, and nothing is written when stderr is not a
/// terminal.
pub fn notify(io: std.Io, message: []const u8) void {
    if (!(std.Io.File.stderr().isTty(io) catch false)) return;
    var buf: [1024]u8 = undefined;
    const sequence = formatNotification(&buf, message) catch return;
    std.Io.File.stderr().writeStreamingAll(io, sequence) catch {};
}

fn formatNotification(buf: []u8, message: []const u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    // OSC 9 carries the message alone and the terminal names the app itself,
    // so "zagent · " is part of the message here.
    try w.writeAll(ansi.NOTIFY_PREFIX ++ "zagent · ");
    try writeTitleText(&w, message, 120);
    try w.writeAll(ansi.OSC_END);
    // OSC 777 names the app in its own title field instead.
    try w.writeAll(ansi.NOTIFY_777_PREFIX ++ "notify;zagent;");
    try writeTitleText(&w, message, 120);
    try w.writeAll(ansi.OSC_END);
    return w.buffered();
}

fn formatTitle(buf: []u8, activity: []const u8, task: []const u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try w.writeAll(ansi.TITLE_PREFIX);
    const start = w.buffered().len;
    try w.writeAll("zagent · ");
    try writeTitleText(&w, activity, 24);
    if (task.len > 0) {
        try w.writeAll(" · ");
        const used = std.unicode.utf8CountCodepoints(w.buffered()[start..]) catch unreachable;
        // Reserve one character for a possible ellipsis: the entire visible
        // title, including application name and activity, stays below 80.
        try writeTitleText(&w, task, 78 - used);
    }
    try w.writeAll(ansi.OSC_END);
    return w.buffered();
}

/// Keep valid Unicode, flatten whitespace, and remove terminal controls.
fn writeTitleText(w: *std.Io.Writer, bytes: []const u8, limit: usize) !void {
    var i: usize = 0;
    var count: usize = 0;
    while (i < bytes.len) {
        if (count == limit) {
            try w.writeAll("…");
            return;
        }
        if (bytes[i] == 0x1b) {
            i = vt.skipAnsiEscape(bytes, i);
            continue;
        }
        const cp = decodeAt(bytes, i);
        const start = i;
        i += cp.len;
        if (!cp.valid) continue;
        if (cp.value == '\n' or cp.value == '\r' or cp.value == '\t') {
            try w.writeByte(' ');
        } else if (cp.value < 0x20 or (cp.value >= 0x7f and cp.value <= 0x9f)) {
            continue;
        } else {
            try w.writeAll(bytes[start..i]);
        }
        count += 1;
    }
}

/// A codepoint decoded from a byte slice, along with how many bytes it took.
/// An invalid sequence yields the offending byte with `valid == false`, so
/// callers can keep making progress through malformed input.
pub const Codepoint = struct {
    value: u21,
    len: usize,
    valid: bool,
};

/// Decode the codepoint starting at `index`. `index` must be in bounds.
pub fn decodeAt(bytes: []const u8, index: usize) Codepoint {
    const byte = bytes[index];
    if (byte < 0x80) return .{ .value = byte, .len = 1, .valid = true };

    const len = std.unicode.utf8ByteSequenceLength(byte) catch
        return .{ .value = byte, .len = 1, .valid = false };
    if (index + len > bytes.len) return .{ .value = byte, .len = 1, .valid = false };

    const value = std.unicode.utf8Decode(bytes[index..][0..len]) catch
        return .{ .value = byte, .len = 1, .valid = false };
    return .{ .value = value, .len = len, .valid = true };
}

/// Cells occupied by one decoded codepoint. Control characters and invalid
/// bytes are one cell rather than zero, so nothing can be used to hide width.
pub fn codepointWidth(cp: Codepoint) usize {
    if (!cp.valid) return 1;
    const w = wcwidth(cp.value);
    return if (w < 0) 1 else @intCast(w);
}

/// Cells occupied by `bytes` when printed.
///
/// SGR and OSC sequences count as nothing, so this measures bytes that has
/// already been styled as well as plain bytes. Callers that lay out columns
/// depend on that: a padded cell is measured after its colour codes are in it.
///
/// Malformed bytes are counted one cell each and iteration continues, rather
/// than collapsing the whole measurement to zero the way a single `Utf8View`
/// decode error would. A tab counts as one cell: callers that care about tab
/// stops expand them themselves, because the answer depends on the column the
/// tab starts at, which this function does not know.
pub fn width(bytes: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = vt.skipAnsiEscape(bytes, i);
            continue;
        }
        const cp = decodeAt(bytes, i);
        i += cp.len;
        total += codepointWidth(cp);
    }
    return total;
}

/// Longest prefix of `text` that fits in `avail` columns, as a byte length and
/// always on a codepoint boundary.
///
/// Returns at least one codepoint's worth of bytes even when nothing fits, so a
/// caller looping over the remainder cannot fail to make progress. Trailing
/// zero-width codepoints are pulled into the chunk so that a combining mark or
/// a ZWJ sequence never starts the following line.
pub fn takeFit(bytes: []const u8, avail: usize) usize {
    return takeFitMeasured(bytes, avail).bytes;
}

/// What `takeFit` took: its byte length and the cells those bytes occupy.
///
/// `width` answers exactly what `width` answers for those same bytes, so a
/// caller that lays out with both does not measure them twice.
pub const Fit = struct {
    /// Bytes taken, always on a codepoint boundary.
    bytes: usize,
    /// Cells `bytes` occupies when printed: `width(bytes)`, including a first
    /// codepoint forced in when nothing fits and any trailing zero-width
    /// codepoints pulled in after it, which add nothing.
    width: usize,
};

/// `takeFit` with the width worked out on the same pass, so a caller that needs
/// both does not measure the same bytes twice.
pub fn takeFitMeasured(bytes: []const u8, avail: usize) Fit {
    if (bytes.len == 0) return .{ .bytes = 0, .width = 0 };

    var i: usize = 0;
    var used: usize = 0;
    var escaped = false;
    while (i < bytes.len) {
        const cp = decodeAt(bytes, i);
        const w = codepointWidth(cp);
        if (used + w > avail) break;
        // An escape sequence's bytes are counted as cells here — that is how
        // the chunk has always been chosen — while `width` counts the whole
        // sequence as nothing. The prefix is remeasured below when one is in
        // it, so that `width` still answers `width(bytes)`.
        if (bytes[i] == 0x1b) escaped = true;
        used += w;
        i += cp.len;
    }
    if (i == 0) {
        // Nothing fits, but the chunk still takes one codepoint so that the
        // caller looping over the remainder makes progress; what it took is
        // that codepoint's own width, not the zero the loop never added.
        const cp = decodeAt(bytes, 0);
        i = cp.len;
        used = codepointWidth(cp);
        escaped = bytes[0] == 0x1b;
    }

    while (i < bytes.len) {
        const cp = decodeAt(bytes, i);
        if (codepointWidth(cp) != 0) break;
        i += cp.len;
    }
    return .{ .bytes = i, .width = if (escaped) width(bytes[0..i]) else used };
}

/// Columns a renderer may fill. One cell is left empty so that writing a full
/// line never leaves the terminal in the pending-wrap state, where the
/// following newline moves down two rows on several emulators.
pub fn usableWidth(cols: usize) usize {
    return if (cols <= min_columns) min_columns else cols - 1;
}

/// Terminal width in columns, or `default_columns` if it cannot be determined.
///
/// Deliberately does not fall back to a cursor-position report: that trick has
/// to read the reply from the same descriptor, which is not readable when the
/// output is a pipe (`zagent "q" | less`) and would consume a line of the
/// user's input when it is a redirected file.
pub fn columns(file: std.Io.File) usize {
    return switch (builtin.os.tag) {
        // Zig 0.16's std has no GetConsoleScreenBufferInfo, so there is no
        // console size to query here. Wrapping at 80 costs only the hanging
        // indent, and terminal soft-wrap keeps the text readable.
        .windows => default_columns,
        else => blk: {
            var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
            const rc = std.posix.system.ioctl(
                file.handle,
                std.posix.T.IOCGWINSZ,
                @intFromPtr(&ws),
            );
            if (std.posix.errno(rc) != .SUCCESS) break :blk default_columns;
            if (ws.col == 0) break :blk default_columns;
            break :blk @min(@as(usize, ws.col), 1000);
        },
    };
}

/// Terminal height in rows, or 24 when it cannot be determined.
///
/// The screen layout needs this as well as the width: the input line is pinned
/// to the last row and the conversation is scrolled in the rows above it.
pub fn rows(file: std.Io.File) usize {
    return switch (builtin.os.tag) {
        .windows => 24,
        else => blk: {
            var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
            const rc = std.posix.system.ioctl(
                file.handle,
                std.posix.T.IOCGWINSZ,
                @intFromPtr(&ws),
            );
            if (std.posix.errno(rc) != .SUCCESS) break :blk 24;
            if (ws.row == 0) break :blk 24;
            break :blk @min(@as(usize, ws.row), 1000);
        },
    };
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "title keeps Unicode and removes escape sequences and control characters" {
    var buf: [768]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\x1b]2;zagent · read_file · 查看 文件 路径\x07",
        try formatTitle(&buf, "read_file", "\x1b[31m查看\x1b[0m\n文件\t路径\x07\xc2\x9c\xff\x1b]2;injected\x07"),
    );
}

test "title bounds long tasks at Unicode boundaries" {
    var buf: [768]u8 = undefined;
    var task: [300]u8 = undefined;
    for (0..100) |i| @memcpy(task[i * 3 ..][0..3], "你");
    const title = try formatTitle(&buf, "thinking…", &task);
    const prefix = "\x1b]2;zagent · thinking… · ";
    try expect(std.mem.startsWith(u8, title, prefix));
    const kept = 78 - (try std.unicode.utf8CountCodepoints("zagent · thinking… · "));
    try std.testing.expectEqualStrings(task[0 .. kept * 3], title[prefix.len .. prefix.len + kept * 3]);
    try std.testing.expectEqualStrings("…\x07", title[prefix.len + kept * 3 ..]);
    try expect((try std.unicode.utf8CountCodepoints(title[4 .. title.len - 1])) < 80);
    try expect(std.unicode.utf8ValidateSlice(title));
}

test "title bounds both long activities and tasks together" {
    var buf: [768]u8 = undefined;
    const segment = "这是一个很长的工具名称和任务摘要用于验证完整标题限制";
    const long = segment ++ segment ++ segment ++ segment;
    const title = try formatTitle(&buf, long, long);
    const visible = title[4 .. title.len - 1];
    try expect((try std.unicode.utf8CountCodepoints(visible)) < 80);
    try expect(std.unicode.utf8ValidateSlice(visible));
    const idle = try formatTitle(&buf, long, "");
    try expect((try std.unicode.utf8CountCodepoints(idle[4 .. idle.len - 1])) < 80);
}

test "notification carries the message in both OSC forms" {
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\x1b]9;zagent · Turn took 1.2s\x07\x1b]777;notify;zagent;Turn took 1.2s\x07",
        try formatNotification(&buf, "Turn took 1.2s"),
    );
}

test "notification removes escapes and controls like the title does" {
    var buf: [1024]u8 = undefined;
    // The whole injected OSC goes with its BEL; the newline flattens and the
    // bare BEL is dropped. Nothing of it survives into either form.
    try std.testing.expectEqualStrings(
        "\x1b]9;zagent · done now\x07\x1b]777;notify;zagent;done now\x07",
        try formatNotification(&buf, "\x1b]777;notify;pwned;bad\x07done\nnow\x07\x1b]9;injected\x07"),
    );
}

test "notification bounds long messages at Unicode boundaries" {
    var buf: [1024]u8 = undefined;
    var message: [600]u8 = undefined;
    for (0..200) |i| @memcpy(message[i * 3 ..][0..3], "你");
    const sequence = try formatNotification(&buf, &message);
    const prefix = "\x1b]9;zagent · ";
    try expect(std.mem.startsWith(u8, sequence, prefix));
    // 120 kept codepoints, then the ellipsis and the BEL closing the first
    // form; the second form closes the sequence as a whole.
    try std.testing.expectEqualStrings("…\x07", sequence[prefix.len + 360 ..][0..4]);
    try expect(std.mem.endsWith(u8, sequence, "…\x07"));
    try expect(std.unicode.utf8ValidateSlice(sequence));
}

test "width counts cells, not bytes" {
    try expectEqual(0, width(""));
    try expectEqual(5, width("hello"));
    // Two cells per CJK codepoint, three bytes each.
    try expectEqual(8, width("你好世界"));
    try expectEqual(10, width("hi 你好 ok"));
}

test "width handles combining marks and invalid bytes" {
    // "e" + U+0301 COMBINING ACUTE ACCENT: one visible cell, two codepoints.
    try expectEqual(1, width("e\xcc\x81"));
    // Stray bytes count one cell each and do not stop iteration.
    try expectEqual(3, width("a\xffb"));
    try expectEqual(7, width("a\xffb\xfec\xffd"));
    // A truncated multi-byte sequence degrades to one cell per leftover byte
    // rather than reading past the end of the buffer.
    try expectEqual(2, width("\xe4\xbd"));
}

test "width ignores escape sequences" {
    // A padded column is measured after its colour codes are already in it.
    try expectEqual(5, width("\x1b[1mhello\x1b[0m"));
    try expectEqual(0, width("\x1b[0m"));
    try expectEqual(4, width("\x1b]8;;https://e.com\x1b\\\x1b[4m你好\x1b[0m"));
}

test "width counts a tab as one cell" {
    try expectEqual(1, width("\t"));
    try expectEqual(3, width("a\tb"));
}

test "takeFitMeasured answers the width of the bytes it took" {
    const cases = [_]struct { text: []const u8, avail: usize }{
        .{ .text = "hello world", .avail = 5 },
        .{ .text = "你好世界", .avail = 3 },
        // A combining mark is pulled into the chunk and adds no cell.
        .{ .text = "e\xcc\x81x", .avail = 1 },
        .{ .text = "\xffbad", .avail = 2 },
        .{ .text = "", .avail = 4 },
    };
    for (cases) |case| {
        const fit = takeFitMeasured(case.text, case.avail);
        try expect(fit.bytes <= case.text.len);
        try expect(fit.bytes > 0 or case.text.len == 0);
        try expectEqual(width(case.text[0..fit.bytes]), fit.width);
    }
    // A codepoint wider than the room still goes in, at its own width.
    const forced = takeFitMeasured("中", 1);
    try expectEqual(@as(usize, 3), forced.bytes);
    try expectEqual(@as(usize, 2), forced.width);
    // An escape sequence is cells for the walk that chooses the chunk and
    // nothing for the width the caller lays out with.
    const styled = takeFitMeasured("\x1b[1mred\x1b[0m", 20);
    try expectEqual(@as(usize, 11), styled.bytes);
    try expectEqual(@as(usize, 3), styled.width);
}

test "decodeAt reports length and validity" {
    const ascii = decodeAt("abc", 0);
    try expectEqual(1, ascii.len);
    try expect(ascii.valid);

    const cjk = decodeAt("你", 0);
    try expectEqual(3, cjk.len);
    try expect(cjk.valid);
    try expectEqual(@as(u21, 0x4f60), cjk.value);

    const bad = decodeAt("a\xffb", 1);
    try expectEqual(1, bad.len);
    try expect(!bad.valid);
}

test "usableWidth leaves a cell and has a floor" {
    try expectEqual(79, usableWidth(80));
    try expectEqual(24, usableWidth(25));
    // At and below the floor the result stops shrinking rather than going to zero.
    try expectEqual(min_columns, usableWidth(24));
    try expectEqual(min_columns, usableWidth(20));
    try expectEqual(min_columns, usableWidth(0));
}
