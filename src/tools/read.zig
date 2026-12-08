//! The `read` tool: one numbered page of a file, a repeat folded into a marker.

const std = @import("std");
const parse_common = @import("../model/parse_common.zig");
const args_mod = @import("args.zig");
const summary = @import("summary.zig");
const result_mod = @import("result.zig");
const tool = @import("tool.zig");

const ToolResult = result_mod.ToolResult;
const toolError = result_mod.toolError;
const optionalUnsigned = args_mod.optionalUnsigned;

/// One page of a file: where it starts, how many lines it may hold, and whether
/// each line carries the number it has in the file.
pub const ReadPage = struct {
    /// 1-based number of the first line to read.
    offset: usize = 1,
    /// Number of lines to read; null reads all remaining lines.
    limit: ?usize = null,
    /// Whether each line is prefixed with its 1-based number, as `42:`. A page
    /// read out of cached output is not numbered: it is the text a tool
    /// produced, which may carry numbers of its own already.
    numbered: bool = true,
};

pub fn parseReadPage(allocator: std.mem.Allocator, arguments: []const u8) !ReadPage {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, arguments, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidArguments;
    return readPageOf(parsed.value.object);
}

/// The page out of an arguments object that has already been parsed: the
/// offsets are questions about one document, and the document is read once.
fn readPageOf(fields: std.json.ObjectMap) !ReadPage {
    return .{
        .offset = (try optionalUnsigned(fields.get("offset"), 1)) orelse 1,
        .limit = try optionalUnsigned(fields.get("limit"), 1),
    };
}

/// How one attempt to read a line ended.
pub const LineEnd = enum {
    /// A whole line is in the buffer, without its terminator.
    line,
    /// The file ended before the buffer held anything.
    eof,
    /// The line is longer than the cap it was read against and was abandoned
    /// whole: the buffer holds its first `cap` bytes, and the rest of the line
    /// was consumed so it cannot come back as a line of its own.
    too_long,
};

/// Read the next line into `out`, holding at most `cap` bytes of it. A CRLF
/// terminator is normalised away, so a page is one line per row either way.
pub fn readLine(reader: *std.Io.Reader, allocator: std.mem.Allocator, out: *std.ArrayList(u8), cap: usize) !LineEnd {
    out.clearRetainingCapacity();
    while (true) {
        if (reader.bufferedLen() == 0) {
            reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => return if (out.items.len == 0) .eof else .line,
                else => return err,
            };
            continue;
        }
        // The run the reader already holds is taken in one piece: a page of a
        // long file arrives in buffer-sized chunks, and asking for one byte at
        // a time is what made reading a big file slow.
        const buffered = reader.buffered();
        const newline = std.mem.indexOfScalar(u8, buffered, '\n');
        const taken = if (newline) |at| buffered[0..at] else buffered;
        const room = cap -| out.items.len;
        if (taken.len > room) {
            try out.appendSlice(allocator, taken[0..room]);
            reader.toss(room);
            // The rest of the line is abandoned with its beginning. Handed
            // on, the tail would look like a line of its own, and a caller
            // that skips what it cannot hold would then skip a line it has
            // already seen half of. It runs to the terminator in buffer-sized
            // pieces, the way the line itself is read above.
            while (true) {
                if (reader.bufferedLen() == 0) {
                    reader.fillMore() catch |err| switch (err) {
                        error.EndOfStream => return .too_long,
                        else => return err,
                    };
                    continue;
                }
                const rest = reader.buffered();
                if (std.mem.indexOfScalar(u8, rest, '\n')) |at| {
                    reader.toss(at + 1);
                    return .too_long;
                }
                reader.toss(rest.len);
            }
        }
        try out.appendSlice(allocator, taken);
        reader.toss(taken.len);
        if (newline != null) {
            reader.toss(1);
            if (out.items.len > 0 and out.items[out.items.len - 1] == '\r') out.items.len -= 1;
            return .line;
        }
    }
}

/// Consume one line without holding any of it. False means the file ended
/// before a line was there.
pub fn skipLine(reader: *std.Io.Reader) !bool {
    var consumed = false;
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return consumed,
            else => return err,
        };
        consumed = true;
        if (byte == '\n') return true;
    }
}

/// Number a line as `42:`, so a model reading the page can copy a reference
/// that reads as one, rather than a bare figure in a column it has to count.
pub fn appendNumberedLine(body: *std.ArrayList(u8), allocator: std.mem.Allocator, number: usize, line_text: []const u8) !void {
    var digits_buf: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{number}) catch unreachable;
    try body.appendSlice(allocator, digits);
    try body.append(allocator, ':');
    try body.appendSlice(allocator, line_text);
    try body.append(allocator, '\n');
}

/// Append a line as the file holds it, with nothing in front of it.
pub fn appendPlainLine(body: *std.ArrayList(u8), allocator: std.mem.Allocator, line_text: []const u8) !void {
    try body.appendSlice(allocator, line_text);
    try body.append(allocator, '\n');
}

/// The read tool: one numbered page of one file.
pub const spec: tool.Tool = .{
    .name = "read",
    .description = "Read a file page, numbered by line. Follow the next offset for more; use limit to request fewer lines.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file"},"offset":{"type":"integer","minimum":1,"description":"1-based number of the first line to read; defaults to 1"},"limit":{"type":"integer","minimum":1,"description":"Number of lines to read; defaults to all remaining lines; large results are cached by CCR"}},"required":["path"]}
    ,
    .label = "read…",
    .summary = writeSummary,
    .run = run,
};

/// A page is named by the file and the lines it covers: the offsets are what
/// tells one read of a file from another in a conversation, and without them
/// two pages of the same file are the same line.
fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    return summary.writeFields(w, ctx.allocator, arguments, &.{ "path", "offset", "limit" });
}

fn run(ctx: tool.Context, arguments: []const u8) !ToolResult {
    // The call's JSON is read once: the path and the page are two questions
    // about one document, and the document is not re-read to answer them.
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, arguments, .{}) catch
        return ctx.refuse("Error: missing 'path' argument");
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return ctx.refuse("Error: missing 'path' argument"),
    };
    const path = switch (object.get("path") orelse return ctx.refuse("Error: missing 'path' argument")) {
        .string => |text| try ctx.allocator.dupe(u8, text),
        else => return ctx.refuse("Error: missing 'path' argument"),
    };
    defer ctx.allocator.free(path);
    const page = readPageOf(object) catch return ctx.refuse(
        "Error: read takes a path plus an optional 'offset' (1-based first line) and 'limit' (line count), both integers of at least 1",
    );
    const result = try readFilePage(ctx.io, ctx.allocator, path, page);
    // A failed read shows nothing that could already be in the conversation.
    if (result.is_error) return result;
    // Read is the one tool whose output a later call can repeat, so the second
    // copy is folded away here, where the page that was asked for and the
    // history it repeats are both at hand. The page comes from what this call
    // already parsed: the arguments are one document and are read once.
    // The fold takes the page's own buffer over rather than copying it, so a
    // read nothing repeats is handed on exactly as it was read.
    return .{
        .output = try deduplicateKeyed(ctx.allocator, history(ctx), .{ .path = path, .page = page }, result.output),
        .is_error = false,
    };
}

/// The conversation so far. A call made outside an agent loop has no history
/// to consult, and so nothing to point a repeated page at.
fn history(ctx: tool.Context) []const parse_common.Message {
    const agent = ctx.agent orelse return &.{};
    return agent.history.items;
}

/// The marker standing in for a read whose output is already in the history.
/// The reference it carries is only a pointer, which is why the original
/// result it names is never treated as a cache hit.
const duplicate_marker = "[Duplicate read omitted: same path, page and content SHA-256={s}. See earlier tool result {s} in this context.]";

/// Keep one full copy of identical read output in the live context. Do not
/// treat a marker as a cache hit: once the original result is gone, the model
/// must receive the contents again rather than a reference to a missing
/// message. The returned string is owned by the caller, just like a normal
/// tool result, and `content` stays the caller's — which is why the fold
/// below is handed a copy of its own to take over.
pub fn deduplicateReadResult(
    allocator: std.mem.Allocator,
    messages: []const parse_common.Message,
    arguments: []const u8,
    content: []const u8,
) ![]const u8 {
    // The call's arguments are read once, and the tree that reading made is
    // what the key below borrows from for as long as it is needed.
    const key = (try parseKey(allocator, arguments)) orelse return allocator.dupe(u8, content);
    defer key.deinit();
    return deduplicateKeyed(allocator, messages, key.key, try allocator.dupe(u8, content));
}

/// What makes two reads the same page: the file a call named, exactly as its
/// arguments spell it, and the lines it asked for. The outputs of a candidate
/// are already known to be the same bytes when this is what is compared, so a
/// repeat is settled by the page the two calls named rather than by hashing
/// those bytes a second and a third time.
pub const Key = struct {
    path: []const u8,
    page: ReadPage,
};

/// The same page, compared field by field: nothing about a call's JSON
/// spelling reaches this, and no bytes of the output are hashed to get here.
fn samePage(a: Key, b: Key) bool {
    if (!std.mem.eql(u8, a.path, b.path)) return false;
    return a.page.offset == b.page.offset and a.page.limit == b.page.limit;
}

/// The key a parsed call names, borrowed from the tree it was parsed into, or
/// null when it names no page this tool could have read.
fn keyIn(value: std.json.Value) ?Key {
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    const path = object.get("path") orelse return null;
    if (path != .string) return null;
    const page = readPageOf(object) catch return null;
    return .{ .path = path.string, .page = page };
}

/// A key still in JSON, with the tree it borrows from beside it.
const ParsedKey = struct {
    tree: std.json.Parsed(std.json.Value),
    key: Key,

    fn deinit(self: ParsedKey) void {
        self.tree.deinit();
    }
};

fn parseKey(allocator: std.mem.Allocator, arguments: []const u8) !?ParsedKey {
    const tree = std.json.parseFromSlice(std.json.Value, allocator, arguments, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Arguments that do not parse name no page: the tool's own parser is
        // where that is reported, not here.
        else => return null,
    };
    const key = keyIn(tree.value) orelse {
        tree.deinit();
        return null;
    };
    return .{ .tree = tree, .key = key };
}

/// Fold `content` into the marker of the earlier result it repeats, when it
/// repeats one: `key` is the page this call asked for. The buffer is taken
/// over whole: what comes back is either that same buffer or the smaller
/// marker standing in for it, and on the way out nothing is copied.
fn deduplicateKeyed(
    allocator: std.mem.Allocator,
    messages: []const parse_common.Message,
    key: Key,
    content: []const u8,
) ![]const u8 {
    errdefer allocator.free(content);
    for (messages, 0..) |message, index| {
        if (!std.mem.eql(u8, message.role, "tool")) continue;
        const id = message.tool_call_id orelse continue;
        const previous_content = (message.tool_result orelse continue).output;
        // A duplicate marker cannot stand in for a full result. A length
        // that differs settles it before any of the bytes are compared.
        if (previous_content.len != content.len) continue;
        if (!std.mem.eql(u8, previous_content, content)) continue;
        var previous_index = index;
        scan: while (previous_index > 0) {
            previous_index -= 1;
            const calls = messages[previous_index].tool_calls orelse continue;
            for (calls) |previous_call| {
                if (!std.mem.eql(u8, previous_call.id, id)) continue;
                // Only a read can repeat a read — and a call id is
                // answered once, so the call has been found now and the
                // history behind it holds nothing more to find.
                if (!std.mem.eql(u8, previous_call.name, spec.name)) break :scan;
                // The earlier call's page, out of its own arguments: the two
                // outputs are the same bytes already, so the page is what is
                // left to settle, and it is compared rather than hashed.
                const previous = (try parseKey(allocator, previous_call.arguments)) orelse break :scan;
                defer previous.deinit();
                if (samePage(previous.key, key)) {
                    var content_digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(content, &content_digest, .{});
                    const marker = try std.fmt.allocPrint(allocator, duplicate_marker, .{ std.fmt.bytesToHex(content_digest, .lower), id });
                    // The marker only stands in when it is the smaller of
                    // the two; a page it would not shrink is kept as it
                    // stands rather than copied onto itself.
                    if (marker.len < content.len) {
                        allocator.free(content);
                        return marker;
                    }
                    allocator.free(marker);
                    return content;
                }
                break :scan;
            }
        }
    }
    return content;
}

/// How much one page of a read may hold. A read with no limit is bounded
/// after all: a path that turns out to be a machine-written log or a bundle
/// minified to one line must not take the process down with it. The page
/// stops where the cap reached and names the next line, the same as a page
/// that ran out of its line limit.
const max_page_bytes: usize = 32 * 1024 * 1024;

/// How much of one line a read holds. The page budget bounds the whole page;
/// this bounds the single line that could fill it on its own. What a line
/// loses past it cannot be paged back either way: the offsets below name
/// lines, and none reaches into one.
const max_line_bytes: usize = 8 * 1024 * 1024;

/// Read a page of a file, each line carrying the number it has in the file
/// unless the page asks for the text alone.
///
/// The page starts at `offset` and holds up to `limit` lines, or all remaining
/// lines when no limit is supplied, bounded by `max_page_bytes` and
/// `max_line_bytes` above. It always ends on a line boundary, so the offset it reports
/// as the next one is a line the model has not seen a part of.
pub fn readFilePage(io: std.Io, allocator: std.mem.Allocator, path: []const u8, page: ReadPage) !ToolResult {
    return readFilePageCapped(io, allocator, path, page, max_page_bytes, max_line_bytes);
}

/// The read itself, against explicit caps. The tool reads against its own,
/// above; `ccr_retrieve` pages a cached entry against the output budget, and
/// tests bring small caps so their files stay small.
pub fn readFilePageCapped(io: std.Io, allocator: std.mem.Allocator, path: []const u8, page: ReadPage, page_bytes: usize, line_bytes: usize) !ToolResult {
    if (page.offset == 0 or (page.limit != null and page.limit.? == 0))
        return toolError(allocator, "Error: offset is a 1-based line number and limit a count of lines; both must be at least 1", .{});
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        return .{
            .output = try std.fmt.allocPrint(allocator, "Error opening '{s}': {s}", .{ path, @errorName(err) }),
            .is_error = true,
        };
    };
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    const reader = &file_reader.interface;

    // Lines before the page are skipped rather than read, so an offset deep
    // into a large file costs one pass and no memory.
    var line: usize = 1;
    while (line < page.offset) {
        const skipped = skipLine(reader) catch |err|
            return toolError(allocator, "Error reading '{s}': {s}", .{ path, @errorName(err) });
        if (!skipped) break;
        line += 1;
    }

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);

    var shown: usize = 0;
    // The line the next page starts at, when this one stopped short.
    var resumes_at: ?usize = null;
    // The line whose remainder the line cap swallowed, when one did.
    var cut_at: ?usize = null;
    while (page.limit == null or shown < page.limit.?) {
        // The page is as full as it may be; what follows is the next page's.
        if (body.items.len >= page_bytes) break;
        const ending = readLine(reader, allocator, &current, line_bytes) catch |err|
            return toolError(allocator, "Error reading '{s}': {s}", .{ path, @errorName(err) });
        if (ending == .eof) break;
        if (page.numbered) {
            try appendNumberedLine(&body, allocator, line, current.items);
        } else {
            try appendPlainLine(&body, allocator, current.items);
        }
        shown += 1;
        line += 1;
        if (ending == .too_long) {
            // The rest of the line was consumed with its beginning and is
            // gone. The page ends here: the loss is said on its own line
            // rather than buried between the lines that follow it.
            cut_at = line - 1;
            break;
        }
    }
    // A page that stopped with the file still going only continues if another
    // line is there; the file may have ended exactly on the limit or the cap.
    if (resumes_at == null and (cut_at != null or body.items.len >= page_bytes or (page.limit != null and shown == page.limit.?))) {
        if ((reader.peekByte() catch null) != null) resumes_at = line;
    }

    // The page is handed over as the file holds it. Reading is how the model
    // gets the exact text of what it means to quote, copy or patch, so nothing
    // is rewritten on the way out: a sanitiser here would drop escape
    // sequences and escape bytes that are not UTF-8, handing the model text
    // that is not in the file. The screen is guarded where it is written.
    if (cut_at) |cut_line| {
        // A line the cap cut is the one loss a page cannot cover: its
        // remainder is not a line any offset names. Said in so many words,
        // and the page after names the line that follows.
        //
        // The note is appended to the page's own buffer rather than printed
        // around a copy of it: the marker is small and the page may be a
        // whole budget of bytes, which no note about truncation justifies
        // copying.
        body.items.len = std.mem.trimEnd(u8, body.items, "\n").len;
        if (resumes_at) |next| {
            try body.print(allocator, "\n[Output truncated: line {d} is longer than {d} bytes and its remainder cannot be paged; continue with offset={d} (1-based line number).]", .{ cut_line, line_bytes, next });
        } else {
            try body.print(allocator, "\n[Output truncated: line {d} is longer than {d} bytes and its remainder cannot be paged.]", .{ cut_line, line_bytes });
        }
        return .{ .output = try body.toOwnedSlice(allocator), .is_error = false };
    }
    if (resumes_at) |next| {
        body.items.len = std.mem.trimEnd(u8, body.items, "\n").len;
        try body.print(allocator, "\n[Output truncated; continue with offset={d} (1-based line number).]", .{next});
        return .{ .output = try body.toOwnedSlice(allocator), .is_error = false };
    }
    // The page is handed over as it stands: the list's own buffer is the
    // output, not a copy of it.
    return .{ .output = try body.toOwnedSlice(allocator), .is_error = false };
}

test "a line is read from the chunks the reader holds" {
    const a = std.testing.allocator;
    // One buffer holding several lines: the reader hands them out as they
    // are, with a CRLF terminator, a line too long for the cap, and a last
    // line with no newline at all.
    var reader: std.Io.Reader = .fixed("one\r\ntwo\nthree");
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);

    try std.testing.expectEqual(LineEnd.line, try readLine(&reader, a, &line, 64));
    try std.testing.expectEqualStrings("one", line.items);
    try std.testing.expectEqual(LineEnd.line, try readLine(&reader, a, &line, 64));
    try std.testing.expectEqualStrings("two", line.items);
    try std.testing.expectEqual(LineEnd.line, try readLine(&reader, a, &line, 64));
    try std.testing.expectEqualStrings("three", line.items);
    try std.testing.expectEqual(LineEnd.eof, try readLine(&reader, a, &line, 64));
    try std.testing.expectEqual(@as(usize, 0), line.items.len);

    // A line past the cap fills it and is abandoned whole, as a line the
    // caller cannot hold is not shown in part: the next read is the next
    // line, not the tail of this one.
    var long: std.Io.Reader = .fixed("12345\n6\n");
    try std.testing.expectEqual(LineEnd.too_long, try readLine(&long, a, &line, 3));
    try std.testing.expectEqualStrings("123", line.items);
    try std.testing.expectEqual(LineEnd.line, try readLine(&long, a, &line, 3));
    try std.testing.expectEqualStrings("6", line.items);
}

test "a line at the cap is read whole and one past it is abandoned with its tail" {
    const a = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);

    // A line that fills the cap exactly is a line, not an abandoned one.
    var exact: std.Io.Reader = .fixed("abc\nd\n");
    try std.testing.expectEqual(LineEnd.line, try readLine(&exact, a, &line, 3));
    try std.testing.expectEqualStrings("abc", line.items);
    try std.testing.expectEqual(LineEnd.line, try readLine(&exact, a, &line, 3));
    try std.testing.expectEqualStrings("d", line.items);

    // Two over-long lines in a row are two abandoned lines, and the read
    // after them is the line that follows.
    var twin: std.Io.Reader = .fixed("12345\n67890\n1\n");
    try std.testing.expectEqual(LineEnd.too_long, try readLine(&twin, a, &line, 3));
    try std.testing.expectEqualStrings("123", line.items);
    try std.testing.expectEqual(LineEnd.too_long, try readLine(&twin, a, &line, 3));
    try std.testing.expectEqualStrings("678", line.items);
    try std.testing.expectEqual(LineEnd.line, try readLine(&twin, a, &line, 3));
    try std.testing.expectEqualStrings("1", line.items);
    try std.testing.expectEqual(LineEnd.eof, try readLine(&twin, a, &line, 3));

    // An over-long line with no terminator at all is abandoned at the end of
    // the file, and nothing of it is left for the next read.
    var tail: std.Io.Reader = .fixed("12345");
    try std.testing.expectEqual(LineEnd.too_long, try readLine(&tail, a, &line, 3));
    try std.testing.expectEqualStrings("123", line.items);
    try std.testing.expectEqual(LineEnd.eof, try readLine(&tail, a, &line, 3));
    try std.testing.expectEqual(@as(usize, 0), line.items.len);
}

test "read takes a 1-based offset and a line limit" {
    const a = std.testing.allocator;
    const defaults = try parseReadPage(a, "{}");
    try std.testing.expectEqual(@as(usize, 1), defaults.offset);
    try std.testing.expect(defaults.limit == null);
    for ([_][]const u8{
        "[]",                "{\"offset\":0}",   "{\"offset\":-1}",
        "{\"limit\":0}",     "{\"offset\":1.5}", "{\"limit\":\"2\"}",
        "{\"offset\":null}", "{\"limit\":null}",
    }) |json| try std.testing.expectError(error.InvalidArguments, parseReadPage(a, json));
    const page = try parseReadPage(a, "{\"offset\":100,\"limit\":50}");
    try std.testing.expectEqual(@as(usize, 100), page.offset);
    try std.testing.expectEqual(@as(?usize, 50), page.limit);
}

test "read streams a page from deep in a large file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(a);
    // More than 1 MiB before the target, without allocating skipped lines.
    try data.appendNTimes(a, 'x', 1024 * 1024 + 1);
    try data.appendSlice(a, "\none\r\ntwo\nlast");
    try tmp.dir.writeFile(io, .{ .sub_path = "large.txt", .data = data.items });
    const path = try tmp.dir.realPathFileAlloc(io, "large.txt", a);
    defer a.free(path);

    // A page is numbered by the line's place in the file, not by its place in
    // the page, and a CRLF terminator does not survive into the output.
    const page = try readFilePage(io, a, path, .{ .offset = 2, .limit = 2 });
    defer page.deinit(a);
    try std.testing.expect(!page.is_error);
    try std.testing.expectEqualStrings(
        "2:one\n3:two\n[Output truncated; continue with offset=4 (1-based line number).]",
        page.output,
    );
    try std.testing.expect(std.mem.indexOf(u8, page.output, "continue with offset=4") != null);

    const tail = try readFilePage(io, a, path, .{ .offset = 4 });
    defer tail.deinit(a);
    try std.testing.expectEqualStrings("4:last\n", tail.output);

    // A page past the last line has no lines to show: the page is empty, and
    // says nothing a file does not.
    const beyond = try readFilePage(io, a, path, .{ .offset = 5 });
    defer beyond.deinit(a);
    try std.testing.expectEqualStrings("", beyond.output);

    // Even a first line larger than the presentation budget is returned whole.
    const full = try readFilePage(io, a, path, .{});
    defer full.deinit(a);
    try std.testing.expect(!full.is_error);
    try std.testing.expect(std.mem.startsWith(u8, full.output, "1:xxx"));
    try std.testing.expect(std.mem.indexOf(u8, full.output, "4:last") != null);
    // The cache, not the file reader, owns the presentation budget: a read of
    // a large file is handed over whole and cached afterwards.
    try std.testing.expect(full.output.len > @import("ccr.zig").max_output_bytes);
}

test "read returns every line when no explicit limit is supplied" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(a);
    // More lines than one page holds, so the first page has to stop and say
    // where the next one starts.
    var index: usize = 0;
    const page_bytes = @import("ccr.zig").page_room_bytes;
    while (buffer.items.len <= page_bytes * 2) : (index += 1) try buffer.print(a, "line {d}\n", .{index});
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = buffer.items });
    const path = try tmp.dir.realPathFileAlloc(io, "lines.txt", a);
    defer a.free(path);

    const first = try readFilePage(io, a, path, .{});
    defer first.deinit(a);
    try std.testing.expect(std.mem.startsWith(u8, first.output, "1:line 0\n"));
    try std.testing.expectEqual(index, std.mem.count(u8, first.output, "\n"));
}

test "read preserves a line longer than a page without splitting a character" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(a);
    while (buffer.items.len <= @import("ccr.zig").page_room_bytes) try buffer.appendSlice(a, "你");
    try tmp.dir.writeFile(io, .{ .sub_path = "utf8", .data = buffer.items });
    const path = try tmp.dir.realPathFileAlloc(io, "utf8", a);
    defer a.free(path);

    const result = try readFilePage(io, a, path, .{});
    defer result.deinit(a);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.output));
    try std.testing.expectEqual(buffer.items.len + 3, result.output.len);
    try std.testing.expectEqualStrings(buffer.items, result.output[2 .. result.output.len - 1]);
}

test "read hands back the file's bytes as they are" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A cursor-move sequence and a byte that is not UTF-8 are the file's own
    // contents: a model reading it to copy it exactly must get them back
    // unchanged, not dropped or escaped.
    const raw = "\x1b[2Jred\xff\nsecond\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "raw.txt", .data = raw });
    const path = try tmp.dir.realPathFileAlloc(io, "raw.txt", a);
    defer a.free(path);

    const result = try readFilePage(io, a, path, .{});
    defer result.deinit(a);
    try std.testing.expectEqualStrings("1:\x1b[2Jred\xff\n2:second\n", result.output);
}

test "a page asked for without numbers is the file's own text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = "one\ntwo\nthree\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "lines.txt", a);
    defer a.free(path);

    // The cache pages a tool's own text: a number in front of it is a second
    // one when the text already carries numbers, and noise when it does not.
    // The offset still counts lines, and the page still names the next one.
    const page = try readFilePage(io, a, path, .{ .offset = 2, .limit = 1, .numbered = false });
    defer page.deinit(a);
    try std.testing.expectEqualStrings(
        "two\n[Output truncated; continue with offset=3 (1-based line number).]",
        page.output,
    );
}

test "read missing file" {
    const result = try readFilePage(std.testing.io, std.testing.allocator, "/nonexistent/path/file.txt", .{});
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.is_error);
}

test "read deduplication compares effective arguments and contents only in live history" {
    const a = std.testing.allocator;
    const long_content = "file contents: abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    var calls = [_]parse_common.ToolCallData{.{ .id = "original", .name = "read", .arguments = "{\"path\":\"a.zig\"}" }};
    const messages = [_]parse_common.Message{
        .{ .role = "assistant", .content = null, .reasoning_content = null, .tool_calls = &calls, .tool_call_id = null },
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "original", .tool_result = .{ .output = long_content, .is_error = false } },
    };
    const duplicate = try deduplicateReadResult(a, &messages, "{ \"offset\": 1, \"path\": \"a.zig\" }", long_content);
    defer a.free(duplicate);
    try std.testing.expect(std.mem.startsWith(u8, duplicate, "[Duplicate read omitted:"));
    try std.testing.expect(std.mem.indexOf(u8, duplicate, "original") != null);

    const Case = struct { args: []const u8 = "{\"path\":\"a.zig\"}", content: []const u8 = long_content };
    for ([_]Case{
        .{ .args = "{\"path\":\"b.zig\"}" },
        .{ .args = "{\"path\":\"a.zig\",\"offset\":2}" },
        .{ .args = "{\"path\":\"a.zig\",\"limit\":1}" },
        .{ .args = "{\"path\":\"a.zig\",\"offset\":1,\"limit\":5}" },
        .{ .content = "changed contents" },
        .{ .args = "{\"path\":\"a.zig\",\"offset\":0}" },
    }) |case| {
        const result = try deduplicateReadResult(a, &messages, case.args, case.content);
        defer a.free(result);
        try std.testing.expectEqualStrings(case.content, result);
    }

    // The original result is gone. A remaining marker is not a cache hit.
    const compacted = [_]parse_common.Message{
        messages[0],
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "original", .tool_result = .{ .output = duplicate, .is_error = false } },
    };
    // Only a read repeats a read: the same arguments under another tool's
    // name say nothing about this page having been in the context.
    var other = [_]parse_common.ToolCallData{.{ .id = "original", .name = "bash", .arguments = calls[0].arguments }};
    const renamed = [_]parse_common.Message{ .{ .role = "assistant", .content = null, .reasoning_content = null, .tool_calls = &other, .tool_call_id = null }, messages[1] };
    const other_tool = try deduplicateReadResult(a, &renamed, calls[0].arguments, long_content);
    defer a.free(other_tool);
    try std.testing.expectEqualStrings(long_content, other_tool);

    const reread = try deduplicateReadResult(a, &compacted, calls[0].arguments, long_content);
    defer a.free(reread);
    try std.testing.expectEqualStrings(long_content, reread);
    const empty = try deduplicateReadResult(a, &.{}, calls[0].arguments, long_content);
    defer a.free(empty);
    try std.testing.expectEqualStrings(long_content, empty);

    // Even identical reads must not grow the context (including equal sizes).
    const boundary = try std.fmt.allocPrint(a, duplicate_marker, .{ "0000000000000000000000000000000000000000000000000000000000000000", "original" });
    defer a.free(boundary);
    for ([_][]const u8{ "", "short", boundary }) |content| {
        const short_messages = [_]parse_common.Message{
            messages[0],
            .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "original", .tool_result = .{ .output = content, .is_error = false } },
        };
        const result = try deduplicateReadResult(a, &short_messages, calls[0].arguments, content);
        defer a.free(result);
        try std.testing.expectEqualStrings(content, result);
    }
}

test "a read over the page budget stops at it and names the next line" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = "one\ntwo\nthree\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "lines.txt", a);
    defer a.free(path);

    // A page of ten bytes holds two six-byte numbered lines and stops before
    // the third, which is what the page after it starts with.
    const first = try readFilePageCapped(io, a, path, .{}, 10, 64);
    defer first.deinit(a);
    try std.testing.expect(!first.is_error);
    try std.testing.expectEqualStrings(
        "1:one\n2:two\n[Output truncated; continue with offset=3 (1-based line number).]",
        first.output,
    );

    // The page that continues runs to the end of the file, and a page that
    // reached the end says nothing about truncation.
    const rest = try readFilePageCapped(io, a, path, .{ .offset = 3 }, 10, 64);
    defer rest.deinit(a);
    try std.testing.expectEqualStrings("3:three\n", rest.output);
}

test "a line over the line budget is cut and the loss is said" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "long.txt", .data = "123456\nnext\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "long.txt", a);
    defer a.free(path);

    // The line keeps its first four bytes; the rest is consumed with it, and
    // no offset names it, so the page says so and ends there.
    const first = try readFilePageCapped(io, a, path, .{}, 1000, 4);
    defer first.deinit(a);
    try std.testing.expect(!first.is_error);
    try std.testing.expectEqualStrings(
        "1:1234\n[Output truncated: line 1 is longer than 4 bytes and its remainder cannot be paged; continue with offset=2 (1-based line number).]",
        first.output,
    );

    const rest = try readFilePageCapped(io, a, path, .{ .offset = 2 }, 1000, 4);
    defer rest.deinit(a);
    try std.testing.expectEqualStrings("2:next\n", rest.output);

    // A cut line that is also the file's last has nothing to continue with.
    try tmp.dir.writeFile(io, .{ .sub_path = "only.txt", .data = "123456" });
    const only = try tmp.dir.realPathFileAlloc(io, "only.txt", a);
    defer a.free(only);
    const last = try readFilePageCapped(io, a, only, .{}, 1000, 4);
    defer last.deinit(a);
    try std.testing.expectEqualStrings(
        "1:1234\n[Output truncated: line 1 is longer than 4 bytes and its remainder cannot be paged.]",
        last.output,
    );
}
