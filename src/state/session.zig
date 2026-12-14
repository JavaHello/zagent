//! Durable conversations. API configuration and credentials are excluded.
const std = @import("std");
const atomic_file = @import("../util/atomic_file.zig");
const parse_common = @import("../model/parse_common.zig");
const plan_mod = @import("plan.zig");
const signals = @import("../util/signals.zig");
const Message = parse_common.Message;

/// A child ID is local to its parent. Paths are outputs, not identifiers.
pub const Identity = struct {
    session_id: []const u8,
    parent_id: ?[]const u8 = null,

    pub fn path(self: Identity, a: std.mem.Allocator, dir: []const u8, suffix: []const u8) ![]u8 {
        if (self.parent_id) |parent| return std.fmt.allocPrint(a, "{s}/{s}-{s}{s}", .{ dir, parent, self.session_id, suffix });
        return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ dir, self.session_id, suffix });
    }
};

pub const Child = struct {
    parent: []const u8,
    id: []const u8,
    title: []const u8,
    status: enum { running, interrupted, completed, failed } = .running,
};
/// Only the current snapshot schema is accepted.
const schema_version: u32 = 4;

/// What a session holds: its messages and the plan of the work in progress.
pub const Loaded = struct {
    messages: std.ArrayList(Message),
    plan: plan_mod.Plan,
    child: ?Child = null,

    pub fn deinit(self: *Loaded, allocator: std.mem.Allocator) void {
        for (self.messages.items) |message| message.deinit(allocator);
        self.messages.deinit(allocator);
        self.plan.deinit();
        if (self.child) |child| {
            allocator.free(child.parent);
            allocator.free(child.id);
            allocator.free(child.title);
        }
        self.* = undefined;
    }
};

pub fn newId(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    std.Io.random(io, &bytes);
    return std.fmt.allocPrint(allocator, "{s}", .{std.fmt.bytesToHex(bytes, .lower)});
}

pub fn childExists(io: std.Io, allocator: std.mem.Allocator, dir: []const u8, identity: Identity) !bool {
    const path = try identity.path(allocator, dir, ".json");
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn validateId(id: []const u8) !void {
    if (id.len != 32) return error.InvalidSessionId;
    for (id) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidSessionId;
    }
}

test "child pending tools become unknown outcomes and running becomes interrupted" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "child.json" });
    defer a.free(path);
    var plan = plan_mod.Plan.init(a);
    defer plan.deinit();
    var calls = [_]parse_common.ToolCallData{.{ .id = "unknown", .name = "bash", .arguments = "{}" }};
    var messages = [_]Message{.{ .role = "assistant", .content = null, .reasoning_content = "thinking", .tool_calls = &calls, .tool_call_id = null }};
    try saveChild(io, a, path, &messages, &plan, .{ .parent = "parent", .id = "s7", .title = "child title" });
    var loaded = try load(io, a, path);
    defer loaded.deinit(a);
    try std.testing.expectEqualStrings("parent", loaded.child.?.parent);
    try std.testing.expectEqualStrings("s7", loaded.child.?.id);
    try std.testing.expectEqualStrings("child title", loaded.child.?.title);
    try std.testing.expect(loaded.child.?.status == .interrupted);
    try std.testing.expectEqual(@as(usize, 2), loaded.messages.items.len);
    try std.testing.expectEqualStrings("unknown", loaded.messages.items[1].tool_call_id.?);
    try std.testing.expect(loaded.messages.items[1].tool_result.?.is_error);
    try std.testing.expect(std.mem.indexOf(u8, loaded.messages.items[1].tool_result.?.output, "NOT replayed") != null);
    try saveChild(io, a, path, loaded.messages.items, &plan, .{ .parent = "parent", .id = "s7", .title = "child title", .status = .completed });
    var again = try load(io, a, path);
    defer again.deinit(a);
    try std.testing.expect(again.child.?.status == .completed);
    try std.testing.expectEqual(@as(usize, 2), again.messages.items.len);
}

test "compression file round-trips the system prompt and messages" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "compress.json" });
    defer a.free(path);

    const system = "system prompt, never compressed";
    var calls = [_]parse_common.ToolCallData{.{ .id = "c1", .name = "read", .arguments = "{}" }};
    var messages = [_]Message{
        .{ .role = "user", .content = "question", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
        .{ .role = "assistant", .content = null, .reasoning_content = "think", .tool_calls = &calls, .tool_call_id = null },
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "c1", .tool_result = .{ .output = "answer", .is_error = false } },
    };
    try writeCompressionFile(io, a, path, system, &messages);

    // One field per line, so the compression agent can page through it: a
    // minified conversation would be one line no offset can reach into.
    const raw = try tmp.dir.readFileAlloc(io, "compress.json", a, .limited(64 * 1024));
    defer a.free(raw);
    try std.testing.expect(std.mem.count(u8, raw, "\n") > messages.len);

    var loaded = try readCompressionFile(io, a, path);
    defer loaded.deinit(a);
    try std.testing.expectEqualStrings(system, loaded.system);
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);
    try std.testing.expectEqualStrings("question", loaded.messages.items[0].content.?);
    try std.testing.expectEqualStrings("c1", loaded.messages.items[2].tool_call_id.?);
    try std.testing.expectEqualStrings("answer", loaded.messages.items[2].tool_result.?.output);
}

test "compression file rejects an unmatched tool call" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "compress.json", .data = "{\"system\":\"s\",\"messages\":[{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":null,\"tool_calls\":[{\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"}],\"tool_call_id\":null,\"response_items\":null,\"tool_result\":null}]}" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "compress.json" });
    defer a.free(path);
    try std.testing.expectError(error.InvalidSessionToolSequence, readCompressionFile(io, a, path));
}

test "compression file rejects a summary edit the recording ignores" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `content` was summarized but the recording kept the original text: the
    // request builders replay the recording, so such an edit would change
    // nothing the model reads and is refused.
    try tmp.dir.writeFile(io, .{ .sub_path = "compress.json", .data = "{\"system\":\"s\",\"messages\":[{\"role\":\"assistant\",\"content\":\"a short summary\",\"reasoning_content\":null,\"tool_calls\":null,\"tool_call_id\":null,\"response_items\":\"[{\\\"type\\\":\\\"text\\\",\\\"text\\\":\\\"the original long words\\\"}]\",\"tool_result\":null}]}" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "compress.json" });
    defer a.free(path);
    try std.testing.expectError(error.InvalidSessionResponseItems, readCompressionFile(io, a, path));
}

test "compression file rejects calls the recording no longer matches" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The summary names two calls, the recording kept one: the pairing above
    // is intact, but a replay would ask for one result where the conversation
    // holds two.
    try tmp.dir.writeFile(io, .{ .sub_path = "compress.json", .data = "{\"system\":\"s\",\"messages\":[{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":null,\"tool_calls\":[{\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"},{\"id\":\"c2\",\"name\":\"read\",\"arguments\":\"{}\"}],\"tool_call_id\":null,\"response_items\":\"[{\\\"type\\\":\\\"function_call\\\",\\\"call_id\\\":\\\"c1\\\",\\\"name\\\":\\\"read\\\",\\\"arguments\\\":\\\"{}\\\"}]\",\"tool_result\":null},{\"role\":\"tool\",\"content\":null,\"reasoning_content\":null,\"tool_calls\":null,\"tool_call_id\":\"c1\",\"response_items\":null,\"tool_result\":{\"output\":\"a\",\"is_error\":false,\"exit_code\":null,\"timed_out\":false,\"termination\":null,\"ccr_id\":null}},{\"role\":\"tool\",\"content\":null,\"reasoning_content\":null,\"tool_calls\":null,\"tool_call_id\":\"c2\",\"response_items\":null,\"tool_result\":{\"output\":\"b\",\"is_error\":false,\"exit_code\":null,\"timed_out\":false,\"termination\":null,\"ccr_id\":null}}]}" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "compress.json" });
    defer a.free(path);
    try std.testing.expectError(error.InvalidSessionResponseItems, readCompressionFile(io, a, path));
}

test "compression file accepts a recording that still matches its summary" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Words unchanged, spacing not: a text block that says nothing is dropped
    // from recordings while its spaces stay in `content`, so only the words
    // are compared.
    try tmp.dir.writeFile(io, .{ .sub_path = "compress.json", .data = "{\"system\":\"s\",\"messages\":[{\"role\":\"assistant\",\"content\":\"hello world\",\"reasoning_content\":null,\"tool_calls\":[{\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"}],\"tool_call_id\":null,\"response_items\":\"[{\\\"type\\\":\\\"message\\\",\\\"role\\\":\\\"assistant\\\",\\\"content\\\":[{\\\"type\\\":\\\"output_text\\\",\\\"text\\\":\\\"hello   world\\\"}]},{\\\"type\\\":\\\"function_call\\\",\\\"call_id\\\":\\\"c1\\\",\\\"name\\\":\\\"read\\\",\\\"arguments\\\":\\\"{}\\\"}]\",\"tool_result\":null},{\"role\":\"tool\",\"content\":null,\"reasoning_content\":null,\"tool_calls\":null,\"tool_call_id\":\"c1\",\"response_items\":null,\"tool_result\":{\"output\":\"a\",\"is_error\":false,\"exit_code\":null,\"timed_out\":false,\"termination\":null,\"ccr_id\":null}}]}" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "compress.json" });
    defer a.free(path);
    var loaded = try readCompressionFile(io, a, path);
    defer loaded.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), loaded.messages.items.len);
    try std.testing.expect(loaded.messages.items[0].response_items != null);
}

test "session IDs are unique and cannot escape the session directory" {
    const a = std.testing.allocator;
    const first = try newId(std.testing.io, a);
    defer a.free(first);
    const second = try newId(std.testing.io, a);
    defer a.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try validateId(first);
    try std.testing.expectError(error.InvalidSessionId, validateId("../session"));
    try std.testing.expectError(error.InvalidSessionId, validateId("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"));
}

pub fn save(io: std.Io, allocator: std.mem.Allocator, path: []const u8, messages: []Message, plan: *const plan_mod.Plan) !void {
    return saveChild(io, allocator, path, messages, plan, null);
}

pub fn saveChild(io: std.Io, allocator: std.mem.Allocator, path: []const u8, messages: []Message, plan: *const plan_mod.Plan, child: ?Child) !void {
    return saveSnapshot(io, allocator, path, messages, plan, child, null);
}

pub fn saveSnapshot(io: std.Io, allocator: std.mem.Allocator, path: []const u8, messages: []Message, plan: *const plan_mod.Plan, child: ?Child, identity: ?Identity) !void {
    const cwd = std.Io.Dir.cwd();
    const workspace = try cwd.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(workspace);
    const steps = try plan.stored(allocator);
    defer allocator.free(steps);
    // The images are left out: a checkpoint is written whole at every request
    // boundary and every `checkpoint_window_ms`, and a conversation that has
    // been shown a few photos would rewrite their megabytes of base64 every
    // time. A resume restores the conversation's words — `content` keeps the
    // placeholders that name the media — and not the pixels behind them.
    const stripped = try withoutImages(allocator, messages);
    defer allocator.free(stripped);
    // A temporary name of this save's own: a checkpoint that overlaps another
    // save of the same session must not share the file it writes before the
    // rename, or the two truncate each other in it.
    const temporary = try atomic_file.temporaryPath(allocator, io, path);
    defer allocator.free(temporary);
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    errdefer cwd.deleteFile(io, temporary) catch {};
    // Written straight to the file: a checkpoint is as large as the whole
    // conversation, and holding a serialized copy of it as well would double
    // that peak on every save.
    var buf: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    try std.json.Stringify.value(.{
        .version = schema_version,
        .session_id = if (identity) |key| key.session_id else null,
        .parent_id = if (identity) |key| key.parent_id else null,
        .workspace = workspace,
        .messages = stripped,
        .plan = steps,
        .child = child,
    }, .{}, &file_writer.interface);
    try file_writer.interface.flush();
    // The bytes have to be on the disk before the name points at them: a
    // rename that lands while the data is still in the cache leaves a new
    // session file whose contents a power loss never wrote.
    try file.sync(io);
    try cwd.rename(temporary, cwd, path, io);
}

/// The messages as the files here hold them: `images` is null in every one.
/// Both saves leave the attachments' bytes out — the checkpoint for what it
/// would cost to rewrite them, the compression file for what its reader can
/// page through — and this is the whole of how.
fn withoutImages(allocator: std.mem.Allocator, messages: []const Message) ![]Message {
    const stripped = try allocator.alloc(Message, messages.len);
    for (messages, stripped) |message, *copy| {
        copy.* = message;
        copy.images = null;
    }
    return stripped;
}

/// A context-compression file: the standing system prompt, kept apart so the
/// compressor never has to touch it, and the settled conversation it may
/// compress. The same message schema as a session snapshot, without the plan
/// or child record a resume would need.
pub const CompressionFile = struct {
    system: []u8,
    messages: std.ArrayList(Message),

    pub fn deinit(self: *CompressionFile, allocator: std.mem.Allocator) void {
        allocator.free(self.system);
        for (self.messages.items) |message| message.deinit(allocator);
        self.messages.deinit(allocator);
        self.* = undefined;
    }
};

/// Write `system` and `messages` as one compression file, atomically. The
/// system prompt is written exactly as it is: the compressor is told to leave
/// it alone, and the reader confirms it did.
///
/// The file is written indented, not minified: the compression agent reads it
/// with the `read` and `ccr_retrieve` tools, which page by lines, and a
/// minified conversation is one unpageable line no offset can reach into.
/// Indentation costs nothing on the way back — the reader parses either.
pub fn writeCompressionFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8, system: []const u8, messages: []const Message) !void {
    const cwd = std.Io.Dir.cwd();
    const temporary = try atomic_file.temporaryPath(allocator, io, path);
    defer allocator.free(temporary);
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    errdefer cwd.deleteFile(io, temporary) catch {};
    var buf: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    // The images are left out: the compressor reads this file page by page,
    // and a base64 payload is one unpageable line of megabytes. What survives
    // the compression is the summary text, placeholders included, so the
    // bytes would not travel back either way.
    const stripped = try withoutImages(allocator, messages);
    defer allocator.free(stripped);
    try std.json.Stringify.value(.{ .system = system, .messages = stripped }, .{ .whitespace = .indent_2 }, &file_writer.interface);
    try file_writer.interface.flush();
    try file.sync(io);
    try cwd.rename(temporary, cwd, path, io);
}

/// Read a compression file back into owned strings, validating that every
/// message still shapes a conversation the agent can replay.
pub fn readCompressionFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !CompressionFile {
    const cwd = std.Io.Dir.cwd();
    var file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &buf);
    var source = std.json.Reader.init(allocator, &file_reader.interface);
    defer source.deinit();
    return readCompressionSource(io, allocator, &source);
}

fn readCompressionSource(io: std.Io, allocator: std.mem.Allocator, source: *std.json.Reader) !CompressionFile {
    _ = io;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const scan = arena_state.allocator();

    var system: ?[]u8 = null;
    var messages: std.ArrayList(Message) = .empty;
    errdefer {
        if (system) |text| allocator.free(text);
        for (messages.items) |message| message.deinit(allocator);
        messages.deinit(allocator);
    }
    var system_seen = false;
    var messages_seen = false;

    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "system")) {
            if (system_seen) return error.DuplicateField;
            system_seen = true;
            system = try readOwnedString(source, allocator);
        } else if (std.mem.eql(u8, key, "messages")) {
            if (messages_seen) return error.DuplicateField;
            messages_seen = true;
            try readStoredMessages(source, allocator, scan, &messages);
        } else return error.UnknownField;
    }
    const owned_system = system orelse return error.MissingField;
    if (!messages_seen) return error.MissingField;
    try validateCompressionMessages(allocator, &messages);
    return .{ .system = owned_system, .messages = messages };
}

/// A required string, owned by `allocator`, as `readOptionalOwnedString` reads
/// an optional one.
fn readOwnedString(source: *std.json.Reader, allocator: std.mem.Allocator) ![]u8 {
    if (try source.peekNextTokenType() != .string) return error.InvalidSessionSnapshot;
    const token = try source.nextAllocMax(allocator, .alloc_always, std.math.maxInt(usize));
    return switch (token) {
        .allocated_string => |text| text,
        else => error.InvalidSessionSnapshot,
    };
}

/// Canonical roles and reject a conversation whose tool calls and results no
/// longer pair up. A compression file is not a child snapshot, so an
/// unmatched call at the end is corruption rather than an interrupted run.
/// Each message's recorded items are checked against its summary fields too:
/// see `validateResponseItems`.
pub fn validateCompressionMessages(allocator: std.mem.Allocator, messages: *std.ArrayList(Message)) !void {
    var pending: ?[]parse_common.ToolCallData = null;
    var next_tool: usize = 0;
    for (messages.items) |*message| {
        message.role = if (std.mem.eql(u8, message.role, "user")) "user" else if (std.mem.eql(u8, message.role, "assistant")) "assistant" else if (std.mem.eql(u8, message.role, "tool")) "tool" else return error.InvalidSessionRole;
        try validateResponseItems(allocator, message);
        if (std.mem.eql(u8, message.role, "tool")) {
            if (message.content != null or message.tool_result == null) return error.InvalidSessionToolResult;
        } else if (message.tool_result != null) return error.InvalidSessionToolResult;
        if (pending) |calls| {
            if (!std.mem.eql(u8, message.role, "tool") or message.tool_call_id == null or !std.mem.eql(u8, calls[next_tool].id, message.tool_call_id.?)) return error.InvalidSessionToolSequence;
            next_tool += 1;
            if (next_tool == calls.len) pending = null;
        } else if (std.mem.eql(u8, message.role, "tool")) return error.InvalidSessionToolSequence;
        if (message.tool_calls) |calls| {
            if (!std.mem.eql(u8, message.role, "assistant") or calls.len == 0) return error.InvalidSessionToolSequence;
            pending = calls;
            next_tool = 0;
        }
    }
    if (pending != null) return error.InvalidSessionToolSequence;
}

/// A message's recorded items replay in place of its summary fields: the
/// request builders prefer `response_items` over `content` and `tool_calls`
/// when both are there. A compression that replaces `content` while leaving
/// the recording alone would therefore change nothing the model reads — it is
/// rejected here rather than accepted as a compression that silently did
/// nothing. When the recording stays, its text and calls must still be the
/// summary's; when the summary is edited, the recording must go with it.
///
/// Items this client cannot read — another protocol's shape, or JSON that is
/// not a recording at all — are left to the request builders, which drop them
/// and fall back to the summary. A message with nothing recognizable in its
/// items is likewise not this check's business.
fn validateResponseItems(allocator: std.mem.Allocator, message: *const Message) !void {
    const recorded = message.response_items orelse return;
    if (!std.mem.eql(u8, message.role, "assistant")) return;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, recorded, .{}) catch return;
    if (parsed != .array) return;

    // What the recording would replay: the text of its message blocks in
    // order, and the ids and names of its calls in order. Both spellings are
    // read — Messages blocks (`text`, `tool_use`) and Responses items
    // (`message`, `function_call`) — because either can be what a session
    // carries.
    var text: std.ArrayList(u8) = .empty;
    var calls: std.ArrayList(struct { id: []const u8, name: []const u8 }) = .empty;
    var recognized: usize = 0;
    for (parsed.array.items) |item| {
        if (item != .object) return;
        const kind = parse_common.stringValue(item.object.get("type")) orelse return;
        if (std.mem.eql(u8, kind, "text")) {
            const value = parse_common.stringValue(item.object.get("text")) orelse return;
            try text.appendSlice(arena, value);
            recognized += 1;
        } else if (std.mem.eql(u8, kind, "tool_use")) {
            const id = parse_common.stringValue(item.object.get("id")) orelse return;
            const name = parse_common.stringValue(item.object.get("name")) orelse return;
            try calls.append(arena, .{ .id = id, .name = name });
            recognized += 1;
        } else if (std.mem.eql(u8, kind, "message")) {
            const blocks = item.object.get("content") orelse return;
            if (blocks != .array) return;
            for (blocks.array.items) |block| {
                if (block != .object) return;
                const block_type = parse_common.stringValue(block.object.get("type")) orelse return;
                const field = if (std.mem.eql(u8, block_type, "output_text")) "text" else if (std.mem.eql(u8, block_type, "refusal")) "refusal" else return;
                const value = parse_common.stringValue(block.object.get(field)) orelse return;
                try text.appendSlice(arena, value);
                recognized += 1;
            }
        } else if (std.mem.eql(u8, kind, "function_call")) {
            const id = parse_common.stringValue(item.object.get("call_id")) orelse return;
            const name = parse_common.stringValue(item.object.get("name")) orelse return;
            try calls.append(arena, .{ .id = id, .name = name });
            recognized += 1;
        } else if (std.mem.eql(u8, kind, "thinking") or std.mem.eql(u8, kind, "redacted_thinking") or std.mem.eql(u8, kind, "reasoning")) {
            // Carried for the signature, saying nothing this check compares.
            recognized += 1;
        } else return;
    }
    if (recognized == 0) return;

    const calls_match = blk: {
        const summary_calls = message.tool_calls orelse break :blk calls.items.len == 0;
        if (calls.items.len != summary_calls.len) break :blk false;
        for (calls.items, summary_calls) |recorded_call, summary_call| {
            if (!std.mem.eql(u8, recorded_call.id, summary_call.id)) break :blk false;
            if (!std.mem.eql(u8, recorded_call.name, summary_call.name)) break :blk false;
        }
        break :blk true;
    };
    if (!calls_match) return error.InvalidSessionResponseItems;
    // Whitespace-blind because the recorders are: a text block that says
    // nothing is dropped from the recording but its spaces stay in `content`,
    // so only the words have to agree. An edit that changed the words changed
    // what the summary says while the recording kept the original — exactly
    // the compression this rejects.
    if (!equateIgnoringWhitespace(message.content orelse "", text.items)) return error.InvalidSessionResponseItems;
}

/// Whether two texts are the same once every ASCII whitespace byte is left
/// out.
fn equateIgnoringWhitespace(a: []const u8, b: []const u8) bool {
    var ai: usize = 0;
    var bi: usize = 0;
    while (true) {
        while (ai < a.len and std.ascii.isWhitespace(a[ai])) : (ai += 1) {}
        while (bi < b.len and std.ascii.isWhitespace(b[bi])) : (bi += 1) {}
        if (ai >= a.len or bi >= b.len) return ai >= a.len and bi >= b.len;
        if (a[ai] != b[bi]) return false;
        ai += 1;
        bi += 1;
    }
}

/// Returns owned messages with canonical static role strings, ready for Agent,
/// together with the plan the session carries.
/// A missing session is a new conversation. A corrupt/wrong-workspace one fails.
pub fn load(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Loaded {
    return loadSnapshot(io, allocator, path, null);
}

pub fn loadSnapshot(io: std.Io, allocator: std.mem.Allocator, path: []const u8, expected: ?Identity) !Loaded {
    const cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .messages = .empty, .plan = plan_mod.Plan.init(allocator) },
        else => return err,
    };
    defer file.close(io);
    // The snapshot streams through a fixed buffer and is read field by field,
    // owning each string as it arrives: reading the file in whole and parsing a
    // tree of it held the bytes, the tree and the owned copy in memory at once
    // — three times the session, for a load that keeps one of them.
    var buf: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &buf);
    var source = std.json.Reader.init(allocator, &file_reader.interface);
    defer source.deinit();
    return loadSource(io, allocator, &source, expected);
}

/// The snapshot as a token stream: `load` above reads the file this way.
///
/// The structure of the document is read first — every message owned and
/// whole as its fields arrive — and the rules a conversation is held to come
/// after its version and workspace are confirmed, so a file this build cannot
/// resume at all is refused as that, rather than as a conversation it never
/// read. That is the order the typed parse gave this file before it was read
/// as tokens, and its error names are kept: the tests of this file name them.
fn loadSource(io: std.Io, allocator: std.mem.Allocator, source: *std.json.Reader, expected: ?Identity) !Loaded {
    // Keys, role spellings and enum names are only compared and dropped, so
    // they are read into one arena and freed together; messages keep their own
    // strings with `allocator`, the ones the history will free one by one.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const scan = arena_state.allocator();

    var version: ?u32 = null;
    var workspace: ?[]const u8 = null;
    var messages: std.ArrayList(Message) = .empty;
    errdefer {
        for (messages.items) |message| message.deinit(allocator);
        messages.deinit(allocator);
    }
    var steps: std.ArrayList(plan_mod.Stored) = .empty;
    var child: ?Child = null;
    errdefer if (child) |value| {
        allocator.free(value.parent);
        allocator.free(value.id);
        allocator.free(value.title);
    };
    var messages_seen = false;
    var plan_seen = false;
    var child_seen = false;
    var session_id: ?[]const u8 = null;
    var parent_id: ?[]const u8 = null;
    var session_seen = false;
    var parent_seen = false;

    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "version")) {
            if (version != null) return error.DuplicateField;
            version = try readVersion(source, scan);
        } else if (std.mem.eql(u8, key, "session_id")) {
            if (session_seen) return error.DuplicateField;
            session_seen = true;
            session_id = try readOptionalString(source, scan);
        } else if (std.mem.eql(u8, key, "parent_id")) {
            if (parent_seen) return error.DuplicateField;
            parent_seen = true;
            parent_id = try readOptionalString(source, scan);
        } else if (std.mem.eql(u8, key, "workspace")) {
            if (workspace != null) return error.DuplicateField;
            workspace = try nextString(source, scan);
        } else if (std.mem.eql(u8, key, "messages")) {
            if (messages_seen) return error.DuplicateField;
            messages_seen = true;
            try readStoredMessages(source, allocator, scan, &messages);
        } else if (std.mem.eql(u8, key, "plan")) {
            if (plan_seen) return error.DuplicateField;
            plan_seen = true;
            try readStoredPlan(source, scan, &steps);
        } else if (std.mem.eql(u8, key, "child")) {
            if (child_seen) return error.DuplicateField;
            child_seen = true;
            child = try readChild(source, allocator, scan);
        } else return error.UnknownField;
    }
    // The fields the schema requires are named in the order it declares them,
    // before any value among them is judged: a file that is not a snapshot of
    // this schema at all says so first.
    const written_version = version orelse return error.MissingField;
    const written_workspace = workspace orelse return error.MissingField;
    if (!messages_seen) return error.MissingField;
    if (!plan_seen) return error.MissingField;
    if (written_version != schema_version) return error.UnsupportedSessionVersion;
    if (expected) |key| {
        if ((child != null) != (key.parent_id != null)) return error.InvalidSessionId;
        if (!std.mem.eql(u8, session_id orelse return error.InvalidSessionId, key.session_id)) return error.InvalidSessionId;
        if (!parent_seen or (parent_id == null) != (key.parent_id == null)) return error.InvalidSessionId;
        if (parent_id) |parent| if (!std.mem.eql(u8, parent, key.parent_id.?)) return error.InvalidSessionId;
    }
    const workspace_path = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(workspace_path);
    if (!std.mem.eql(u8, workspace_path, written_workspace)) return error.SessionWorkspaceMismatch;

    // Only checkpoint complete tool batches: unmatched calls indicate corrupt input.
    var pending: ?[]parse_common.ToolCallData = null;
    var next_tool: usize = 0;
    for (messages.items) |*message| {
        message.role = if (std.mem.eql(u8, message.role, "user")) "user" else if (std.mem.eql(u8, message.role, "assistant")) "assistant" else if (std.mem.eql(u8, message.role, "tool")) "tool" else return error.InvalidSessionRole;
        if (std.mem.eql(u8, message.role, "tool")) {
            if (message.content != null or message.tool_result == null) return error.InvalidSessionToolResult;
        } else if (message.tool_result != null) return error.InvalidSessionToolResult;
        if (pending) |calls| {
            if (!std.mem.eql(u8, message.role, "tool") or message.tool_call_id == null or !std.mem.eql(u8, calls[next_tool].id, message.tool_call_id.?)) return error.InvalidSessionToolSequence;
            next_tool += 1;
            if (next_tool == calls.len) pending = null;
        } else if (std.mem.eql(u8, message.role, "tool")) return error.InvalidSessionToolSequence;
        if (message.tool_calls) |calls| {
            if (!std.mem.eql(u8, message.role, "assistant") or calls.len == 0) return error.InvalidSessionToolSequence;
            pending = calls;
            next_tool = 0;
        }
    }
    if (pending) |calls| {
        if (child == null) return error.InvalidSessionToolSequence;
        // Never replay an unacknowledged side effect. Close the protocol with
        // an explicit unknown outcome; the model must inspect before retrying.
        for (calls[next_tool..]) |call| {
            const content = try allocator.dupe(u8, "Interrupted before confirmation. Outcome unknown; inspect state before retrying. This tool was NOT replayed.");
            errdefer allocator.free(content);
            const id = try allocator.dupe(u8, call.id);
            errdefer allocator.free(id);
            const result: parse_common.ToolResult = .{ .output = content, .is_error = true };
            const rendered = try parse_common.formatToolOutput(allocator, result);
            errdefer allocator.free(rendered);
            try messages.append(allocator, .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = id, .tool_result = result, .tool_result_json = rendered });
        }
    }
    const plan = restored: {
        var value = plan_mod.Plan.init(allocator);
        errdefer value.deinit();
        try value.restore(steps.items);
        break :restored value;
    };
    if (child) |*value| {
        // A run this process no longer watches is one nobody confirms again.
        if (value.status == .running) value.status = .interrupted;
    }
    return .{ .messages = messages, .plan = plan, .child = child };
}

/// The `version` a snapshot was written with. A number that is not a whole
/// `u32` is not a version of anything.
fn readVersion(source: *std.json.Reader, scan: std.mem.Allocator) !u32 {
    if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
    const token = try source.nextAllocMax(scan, .alloc_if_needed, std.math.maxInt(usize));
    return switch (token) {
        .number, .allocated_number => |text| std.fmt.parseInt(u32, text, 10),
        else => error.UnexpectedToken,
    };
}

/// The messages array, read message by message into owned `Message`s. Which
/// roles and tool batches the conversation may hold is judged later, by
/// `loadSource`; what is settled here is only that every message is one the
/// schema describes.
fn readStoredMessages(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator, messages: *std.ArrayList(Message)) !void {
    try expectToken(source, .array_begin);
    while (true) {
        switch (try source.peekNextTokenType()) {
            .array_end => {
                _ = try source.next();
                return;
            },
            .object_begin => {},
            else => return error.UnexpectedToken,
        }
        var message: Message = .{ .role = undefined, .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = null };
        errdefer message.deinit(allocator);
        try readStoredMessage(source, allocator, scan, &message);
        try messages.append(allocator, message);
    }
}

/// One stored message: every field of the schema exactly once, no field it
/// does not name. The strings the history keeps are owned as they arrive; the
/// role is only spelled here and resolved where the conversation is judged.
fn readStoredMessage(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator, message: *Message) !void {
    var role_seen = false;
    var content_seen = false;
    var reasoning_seen = false;
    var calls_seen = false;
    var call_id_seen = false;
    var items_seen = false;
    var result_seen = false;
    var images_seen = false;
    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "role")) {
            if (role_seen) return error.DuplicateField;
            role_seen = true;
            message.role = try nextString(source, scan);
        } else if (std.mem.eql(u8, key, "content")) {
            if (content_seen) return error.DuplicateField;
            content_seen = true;
            message.content = try readOptionalOwnedString(source, allocator);
        } else if (std.mem.eql(u8, key, "reasoning_content")) {
            if (reasoning_seen) return error.DuplicateField;
            reasoning_seen = true;
            message.reasoning_content = try readOptionalOwnedString(source, allocator);
        } else if (std.mem.eql(u8, key, "tool_calls")) {
            if (calls_seen) return error.DuplicateField;
            calls_seen = true;
            message.tool_calls = try readToolCalls(source, allocator, scan);
        } else if (std.mem.eql(u8, key, "tool_call_id")) {
            if (call_id_seen) return error.DuplicateField;
            call_id_seen = true;
            message.tool_call_id = try readOptionalOwnedString(source, allocator);
        } else if (std.mem.eql(u8, key, "response_items")) {
            if (items_seen) return error.DuplicateField;
            items_seen = true;
            message.response_items = try readOptionalOwnedString(source, allocator);
        } else if (std.mem.eql(u8, key, "tool_result")) {
            if (result_seen) return error.DuplicateField;
            result_seen = true;
            message.tool_result = try readToolResult(source, allocator, scan);
        } else if (std.mem.eql(u8, key, "images")) {
            // Optional in the schema: a snapshot written before images
            // existed carries none, and reads as none.
            if (images_seen) return error.DuplicateField;
            images_seen = true;
            message.images = try readOptionalImages(source, allocator, scan);
        } else return error.UnknownField;
    }
    if (!role_seen or !content_seen or !reasoning_seen or !calls_seen or !call_id_seen or !items_seen or !result_seen) return error.MissingField;
    // A tool result is rendered for the model as it is read back, the way a
    // result recorded in this process is rendered when it arrives.
    if (message.tool_result) |result| message.tool_result_json = try parse_common.formatToolOutput(allocator, result);
}

/// The images a message carries: null, or an array of the media type, the
/// base64 data, the name and the byte count of each.
fn readOptionalImages(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator) !?[]parse_common.Media {
    switch (try source.peekNextTokenType()) {
        .null => {
            _ = try source.next();
            return null;
        },
        .array_begin => {},
        else => return error.UnexpectedToken,
    }
    _ = try source.next();
    var images: std.ArrayList(parse_common.Media) = .empty;
    errdefer {
        for (images.items) |image| image.deinit(allocator);
        images.deinit(allocator);
    }
    while (true) {
        switch (try source.peekNextTokenType()) {
            .array_end => {
                _ = try source.next();
                return try images.toOwnedSlice(allocator);
            },
            .object_begin => {},
            else => return error.UnexpectedToken,
        }
        try images.append(allocator, try readImage(source, allocator, scan));
    }
}

/// One stored image: `media_type`, `data`, `name` and `bytes`, each exactly
/// once. All strings are owned by the history's allocator.
fn readImage(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator) !parse_common.Media {
    var media_type: ?[]const u8 = null;
    var data: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var bytes: ?usize = null;
    errdefer {
        if (media_type) |value| allocator.free(value);
        if (data) |value| allocator.free(value);
        if (name) |value| allocator.free(value);
    }
    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "media_type")) {
            if (media_type != null) return error.DuplicateField;
            media_type = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "data")) {
            if (data != null) return error.DuplicateField;
            data = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "name")) {
            if (name != null) return error.DuplicateField;
            name = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "bytes")) {
            if (bytes != null) return error.DuplicateField;
            bytes = try readByteCount(source, scan);
        } else return error.UnknownField;
    }
    return .{
        .media_type = media_type orelse return error.MissingField,
        .data = data orelse return error.MissingField,
        .name = name orelse return error.MissingField,
        .bytes = bytes orelse return error.MissingField,
    };
}

/// The size an image held before encoding. A number that is not a whole
/// nonnegative `usize` is not a size.
fn readByteCount(source: *std.json.Reader, scan: std.mem.Allocator) !usize {
    if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
    const token = try source.nextAllocMax(scan, .alloc_if_needed, std.math.maxInt(usize));
    return switch (token) {
        .number, .allocated_number => |text| std.fmt.parseInt(usize, text, 10),
        else => error.UnexpectedToken,
    };
}

/// A string or null, owned by `allocator` when there is one. A string with
/// escapes is unescaped by the reader, so the copy it makes is the copy the
/// caller keeps — there is never a second one.
fn readOptionalOwnedString(source: *std.json.Reader, allocator: std.mem.Allocator) !?[]const u8 {
    switch (try source.peekNextTokenType()) {
        .null => {
            _ = try source.next();
            return null;
        },
        .string => {
            const token = try source.nextAllocMax(allocator, .alloc_always, std.math.maxInt(usize));
            return switch (token) {
                .allocated_string => |text| text,
                else => error.UnexpectedToken,
            };
        },
        else => return error.UnexpectedToken,
    }
}

/// The calls an assistant message makes: null, or a nonempty-able array of
/// id/name/arguments triples. Whether a batch may be empty is a rule about the
/// conversation, settled with the rest of them.
fn readToolCalls(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator) !?[]parse_common.ToolCallData {
    switch (try source.peekNextTokenType()) {
        .null => {
            _ = try source.next();
            return null;
        },
        .array_begin => {},
        else => return error.UnexpectedToken,
    }
    _ = try source.next();
    var calls: std.ArrayList(parse_common.ToolCallData) = .empty;
    errdefer {
        for (calls.items) |call| call.deinit(allocator);
        calls.deinit(allocator);
    }
    while (true) {
        switch (try source.peekNextTokenType()) {
            .array_end => {
                _ = try source.next();
                const owned = try calls.toOwnedSlice(allocator);
                return owned;
            },
            .object_begin => {},
            else => return error.UnexpectedToken,
        }
        try calls.append(allocator, try readToolCall(source, allocator, scan));
    }
}

/// One tool call: `id`, `name` and `arguments`, each exactly once.
fn readToolCall(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator) !parse_common.ToolCallData {
    var id: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var arguments: ?[]const u8 = null;
    errdefer {
        if (id) |value| allocator.free(value);
        if (name) |value| allocator.free(value);
        if (arguments) |value| allocator.free(value);
    }
    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "id")) {
            if (id != null) return error.DuplicateField;
            id = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "name")) {
            if (name != null) return error.DuplicateField;
            name = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "arguments")) {
            if (arguments != null) return error.DuplicateField;
            arguments = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else return error.UnknownField;
    }
    return .{
        .id = id orelse return error.MissingField,
        .name = name orelse return error.MissingField,
        .arguments = arguments orelse return error.MissingField,
    };
}

/// One tool result: the output the history owns, and the status around it.
/// `termination` is read as the name it was written as and looked up in the
/// signal table, so a restored status points at that table like a live one.
fn readToolResult(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator) !?parse_common.ToolResult {
    switch (try source.peekNextTokenType()) {
        .null => {
            _ = try source.next();
            return null;
        },
        .object_begin => {},
        else => return error.UnexpectedToken,
    }
    var output: ?[]const u8 = null;
    var is_error: ?bool = null;
    var exit_code: ?u8 = null;
    var timed_out: bool = false;
    var termination: ?[]const u8 = null;
    var ccr_id: ?parse_common.CcrId = null;
    errdefer if (output) |value| allocator.free(value);
    var output_seen = false;
    var error_seen = false;
    var exit_seen = false;
    var timed_seen = false;
    var termination_seen = false;
    var ccr_seen = false;
    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "output")) {
            if (output_seen) return error.DuplicateField;
            output_seen = true;
            output = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "is_error")) {
            if (error_seen) return error.DuplicateField;
            error_seen = true;
            is_error = try readBool(source);
        } else if (std.mem.eql(u8, key, "exit_code")) {
            if (exit_seen) return error.DuplicateField;
            exit_seen = true;
            exit_code = try readOptionalExitCode(source, scan);
        } else if (std.mem.eql(u8, key, "timed_out")) {
            if (timed_seen) return error.DuplicateField;
            timed_seen = true;
            timed_out = try readBool(source);
        } else if (std.mem.eql(u8, key, "termination")) {
            if (termination_seen) return error.DuplicateField;
            termination_seen = true;
            const written = try readOptionalOwnedString(source, scan);
            termination = if (written) |text| signals.canonical(text) else null;
        } else if (std.mem.eql(u8, key, "ccr_id")) {
            if (ccr_seen) return error.DuplicateField;
            ccr_seen = true;
            ccr_id = try readOptionalCcrId(source, scan);
        } else return error.UnknownField;
    }
    // The output a call left out is still one the message owns and frees.
    if (output == null) output = try allocator.dupe(u8, "");
    return .{
        .output = output.?,
        .is_error = is_error orelse return error.MissingField,
        .exit_code = exit_code,
        .timed_out = timed_out,
        .termination = termination,
        .ccr_id = ccr_id,
    };
}

fn readBool(source: *std.json.Reader) !bool {
    return switch (try source.next()) {
        .true => true,
        .false => false,
        else => error.UnexpectedToken,
    };
}

/// The exit status of a call, or null for a call that chose its own fate. A
/// number a `u8` cannot hold is not an exit status.
fn readOptionalExitCode(source: *std.json.Reader, scan: std.mem.Allocator) !?u8 {
    switch (try source.peekNextTokenType()) {
        .null => {
            _ = try source.next();
            return null;
        },
        .number => {
            const token = try source.nextAllocMax(scan, .alloc_if_needed, std.math.maxInt(usize));
            return switch (token) {
                .number, .allocated_number => |text| try std.fmt.parseInt(u8, text, 10),
                else => error.UnexpectedToken,
            };
        },
        else => return error.UnexpectedToken,
    }
}

/// The entry id a cached result stands for: exactly `ccr_id_len` characters,
/// copied by value — a status carries no memory of its own.
fn readOptionalCcrId(source: *std.json.Reader, scan: std.mem.Allocator) !?parse_common.CcrId {
    const written = try readOptionalOwnedString(source, scan) orelse return null;
    const CcrId = parse_common.CcrId;
    if (written.len != @sizeOf(CcrId)) return error.LengthMismatch;
    var id: CcrId = undefined;
    @memcpy(&id, written);
    return id;
}

/// The plan as it was stored: title, status and note per step. The strings are
/// read into `scan` — `Plan.restore` copies what it keeps — and a status no
/// build of this program can name is refused rather than dropped.
fn readStoredPlan(source: *std.json.Reader, scan: std.mem.Allocator, steps: *std.ArrayList(plan_mod.Stored)) !void {
    try expectToken(source, .array_begin);
    while (true) {
        switch (try source.peekNextTokenType()) {
            .array_end => {
                _ = try source.next();
                return;
            },
            .object_begin => {},
            else => return error.UnexpectedToken,
        }
        try steps.append(scan, try readStoredStep(source, scan));
    }
}

fn readStoredStep(source: *std.json.Reader, scan: std.mem.Allocator) !plan_mod.Stored {
    var step: plan_mod.Stored = .{ .title = "" };
    var title_seen = false;
    var status_seen = false;
    var note_seen = false;
    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "title")) {
            if (title_seen) return error.DuplicateField;
            title_seen = true;
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            step.title = try nextString(source, scan);
        } else if (std.mem.eql(u8, key, "status")) {
            if (status_seen) return error.DuplicateField;
            status_seen = true;
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            const tag = try nextString(source, scan);
            step.status = std.meta.stringToEnum(plan_mod.Status, tag) orelse return error.InvalidEnumTag;
        } else if (std.mem.eql(u8, key, "note")) {
            if (note_seen) return error.DuplicateField;
            note_seen = true;
            step.note = try readOptionalString(source, scan);
        } else return error.UnknownField;
    }
    if (!title_seen) return error.MissingField;
    return step;
}

/// A string or null, borrowed from `scan` for the length of one field.
fn readOptionalString(source: *std.json.Reader, scan: std.mem.Allocator) !?[]const u8 {
    return switch (try source.peekNextTokenType()) {
        .null => blk: {
            _ = try source.next();
            break :blk null;
        },
        else => try nextString(source, scan),
    };
}

/// The run a snapshot was saved for: null, or its identity and state. The
/// strings are the loaded session's own; the status keeps the name it arrived
/// as only long enough to be looked up.
fn readChild(source: *std.json.Reader, allocator: std.mem.Allocator, scan: std.mem.Allocator) !?Child {
    switch (try source.peekNextTokenType()) {
        .null => {
            _ = try source.next();
            return null;
        },
        .object_begin => {},
        else => return error.UnexpectedToken,
    }
    var result: Child = .{ .parent = "", .id = "", .title = "" };
    var parent: ?[]const u8 = null;
    var id: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    errdefer {
        if (parent) |value| allocator.free(value);
        if (id) |value| allocator.free(value);
        if (title) |value| allocator.free(value);
    }
    var parent_seen = false;
    var id_seen = false;
    var title_seen = false;
    var status_seen = false;
    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan) orelse break;
        if (std.mem.eql(u8, key, "parent")) {
            if (parent_seen) return error.DuplicateField;
            parent_seen = true;
            parent = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "id")) {
            if (id_seen) return error.DuplicateField;
            id_seen = true;
            id = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "title")) {
            if (title_seen) return error.DuplicateField;
            title_seen = true;
            title = try readOptionalOwnedString(source, allocator) orelse return error.UnexpectedToken;
        } else if (std.mem.eql(u8, key, "status")) {
            if (status_seen) return error.DuplicateField;
            status_seen = true;
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            const tag = try nextString(source, scan);
            result.status = std.meta.stringToEnum(@TypeOf(result.status), tag) orelse return error.InvalidEnumTag;
        } else return error.UnknownField;
    }
    return .{
        .parent = parent orelse return error.MissingField,
        .id = id orelse return error.MissingField,
        .title = title orelse return error.MissingField,
        .status = result.status,
    };
}

/// The ID of a resumable snapshot, taken from its file name: exactly
/// `<32 lowercase hex>.json`. Child snapshots (`<id>-s1.json`) and the
/// temporary file a save renames into place are not sessions of their own.
pub fn idFromFileName(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, ".json")) return null;
    const id = name[0 .. name.len - ".json".len];
    validateId(id) catch return null;
    return id;
}

/// How much of a conversation's first question a title keeps. A menu that
/// scrolls through a paragraph per row is not a list a person reads.
pub const max_title_codepoints: usize = 60;

/// One saved conversation, as the session list shows it. `id` and `title` are
/// owned by whoever holds the summary.
pub const Summary = struct {
    id: []u8,
    /// When the snapshot was last written, in seconds since the epoch.
    modified: i64,
    messages: usize,
    /// The first thing the user asked, on one line; empty when no turn was
    /// completed before the session was left.
    title: []u8,

    pub fn deinit(self: *Summary, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        self.* = undefined;
    }
};

/// The sessions of one workspace, newest first.
pub const Listing = struct {
    items: []Summary,
    /// Files among those read that are named like a session but could not be
    /// read as one of the current schema. They are not offered, because
    /// resuming them fails.
    skipped: usize,

    pub fn deinit(self: *Listing, allocator: std.mem.Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        if (self.items.len > 0) allocator.free(self.items);
        self.* = undefined;
    }
};

/// Read the snapshots in `directory` as a session list, newest first. A
/// missing directory is an empty listing: a workspace whose first session is
/// starting has nothing saved yet. `limit` bounds how many summaries are
/// parsed, not how many files are seen.
pub fn list(io: std.Io, allocator: std.mem.Allocator, directory: []const u8, limit: usize) !Listing {
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .items = &.{}, .skipped = 0 },
        else => return err,
    };
    defer dir.close(io);

    const Candidate = struct {
        name: []u8,
        /// Kept at full resolution: two sessions saved in the same second are
        /// still "newest last" to the person who saved them.
        modified: std.Io.Timestamp,
    };
    var candidates: std.ArrayList(Candidate) = .empty;
    defer {
        for (candidates.items) |candidate| allocator.free(candidate.name);
        candidates.deinit(allocator);
    }
    var skipped: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        _ = idFromFileName(entry.name) orelse continue;
        const stat = dir.statFile(io, entry.name, .{}) catch {
            skipped += 1;
            continue;
        };
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try candidates.append(allocator, .{ .name = name, .modified = stat.mtime });
    }
    // Only the newest few are read: their stat is what the order is made of,
    // and parsing every conversation in the folder would be work nobody sees.
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn lt(_: void, a: Candidate, b: Candidate) bool {
            if (a.modified.nanoseconds != b.modified.nanoseconds) return a.modified.nanoseconds > b.modified.nanoseconds;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);

    const keep = @min(limit, candidates.items.len);
    var items: std.ArrayList(Summary) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    try items.ensureTotalCapacity(allocator, keep);
    for (candidates.items[0..keep]) |candidate| {
        // Each snapshot streams through a fixed buffer: the list shows a title
        // and a count, and reading a conversation in whole to find those two
        // made a picker's memory as large as every session it listed.
        var buf: [64 * 1024]u8 = undefined;
        var file = dir.openFile(io, candidate.name, .{}) catch {
            skipped += 1;
            continue;
        };
        defer file.close(io);
        var file_reader = file.reader(io, &buf);
        var source = std.json.Reader.init(allocator, &file_reader.interface);
        defer source.deinit();
        const summary = summarizeSource(allocator, candidate.name[0..32], candidate.modified.toSeconds(), &source) catch {
            skipped += 1;
            continue;
        };
        items.appendAssumeCapacity(summary);
    }
    return .{ .items = try items.toOwnedSlice(allocator), .skipped = skipped };
}

/// The snapshot as a row of the list: the schema it was written with, how many
/// messages it holds, and the first thing the user asked.
///
/// Unknown fields are ignored, so the list reads what it shows without adopting
/// the whole schema, and the messages themselves are stepped over rather than
/// parsed. A snapshot is as large as its conversation, and the list shows a
/// title and a count; reading every message's text to find those is what made
/// opening a session list slow.
fn summarize(allocator: std.mem.Allocator, id: []const u8, modified: i64, data: []const u8) !Summary {
    var scanner = std.json.Scanner.initCompleteInput(allocator, data);
    defer scanner.deinit();
    return summarizeSource(allocator, id, modified, &scanner);
}

/// The same, read from a token stream that may still be fed as the scan walks
/// it — a file read in blocks, rather than a slice already in memory. Every
/// string the scan keeps is copied into its arena, because a borrowed one
/// would point into a buffer the next block replaces.
fn summarizeSource(allocator: std.mem.Allocator, id: []const u8, modified: i64, source: anytype) !Summary {
    // The strings the scan does read are kept in one arena and freed together,
    // whatever ends the scan.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const scan = arena_state.allocator();

    var version: ?u32 = null;
    var messages: ?usize = null;
    var asked: ?[]const u8 = null;

    try expectToken(source, .object_begin);
    while (true) {
        const key = try fieldName(source, scan);
        if (key == null) break;
        if (std.mem.eql(u8, key.?, "version")) {
            if (try source.peekNextTokenType() != .number) return error.UnsupportedSessionVersion;
            const written = switch (try source.next()) {
                .number => |text| text,
                else => return error.UnsupportedSessionVersion,
            };
            version = std.fmt.parseInt(u32, written, 10) catch return error.UnsupportedSessionVersion;
        } else if (std.mem.eql(u8, key.?, "messages")) {
            var count: usize = 0;
            try readMessages(source, scan, &count, &asked);
            messages = count;
        } else try source.skipValue();
    }
    // Only the current schema can be resumed, so only it is offered.
    if (version == null or version.? != schema_version) return error.UnsupportedSessionVersion;
    if (messages == null) return error.InvalidSessionSnapshot;
    const owned_id = try allocator.dupe(u8, id);
    errdefer allocator.free(owned_id);
    return .{
        .id = owned_id,
        .modified = modified,
        .messages = messages.?,
        .title = try titleOf(allocator, asked),
    };
}

/// The next token, which must open the structure the caller expects. Works on
/// a complete input or a stream alike: both are walked through these.
fn expectToken(source: anytype, comptime wanted: std.json.TokenType) !void {
    if (try source.peekNextTokenType() != wanted) return error.InvalidSessionSnapshot;
    _ = try source.next();
}

/// The next key of an object, or null at its end. A key is only ever used for
/// the length of one field, so it is copied into `scan`, which outlives the
/// scan's own buffers.
fn fieldName(source: anytype, scan: std.mem.Allocator) !?[]const u8 {
    switch (try source.peekNextTokenType()) {
        .object_end => {
            _ = try source.next();
            return null;
        },
        .string => return try nextString(source, scan),
        else => return error.InvalidSessionSnapshot,
    }
}

/// The next string, owned by `scan`. The reader makes the copy — escapes are
/// resolved into it, and a stream's plain strings are copied out of its buffer
/// before the next block replaces it — so what the caller keeps is the only
/// copy there is.
fn nextString(source: anytype, scan: std.mem.Allocator) ![]const u8 {
    if (try source.peekNextTokenType() != .string) return error.InvalidSessionSnapshot;
    const token = try source.nextAllocMax(scan, .alloc_always, std.math.maxInt(usize));
    return switch (token) {
        .string, .allocated_string => |text| text,
        else => error.InvalidSessionSnapshot,
    };
}

/// Count the messages and keep the first one the user asked, stepping over
/// every other value the conversation holds.
fn readMessages(source: anytype, scan: std.mem.Allocator, count: *usize, asked: *?[]const u8) !void {
    try expectToken(source, .array_begin);
    while (true) {
        switch (try source.peekNextTokenType()) {
            .array_end => {
                _ = try source.next();
                return;
            },
            // An element that is not an object is counted with the rest and
            // has nothing a list can show.
            else => {},
        }
        count.* += 1;
        if (try source.peekNextTokenType() != .object_begin) {
            try source.skipValue();
            continue;
        }
        _ = try source.next();
        var role: ?[]const u8 = null;
        var content: ?[]const u8 = null;
        // Once the question is found there is nothing else to read in any
        // message: the rest of the conversation is stepped over as bytes.
        const looking = asked.* == null;
        while (true) {
            const key = try fieldName(source, scan) orelse break;
            if (looking and std.mem.eql(u8, key, "role")) {
                role = if (try source.peekNextTokenType() == .string) try nextString(source, scan) else null;
                if (role == null) try source.skipValue();
            } else if (looking and std.mem.eql(u8, key, "content")) {
                content = if (try source.peekNextTokenType() == .string) try nextString(source, scan) else null;
                if (content == null) try source.skipValue();
            } else try source.skipValue();
        }
        // The first question is what a list of conversations can honestly say
        // about one. A question that says nothing — only blanks — is passed
        // over for the next one, the way a title that came out empty was.
        if (asked.* != null) continue;
        if (role == null or content == null) continue;
        if (!std.mem.eql(u8, role.?, "user")) continue;
        if (!hasWords(content.?)) continue;
        asked.* = content.?;
    }
}

/// Whether `text` holds anything a title could be made of: the blanks a line
/// drops, and no more, is what `oneLine` has nothing to say about.
fn hasWords(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const len: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + len, text.len);
        const scalar: u21 = std.unicode.utf8Decode(text[i..end]) catch 0xFFFD;
        i = end;
        const blank = scalar == ' ' or scalar == 0xa0 or scalar == 0x3000 or scalar < 0x20 or scalar == 0x7f;
        if (!blank) return true;
    }
    return false;
}

/// The first question the user asked, which is what a list of conversations can
/// honestly say about one. Owned by the caller.
fn titleOf(allocator: std.mem.Allocator, asked: ?[]const u8) ![]u8 {
    const content = asked orelse return allocator.alloc(u8, 0);
    return oneLine(allocator, content);
}

/// `text` on one line, sanitised, with runs of whitespace collapsed and cut to
/// `max_title_codepoints` so that it fits a menu row.
fn oneLine(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try @import("../util/terminal/sanitize.zig").writeOnOneLine(&aw.writer, text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pending_space = false;
    var points: usize = 0;
    var cut = false;
    const bytes = aw.written();
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        const end = @min(i + seq_len, bytes.len);
        const chunk = bytes[i..end];
        i = end;
        const scalar: u21 = std.unicode.utf8Decode(chunk) catch 0xFFFD;
        const blank = scalar == ' ' or scalar == 0xa0 or scalar == 0x3000 or scalar < 0x20 or scalar == 0x7f;
        if (blank) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (pending_space) {
            if (points == max_title_codepoints) {
                cut = true;
                break;
            }
            try out.append(allocator, ' ');
            points += 1;
            pending_space = false;
        }
        if (points == max_title_codepoints) {
            cut = true;
            break;
        }
        try out.appendSlice(allocator, chunk);
        points += 1;
    }
    if (cut) try out.appendSlice(allocator, "…");
    return out.toOwnedSlice(allocator);
}

/// How long ago a snapshot was written, in the shortest words that say it.
/// Owned by the caller.
pub fn ageLabel(allocator: std.mem.Allocator, now: i64, stamp: i64) ![]u8 {
    const seconds = @max(now - stamp, 0);
    if (seconds < 60) return allocator.dupe(u8, "just now");
    if (seconds < 3600) return std.fmt.allocPrint(allocator, "{d}m ago", .{@divTrunc(seconds, 60)});
    if (seconds < 86400) return std.fmt.allocPrint(allocator, "{d}h ago", .{@divTrunc(seconds, 3600)});
    if (seconds < 30 * 86400) return std.fmt.allocPrint(allocator, "{d}d ago", .{@divTrunc(seconds, 86400)});
    if (seconds < 365 * 86400) return std.fmt.allocPrint(allocator, "{d}mo ago", .{@divTrunc(seconds, 30 * 86400)});
    return std.fmt.allocPrint(allocator, "{d}y ago", .{@divTrunc(seconds, 365 * 86400)});
}

test "session roundtrip retains tool calls, reasoning and the plan" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "session.json" });
    defer allocator.free(path);
    var plan = plan_mod.Plan.init(allocator);
    defer plan.deinit();
    try plan.setSteps(&.{
        .{ .title = "read the code", .status = .completed },
        .{ .title = "write the module", .status = .in_progress, .note = "half way" },
    });
    var calls = [_]parse_common.ToolCallData{
        .{ .id = "1", .name = "shell", .arguments = "{}" },
        .{ .id = "2", .name = "bash", .arguments = "{}" },
    };
    var messages = [_]Message{
        .{ .role = "assistant", .content = null, .reasoning_content = "plan", .tool_calls = &calls, .tool_call_id = null, .response_items = "[{\"type\":\"reasoning\",\"id\":\"rs1\",\"summary\":[],\"encrypted_content\":\"opaque-token\"},{\"type\":\"function_call\",\"call_id\":\"1\",\"name\":\"shell\",\"arguments\":\"{}\"}]" },
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "1", .tool_result = .{ .output = "done", .is_error = true, .exit_code = 7, .timed_out = true, .ccr_id = "abcdef012345".* } },
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "2", .tool_result = .{ .output = "", .is_error = true, .termination = "SIGTERM" } },
    };
    try save(io, allocator, path, &messages, &plan);
    var loaded = try load(io, allocator, path);
    defer loaded.deinit(allocator);
    try std.testing.expect(loaded.messages.items[1].content == null);
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);
    try std.testing.expectEqualStrings("plan", loaded.messages.items[0].reasoning_content.?);
    try std.testing.expectEqualStrings(messages[0].response_items.?, loaded.messages.items[0].response_items.?);
    try std.testing.expectEqualStrings("shell", loaded.messages.items[0].tool_calls.?[0].name);
    try std.testing.expectEqualStrings("done", loaded.messages.items[1].tool_result.?.output);
    try std.testing.expectEqualDeep(messages[1].tool_result, loaded.messages.items[1].tool_result);
    // The signal that ended a call is part of the status, so a restored
    // conversation still shows how it ended.
    try std.testing.expectEqualDeep(messages[2].tool_result, loaded.messages.items[2].tool_result);
    // A tool result is rendered for the model as the snapshot is read back:
    // requests replay it instead of serializing the result again.
    try std.testing.expect(loaded.messages.items[1].tool_result_json != null);
    try std.testing.expect(std.mem.indexOf(u8, loaded.messages.items[1].tool_result_json.?, "\"done\"") != null);
    try std.testing.expectEqual(@as(usize, 2), loaded.plan.steps.items.len);
    try std.testing.expectEqual(plan_mod.Status.in_progress, loaded.plan.steps.items[1].status);
    try std.testing.expectEqualStrings("half way", loaded.plan.steps.items[1].note.?);
    try save(io, allocator, path, messages[0..1], &plan);
    try std.testing.expectError(error.InvalidSessionToolSequence, load(io, allocator, path));
}

test "a snapshot and a compression file both drop attached images" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "session.json" });
    defer allocator.free(path);
    const compress_path = try std.fs.path.join(allocator, &.{ directory, "compress.json" });
    defer allocator.free(compress_path);
    var plan = plan_mod.Plan.init(allocator);
    defer plan.deinit();
    var images = [_]parse_common.Media{.{
        .media_type = "image/png",
        .data = "aGVsbG8=",
        .name = "shot.png",
        .bytes = 5,
    }};
    var messages = [_]Message{
        .{ .role = "user", .content = "look at [image: shot.png]", .reasoning_content = null, .tool_calls = null, .tool_call_id = null, .images = &images },
        .{ .role = "assistant", .content = "a screenshot", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
    };
    try save(io, allocator, path, &messages, &plan);
    var loaded = try load(io, allocator, path);
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), loaded.messages.items.len);
    // The snapshot carries the words and not the pixels: it is written whole
    // at every request boundary, and a base64 payload rewritten every time is
    // what that cannot afford. The placeholder in `content` stays and names
    // the media for the message it rode in.
    try std.testing.expectEqualStrings("look at [image: shot.png]", loaded.messages.items[0].content.?);
    try std.testing.expect(loaded.messages.items[0].images == null);
    try std.testing.expect(loaded.messages.items[1].images == null);

    // The compression file drops the bytes: the compressor reads it page by
    // page, and a base64 payload is one unpageable line of megabytes.
    try writeCompressionFile(io, allocator, compress_path, "system", &messages);
    var compressed = try readCompressionFile(io, allocator, compress_path);
    defer compressed.deinit(allocator);
    try std.testing.expectEqualStrings("look at [image: shot.png]", compressed.messages.items[0].content.?);
    try std.testing.expect(compressed.messages.items[0].images == null);
}

test "snapshots reject removed fields and require the current schema" {
    // Read as the token stream the loader reads, so what is refused here is
    // what a session file would be refused for. The reader keeps the error
    // names the typed parse gave this file: these cases name them.
    const rejects = struct {
        fn snapshot(json: []const u8) !void {
            const a = std.testing.allocator;
            var reader = std.Io.Reader.fixed(json);
            var source = std.json.Reader.init(a, &reader);
            defer source.deinit();
            var loaded = try loadSource(std.testing.io, a, &source, null);
            loaded.deinit(a);
        }
    }.snapshot;
    // A status no longer carries `truncated`: an old one is refused rather
    // than read as a status that never said where the rest of its result went.
    try std.testing.expectError(error.UnknownField, rejects(
        "{\"version\":4,\"workspace\":\"\",\"messages\":[{\"role\":\"tool\",\"content\":null,\"reasoning_content\":null,\"tool_calls\":null,\"tool_call_id\":\"1\",\"response_items\":null,\"tool_result\":{\"is_error\":false,\"exit_code\":null,\"timed_out\":false,\"truncated\":true}}],\"plan\":[]}",
    ));
    // Every field of the schema exactly once, and none it does not name.
    try std.testing.expectError(error.MissingField, rejects(
        "{\"version\":4,\"workspace\":\"\",\"messages\":[{\"role\":\"tool\",\"content\":\"old\",\"reasoning_content\":null,\"tool_calls\":null,\"tool_call_id\":\"1\"}],\"plan\":[]}",
    ));
    try std.testing.expectError(error.UnknownField, rejects(
        "{\"version\":3,\"workspace\":\"\",\"messages\":[],\"plan\":[],\"scratch_dirs\":[]}",
    ));
    // Replaced plan enum values are not migrated or silently discarded.
    inline for (.{ "active", "done" }) |status| {
        try std.testing.expectError(error.InvalidEnumTag, rejects(
            "{\"version\":3,\"workspace\":\"\",\"messages\":[],\"plan\":[{\"title\":\"old step\",\"status\":\"" ++ status ++ "\"}]}",
        ));
    }
    try std.testing.expectError(error.MissingField, rejects(
        "{\"workspace\":\"\",\"messages\":[],\"plan\":[]}",
    ));
    try std.testing.expectError(error.MissingField, rejects(
        "{\"version\":3,\"workspace\":\"\",\"messages\":[]}",
    ));
}

test "a missing session starts empty but malformed JSON is rejected" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "session.json" });
    defer a.free(path);
    var loaded = try load(io, a, path);
    defer loaded.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), loaded.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.plan.steps.items.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "session.json", .data = "{" });
    try std.testing.expectError(error.UnexpectedEndOfInput, load(io, a, path));
}

test "sessions reject incompatible versions and another workspace" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "session.json" });
    defer a.free(path);
    const cases = [_]struct { data: []const u8, expected: anyerror }{
        .{ .data = "{\"version\":2,\"workspace\":\"\",\"messages\":[],\"plan\":[]}", .expected = error.UnsupportedSessionVersion },
        // A snapshot from before the plan was part of the session is refused,
        // not resumed without the state it never had.
        .{ .data = "{\"version\":1,\"workspace\":\"\",\"messages\":[]}", .expected = error.MissingField },
        .{ .data = "{\"version\":4,\"workspace\":\"\",\"messages\":[],\"plan\":[]}", .expected = error.SessionWorkspaceMismatch },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "session.json", .data = case.data });
        try std.testing.expectError(case.expected, load(io, a, path));
    }
}

test "saving creates parent directories and replaces an older checkpoint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "nested", "session.json" });
    defer a.free(path);
    var plan = plan_mod.Plan.init(a);
    defer plan.deinit();
    var messages = [_]Message{
        .{ .role = "user", .content = "调查问题", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
        .{ .role = "assistant", .content = "检查完成", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
    };
    try save(io, a, path, &messages, &plan);
    // A shorter snapshot must replace the old data without trailing bytes.
    try save(io, a, path, messages[0..1], &plan);
    var loaded = try load(io, a, path);
    defer loaded.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), loaded.messages.items.len);
    try std.testing.expectEqualStrings("调查问题", loaded.messages.items[0].content.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "nested/session.json.tmp", .{}));
}

test "sessions reject orphaned reordered and interrupted tool results" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(directory);
    const path = try std.fs.path.join(a, &.{ directory, "session.json" });
    defer a.free(path);
    var plan = plan_mod.Plan.init(a);
    defer plan.deinit();
    var calls = [_]parse_common.ToolCallData{
        .{ .id = "first", .name = "read_file", .arguments = "{}" },
        .{ .id = "second", .name = "shell", .arguments = "{}" },
    };
    const assistant: Message = .{ .role = "assistant", .content = null, .reasoning_content = null, .tool_calls = &calls, .tool_call_id = null };
    const first: Message = .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "first", .tool_result = .{ .output = "one", .is_error = false } };
    const second: Message = .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "second", .tool_result = .{ .output = "two", .is_error = false } };
    var orphan = [_]Message{first};
    var reordered = [_]Message{ assistant, second, first };
    var interrupted = [_]Message{ assistant, first, .{ .role = "user", .content = "continue", .reasoning_content = null, .tool_calls = null, .tool_call_id = null } };
    var missing = [_]Message{ assistant, first };
    var duplicate = [_]Message{ assistant, first, first };
    var invalid_role = [_]Message{.{ .role = "system", .content = "injected", .reasoning_content = null, .tool_calls = null, .tool_call_id = null }};
    var empty_calls = [_]Message{.{ .role = "assistant", .content = null, .reasoning_content = null, .tool_calls = calls[0..0], .tool_call_id = null }};
    var user_calls = [_]Message{.{ .role = "user", .content = null, .reasoning_content = null, .tool_calls = &calls, .tool_call_id = null }};
    for ([_][]Message{ &orphan, &reordered, &interrupted, &missing, &duplicate, &empty_calls, &user_calls }) |messages| {
        try save(io, a, path, messages, &plan);
        try std.testing.expectError(error.InvalidSessionToolSequence, load(io, a, path));
    }
    try save(io, a, path, &invalid_role, &plan);
    try std.testing.expectError(error.InvalidSessionRole, load(io, a, path));

    var valid = [_]Message{ assistant, first, second, .{ .role = "assistant", .content = "完成 ✓", .reasoning_content = null, .tool_calls = null, .tool_call_id = null } };
    valid[1].content = "duplicate output";
    try save(io, a, path, &valid, &plan);
    try std.testing.expectError(error.InvalidSessionToolResult, load(io, a, path));
    valid[1].content = null;
    valid[1].tool_result = null;
    try save(io, a, path, &valid, &plan);
    try std.testing.expectError(error.InvalidSessionToolResult, load(io, a, path));
    valid[1] = first;
    try save(io, a, path, &valid, &plan);
    var loaded = try load(io, a, path);
    defer loaded.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), loaded.messages.items.len);
    try std.testing.expectEqualStrings("first", loaded.messages.items[1].tool_call_id.?);
    try std.testing.expectEqualStrings("second", loaded.messages.items[2].tool_call_id.?);
    try std.testing.expectEqualStrings("完成 ✓", loaded.messages.items[3].content.?);
}

test "session list file names are only plain current-format snapshots" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const id = try newId(io, a);
    defer a.free(id);

    const name = try std.fmt.allocPrint(a, "{s}.json", .{id});
    defer a.free(name);
    try std.testing.expectEqualStrings(id, idFromFileName(name).?);

    const child = try std.fmt.allocPrint(a, "{s}-s1.json", .{id});
    defer a.free(child);
    try std.testing.expect(idFromFileName(child) == null);

    const temporary = try std.fmt.allocPrint(a, "{s}.json.tmp", .{id});
    defer a.free(temporary);
    try std.testing.expect(idFromFileName(temporary) == null);

    try std.testing.expect(idFromFileName("short.json") == null);
    try std.testing.expect(idFromFileName("notes.txt") == null);

    var upper_buf: [32]u8 = undefined;
    const upper = try std.fmt.allocPrint(a, "{s}.json", .{std.ascii.upperString(&upper_buf, id)});
    defer a.free(upper);
    try std.testing.expect(idFromFileName(upper) == null);
}

test "the session list reads newest first and skips what cannot be resumed" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    var sdir = try tmp.dir.openDir(io, "sessions", .{});
    defer sdir.close(io);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);

    var plan = plan_mod.Plan.init(a);
    defer plan.deinit();
    try plan.setSteps(&.{
        .{ .title = "read the code", .status = .completed },
        .{ .title = "write the module", .status = .pending },
    });

    const stamp: i64 = 1_700_000_000;
    const newest = try newId(io, a);
    defer a.free(newest);
    var newest_messages = [_]Message{.{ .role = "user", .content = "  Fix\n\tthe   build  ", .reasoning_content = null, .tool_calls = null, .tool_call_id = null }};
    const newest_path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ sessions, newest });
    defer a.free(newest_path);
    try save(io, a, newest_path, &newest_messages, &plan);

    const middle = try newId(io, a);
    defer a.free(middle);
    var middle_messages = [_]Message{
        .{ .role = "user", .content = "second question", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
        .{ .role = "assistant", .content = "answer", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
    };
    const middle_path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ sessions, middle });
    defer a.free(middle_path);
    try save(io, a, middle_path, &middle_messages, &plan);

    const empty = try newId(io, a);
    defer a.free(empty);
    const empty_path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ sessions, empty });
    defer a.free(empty_path);
    try save(io, a, empty_path, &.{}, &plan);

    // Older schema, corrupt snapshot and a child snapshot: none of them is a
    // session this build can offer.
    const stale = try newId(io, a);
    defer a.free(stale);
    const stale_name = try std.fmt.allocPrint(a, "{s}.json", .{stale});
    defer a.free(stale_name);
    try sdir.writeFile(io, .{ .sub_path = stale_name, .data = "{\"version\":3,\"workspace\":\"/w\",\"messages\":[],\"plan\":[]}" });

    const broken = try newId(io, a);
    defer a.free(broken);
    const broken_name = try std.fmt.allocPrint(a, "{s}.json", .{broken});
    defer a.free(broken_name);
    try sdir.writeFile(io, .{ .sub_path = broken_name, .data = "{" });

    const child_name = try std.fmt.allocPrint(a, "{s}-s1.json", .{newest});
    defer a.free(child_name);
    try sdir.writeFile(io, .{ .sub_path = child_name, .data = "{\"version\":4,\"workspace\":\"/w\",\"messages\":[],\"plan\":[],\"child\":null}" });

    // Distinct write times, newest first.
    const newest_name = try std.fmt.allocPrint(a, "{s}.json", .{newest});
    defer a.free(newest_name);
    const middle_name = try std.fmt.allocPrint(a, "{s}.json", .{middle});
    defer a.free(middle_name);
    const empty_name = try std.fmt.allocPrint(a, "{s}.json", .{empty});
    defer a.free(empty_name);
    try sdir.setTimestamps(io, newest_name, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds((stamp + 3) * std.time.ns_per_s) } });
    try sdir.setTimestamps(io, middle_name, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds((stamp + 2) * std.time.ns_per_s) } });
    try sdir.setTimestamps(io, empty_name, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds((stamp + 1) * std.time.ns_per_s) } });
    // The unreadable files are older still, so a one-item listing reads the
    // newest session rather than one of them.
    try sdir.setTimestamps(io, stale_name, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds((stamp - 10) * std.time.ns_per_s) } });
    try sdir.setTimestamps(io, broken_name, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds((stamp - 20) * std.time.ns_per_s) } });

    var listing = try list(io, a, sessions, 10);
    defer listing.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), listing.skipped);
    try std.testing.expectEqual(@as(usize, 3), listing.items.len);
    try std.testing.expectEqualStrings(newest, listing.items[0].id);
    try std.testing.expectEqualStrings("Fix the build", listing.items[0].title);
    try std.testing.expectEqual(@as(usize, 1), listing.items[0].messages);
    try std.testing.expectEqual(stamp + 3, listing.items[0].modified);
    try std.testing.expectEqualStrings(middle, listing.items[1].id);
    try std.testing.expectEqualStrings("second question", listing.items[1].title);
    try std.testing.expectEqual(@as(usize, 2), listing.items[1].messages);
    try std.testing.expectEqualStrings(empty, listing.items[2].id);
    try std.testing.expectEqualStrings("", listing.items[2].title);

    // Only the newest file is read when the caller asks for one, so a broken
    // older snapshot is not counted among the skips.
    var limited = try list(io, a, sessions, 1);
    defer limited.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), limited.items.len);
    try std.testing.expectEqual(@as(usize, 0), limited.skipped);

    // A workspace with no saved session yet has an empty listing, not an error.
    const absent = try std.fs.path.join(a, &.{ root, "absent" });
    defer a.free(absent);
    var none = try list(io, a, absent, 10);
    defer none.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
    try std.testing.expectEqual(@as(usize, 0), none.skipped);
}

test "a listing counts the messages it does not read" {
    const a = std.testing.allocator;
    // A checkpoint holds calls, results and reasoning far larger than anything
    // a list shows; they are stepped over, and only the count and the first
    // question come out of it.
    const data =
        "{\"version\":4,\"workspace\":\"/w\",\"messages\":[" ++
        "{\"role\":\"user\",\"content\":null}," ++
        "{\"role\":\"user\",\"content\":\"line\\nnext\"}," ++
        "{\"role\":\"assistant\",\"content\":\"answer\",\"reasoning_content\":\"why\"," ++
        "\"tool_calls\":[{\"id\":\"1\",\"name\":\"bash\",\"arguments\":\"{}\"}]}," ++
        "{\"role\":\"tool\",\"tool_call_id\":\"1\"," ++
        "\"tool_result\":{\"output\":\"ok\",\"is_error\":false,\"exit_code\":0}}" ++
        "],\"plan\":[{\"title\":\"step\",\"status\":\"pending\"}],\"child\":null}";
    const summary = try summarize(a, "0123456789abcdef0123456789abcdef", 7, data);
    defer a.free(summary.id);
    defer a.free(summary.title);
    try std.testing.expectEqual(@as(usize, 4), summary.messages);
    try std.testing.expectEqualStrings("line next", summary.title);

    // A question that says nothing is passed over for the next one, and a
    // snapshot of another schema is not offered at all.
    const latter =
        "{\"version\":4,\"workspace\":\"/w\"," ++
        "\"messages\":[{\"role\":\"user\",\"content\":\"   \"},{\"role\":\"user\",\"content\":\"real one\"}]," ++
        "\"plan\":[]}";
    const found = try summarize(a, "0123456789abcdef0123456789abcdef", 7, latter);
    defer a.free(found.id);
    defer a.free(found.title);
    try std.testing.expectEqualStrings("real one", found.title);
    try std.testing.expectEqual(@as(usize, 2), found.messages);
    try std.testing.expectError(error.UnsupportedSessionVersion, summarize(
        a,
        "0123456789abcdef0123456789abcdef",
        7,
        "{\"version\":3,\"messages\":[]}",
    ));
    try std.testing.expectError(error.InvalidSessionSnapshot, summarize(
        a,
        "0123456789abcdef0123456789abcdef",
        7,
        "{\"version\":4}",
    ));
}

test "a session title is one short line of plain text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);

    const id = try newId(io, a);
    defer a.free(id);
    var filler: [100]u8 = undefined;
    @memset(&filler, 'x');
    const content = try std.mem.concat(a, u8, &.{ "hello\n\x1b[31mworld\x1b[0m ", &filler });
    defer a.free(content);
    var messages = [_]Message{.{ .role = "user", .content = content, .reasoning_content = null, .tool_calls = null, .tool_call_id = null }};
    var plan = plan_mod.Plan.init(a);
    defer plan.deinit();
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ sessions, id });
    defer a.free(path);
    try save(io, a, path, &messages, &plan);

    var listing = try list(io, a, sessions, 10);
    defer listing.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), listing.items.len);
    const title = listing.items[0].title;
    try std.testing.expect(std.mem.startsWith(u8, title, "hello world x"));
    try std.testing.expect(std.mem.endsWith(u8, title, "…"));
    try std.testing.expect(std.mem.indexOfScalar(u8, title, 0x1b) == null);
    try std.testing.expectEqual(max_title_codepoints + 1, try std.unicode.utf8CountCodepoints(title));
}

test "ages read as the shortest span that says them" {
    const a = std.testing.allocator;
    const now: i64 = 1_700_000_000;
    const cases = [_]struct { ago: i64, expected: []const u8 }{
        .{ .ago = 0, .expected = "just now" },
        .{ .ago = 59, .expected = "just now" },
        .{ .ago = 60, .expected = "1m ago" },
        .{ .ago = 3599, .expected = "59m ago" },
        .{ .ago = 3600, .expected = "1h ago" },
        .{ .ago = 2 * 86400, .expected = "2d ago" },
        .{ .ago = 40 * 86400, .expected = "1mo ago" },
        .{ .ago = 400 * 86400, .expected = "1y ago" },
        // A clock that moved backwards still reads as something.
        .{ .ago = -120, .expected = "just now" },
    };
    for (cases) |case| {
        const label = try ageLabel(a, now, now - case.ago);
        defer a.free(label);
        try std.testing.expectEqualStrings(case.expected, label);
    }
}
