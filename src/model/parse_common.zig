//! Parsing both wire protocols have in common, and the shared wire types.
//!
//! `openai.zig` and `anthropic.zig` read answers whose members differ only in
//! spelling: a string field, a usage counter, the calls a reply makes, the
//! reason it stopped. What is identical lives here, so the two readers differ
//! where the protocols differ — the mapping of content blocks — and nowhere
//! else. Everything here works on an already-parsed `std.json.Value`, so a
//! response body is parsed once and read from that one tree.
//!
//! The message, tool-call and tool-result types also live here: they are what
//! both protocols carry, and what `model/`, `tools/` and `state/` need without
//! any of them importing another.
const std = @import("std");

/// A string member, or `error.InvalidResponse` for a member that is missing or
/// not a string. The name of the error is what both parsers have always
/// reported for a reply that does not shape up.
pub fn stringField(value: std.json.Value, key: []const u8) ![]const u8 {
    if (value != .object) return error.InvalidResponse;
    return stringValue(value.object.get(key)) orelse error.InvalidResponse;
}

/// A string held by a value, or null when the value is absent or not a string.
pub fn stringValue(value: ?std.json.Value) ?[]const u8 {
    const held = value orelse return null;
    if (held != .string) return null;
    return held.string;
}

/// One nonnegative integer counter of a usage object, or null when it is
/// missing or malformed. Missing counters are zero, never estimates.
pub fn usageCounter(object: std.json.Value, name: []const u8) ?u64 {
    if (object != .object) return null;
    const value = object.object.get(name) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

/// Whether a role carries the request's standing instructions rather than the
/// conversation. Both protocols hoist such text out of the thread: the
/// Responses API reads it from `instructions`, the Messages API from `system`.
pub fn carriesInstructions(role: []const u8) bool {
    return std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer");
}

/// A tool call as both protocols report it. The id is the call's own (a
/// `call_id` for Responses, a block `id` for Messages) and is what a result
/// names; `arguments` is always the call's input as a JSON object's text.
pub const ToolCallData = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,

    pub fn deinit(self: ToolCallData, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.arguments);
    }
};

/// The name `ccr` gives a cached entry: twelve hex characters, drawn at random
/// so two entries of one run cannot collide.
pub const ccr_id_len: usize = 12;
pub const CcrId = [ccr_id_len]u8;

/// How many bytes of a tool result are kept inline before the output cache
/// takes over; the cache and a search budget share this one ceiling.
pub const max_output_bytes: usize = 8 * 1024;

/// A silent tool returns an empty output string; status carries its outcome.
pub const no_output = "";

/// Serialize the complete result, including the CCR identity, for the model.
pub fn formatToolOutput(allocator: std.mem.Allocator, result: ToolResult) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, result, .{});
}

/// The shape of a tool result: the text a tool hands the agent, how the call
/// ended, and the JSON object the model receives. Nothing is cleaned, clipped
/// or cached here; a tool's text is the tool's own answer.
pub const ToolResult = struct {
    output: []const u8 = "",
    is_error: bool,
    exit_code: ?u8 = null,
    timed_out: bool = false,
    /// The signal that ended the program, for a tool that ran one: a name from
    /// the table in `util/signals.zig`, never owned and never freed with the
    /// result. Null for a tool that ran nothing and for a program that chose
    /// its own exit status.
    termination: ?[]const u8 = null,
    /// The entry this content stands for, when it stands for one: `ccr` names
    /// the entry it just wrote, in place of a body too long to hand over.
    ccr_id: ?CcrId = null,

    /// A tool response is a single JSON object, not a status header and body.
    pub fn jsonStringify(self: ToolResult, jw: anytype) !void {
        try jw.write(.{
            .output = self.output,
            .is_error = self.is_error,
            .exit_code = self.exit_code,
            .timed_out = self.timed_out,
            .termination = self.termination,
            .ccr_id = if (self.ccr_id) |*id| @as(?[]const u8, id) else null,
        });
    }

    pub fn deinit(self: ToolResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

/// A result from text the caller already owns and hands over: the text becomes
/// the content unchanged, so only the status is added.
pub fn ownedResult(content: []u8, status: ToolResult) ToolResult {
    var result = status;
    result.output = content;
    return result;
}

pub fn toolError(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !ToolResult {
    return .{ .output = try std.fmt.allocPrint(allocator, fmt, args), .is_error = true };
}

/// What a carried file is, for the protocols that spell their parts by kind
/// and for the placeholder the text writes.
pub const Kind = enum { image, audio, video };

/// What a media type names: the kind of file it describes, read off its
/// prefix.
pub fn kindOf(media_type: []const u8) Kind {
    if (std.mem.startsWith(u8, media_type, "audio/")) return .audio;
    if (std.mem.startsWith(u8, media_type, "video/")) return .video;
    return .image;
}

/// Which kinds of media this conversation may carry, as the configuration
/// resolved them: images are offered by default everywhere, while audio and
/// video follow the model — the full-modality backends (MiMo and kin) take
/// them and no other endpoint does. Every kind is a switch of its own the
/// settings can turn off or on against that default.
///
/// A kind that is off is refused where it would be carried: a file named in a
/// prompt is left unattached with the reason in the text, and the tool that
/// reads one of that kind is not offered and refuses the call.
pub const Caps = struct {
    image: bool = true,
    audio: bool = false,
    video: bool = false,

    /// Whether a file of this kind may be attached.
    pub fn enabled(self: Caps, kind: Kind) bool {
        return switch (kind) {
            .image => self.image,
            .audio => self.audio,
            .video => self.video,
        };
    }
};

/// One file a message carries, in the shape both protocols send: the file's
/// bytes as base64, and the media type its magic bytes named. It began as
/// images alone and now carries audio and video as well; the kind travels in
/// the media type rather than in a field of its own. All three strings are
/// owned by the allocator that frees the message.
pub const Media = struct {
    /// The media type the magic bytes named: `image/png`, `audio/wav`,
    /// `video/mp4` and kin. The extension that pointed at the file is not
    /// trusted with this.
    media_type: []const u8,
    /// The file's bytes as base64: the standard alphabet, padded, on one
    /// line. Each protocol wraps this its own way.
    data: []const u8,
    /// The file's name without its directory: what the placeholder in the
    /// text and the terminal name it by.
    name: []const u8,
    /// How many bytes the file held before the encoding above.
    bytes: usize,

    /// What this file is, read off the media type the magic bytes named.
    pub fn kind(self: Media) Kind {
        return kindOf(self.media_type);
    }

    pub fn deinit(self: Media, allocator: std.mem.Allocator) void {
        allocator.free(self.media_type);
        allocator.free(self.data);
        allocator.free(self.name);
    }

    /// A copy whose strings belong to `allocator`.
    pub fn dupe(self: Media, allocator: std.mem.Allocator) !Media {
        const media_type = try allocator.dupe(u8, self.media_type);
        errdefer allocator.free(media_type);
        const data = try allocator.dupe(u8, self.data);
        errdefer allocator.free(data);
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        return .{ .media_type = media_type, .data = data, .name = name, .bytes = self.bytes };
    }
};

/// One message of the conversation, in the common shape both protocols reduce
/// to. `response_items` is the reply's own items, exactly as the server sent
/// them; `content`, `reasoning_content` and `tool_calls` are the summary the
/// terminal and the tool loop read.
pub const Message = struct {
    role: []const u8,
    content: ?[]const u8,
    reasoning_content: ?[]const u8,
    tool_calls: ?[]ToolCallData,
    tool_call_id: ?[]const u8,
    /// The reply's own items, exactly as the server sent them: Responses output
    /// items with their encrypted reasoning, or Messages content blocks with
    /// their signed thinking. Replaying them keeps the turn as the model wrote
    /// it; `content`, `reasoning_content` and `tool_calls` are the summary the
    /// terminal and the tool loop read.
    response_items: ?[]const u8 = null,
    /// Sole owner of tool output and execution metadata; content stays null.
    tool_result: ?ToolResult = null,
    /// The tool result as the model takes it: `formatToolOutput` of
    /// `tool_result`, rendered once when the message was recorded or read
    /// back. Request building replays this instead of serializing and
    /// escaping every past result again on every turn. No file carries it —
    /// `jsonStringify` writes the stored schema only, and a message read
    /// back renders its own copy.
    tool_result_json: ?[]const u8 = null,
    /// The media attached to this message: the `[image: name]`, `[audio:
    /// name]` and `[video: name]` placeholders in `content` name them for the
    /// terminal, and this carries the bytes the protocols send. Only a user
    /// message that named media files has any; the field is absent from
    /// snapshots written before it existed and reads as null. The name is
    /// what it began with — images alone — and stays `images` because that is
    /// the key the session schema writes and reads.
    images: ?[]Media = null,

    /// The stored schema and nothing more: `tool_result_json` is this
    /// process's rendering, rebuilt when a message is read back, and no
    /// snapshot or compression file grows by it.
    pub fn jsonStringify(self: Message, jw: anytype) !void {
        try jw.write(.{
            .role = self.role,
            .content = self.content,
            .reasoning_content = self.reasoning_content,
            .tool_calls = self.tool_calls,
            .tool_call_id = self.tool_call_id,
            .response_items = self.response_items,
            .tool_result = self.tool_result,
            .images = self.images,
        });
    }

    pub fn deinit(self: Message, allocator: std.mem.Allocator) void {
        if (self.content) |c| allocator.free(c);
        if (self.tool_result) |result| result.deinit(allocator);
        if (self.tool_result_json) |rendered| allocator.free(rendered);
        if (self.images) |images| {
            for (images) |image| image.deinit(allocator);
            allocator.free(images);
        }
        if (self.reasoning_content) |c| allocator.free(c);
        if (self.tool_calls) |calls| {
            for (calls) |call| call.deinit(allocator);
            allocator.free(calls);
        }
        if (self.tool_call_id) |id| allocator.free(id);
        if (self.response_items) |items| allocator.free(items);
    }
};

/// The tool calls of one reply, collected as they are read and owned by the
/// caller's allocator.
///
/// Call ids must be unique within a reply: a result names the call it answers,
/// and two calls under one id would leave that answer ambiguous. The ids seen
/// so far are held in a set, so a reply with many calls costs one lookup each
/// rather than a scan of every call before it.
pub const CallCollector = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList(ToolCallData) = .empty,
    seen: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) CallCollector {
        return .{ .allocator = allocator, .seen = .init(allocator) };
    }

    /// Release every call collected so far. Used on the error path, where the
    /// partial reply is not handed on.
    pub fn deinit(self: *CallCollector) void {
        for (self.calls.items) |call| call.deinit(self.allocator);
        self.calls.deinit(self.allocator);
        self.seen.deinit();
    }

    /// Whether a call with this id was already collected.
    pub fn has(self: *const CallCollector, id: []const u8) bool {
        return self.seen.contains(id);
    }

    /// How many calls have been collected.
    pub fn count(self: *const CallCollector) usize {
        return self.calls.items.len;
    }

    /// Collect one call whose arguments are already the JSON object's text.
    pub fn add(self: *CallCollector, id: []const u8, name: []const u8, arguments: []const u8) !void {
        if (self.seen.contains(id)) return error.DuplicateCallId;
        const owned_args = try self.allocator.dupe(u8, arguments);
        errdefer self.allocator.free(owned_args);
        try self.addOwned(id, name, owned_args);
    }

    /// Collect one call whose arguments are owned by this collector's
    /// allocator. Ownership moves to the collector on success and stays with
    /// the caller when the call is refused.
    pub fn addOwned(self: *CallCollector, id: []const u8, name: []const u8, arguments: []u8) !void {
        if (self.seen.contains(id)) return error.DuplicateCallId;
        const owned_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned_id);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        // The set's keys are the ids the calls own; both are released by
        // `deinit`, in one pass over the calls.
        try self.seen.put(owned_id, {});
        errdefer _ = self.seen.remove(owned_id);
        try self.calls.append(self.allocator, .{ .id = owned_id, .name = owned_name, .arguments = arguments });
    }

    /// Collect one call whose input arrived as a parsed object. The input is
    /// rendered as the JSON text a call carries only after the id has been
    /// accepted, so a duplicated id is reported before anything is allocated.
    pub fn addInput(self: *CallCollector, id: []const u8, name: []const u8, input: std.json.Value) !void {
        if (self.seen.contains(id)) return error.DuplicateCallId;
        const arguments = try std.json.Stringify.valueAlloc(self.allocator, input, .{});
        errdefer self.allocator.free(arguments);
        try self.addOwned(id, name, arguments);
    }

    /// The calls as the reply hands them over, or null when it made none.
    pub fn finish(self: *CallCollector) !?[]ToolCallData {
        if (self.calls.items.len == 0) return null;
        return try self.calls.toOwnedSlice(self.allocator);
    }
};

/// The reason a reply stopped, as the summary the tool loop reads: a reply the
/// token limit cut off is `length`, one that made calls is `tool_calls`, and
/// one that simply ended is `stop`.
pub fn finishReason(allocator: std.mem.Allocator, truncated: bool, has_calls: bool) ![]u8 {
    return allocator.dupe(u8, if (truncated) "length" else if (has_calls) "tool_calls" else "stop");
}

/// A copy of a parsed document in `arena`, strings included: what is kept past
/// the buffer it was read from has to stop pointing into that buffer.
///
/// An event's own parse borrows the event; the block of it the answer keeps is
/// copied out here, and only it — the rest of the event is free to go.
pub fn cloneValue(arena: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    switch (value) {
        .null, .bool, .integer, .float, .number_string => return value,
        .string => |text| return .{ .string = try arena.dupe(u8, text) },
        .array => |items| {
            var copy: std.json.Array = .init(arena);
            try copy.ensureTotalCapacity(items.items.len);
            for (items.items) |item| try copy.append(try cloneValue(arena, item));
            return .{ .array = copy };
        },
        .object => |fields| {
            var copy: std.json.ObjectMap = .{};
            try copy.ensureTotalCapacity(arena, fields.count());
            var it = fields.iterator();
            while (it.next()) |entry| {
                try copy.put(arena, try arena.dupe(u8, entry.key_ptr.*), try cloneValue(arena, entry.value_ptr.*));
            }
            return .{ .object = copy };
        },
    }
}

/// The recorded items of earlier turns, parsed once and kept.
///
/// A reply is stored as the items the server sent, as a serialized document,
/// and every later request sends those items back. Reading them is what would
/// parse the whole conversation again on every round of a session; the tree is
/// kept here instead, so each recording is parsed the first time it is
/// replayed and never after. The copies held here trade memory for that: one
/// parsed copy of the recorded turns, for as long as the conversation runs.
pub const ItemsCache = struct {
    /// Owns the copies and the trees read out of them.
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    /// The first entry under each hash; entries with one hash chain through
    /// their `next`. A lookup hashes its recording once and walks a chain of
    /// one entry in all but the rare collision, instead of scanning every
    /// recording the conversation has ever replayed.
    index: std.AutoHashMapUnmanaged(u64, usize) = .empty,

    const Entry = struct {
        hash: u64,
        /// The recording as it came; the tree is compared against it on a
        /// lookup, so a recording that changed is parsed again.
        source: []const u8,
        value: std.json.Value,
        /// The next entry under the same hash, when there is one.
        next: ?usize = null,
    };

    pub fn init(allocator: std.mem.Allocator) ItemsCache {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *ItemsCache) void {
        self.arena.deinit();
    }

    /// Forget every parsed recording.
    ///
    /// The conversation that produced them is gone or rebuilt, so no
    /// recording of it will be looked up again; keeping them would hold a
    /// second copy of a conversation that no longer exists. The trees borrow
    /// from the cache's own arena and go with it.
    pub fn clear(self: *ItemsCache) void {
        const backing = self.arena.child_allocator;
        self.arena.deinit();
        self.arena = .init(backing);
        self.entries = .empty;
        self.index = .empty;
    }

    /// The parsed items of one recording: the tree kept from an earlier
    /// request while the recording is unchanged, or a fresh parse kept for the
    /// requests to come. The tree borrows from this cache and outlives any one
    /// request.
    pub fn valueFor(self: *ItemsCache, items: []const u8) !std.json.Value {
        const hash = std.hash.Wyhash.hash(0, items);
        if (self.index.get(hash)) |first| {
            var at = first;
            while (true) {
                const entry = self.entries.items[at];
                if (std.mem.eql(u8, entry.source, items)) return entry.value;
                at = entry.next orelse break;
            }
        }
        const arena = self.arena.allocator();
        const source = try arena.dupe(u8, items);
        errdefer arena.free(source);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, source, .{});
        const at = self.entries.items.len;
        // An entry that could not be linked into the index is one no lookup
        // finds: the next lookup parses the recording again rather than
        // walking a half-linked chain.
        try self.entries.append(arena, .{ .hash = hash, .source = source, .value = value });
        const gop = try self.index.getOrPut(arena, hash);
        self.entries.items[at].next = if (gop.found_existing) gop.value_ptr.* else null;
        gop.value_ptr.* = at;
        return value;
    }
};

/// One recording read through a cache when there is one, and parsed on its own
/// when there is not.
pub fn itemsValue(arena: std.mem.Allocator, cache: ?*ItemsCache, items: []const u8) !std.json.Value {
    if (cache) |cached| return cached.valueFor(items);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, items, .{});
}

test "a recording is parsed once and clear forgets the conversation" {
    const a = std.testing.allocator;
    var cache = ItemsCache.init(a);
    defer cache.deinit();

    const one = "[{\"a\":1}]";
    const two = "[{\"b\":2}]";
    const first = try cache.valueFor(one);
    const second = try cache.valueFor(two);
    try std.testing.expect(first.array.items.ptr != second.array.items.ptr);
    // The same recording brings back the same tree, not a second parse.
    try std.testing.expect(first.array.items.ptr == (try cache.valueFor(one)).array.items.ptr);
    try std.testing.expect(second.array.items.ptr == (try cache.valueFor(two)).array.items.ptr);
    // A changed recording is not the old tree under a new name.
    const changed = "[{\"a\":3}]";
    try std.testing.expect(first.array.items.ptr != (try cache.valueFor(changed)).array.items.ptr);

    // The conversation these came from is cleared: nothing of it is kept,
    // and the lookups after work as the ones before did.
    cache.clear();
    const parsed_again = try cache.valueFor(one);
    try std.testing.expectEqual(@as(i64, 1), parsed_again.array.items[0].object.get("a").?.integer);
    try std.testing.expect(parsed_again.array.items.ptr == (try cache.valueFor(one)).array.items.ptr);
    try std.testing.expectEqual(@as(i64, 2), (try cache.valueFor(two)).array.items[0].object.get("b").?.integer);
}
