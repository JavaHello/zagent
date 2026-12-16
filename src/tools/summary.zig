//! The rest of a call's line: its arguments, named rather than serialised.
//!
//! A call reaches a tool as JSON, and a line that shows that JSON as it arrived
//! is showing a serialisation to someone who wanted to read an intention:
//! `⚙ read {"path":"src/main.zig","offset":40,"limit":20}` is the same call as
//! `⚙ read src/main.zig · offset 40 · limit 20`, and only the second one is read
//! without decoding braces and quotes by eye. A block of content in the
//! arguments — `write` carries a whole file — makes the difference sharper
//! still: the first form is the file, escaped, on the terminal.
//!
//! So a tool names the arguments worth showing in its own spec (`Tool.summary`),
//! through `writeFields` below. A tool whose arguments this program does not
//! know — an MCP server's — gets `writeObject`, which names all of them and cuts
//! each one short. Neither writes a control byte: this is model output, and it
//! is sanitised as it is written.
const std = @import("std");
const sanitize = @import("../util/terminal/sanitize.zig");
const term = @import("../ui/term.zig");
const truncateUtf8 = @import("../util/text.zig").truncateUtf8;

/// What one argument value may take of the line before it is cut. A shell
/// command is worth reading to its end; an MCP argument holding a file is not.
const value_bytes: usize = 200;

/// Between one argument and the next.
const separator = " · ";

/// Write the arguments `fields` names, in that order, as one line:
/// `src/main.zig · offset 40 · limit 20`.
///
/// The first one is written bare, because it is what the call is about; the ones
/// after it carry their names, so that no two values are read as one. An
/// argument the call did not send, an empty string and a flag that is off are
/// left out: the line says what the call asked for, and a default is not
/// something it asked for — unless the tool declares one for that argument, as
/// `bash` does for `cwd` through `writeFieldsWithDefaults`.
///
/// Answers whether anything was written. A tool whose arguments it cannot read
/// says so, and its call keeps the raw text: that is the one case where the JSON
/// is all there is to show.
pub fn writeFields(
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    arguments: []const u8,
    fields: []const []const u8,
) !bool {
    return writeFieldsWithDefaults(w, allocator, arguments, fields, &.{});
}

/// What a tool does when a call says nothing about one of its arguments: the
/// value `writeFieldsWithDefaults` writes in its place.
///
/// A default the call did not choose can still be part of what the call is.
/// `bash` is the tool that has one: every command runs somewhere, and a call
/// that names no directory runs in the working directory. Its line says `.`
/// there, because "somewhere this program decided" is not what a reader of the
/// line should have to guess.
pub const Default = struct {
    /// The argument the value stands in for, as the tool's spec spells it.
    field: []const u8,
    /// What to write when the call leaves the argument out or sends it empty.
    value: []const u8,
};

/// `writeFields`, with the values a tool declared for the arguments a call says
/// nothing about. Every field is written where the tool listed it, so a
/// defaulted one sits between its neighbours exactly as a sent one would.
pub fn writeFieldsWithDefaults(
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    arguments: []const u8,
    fields: []const []const u8,
    defaults: []const Default,
) !bool {
    const parsed = parseObject(allocator, arguments) orelse return false;
    defer parsed.deinit();
    var line: Line = .{ .w = w, .allocator = allocator };
    for (fields) |field| {
        if (parsed.value.object.get(field)) |value| {
            if (!saysNothing(value)) {
                try line.field(field, value);
                continue;
            }
        }
        for (defaults) |default| {
            if (!std.mem.eql(u8, default.field, field)) continue;
            try line.field(field, .{ .string = default.value });
            break;
        }
    }
    return line.written;
}

/// The same for a call whose arguments no spec here describes: every field it
/// carries, in the order it sent them.
pub fn writeObject(w: *std.Io.Writer, allocator: std.mem.Allocator, arguments: []const u8) !bool {
    const parsed = parseObject(allocator, arguments) orelse return false;
    defer parsed.deinit();
    var line: Line = .{ .w = w, .allocator = allocator };
    var fields = parsed.value.object.iterator();
    while (fields.next()) |entry| try line.field(entry.key_ptr.*, entry.value_ptr.*);
    return line.written;
}

/// Write one argument value on the call's line: sanitised onto one line, and cut
/// where it stops being worth reading.
pub fn writeText(w: *std.Io.Writer, raw: []const u8) !void {
    const cut = truncateUtf8(raw, value_bytes);
    try sanitize.writeOnOneLine(w, cut);
    if (cut.len < raw.len) try w.writeAll("…");
}

/// Write `text` cut to `avail` columns, ending in `…` when something was lost,
/// so that a call stays one line whatever it was asked to do.
///
/// `text` carries no escape sequences — it is a summary, which is sanitised as it
/// is built — so it can be measured and cut by column.
pub fn writeFitted(w: *std.Io.Writer, text: []const u8, avail: usize) !void {
    if (term.width(text) <= avail) return w.writeAll(text);
    if (avail == 0) return;
    try w.writeAll(term.clip(text, avail - 1));
    return w.writeAll("…");
}

/// The arguments as the object they should be, or null when they are not one.
fn parseObject(allocator: std.mem.Allocator, arguments: []const u8) ?std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments, .{}) catch return null;
    if (parsed.value != .object) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

/// Whether this value is the call saying nothing about its argument: absent is
/// handled by the caller, and here are the three ways a value says nothing.
fn saysNothing(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .string => |text| text.len == 0,
        // A flag that is off is the default, and says nothing.
        .bool => |on| !on,
        else => false,
    };
}

/// One line being built: where it goes, and whether anything yet has.
const Line = struct {
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    written: bool = false,

    fn field(self: *Line, name: []const u8, value: std.json.Value) !void {
        if (saysNothing(value)) return;
        // A flag carries its name as the whole of what it says: `hidden`, not
        // `hidden true`.
        const flag = value == .bool;
        if (self.written) try self.w.writeAll(separator);
        if (flag) {
            try sanitize.writeOnOneLine(self.w, name);
        } else {
            if (self.written) {
                try sanitize.writeOnOneLine(self.w, name);
                try self.w.writeByte(' ');
            }
            try self.writeValue(value);
        }
        self.written = true;
    }

    fn writeValue(self: *Line, value: std.json.Value) !void {
        switch (value) {
            .string => |text| try writeText(self.w, text),
            .integer => |number| try self.w.print("{d}", .{number}),
            .float => |number| try self.w.print("{d}", .{number}),
            .number_string => |text| try writeText(self.w, text),
            // A nested value has no line of its own to be read on; it is shown
            // as the JSON it is, cut short like any other long argument.
            else => {
                var encoded: std.Io.Writer.Allocating = .init(self.allocator);
                defer encoded.deinit();
                try std.json.Stringify.value(value, .{}, &encoded.writer);
                try writeText(self.w, encoded.written());
            },
        }
    }
};

test "a declared default is written where the call says nothing, in its place in the line" {
    const a = std.testing.allocator;
    const defaults: []const Default = &.{.{ .field = "cwd", .value = "." }};
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    try std.testing.expect(try writeFieldsWithDefaults(&out.writer, a, "{\"command\":\"pwd\",\"timeout_seconds\":30}", &.{ "command", "cwd", "timeout_seconds" }, defaults));
    try std.testing.expectEqualStrings("pwd · cwd . · timeout_seconds 30", out.written());

    // A value the call did send stands: the default is only for silence.
    out.clearRetainingCapacity();
    try std.testing.expect(try writeFieldsWithDefaults(&out.writer, a, "{\"command\":\"pwd\",\"cwd\":\"src\"}", &.{ "command", "cwd" }, defaults));
    try std.testing.expectEqualStrings("pwd · cwd src", out.written());

    // An argument with no default declared stays out, as `writeFields` leaves it.
    out.clearRetainingCapacity();
    try std.testing.expect(try writeFieldsWithDefaults(&out.writer, a, "{\"command\":\"pwd\"}", &.{ "command", "cwd", "limit" }, defaults));
    try std.testing.expectEqualStrings("pwd · cwd .", out.written());
}

test "the fields a tool names are written as one line, the first one bare" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expect(try writeFields(&out.writer, a, "{\"path\":\"src/main.zig\",\"offset\":40,\"limit\":20}", &.{ "path", "offset", "limit" }));
    try std.testing.expectEqualStrings("src/main.zig · offset 40 · limit 20", out.written());
}

test "absent, empty and false arguments are left out of the line" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expect(try writeFields(&out.writer, a, "{\"pattern\":\"fn run\",\"path\":\"\",\"ignore_case\":false,\"hidden\":true}", &.{ "pattern", "path", "ignore_case", "hidden" }));
    // A flag that is on says its name and nothing else.
    try std.testing.expectEqualStrings("fn run · hidden", out.written());
}

test "a command is flattened onto the line and kept whole" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expect(try writeFields(&out.writer, a, "{\"command\":\"cd src\\nmake -j8\"}", &.{"command"}));
    try std.testing.expectEqualStrings("cd src make -j8", out.written());
}

test "arguments that are not an object are not a line" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expect(!try writeFields(&out.writer, a, "not json", &.{"path"}));
    try std.testing.expect(!try writeFields(&out.writer, a, "{}", &.{"path"}));
    try std.testing.expect(!try writeFields(&out.writer, a, "[1,2]", &.{"path"}));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "a tool this program does not know still names every argument it was sent" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expect(try writeObject(&out.writer, a, "{\"path\":\"/tmp\",\"depth\":2,\"nested\":{\"a\":1}}"));
    try std.testing.expectEqualStrings("/tmp · depth 2 · nested {\"a\":1}", out.written());
}

test "a long argument is cut, a wide one too" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const long: [value_bytes + 10]u8 = @splat('x');
    try writeText(&out.writer, &long);
    try std.testing.expectEqual(value_bytes + "…".len, out.written().len);

    out.clearRetainingCapacity();
    try writeFitted(&out.writer, "make -j8 test", 8);
    try std.testing.expectEqualStrings("make -j…", out.written());
}

test "a line that fits is written as it is, and never splits a character" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeFitted(&out.writer, "make test", 40);
    try std.testing.expectEqualStrings("make test", out.written());

    out.clearRetainingCapacity();
    // Two columns per character: the cut lands between the two of them.
    try writeFitted(&out.writer, "搜索工具调用", 6);
    try std.testing.expectEqualStrings("搜索…", out.written());

    out.clearRetainingCapacity();
    try writeFitted(&out.writer, "👩🏽‍💻abc", 2);
    try std.testing.expectEqualStrings("…", out.written());
    out.clearRetainingCapacity();
    try writeFitted(&out.writer, "👩🏽‍💻abc", 3);
    try std.testing.expectEqualStrings("👩🏽‍💻…", out.written());
}
