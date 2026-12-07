//! The HTTP client: requests, retries, streaming, tracing and usage
//! accounting, speaking whichever protocol the configuration selects.

const std = @import("std");
const search_tools = @import("../tools/mod.zig");
const codex_auth = @import("codex_auth.zig");
const grok_auth = @import("grok_auth.zig");
const trace_mod = @import("../debug/trace.zig");
const anthropic = @import("anthropic.zig");
const provider = @import("provider.zig");
const parse_common = @import("parse_common.zig");
const transient_mod = @import("transient.zig");
const tools_cache = @import("tools_cache.zig");
const Config = @import("config.zig").Config;
const ThinkingMode = @import("config.zig").ThinkingMode;
pub const tool_schema = @import("../tools/schema.zig");
pub const ToolDefinition = tool_schema.ToolDefinition;

test "search registration follows installed backends and advertises renamed filesystem tools" {
    const allocator = std.testing.allocator;
    for ([_]search_tools.SearchBackends{ .{}, .{ .rg = true }, .{ .fd = true }, .{ .rg = true, .fd = true } }) |search| {
        const body = try buildRequestWithToolSelection(allocator, "test", &.{}, 100, .{}, false, search);
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        var names: std.StringHashMap(void) = .init(allocator);
        defer names.deinit();
        for (parsed.value.object.get("tools").?.array.items) |tool| {
            try names.put(tool.object.get("name").?.string, {});
            if (std.mem.eql(u8, tool.object.get("name").?.string, "ls")) {
                const params = tool.object.get("parameters").?.object;
                try std.testing.expectEqual(@as(usize, 0), params.get("required").?.array.items.len);
                const path = params.get("properties").?.object.get("path").?.object;
                try std.testing.expectEqualStrings(".", path.get("default").?.string);
            }
        }
        try std.testing.expect(!names.contains("http_request"));
        for ([_][]const u8{ "read", "write", "edit", "ls", "apply_patch", "web_fetch", "web_search", "ccr_retrieve" }) |name| {
            try std.testing.expect(names.contains(name));
        }
        for ([_][]const u8{ "read_file", "write_file", "edit_file", "list_dir" }) |name| {
            try std.testing.expect(!names.contains(name));
        }
        try std.testing.expectEqual(search.rg, names.contains("rg"));
        try std.testing.expectEqual(!search.rg, names.contains("grep"));
        try std.testing.expectEqual(search.fd, names.contains("fd"));
        try std.testing.expectEqual(!search.fd, names.contains("find"));
    }
}

test "omitted names drop from the startup defaults and search selection still applies" {
    const allocator = std.testing.allocator;
    // The tools a sub-agent must not hold, as agent/prompt.zig names them: it
    // cannot ask the user, announce on a terminal it does not own, move the
    // plan, write the shared memory, or start a run (or compression) of its own.
    const omit = [_][]const u8{ "ask_user", "announce_task", "plan", "memory_save", "subagent", "compress_context" };
    for ([_]search_tools.SearchBackends{ .{}, .{ .rg = true }, .{ .fd = true }, .{ .rg = true, .fd = true } }) |search| {
        const body = try buildRequestWithToolSelection(allocator, "test", &.{}, 100, .{ .omit = &omit }, false, search);
        defer allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        var names: std.StringHashMap(void) = .init(allocator);
        defer names.deinit();
        for (parsed.value.object.get("tools").?.array.items) |tool| {
            try names.put(tool.object.get("name").?.string, {});
        }
        try std.testing.expectEqual(@as(usize, 19), names.count());
        for ([_][]const u8{ "memory_search", "bash", "read", "read_image", "read_audio", "read_video", "write", "edit", "apply_patch", "ls", "web_fetch", "web_search", "json_patch", "report", "ccr_retrieve", "load_skill", "read_skill_resource" }) |name| {
            try std.testing.expect(names.contains(name));
        }
        for (omit) |name| try std.testing.expect(!names.contains(name));
        try std.testing.expectEqual(search.rg, names.contains("rg"));
        try std.testing.expectEqual(!search.rg, names.contains("grep"));
        try std.testing.expectEqual(search.fd, names.contains("fd"));
        try std.testing.expectEqual(!search.fd, names.contains("find"));
    }
}

test "omitted names leave an explicit builtin slice unchanged" {
    const allocator = std.testing.allocator;
    const explicit = [_]ToolDefinition{ tool_schema.read, tool_schema.ask_user };
    const body = try buildRequestWithToolSelection(allocator, "test", &.{}, 100, .{
        .builtin = &explicit,
        .omit = &.{"ask_user"},
    }, false, .{ .rg = true, .fd = true });
    defer allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    for (tools, [_][]const u8{ "read", "ask_user" }) |tool, name| {
        try std.testing.expectEqualStrings(name, tool.object.get("name").?.string);
    }
}

test "tool selection composes runtime subsets and MCP schemas without mutating definitions" {
    const a = std.testing.allocator;
    var selected: std.ArrayList(ToolDefinition) = .empty;
    defer selected.deinit(a);
    try selected.appendSlice(a, &.{ tool_schema.read, tool_schema.grep });
    const extra = [_][]const u8{
        \\{"type":"function","function":{"name":"mcp__a","parameters":{"type":"object","properties":{}}}}
        ,
        \\{"type":"function","name":"mcp__flat","parameters":{"type":"object","properties":{}}}
        ,
    };
    const body = try buildRequestWithToolSelection(a, "test", &.{}, 100, .{ .builtin = selected.items, .extra = &extra }, false, .{ .rg = true, .fd = true });
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), tools.len);
    for (tools, [_][]const u8{ "read", "grep", "mcp__a", "mcp__flat" }) |tool, name| {
        try std.testing.expectEqualStrings(name, tool.object.get("name").?.string);
        try std.testing.expect(!tool.object.get("strict").?.bool);
        try std.testing.expect(tool.object.get("function") == null);
    }
    try std.testing.expectEqualStrings("grep", selected.items[1].name);
    try std.testing.expectEqualStrings("grep", tool_schema.grep.name);
}

test "explicit search definitions are independent of startup availability" {
    const a = std.testing.allocator;
    const definitions = [_]ToolDefinition{ tool_schema.rg, tool_schema.grep, tool_schema.fd, tool_schema.find };
    for ([_]search_tools.SearchBackends{ .{}, .{ .rg = true, .fd = true } }) |search| {
        const body = try buildRequestWithToolSelection(a, "test", &.{}, 100, .{ .builtin = &definitions }, false, search);
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        const registered = parsed.value.object.get("tools").?.array.items;
        try std.testing.expectEqual(definitions.len, registered.len);
        for (registered, definitions) |tool, definition| {
            try std.testing.expectEqualStrings(definition.name, tool.object.get("name").?.string);
            const parameters = try std.json.Stringify.valueAlloc(a, tool.object.get("parameters").?, .{});
            defer a.free(parameters);
            const expected = try std.json.parseFromSlice(std.json.Value, a, definition.parameters_json, .{});
            defer expected.deinit();
            const expected_parameters = try std.json.Stringify.valueAlloc(a, expected.value, .{});
            defer a.free(expected_parameters);
            try std.testing.expectEqualStrings(expected_parameters, parameters);
        }
    }
}

test "tool selection distinguishes omitted empty and MCP-only sets" {
    const a = std.testing.allocator;
    const omitted = try buildRequestWithToolSelection(a, "test", &.{}, 100, null, false, .{});
    defer a.free(omitted);
    const parsed_omitted = try std.json.parseFromSlice(std.json.Value, a, omitted, .{});
    defer parsed_omitted.deinit();
    try std.testing.expect(parsed_omitted.value.object.get("tools") == null);

    const extra = [_][]const u8{
        \\{"name":"mcp__only","parameters":{"type":"object","properties":{}}}
        ,
    };
    for ([_][]const []const u8{ &.{}, &extra }, 0..) |entries, expected_len| {
        const body = try buildRequestWithToolSelection(a, "test", &.{}, 100, .{ .builtin = &.{}, .extra = entries }, false, .{});
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(expected_len, parsed.value.object.get("tools").?.array.items.len);
    }
}

test "a cached tool set serves the same build only while its selection is unchanged" {
    const a = std.testing.allocator;
    var cache: tools_cache.ToolsCache = .init(a);
    defer cache.deinit();
    const x = "{\"name\":\"x\",\"parameters\":{}}";
    const selection: ToolSelection = .{ .omit = &.{"bash"}, .extra = &.{x} };

    const first = try cache.functionsFor(7, selection, .{});
    const same = try cache.functionsFor(7, selection, .{});
    // The second ask of an unchanged selection is the build kept, not a new one.
    try std.testing.expect(first.ptr == same.ptr);

    // What it serves is what the uncached builder builds.
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const expected = try buildFunctions(arena_state.allocator(), selection, .{});
    try std.testing.expectEqual(expected.len, first.len);
    for (expected, first) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
    }
    for (first) |function| try std.testing.expect(!std.mem.eql(u8, function.name, "bash"));
    try std.testing.expect(std.mem.eql(u8, first[first.len - 1].name, "x"));

    // A bumped generation, or a selection that differs in any of its inputs,
    // is answered with a fresh build rather than the stale one.
    const regrown = try cache.functionsFor(8, selection, .{ .rg = true });
    for (regrown) |function| {
        try std.testing.expect(std.mem.eql(u8, function.name, "rg") or !std.mem.eql(u8, function.name, "grep"));
    }
    const unomitted = try cache.functionsFor(8, .{ .extra = &.{x} }, .{ .rg = true });
    var saw_bash = false;
    for (unomitted) |function| {
        if (std.mem.eql(u8, function.name, "bash")) saw_bash = true;
    }
    try std.testing.expect(saw_bash);
    // A generation that moved on rebuilds even for the selection before it.
    try std.testing.expect((try cache.functionsFor(9, selection, .{})).len == (try buildFunctions(arena_state.allocator(), selection, .{})).len);
}

test "tool definitions escape names and descriptions when writing JSON" {
    const a = std.testing.allocator;
    const custom = ToolDefinition{ .name = "custom\"name", .description = "line\n中文", .parameters_json = "{\"type\":\"object\",\"properties\":{}}" };
    const body = try buildRequestWithToolSelection(a, "test", &.{}, 100, .{ .builtin = &.{custom} }, false, .{});
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const tool = parsed.value.object.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings(custom.name, tool.get("name").?.string);
    try std.testing.expectEqualStrings(custom.description, tool.get("description").?.string);
}

/// A tool call as the reply reports it; the shape both protocols read.
pub const ToolCallData = parse_common.ToolCallData;

/// One message of the conversation, in the common shape both protocols reduce
/// to. Defined in `parse_common.zig`, the leaf both `model/` and `tools/` import.
pub const Message = parse_common.Message;

/// Token usage the server reported for one request. Optional because a failed
/// or cut-off request may not carry it.
pub const Usage = struct {
    cache_usage_reported: bool = false,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
};

pub const ApiResponse = struct {
    content: ?[]const u8,
    reasoning_content: ?[]const u8,
    tool_calls: ?[]ToolCallData,
    finish_reason: []const u8,
    response_items: ?[]const u8 = null,
    usage: ?Usage = null,

    pub fn deinit(self: ApiResponse, allocator: std.mem.Allocator) void {
        if (self.content) |c| allocator.free(c);
        if (self.reasoning_content) |c| allocator.free(c);
        if (self.tool_calls) |calls| {
            for (calls) |call| call.deinit(allocator);
            allocator.free(calls);
        }
        allocator.free(self.finish_reason);
        if (self.response_items) |items| allocator.free(items);
    }
};

/// A replacement for the HTTP exchange, used to drive `respond` from tests
/// without a socket. Production clients leave it null and talk to the network.
pub const Transport = struct {
    context: *anyopaque,
    /// Handle one request and return the response body, which it owns.
    send: *const fn (context: *anyopaque, allocator: std.mem.Allocator, request: []const u8) anyerror![]u8,
};

/// Receives text as it streams from a Responses request. `delta` is borrowed
/// from the parser's buffer and must be consumed before returning.
pub const StreamSink = struct {
    context: *anyopaque,
    onText: *const fn (context: *anyopaque, delta: []const u8) void,
    /// The chain of thought, as the server narrates it. Optional: a sink that
    /// shows only the answer leaves it null, and the deltas are dropped.
    ///
    /// This is not the answer, so it does not count as text that has been
    /// shown: a request may still be sent again after reasoning arrived, and
    /// whatever showed it is expected to replace what it had.
    onReasoning: ?*const fn (context: *anyopaque, delta: []const u8) void = null,
};

/// The `Authorization` header of a request: the wire's bearer token when it has
/// one, and nothing at all when the credential travels in a header of its own.
fn authorizationHeader(wire: Client.Wire) std.http.Client.Request.Headers.Value {
    return if (wire.authorization) |value| .{ .override = value } else .{ .omit = {} };
}

/// Attempts a request is given: the first try and four retries.
///
/// A backend shedding load says so for seconds at a time, so the last attempts
/// are the ones that outlast the window; a failure the server repeats five
/// times over fifteen seconds is not one more patience would have fixed.
const max_attempts: usize = 5;

/// How long the first retry waits for the network to settle; every later one
/// waits twice as long again — 1s, 2s, 4s, 8s, and no longer than the cap below
/// unless the server asks for it.
const retry_base_delay_ms: i64 = 1000;

/// The longest wait one retry may take, however long the server says to. A
/// `Retry-After` on a shed request names the queue it wants the client out of
/// and can be minutes; a turn is worth waiting out only so much of it.
const retry_max_delay_ms: i64 = 30_000;

/// How long one request may stay silent before its answer is given up on.
///
/// A backend that takes the request, holds the connection open and then sends
/// nothing at all — a proxy buffering the stream, a queue that never reaches
/// the front — would otherwise hold the turn for as long as the socket stays
/// up: the read that waits for the reply has no deadline of its own.
const stall_timeout_ms: i64 = 10 * std.time.ms_per_min;

/// How often the watch below looks at the clock. The limit is minutes long, so
/// a look every second costs nothing and keeps the overshoot out of sight.
const stall_tick_ms: i64 = std.time.ms_per_s;

/// How much of one response body may be read into memory. The answer to a
/// request is bounded by the tokens it may hold, so a body past this is not a
/// reply: it is a proxy or a gateway sending what it likes, and reading it
/// whole is what would take the process down with it. The read stops one byte
/// past the limit — that byte is what tells a cut body from a whole one — and
/// what lies beyond is never read or held.
const max_response_body_bytes: usize = 32 * 1024 * 1024;

/// Ends a request whose answer has stopped arriving.
///
/// `std.http` reads through `std.Io` operations of its own and takes no
/// deadline for a read, so there is nowhere to hang a timeout on the read
/// itself. What there is, is a second task: this one watches the clock while
/// the request's own thread waits in `poll` on the socket, and shuts the socket
/// down once no byte has arrived for the whole limit. The read then ends the
/// way a connection closed by the far end ends, and the exchange around it
/// reports `error.RequestTimeout` in its place.
///
/// The limit is counted from the last byte rather than from the start of the
/// request: an answer that keeps streaming is a slow one, not a stalled one,
/// and is left alone however long it takes.
const Stall = struct {
    io: std.Io,
    /// The connection the request reads from. Shutting it down is what wakes
    /// the waiting read; it is not closed here, because the request still owns
    /// it and closes it on the way out.
    stream: std.Io.net.Stream,
    /// Set by the watch when it gives up, and read by the retry loop once the
    /// request has failed. Atomic because the two run on different threads.
    expired: *std.atomic.Value(bool),
    /// How long the connection may stay quiet, counted from its last byte.
    idle_ms: i64 = stall_timeout_ms,
    /// How often the clock is looked at, so that a test can watch a limit that
    /// is shorter than a second.
    tick_ms: i64 = stall_tick_ms,
    /// Set by the request whenever bytes arrived.
    bytes: std.atomic.Value(bool) = .init(true),
    /// The flag the person's stop sets, when the request belongs to a turn that
    /// has one: the watch is the one thing that can end a read nobody is going
    /// to answer, and a stopped turn is a read nobody is going to answer.
    abort: ?*const std.atomic.Value(bool) = null,
    /// Set when the shutdown was the person's stop rather than a silence, so
    /// that the retry loop around the request can tell the two apart.
    stopped: ?*std.atomic.Value(bool) = null,
    /// Clear once the request is over: a shutdown must never land on the
    /// connection the next request is given.
    armed: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,

    /// Starts watching `stream`.
    ///
    /// A runtime that cannot run the watch alongside the read leaves the
    /// request waiting as it always did: a deadline is not worth refusing to
    /// send a request over.
    fn watch(self: *Stall) void {
        self.armed.store(true, .release);
        self.future = self.io.concurrent(run, .{self}) catch null;
    }

    /// Stops the watch. The request is over, one way or the other, so a
    /// shutdown from here on could only catch a connection that has already
    /// been handed back to the pool.
    fn stop(self: *Stall) void {
        self.armed.store(false, .release);
        const future = self.future orelse return;
        self.future = null;
        var taken = future;
        taken.cancel(self.io);
    }

    /// Records bytes that arrived: the limit is counted from the last of them.
    fn received(self: *Stall) void {
        self.bytes.store(true, .release);
    }

    /// The watch itself, on its own thread.
    ///
    /// It looks for the person's stop before every tick as well as after it: a
    /// stop is felt in the second it was asked for, and none of the limit below
    /// is owed to a request nobody is waiting for any more.
    fn run(self: *Stall) void {
        var deadline = std.Io.Timestamp.addDuration(std.Io.Timestamp.now(self.io, .awake), .fromMilliseconds(self.idle_ms));
        while (self.armed.load(.acquire)) {
            if (self.stoppedByUser()) return self.stopForUser();
            self.io.sleep(.fromMilliseconds(self.tick_ms), .awake) catch return;
            if (!self.armed.load(.acquire)) return;
            if (self.stoppedByUser()) return self.stopForUser();
            if (!self.ranOut(std.Io.Timestamp.now(self.io, .awake), &deadline)) continue;
            self.expired.store(true, .release);
            self.stream.shutdown(self.io, .both) catch {};
            return;
        }
    }

    /// Whether the person stopped the turn this request belongs to. A request
    /// without a turn to stop — a test, a one-shot call — has no flag and is
    /// never stopped this way.
    fn stoppedByUser(self: *Stall) bool {
        const flag = self.abort orelse return false;
        return flag.load(.acquire);
    }

    /// End the request in flight because it was stopped: the reason is recorded
    /// where the retry loop around the request reads it, and the connection is
    /// shut down under the read the request is waiting in.
    fn stopForUser(self: *Stall) void {
        self.recordStop();
        self.stream.shutdown(self.io, .both) catch {};
    }

    /// Records the stop where the retry loop reads it. Kept apart from the
    /// shutdown so the decision can be tested without a connection to shut.
    fn recordStop(self: *Stall) void {
        if (self.stopped) |stopped| stopped.store(true, .release);
    }

    /// Whether the limit has run out by `now`, which is where the decision to
    /// give up on the connection is made.
    ///
    /// Bytes that arrived since the last look buy the request another limit's
    /// worth of patience, so the answer this gives up on is one that has
    /// stopped rather than one that is slow.
    fn ranOut(self: *Stall, now: std.Io.Timestamp, deadline: *std.Io.Timestamp) bool {
        if (self.bytes.swap(false, .acq_rel)) {
            deadline.* = std.Io.Timestamp.addDuration(now, .fromMilliseconds(self.idle_ms));
            return false;
        }
        // A moment is in the past once no time is left before it.
        return std.Io.Timestamp.durationTo(deadline.*, now).nanoseconds >= 0;
    }
};

/// Forwards deltas to the caller's sink and remembers whether any of them got
/// through. The answer is painted as it arrives, so a retry is only safe while
/// this says nothing has been shown yet.
const Delivery = struct {
    target: StreamSink,
    shown: bool = false,

    fn sink(self: *Delivery) StreamSink {
        return .{ .context = self, .onText = onText, .onReasoning = onReasoning };
    }

    fn onText(context: *anyopaque, delta: []const u8) void {
        const self: *Delivery = @ptrCast(@alignCast(context));
        self.shown = true;
        self.target.onText(self.target.context, delta);
    }

    /// Reasoning is passed on but does not count as shown: it is narration, and
    /// a request that failed after some of it has no answer to duplicate yet.
    fn onReasoning(context: *anyopaque, delta: []const u8) void {
        const self: *Delivery = @ptrCast(@alignCast(context));
        const target = self.target.onReasoning orelse return;
        target(self.target.context, delta);
    }
};

/// What a streaming exchange accumulates while its events arrive: the terminal
/// reply a Responses stream sends outright, or the message a Messages stream has
/// to be assembled into from its deltas.
const StreamState = struct {
    /// Set by the terminal Responses event, which carries the whole reply as
    /// its `response` object. It is kept as the document it arrived as: the
    /// reply is read from that one tree, not re-encoded and parsed again.
    completed: ?std.json.Value = null,
    /// The blocks and counters of a Messages stream.
    messages: anthropic.Stream,
    /// What one event's parse needs, emptied before the next event. An event's
    /// JSON is a document per delta, and a long answer sends thousands of
    /// them: an allocation per event is allocator churn a stream never needs.
    scratch: std.heap.ArenaAllocator,
    /// Where the terminal reply is copied to outlive the event it arrived in.
    kept: std.heap.ArenaAllocator,

    fn init(allocator: std.mem.Allocator) StreamState {
        return .{
            .messages = .init(allocator),
            .scratch = .init(allocator),
            .kept = .init(allocator),
        };
    }

    fn deinit(self: *StreamState) void {
        self.messages.deinit();
        self.scratch.deinit();
        self.kept.deinit();
    }
};

/// Whether the attempt that just failed may be repeated: the failure has to be
/// one the network or the server can recover from on their own, no answer text
/// may have reached the screen, and an attempt has to be left.
fn shouldRetry(attempt: usize, shown: bool, transient: bool) bool {
    return transient and !shown and attempt + 1 < max_attempts;
}

/// Whether the stream already carries its whole reply: a Responses stream is
/// handed it in the terminal event, a Messages stream once its message stopped
/// or named the reason it stopped. What arrives after that is a next event
/// nobody needs to read to know this reply is complete.
fn streamSettled(protocol: provider.Protocol, state: *const StreamState) bool {
    return switch (protocol) {
        .responses => state.completed != null,
        .messages => state.messages.stopped or state.messages.stop_reason != null,
    };
}

/// Connection failures that say the transport failed, not the request: a pooled
/// connection the server had already closed, a reset, a timeout, a network that
/// went away, a name that no nameserver answered for. A URL that does not parse,
/// a certificate that does not verify, or a name that does not exist would fail
/// the same way however often it is sent, and is not here.
///
/// `WriteFailed` and `ReadFailed` belong here as well: they are the only names
/// the buffered writer and reader interfaces offer, so the reason a socket
/// write or read failed arrives under one of them.
fn isTransientNetworkError(err: anyerror) bool {
    return switch (err) {
        error.HttpConnectionClosing, // the keep-alive connection was closed under us
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.WriteFailed,
        error.ReadFailed,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.NetworkSubsystemFailed,
        // Every nameserver in /etc/resolv.conf went unanswered in time — a
        // wireless network still coming up, a roaming access point, a router
        // that stopped answering. The name is resolved again on the retry, so
        // one bad lookup does not cost the turn; `UnknownHostName` is absent
        // because a name that does not exist stays missing however often it is
        // looked up.
        error.NameServerFailure,
        => true,
        else => false,
    };
}

/// The reason the socket itself failed, when the interface could only say that
/// something did.
///
/// A buffered writer reports every failure as `WriteFailed` and a reader as
/// `ReadFailed`; the errno — a reset, a pipe the peer closed, a timeout — is
/// kept on the connection that owns the socket. Reading it back is what lets a
/// caller unwind from a poisoned keep-alive connection in the same breath as
/// from a reset, and what makes the reported error say what happened.
///
/// Anything else is passed through untouched: an error that came from an
/// allocating writer is out of memory, not the socket's, and the connection's
/// stale record must not be mistaken for it.
fn transportError(req: *const std.http.Client.Request, err: anyerror) anyerror {
    const connection = req.connection orelse return err;
    return switch (err) {
        error.WriteFailed => connection.stream_writer.err orelse err,
        error.ReadFailed => connection.stream_reader.err orelse err,
        else => err,
    };
}

/// Statuses that say the server was busy or briefly broken rather than that the
/// request was wrong: sending the same request again can work.
fn isTransientStatus(status: std.http.Status) bool {
    return switch (@backingInt(status)) {
        408, 429, 500, 502, 503, 504 => true,
        else => false,
    };
}

/// Whether a failure is one the network or the server can recover from on
/// its own. The codes, the words and the error types both protocols use for
/// it live in `transient.zig`, where that judgment is made in one place and
/// read from whichever shape a protocol's failure arrives in.
const isTransientErrorCode = transient_mod.isTransientErrorCode;
const isTransientErrorText = transient_mod.isTransientErrorText;
const isTransientErrorBody = transient_mod.isTransientErrorBody;
const containsIgnoreCase = transient_mod.containsIgnoreCase;
const looksLikeHtml = transient_mod.looksLikeHtml;

/// The delay a `Retry-After` header asks for, in milliseconds.
///
/// Only the delta-seconds form is read. It is the one a request refused for
/// being too early to serve carries; the HTTP-date form describes a scheduled
/// downtime, which is not something a turn waits out.
fn parseRetryAfter(value: []const u8) ?i64 {
    const seconds = std.fmt.parseInt(i64, std.mem.trim(u8, value, " \t"), 10) catch return null;
    if (seconds <= 0) return null;
    // A header the far end controls must not overflow the multiplication
    // below: a wait this client would cap anyway is answered as the cap.
    if (seconds > retry_max_delay_ms / 1000) return retry_max_delay_ms;
    return seconds * 1000;
}

/// How long to wait before the attempt after `attempt`, or the server's own
/// word for it when the answer gave one, capped so no turn stalls on it.
fn retryDelayMs(attempt: usize, server_hint_ms: ?i64) i64 {
    const backoff = retry_base_delay_ms * (@as(i64, 1) << @intCast(attempt));
    return @min(@max(server_hint_ms orelse backoff, 0), retry_max_delay_ms);
}

/// The `/models` URL. The Codex backend requires the version parameter and
/// answers with the models a client of that version may use.
fn modelsUrl(allocator: std.mem.Allocator, base: []const u8, version: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}?client_version={s}", .{ base, version });
}

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    http_client: std.http.Client,
    api_key: []const u8,
    codex_auth_path: ?[]const u8 = null,
    /// The Grok subscription's sign-in: where its device-code credentials
    /// live, the accounts service that issued them, and where their usage is
    /// read from. Set only for the `grok` preset, in place of an API key.
    grok_auth_path: ?[]const u8 = null,
    grok_auth_issuer: ?[]const u8 = null,
    grok_quota_url: ?[]const u8 = null,
    /// Standard Responses reasoning effort, sent as the outer-level
    /// `reasoning.effort` for every provider, not only for Codex.
    reasoning_effort: ?[]const u8 = null,
    /// Whether the `reasoning` object asks for a narrated summary as well
    /// (`reasoning.summary: "auto"`). The OpenAI API and the Codex backend are
    /// the two that need the request to say so before they stream anything a
    /// reader can follow; DeepSeek narrates its own reasoning text unasked, and
    /// a generic compatible endpoint is not sent a member it may not define.
    reasoning_summary: bool = false,
    /// The Codex backend's fast mode. Only that backend understands its values,
    /// so every other provider omits the field.
    service_tier: ?[]const u8 = null,
    /// Whether the request asks the backend to think, sent as the outer-level
    /// `thinking` member. The presets decide the default; see `ThinkingMode`.
    thinking: ThinkingMode = .omit,
    /// The version reported to the Codex backend's `/models`; null uses
    /// `codex_auth.client_version`. Model discovery is the only thing it
    /// decides — the request itself carries no version.
    codex_client_version: ?[]const u8 = null,
    /// Borrowed from Config, with the same lifetime as model and the fields above.
    prompt_cache_retention: ?[]const u8 = null,
    credentials: ?codex_auth.Credentials = null,
    grok_credentials: ?grok_auth.Credentials = null,
    base_url: []const u8,
    model: []const u8,
    max_tokens: u32,
    /// Which wire protocol this client speaks: the Responses API, or the
    /// Anthropic Messages API. It decides the path, the credential header, and
    /// how a request and its answer are shaped; the retry, tracing and usage
    /// accounting around it are shared.
    protocol: provider.Protocol = .responses,
    /// The last HTTP-level failure, kept rather than printed when it happens.
    /// A request runs while the progress animation owns the terminal's line:
    /// a message written from in here would be glued onto a frame and then
    /// erased by the next one. Whoever stops the animation reports it instead.
    http_error: ?[]u8,
    /// Whether the last response's status was one a retry may fix. Written by
    /// the exchange and read by the retry loop around it; nothing else uses it.
    retryable_status: bool = false,
    /// How long the last failure's `Retry-After` asked to wait, in
    /// milliseconds. Null when the answer did not say, which leaves the retry
    /// loop its own backoff.
    retry_after_ms: ?i64 = null,
    /// The status of the last exchange the server answered with a failure.
    ///
    /// A 401 is the one case the client can repair rather than report: the
    /// token it sent is no longer one the backend accepts, and the refresh
    /// token in the credential file can buy another. Nothing else reads this.
    last_status: ?std.http.Status = null,
    /// Set when the attempt failed on the socket rather than on the request.
    ///
    /// A buffered writer says only `WriteFailed` and a reader only `ReadFailed`,
    /// so the name that comes back is not enough to tell a dead keep-alive
    /// connection from anything else, and the reason behind it — a reset, a
    /// socket the peer had closed, a timeout — differs by platform. What makes
    /// such a failure a transport failure is that it came off the connection at
    /// all, which is what this records.
    socket_failure: bool = false,
    /// Set by the watch that bounds a silent request, once it has given up on
    /// the connection and shut it down. Written from the watch's own thread
    /// while the request reads, so it is atomic; the retry loop around the
    /// request reads it once, and reports `error.RequestTimeout` for it.
    stall_expired: std.atomic.Value(bool) = .init(false),
    /// The flag that says the person stopped the work, set by the agent before
    /// every request and read by the watch below.
    ///
    /// A request waits on a socket for as long as the backend takes, and that
    /// wait is not a boundary a stopped turn can be noticed at: cancelling the
    /// task only asks it to stop, and it cannot act on the request until the
    /// read it is inside returns. Only shutting the connection down ends it,
    /// which is what the watch does when this flag is set.
    stop_flag: ?*const std.atomic.Value(bool) = null,
    /// Set by the watch when the connection was shut down for that reason, and
    /// read once by the retry loop: a stop outranks a silence, and a stopped
    /// request is not sent again.
    stopped: std.atomic.Value(bool) = .init(false),
    search: search_tools.SearchBackends = .{},
    /// Borrowed definitions; callers may replace this slice between requests.
    /// The slice and its strings must remain valid for each request's duration.
    builtin_tools: ?[]const ToolDefinition = null,
    /// Names dropped from the startup default set, for a role that must not
    /// have every tool. Ignored when `builtin_tools` is set, because an
    /// explicit slice is used unchanged.
    builtin_omit: []const []const u8 = &.{},
    /// Bumped to say the tool world changed under the client — a reloaded MCP
    /// registry, a swapped definition list — so the built tool set is stale.
    /// Anything else is noticed by comparing the selection's own content.
    tools_generation: u64 = 0,
    /// The tool set as it was last built, reused while the selection that
    /// produced it is unchanged. `init` sets it; a client built without one
    /// simply builds its tools for every request.
    tools_cache: ?tools_cache.ToolsCache = null,
    /// The recorded turns of this conversation, parsed once and kept. A
    /// request replays every earlier turn, and parsing each recording again on
    /// every round would parse the whole history again, per request.
    items_cache: ?parse_common.ItemsCache = null,
    /// Set only by tests; see `Transport`.
    transport: ?Transport = null,
    /// Where a debug run records what was sent and what came back. Null unless
    /// the run was started with `--debug`.
    trace: ?*trace_mod.Recorder = null,
    /// Which agent and which request of the turn the next exchange belongs to.
    /// The agent sets it before every call, so one trace can hold a whole tree.
    trace_ctx: trace_mod.Ctx = .{},
    /// Strict server-reported totals for the current query; never estimates.
    input_tokens: std.atomic.Value(u64) = .init(0),
    output_tokens: std.atomic.Value(u64) = .init(0),
    total_tokens: std.atomic.Value(u64) = .init(0),
    cached_tokens: std.atomic.Value(u64) = .init(0),
    cache_usage_reports: std.atomic.Value(u64) = .init(0),
    reasoning_tokens: std.atomic.Value(u64) = .init(0),
    requests: std.atomic.Value(u64) = .init(0),
    usage_reports: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Config) Client {
        return .{
            .allocator = allocator,
            .io = io,
            .http_client = .{ .allocator = allocator, .io = io },
            .api_key = config.api_key,
            .codex_auth_path = config.codex_auth_path,
            .grok_auth_path = config.grok_auth_path,
            .grok_auth_issuer = config.grok_auth_issuer,
            .grok_quota_url = config.grok_quota_url,
            .reasoning_effort = config.reasoning_effort,
            .reasoning_summary = switch (config.provider orelse .openai) {
                .openai, .codex => true,
                else => false,
            },
            .service_tier = config.service_tier,
            .thinking = config.thinking,
            .codex_client_version = config.codex_client_version,
            .prompt_cache_retention = config.prompt_cache_retention,
            .base_url = config.base_url,
            .model = config.model,
            .max_tokens = config.max_tokens,
            .protocol = config.protocol,
            .http_error = null,
            .tools_cache = tools_cache.ToolsCache.init(allocator),
            .items_cache = parse_common.ItemsCache.init(allocator),
        };
    }

    /// The token a request is signed with: the access token of whichever
    /// subscription this client signed in to, or the configured API key when
    /// it signed in to none.
    fn requestKey(self: *Client) []const u8 {
        if (self.credentials) |credentials| return credentials.parsed.value.access_token;
        if (self.grok_credentials) |credentials| return credentials.parsed.value.access_token;
        return self.api_key;
    }

    /// The credentials this request is sent with, read from the file only
    /// when what the client already holds cannot be sent as it is.
    ///
    /// A cached token with more than a minute of life left is the one to use:
    /// the credential file is not read and the global refresh lock is not
    /// taken, so turns do not queue behind each other for a token that is
    /// still good. What sends a client back to the file is a cache with
    /// nothing usable in it or a token within a minute of expiring. A 401
    /// does not come through here at all — `respondStreaming` answers it
    /// with `reauthenticate`, which reads the file itself whatever the
    /// cache says.
    fn authenticate(self: *Client) !void {
        if (self.codex_auth_path) |path| {
            if (self.credentials) |credentials| {
                if (credentials.expires_at) |expiration| {
                    if (expiration > std.Io.Timestamp.now(self.io, .real).toSeconds() + 60) return;
                }
            }
            const credentials = try codex_auth.load(self.allocator, self.io, path);
            if (self.credentials) |previous| previous.deinit(self.allocator);
            self.credentials = credentials;
            return;
        }
        const path = self.grok_auth_path orelse return;
        if (self.grok_credentials) |credentials| {
            if (credentials.expires_at) |expiration| {
                if (expiration > std.Io.Timestamp.now(self.io, .real).toSeconds() + 60) return;
            }
        }
        const credentials = try grok_auth.load(self.allocator, self.io, path, self.grok_auth_issuer orelse grok_auth.default_issuer);
        if (self.grok_credentials) |previous| previous.deinit(self.allocator);
        self.grok_credentials = credentials;
    }

    /// Trade the token the backend has just refused for a new one.
    ///
    /// The file is what the refresh is read from and written back to, so this
    /// is only possible while the credentials came from there. A refusal that
    /// survives the refresh is the end of the sign-in, and says so instead of
    /// leaving the 401 as the last word.
    fn reauthenticate(self: *Client) !void {
        if (self.codex_auth_path) |path| {
            const rejected = if (self.credentials) |credentials| credentials.parsed.value.access_token else return;
            const credentials = codex_auth.refresh(self.allocator, self.io, path, rejected) catch |err| {
                self.setHttpError("Codex sign-in expired and could not be refreshed: run `zagent login`");
                return err;
            };
            if (self.credentials) |previous| previous.deinit(self.allocator);
            self.credentials = credentials;
            return;
        }
        const path = self.grok_auth_path orelse return;
        const rejected = if (self.grok_credentials) |credentials| credentials.parsed.value.access_token else return;
        const credentials = grok_auth.refresh(self.allocator, self.io, path, self.grok_auth_issuer orelse grok_auth.default_issuer, rejected) catch |err| {
            self.setHttpError("Grok sign-in expired and could not be refreshed: run `zagent login grok`");
            return err;
        };
        if (self.grok_credentials) |previous| previous.deinit(self.allocator);
        self.grok_credentials = credentials;
    }

    /// Whether a failed request is one where a fresh token is worth spending.
    /// Only a refusal of the credential itself, once per request, and only for
    /// credentials this client can refresh.
    fn shouldReauthenticate(self: *Client, err: anyerror, retried: bool) bool {
        if (retried or err != error.ApiError) return false;
        if (self.codex_auth_path == null and self.grok_auth_path == null) return false;
        const status = self.last_status orelse return false;
        return @backingInt(status) == 401;
    }

    /// Where a request goes and how it is authenticated. Each protocol names
    /// its own path and credential header; the exchange around it is shared.
    ///
    /// Every slice belongs to the caller and is released by `deinit`; the
    /// header values themselves stay borrowed from the client, which outlives
    /// the request they are sent with.
    const Wire = struct {
        url: []u8,
        /// The `Authorization` header, for a bearer token. Null when the
        /// credential travels in `extra` instead.
        authorization: ?[]u8 = null,
        extra: []std.http.Header = &.{},

        fn deinit(self: *Wire, allocator: std.mem.Allocator) void {
            allocator.free(self.url);
            if (self.authorization) |value| allocator.free(value);
            if (self.extra.len > 0) allocator.free(self.extra);
        }
    };

    /// What a URL is being built for: the model request itself, or the list of
    /// models the `/models` command prints.
    const Purpose = enum { request, models };

    fn buildWire(self: *Client, key: []const u8, purpose: Purpose) !Wire {
        const base = std.mem.trimEnd(u8, self.base_url, "/");
        const suffix = switch (purpose) {
            .request => switch (self.protocol) {
                .responses => "/responses",
                .messages => "/messages",
            },
            .models => "/models",
        };
        const url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, suffix });
        errdefer self.allocator.free(url);

        var extra: std.ArrayList(std.http.Header) = .empty;
        errdefer extra.deinit(self.allocator);
        // The Codex backend wants the account and the CLI that asked for it
        // alongside its token, on every path.
        if (self.credentials) |credentials| {
            try extra.append(self.allocator, .{ .name = "ChatGPT-Account-ID", .value = credentials.account_id });
            try extra.append(self.allocator, .{ .name = "originator", .value = "codex_cli_rs" });
        }
        switch (self.protocol) {
            .responses => {},
            // The Messages API takes the key in a header of its own, next to
            // the version of the protocol the request is written for.
            .messages => {
                try extra.append(self.allocator, .{ .name = "x-api-key", .value = key });
                try extra.append(self.allocator, .{ .name = "anthropic-version", .value = anthropic.version });
            },
        }
        const headers = try extra.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(headers);
        return .{
            .url = url,
            .authorization = switch (self.protocol) {
                .responses => try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{key}),
                .messages => null,
            },
            .extra = headers,
        };
    }
    pub fn listModels(self: *Client) ![]u8 {
        try self.authenticate();
        const key = self.requestKey();
        var wire = try self.buildWire(key, .models);
        defer wire.deinit(self.allocator);
        // The Codex backend is the one the CLI's version is sent to, and it
        // will not answer without it: the list it returns is the models whose
        // own minimum version this client satisfies.
        const version = self.codex_client_version orelse codex_auth.client_version;
        const url = if (self.codex_auth_path != null)
            try modelsUrl(self.allocator, wire.url, version)
        else
            try self.allocator.dupe(u8, wire.url);
        defer self.allocator.free(url);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const result = try self.http_client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .headers = .{ .authorization = authorizationHeader(wire) },
            .extra_headers = wire.extra,
            .redirect_behavior = .unhandled,
            .response_writer = &out.writer,
        });
        if (result.status != .ok) return error.ModelsRequestFailed;
        return self.allocator.dupe(u8, out.written());
    }

    /// Forget the token totals of the previous query. Called when a new query
    /// starts, so the counts the spinner shows belong to this query only.
    /// Query subscription limits without making a model request.
    pub fn quotaStatus(self: *Client) ![]u8 {
        if (self.grok_auth_path != null) return self.grokQuotaStatus();
        if (self.codex_auth_path == null) return self.allocator.dupe(u8, "Account quota: unavailable for this provider; check its billing dashboard.\n");
        try self.authenticate();
        const credentials = self.credentials.?;
        const bearer = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{credentials.parsed.value.access_token});
        defer self.allocator.free(bearer);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const result = try self.http_client.fetch(.{
            .location = .{ .url = "https://chatgpt.com/backend-api/wham/usage" },
            .headers = .{ .authorization = .{ .override = bearer } },
            .extra_headers = &.{.{ .name = "ChatGPT-Account-ID", .value = credentials.account_id }},
            .redirect_behavior = .unhandled,
            .response_writer = &out.writer,
        });
        if (result.status == .unauthorized) return error.CodexLoginRequired;
        if (result.status != .ok) return error.QuotaRequestFailed;
        return @import("status.zig").formatQuota(self.allocator, out.written());
    }

    /// The Grok subscription's credit usage, straight from the billing
    /// backend the CLI proxy fronts. No model request is made; a lookup that
    /// fails does not interrupt the conversation.
    fn grokQuotaStatus(self: *Client) ![]u8 {
        try self.authenticate();
        const credentials = self.grok_credentials orelse return error.GrokLoginRequired;
        const bearer = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{credentials.parsed.value.access_token});
        defer self.allocator.free(bearer);
        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(self.allocator);
        // The proxy identifies the client beside the token and takes the
        // subject the sign-in answered with.
        try extra.append(self.allocator, .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" });
        try extra.append(self.allocator, .{ .name = "x-grok-client-version", .value = "zagent" });
        if (credentials.user_id.len > 0)
            try extra.append(self.allocator, .{ .name = "x-userid", .value = credentials.user_id });
        const headers = try extra.toOwnedSlice(self.allocator);
        defer self.allocator.free(headers);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const result = try self.http_client.fetch(.{
            .location = .{ .url = self.grok_quota_url orelse grok_auth.quota_url },
            .headers = .{ .authorization = .{ .override = bearer } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
            .response_writer = &out.writer,
        });
        if (result.status == .unauthorized) return error.GrokLoginRequired;
        if (result.status != .ok) return error.QuotaRequestFailed;
        return @import("status.zig").formatGrokQuota(self.allocator, out.written());
    }

    pub fn resetTokenCounters(self: *Client) void {
        self.input_tokens.store(0, .monotonic);
        self.output_tokens.store(0, .monotonic);
        self.total_tokens.store(0, .monotonic);
        self.cached_tokens.store(0, .monotonic);
        self.cache_usage_reports.store(0, .monotonic);
        self.reasoning_tokens.store(0, .monotonic);
        self.requests.store(0, .monotonic);
        self.usage_reports.store(0, .monotonic);
    }

    pub fn tokenCounts(self: *const Client) struct { input: u64, output: u64, total: u64, cached: u64, reasoning: u64, requests: u64, usage_reports: u64, cache_usage_reports: u64 } {
        return .{
            .input = self.input_tokens.load(.monotonic),
            .output = self.output_tokens.load(.monotonic),
            .total = self.total_tokens.load(.monotonic),
            .cached = self.cached_tokens.load(.monotonic),
            .cache_usage_reports = self.cache_usage_reports.load(.monotonic),
            .reasoning = self.reasoning_tokens.load(.monotonic),
            .requests = self.requests.load(.monotonic),
            .usage_reports = self.usage_reports.load(.monotonic),
        };
    }

    /// Include all sub-agent requests, even those without a usage report.
    pub fn absorbUsage(self: *Client, other: *const Client) void {
        _ = self.input_tokens.fetchAdd(other.input_tokens.load(.monotonic), .monotonic);
        _ = self.output_tokens.fetchAdd(other.output_tokens.load(.monotonic), .monotonic);
        _ = self.total_tokens.fetchAdd(other.total_tokens.load(.monotonic), .monotonic);
        _ = self.cached_tokens.fetchAdd(other.cached_tokens.load(.monotonic), .monotonic);
        _ = self.cache_usage_reports.fetchAdd(other.cache_usage_reports.load(.monotonic), .monotonic);
        _ = self.reasoning_tokens.fetchAdd(other.reasoning_tokens.load(.monotonic), .monotonic);
        _ = self.requests.fetchAdd(other.requests.load(.monotonic), .monotonic);
        _ = self.usage_reports.fetchAdd(other.usage_reports.load(.monotonic), .monotonic);
    }

    fn addUsage(self: *Client, usage: ?Usage) void {
        const u = usage orelse return;
        _ = self.input_tokens.fetchAdd(u.input_tokens, .monotonic);
        _ = self.output_tokens.fetchAdd(u.output_tokens, .monotonic);
        _ = self.total_tokens.fetchAdd(u.total_tokens, .monotonic);
        _ = self.cached_tokens.fetchAdd(u.cached_tokens, .monotonic);
        if (u.cache_usage_reported) _ = self.cache_usage_reports.fetchAdd(1, .monotonic);
        _ = self.reasoning_tokens.fetchAdd(u.reasoning_tokens, .monotonic);
        _ = self.usage_reports.fetchAdd(1, .monotonic);
    }

    /// Account before parsing business output, which can fail independently.
    /// The reply was read as one document, and its counters come out of the
    /// same tree the business fields do, not a second parse of the same body.
    fn recordResponseUsage(self: *Client, root: std.json.Value) void {
        self.addUsage(self.parseUsageOf(root));
    }

    /// The token counters of a reply, in the shape this protocol reports them.
    fn parseUsageOf(self: *Client, root: std.json.Value) ?Usage {
        return switch (self.protocol) {
            .responses => parseUsage(root),
            .messages => anthropic.parseUsage(root),
        };
    }

    /// Read a complete reply in the shape this protocol sends. Text, calls and
    /// the finish reason mean the same thing in both; only the spelling of the
    /// members differs. The document was parsed once by the caller, whose tree
    /// this borrows for as long as the read takes.
    fn parseBodyValue(self: *Client, root: std.json.Value) !ApiResponse {
        return switch (self.protocol) {
            .responses => parseResponseValue(self.allocator, root),
            .messages => anthropic.parseResponseValue(self.allocator, root),
        };
    }

    pub fn deinit(self: *Client) void {
        if (self.http_error) |message| self.allocator.free(message);
        if (self.credentials) |credentials| credentials.deinit(self.allocator);
        if (self.grok_credentials) |credentials| credentials.deinit(self.allocator);
        if (self.tools_cache) |*cache| cache.deinit();
        if (self.items_cache) |*cache| cache.deinit();
        self.http_client.deinit();
    }

    /// Forget the parsed recordings of the conversation this client has been
    /// sending. The history that named them is gone or rebuilt, so none of
    /// them will be replayed again; kept, they would hold a second copy of a
    /// conversation that no longer exists.
    pub fn clearItemsCache(self: *Client) void {
        if (self.items_cache) |*cache| cache.clear();
    }

    /// Forget the failure recorded for the last request, without reporting it.
    /// Used when that request is sent again: what it said no longer describes
    /// the outcome the caller will see.
    fn discardHttpError(self: *Client) void {
        if (self.http_error) |message| self.allocator.free(message);
        self.http_error = null;
    }

    /// Drop every pooled connection, so the next attempt opens a new one. A
    /// request can fail because the keep-alive connection it reused had already
    /// been closed by the server, and sending it again on that same connection
    /// would fail the same way.
    fn resetHttpClient(self: *Client) void {
        self.http_client.deinit();
        self.http_client = .{ .allocator = self.allocator, .io = self.io };
    }

    /// Take the failure recorded for the last request, if there was one, and
    /// with it the ownership of the message.
    pub fn takeHttpError(self: *Client) ?[]u8 {
        const message = self.http_error;
        self.http_error = null;
        return message;
    }

    /// The token budget a Messages request reserves for thinking, or null when
    /// the request asks for none. `AI_THINKING=enabled` is the switch: unlike
    /// DeepSeek, the Messages API thinks only when it is told to.
    fn thinkingBudget(self: *const Client) ?u32 {
        if (self.thinking != .enabled) return null;
        return anthropic.thinkingBudget(self.max_tokens);
    }

    /// The tools a selection offers: the build the cache already holds while
    /// the selection is unchanged, or a fresh build into `arena` for a client
    /// that keeps no cache.
    fn toolFunctions(self: *Client, arena: std.mem.Allocator, selection: ?ToolSelection) ![]const tool_schema.Function {
        if (self.tools_cache) |*cache| return cache.functionsFor(self.tools_generation, selection, self.search);
        return buildFunctions(arena, selection, self.search);
    }

    /// The body of one request, in the shape this protocol sends.
    fn buildWireRequest(self: *Client, messages: []const Message, extra_tools: []const []const u8) ![]u8 {
        const selection: ToolSelection = .{ .builtin = self.builtin_tools, .omit = self.builtin_omit, .extra = extra_tools };
        if (self.protocol == .messages) {
            // The Messages API defines none of the Responses knobs below, so it
            // is built on its own rather than projected from the same body.
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            return anthropic.buildRequest(self.allocator, .{
                .model = self.model,
                .max_tokens = self.max_tokens,
                .messages = messages,
                .tools = try self.toolFunctions(arena, selection),
                .stream = true,
                .thinking_budget = self.thinkingBudget(),
                .items_cache = if (self.items_cache) |*cache| cache else null,
            });
        }
        const codex = self.codex_auth_path != null;
        // One render, whatever the settings add: the body is the whole
        // conversation, and reading it back to add a member would copy all of
        // it, again, on every round of the session.
        return buildRequestBody(self.allocator, .{
            .model = self.model,
            .max_tokens = self.max_tokens,
            .messages = messages,
            .selection = selection,
            .stream = true,
            .search = self.search,
            .tools_cache = if (self.tools_cache) |*cache| cache else null,
            .tools_generation = self.tools_generation,
            .items_cache = if (self.items_cache) |*cache| cache else null,
            .extras = .{
                .codex = codex,
                // `reasoning.effort` is a Responses field of its own, so it is
                // not tied to the Codex projection; only `service_tier` is
                // Codex's fast mode.
                .reasoning_effort = self.reasoning_effort,
                .reasoning_summary = self.reasoning_summary,
                .thinking = self.thinking,
                .service_tier = if (codex) self.service_tier else null,
                .prompt_cache_retention = self.prompt_cache_retention,
            },
        });
    }

    /// Stream a request with built-in and MCP tools, in the protocol this
    /// client speaks.
    ///
    /// A request the backend answers with 401 is sent once more with the token
    /// the refresh token buys: the credential can be stale in a way its clock
    /// does not show — another client of the same ChatGPT sign-in refreshed it,
    /// and the backend no longer accepts the copy this one holds. Nothing has
    /// been shown to the caller when a request is refused, so the second
    /// attempt costs no repeated text.
    pub fn respondStreaming(
        self: *Client,
        messages: []const Message,
        extra_tools: []const []const u8,
        sink: StreamSink,
    ) !ApiResponse {
        try self.authenticate();

        const req_json = try self.buildWireRequest(messages, extra_tools);
        defer self.allocator.free(req_json);

        var retried = false;
        while (true) {
            const key = self.requestKey();
            var wire = try self.buildWire(key, .request);
            const attempt = self.performResponseStream(&wire, req_json, sink);
            wire.deinit(self.allocator);
            const response = attempt catch |err| {
                if (!self.shouldReauthenticate(err, retried)) return err;
                retried = true;
                // The refusal is the credential's, not the request's: the
                // message saying so is written over by the one the failed
                // refresh leaves behind.
                self.discardHttpError();
                try self.reauthenticate();
                continue;
            };
            return response;
        }
    }

    /// The exchange, recorded when the run is being debugged.
    ///
    /// A build without tracing sends the request and keeps nothing of it: the
    /// recorder is not part of such a binary at all, so the branch that would
    /// wrap the exchange is not compiled.
    fn performResponseStream(
        self: *Client,
        wire: *const Wire,
        req_json: []const u8,
        sink: StreamSink,
    ) !ApiResponse {
        if (comptime trace_mod.enabled) {
            if (self.trace != null) return self.recordedResponseStream(wire, req_json, sink);
        }
        return self.exchangeStreaming(wire, req_json, sink, null);
    }

    /// The same exchange, with its bytes written into the trace the run holds.
    ///
    /// The recording wraps the whole exchange rather than sitting inside it: a
    /// request that fails part-way is exactly the one whose bytes are wanted,
    /// and the body has to be caught as it arrives, before the reader drops it.
    fn recordedResponseStream(
        self: *Client,
        wire: *const Wire,
        req_json: []const u8,
        sink: StreamSink,
    ) !ApiResponse {
        const trace = self.trace orelse
            return self.exchangeStreaming(wire, req_json, sink, null);

        trace.request(self.trace_ctx, wire.url, self.model, req_json, estimateTokens(req_json));
        const started = std.Io.Timestamp.now(self.io, .awake);
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(self.allocator);

        const parsed = self.exchangeStreaming(wire, req_json, sink, &raw) catch |err| {
            // What the server said is more useful than the error's name, when
            // it said anything at all.
            const message = self.http_error orelse @errorName(err);
            trace.failure(self.trace_ctx, message, raw.items, started.untilNow(self.io, .awake).toMilliseconds());
            return err;
        };
        const calls = parsed.tool_calls orelse &.{};
        const recorded = self.allocator.alloc(trace_mod.Call, calls.len) catch null;
        defer if (recorded) |entries| self.allocator.free(entries);
        if (recorded) |entries| for (calls, entries) |call, *entry| {
            entry.* = .{ .id = call.id, .name = call.name, .arguments = call.arguments };
        };
        trace.response(self.trace_ctx, .{
            .finish_reason = parsed.finish_reason,
            .content = parsed.content,
            .reasoning = parsed.reasoning_content,
            .tool_calls = recorded orelse &.{},
            .in_tokens = if (parsed.usage) |usage| usage.input_tokens else null,
            .out_tokens = if (parsed.usage) |usage| usage.output_tokens else null,
            .total_tokens = if (parsed.usage) |usage| usage.total_tokens else null,
            .cached_tokens = if (parsed.usage) |usage| (if (usage.cache_usage_reported) usage.cached_tokens else null) else null,
            .reasoning_tokens = if (parsed.usage) |usage| usage.reasoning_tokens else null,
            .ms = started.untilNow(self.io, .awake).toMilliseconds(),
            .raw = raw.items,
        });
        return parsed;
    }

    /// A streaming Responses request. The body is an SSE stream: every event
    /// is a `data:` line carrying one JSON object. Text deltas are forwarded
    /// to `sink` as they arrive, and the final event carries the complete
    /// response object, which is parsed exactly like a non-streaming reply.
    ///
    /// The request is retried while the failure is one the network or the
    /// server can be expected to recover from: a connection the server had
    /// already closed, a reset, a timeout, or a status that says the server was
    /// busy (408, 429, 5xx). A body that names a full queue or an overloaded
    /// model counts as that even when it arrived under a 200.
    ///
    /// A retry is only sent while none of the answer has reached the caller.
    /// Deltas are painted as they arrive, so text shown once must never arrive
    /// a second time: a stream that fails after the reply started ends the turn
    /// instead of being sent again.
    ///
    /// A request the backend leaves silent for ten minutes is neither retried
    /// nor waited on: its watch shuts the connection down, and the turn ends
    /// with `error.RequestTimeout`. A request the person stops waits for
    /// nothing at all: its watch shuts the connection down the second the stop
    /// is set, and the turn ends with `error.Canceled`.
    fn exchangeStreaming(self: *Client, wire: *const Wire, req_json: []const u8, sink: StreamSink, raw: ?*std.ArrayList(u8)) !ApiResponse {
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            var delivery: Delivery = .{ .target = sink };
            const recorded = if (raw) |buffer| buffer.items.len else 0;
            if (self.exchangeOnce(wire, req_json, delivery.sink(), raw)) |response| {
                // A stream that ended on a read failure after its terminal
                // event left the connection it was reading from broken. The
                // answer is whole, but the socket it came on must not be
                // handed to the next request.
                if (self.socket_failure) self.resetHttpClient();
                return response;
            } else |err| {
                // The answer stopped arriving for the whole limit and the
                // watch shut the connection down under the read: there is no
                // reply to read, no connection left worth keeping, and nothing
                // a second attempt could find sooner than another ten minutes
                // of the same silence.
                if (self.stall_expired.swap(false, .acq_rel)) {
                    self.resetHttpClient();
                    return error.RequestTimeout;
                }
                // The person stopped the turn: the watch shut the connection
                // down under this attempt, and what it ended on is not sent
                // again — the work is off, not slow.
                if (self.stopped.swap(false, .acq_rel)) {
                    self.resetHttpClient();
                    return error.Canceled;
                }
                // A failure that came off the socket is the transport's,
                // whatever name it came back under, and the connection it
                // happened on must not be reused.
                const transient = self.retryable_status or self.socket_failure or isTransientNetworkError(err);
                if (!shouldRetry(attempt, delivery.shown, transient)) {
                    // The turn ends here, but the connection it failed on is
                    // still in the pool: without dropping it the next request
                    // would be written to the same dead socket and fail the
                    // same way, one turn after another.
                    if (self.socket_failure or isTransientNetworkError(err)) self.resetHttpClient();
                    return err;
                }
                // The wait the server asked for, when it asked for one, and
                // this client's own backoff otherwise. Read before the failure
                // is discarded: the hint belongs to the attempt that failed.
                const delay = retryDelayMs(attempt, self.retry_after_ms);
                // The bytes and the message of this attempt belong to a request
                // that is being sent again: the trace keeps what counts, and
                // only the final failure is worth reporting.
                if (raw) |buffer| buffer.shrinkRetainingCapacity(recorded);
                self.discardHttpError();
                if (comptime trace_mod.enabled) {
                    if (self.trace) |trace| trace.note(self.trace_ctx, "warn", "the request failed before any answer text arrived; it was sent again after a wait");
                }
                // The failure may have been the pooled connection the request
                // reused, so the retry has to reach the server on a fresh one.
                self.resetHttpClient();
                try self.io.sleep(.fromMilliseconds(delay), .awake);
                continue;
            }
        }
    }

    /// The failure to report for a read or write the connection itself failed,
    /// recorded so that the retry loop can tell it apart from a failure of the
    /// request.
    ///
    /// Only the socket operations of an exchange call this: an allocating
    /// writer that runs out of memory is not the transport's, and reports
    /// itself instead.
    fn transportFailure(self: *Client, req: *const std.http.Client.Request, err: anyerror) anyerror {
        const reason = transportError(req, err);
        // A canceled request is the user's doing, not the transport's: it is
        // neither sent again nor allowed to cost the pool its connections.
        if (reason != error.Canceled) self.socket_failure = true;
        return reason;
    }

    /// One attempt at the exchange: the request, its response, and the stream
    /// that carries the answer to the sink.
    fn exchangeOnce(self: *Client, wire: *const Wire, req_json: []const u8, sink: StreamSink, raw: ?*std.ArrayList(u8)) !ApiResponse {
        _ = self.requests.fetchAdd(1, .monotonic);
        self.retryable_status = false;
        self.retry_after_ms = null;
        self.last_status = null;
        self.socket_failure = false;
        // The previous attempt's watch, if any, said what it had to say. A
        // stop that raced an answer that completed is consumed here rather
        // than carried into a later request, where an unrelated failure would
        // be reported as the person's cancellation and spared its retry.
        self.stall_expired.store(false, .release);
        self.stopped.store(false, .release);
        if (self.transport) |transport| {
            // Tests drive the buffered path; streaming is a network detail.
            const body = try transport.send(transport.context, self.allocator, req_json);
            defer self.allocator.free(body);
            if (raw) |buffer| buffer.appendSlice(self.allocator, body) catch {};
            self.discardHttpError();
            // The body is parsed once: the usage and the business fields of
            // the reply are read from the same tree.
            const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, body, .{});
            defer parsed.deinit();
            self.recordResponseUsage(parsed.value);
            return self.parseBodyValue(parsed.value);
        }

        const uri = try std.Uri.parse(wire.url);
        var req = try self.http_client.request(.POST, uri, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = authorizationHeader(wire.*),
            },
            .extra_headers = wire.extra,
            .redirect_behavior = .unhandled,
        });
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = req_json.len };
        // The request is written to the socket here, and a failure of that
        // write is described only as `WriteFailed`: the reason is read back off
        // the connection so that it can be recognised, retried and reported.
        var body = req.sendBodyUnflushed(&.{}) catch |err| return self.transportFailure(&req, err);
        body.writer.writeAll(req_json) catch |err| return self.transportFailure(&req, err);
        body.end() catch |err| return self.transportFailure(&req, err);
        req.connection.?.flush() catch |err| return self.transportFailure(&req, err);

        // Everything below waits on the backend's answer. A backend that has
        // sent nothing for the whole limit is not going to, so the wait runs
        // under a watch that shuts the connection down instead of leaving the
        // turn hanging on a socket nobody speaks on again.
        var stall: Stall = .{
            .io = self.io,
            .stream = req.connection.?.stream_reader.stream,
            .expired = &self.stall_expired,
            .abort = self.stop_flag,
            .stopped = &self.stopped,
        };
        stall.watch();
        defer stall.stop();

        var redirect_buffer: [8192]u8 = undefined;
        var response = req.receiveHead(&redirect_buffer) catch |err| return self.transportFailure(&req, err);
        // The head is the answer's first byte, and the limit counts from it.
        stall.received();

        // Inspect headers before creating the body reader, which invalidates
        // the response head's borrowed storage.
        var json_response = false;
        // Read here for the same reason: a shed request says how long to wait
        // in a header of its own.
        var retry_after_ms: ?i64 = null;
        var header_it = response.head.iterateHeaders();
        while (header_it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
                if (std.mem.indexOf(u8, header.value, "application/json") != null) json_response = true;
            } else if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
                retry_after_ms = parseRetryAfter(header.value);
            }
        }
        // Remembered for the whole attempt: whichever way it then fails, the
        // wait the answer asked for is the one the retry loop takes.
        self.retry_after_ms = retry_after_ms;
        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try self.allocator.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try self.allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buffer.len > 0) self.allocator.free(decompress_buffer);

        var transfer_buffer: [4096]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

        if (response.head.status != .ok) {
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer aw.deinit();
            // A failure body is read as far as the body limit and no further:
            // what a proxy puts behind a status code has no bound but this
            // one. The beginning of a body over it is still enough for the
            // parse below, which already treats an unreadable body as the
            // empty one, so the cut costs nothing here.
            _ = readBodyAtMost(reader, &aw, max_response_body_bytes) catch {};
            if (raw) |buffer| buffer.appendSlice(self.allocator, aw.written()) catch {};
            self.last_status = response.head.status;
            // The body decides as well as the status: a failure the server
            // describes as a full queue is worth sending again whatever number
            // it arrived under. Everything asked of the body — the usage it
            // reports, its words, its code — is read from one parse of it.
            var parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, self.allocator, aw.written(), .{}) catch null;
            defer if (parsed) |*value| value.deinit();
            const root: std.json.Value = if (parsed) |value| value.value else .{ .null = {} };
            self.recordResponseUsage(root);
            self.recordHttpErrorRoot(response.head.status, aw.written(), root);
            return error.ApiError;
        }

        self.discardHttpError();

        if (json_response) {
            var buffered: std.Io.Writer.Allocating = .init(self.allocator);
            defer buffered.deinit();
            // The body of a whole reply is held in memory to be parsed, so it
            // is held to the body limit: a body that arrives past it is not a
            // reply this client is going to parse.
            const truncated = readBodyAtMost(reader, &buffered, max_response_body_bytes) catch |err| switch (err) {
                error.ReadFailed => return self.transportFailure(&req, err),
                // The writer here collects the body in memory, so the only
                // way it can fail is that the allocation did.
                error.WriteFailed => return error.OutOfMemory,
            };
            if (truncated) return error.ResponseTooLarge;
            if (raw) |buffer| buffer.appendSlice(self.allocator, buffered.written()) catch {};
            // The body is parsed once, and its usage and its business fields
            // are read from that one tree.
            const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, buffered.written(), .{});
            defer parsed.deinit();
            self.recordResponseUsage(parsed.value);
            return self.parseBodyValue(parsed.value) catch |err| {
                if (err == error.ApiError) self.recordHttpErrorRoot(response.head.status, buffered.written(), parsed.value);
                return err;
            };
        }

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(self.allocator);
        var state: StreamState = .init(self.allocator);
        defer state.deinit();

        // Set when the body failed after the reply's terminal event had
        // arrived: the answer is whole, and the half line of whatever came
        // after it is no part of it.
        var ended_after_terminal = false;
        // A stream is a body too, and a body has a limit: what arrives is
        // counted as the stream is walked, so a proxy that streams what it
        // likes holds no more than one chunk past the limit at a time.
        var body_bytes: usize = 0;
        while (true) {
            const avail = reader.buffered();
            if (avail.len == 0) {
                reader.fillMore() catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => {
                        // A terminal event in hand is a whole reply, and some
                        // proxies and gateways never close the body cleanly
                        // after the last event of one. The answer that already
                        // arrived must not be lost to a truncated ending
                        // nobody is going to send again.
                        if (!streamSettled(self.protocol, &state)) return response.bodyErr() orelse self.transportFailure(&req, err);
                        ended_after_terminal = true;
                        self.socket_failure = true;
                        break;
                    },
                };
                // Every chunk that arrives restarts the limit: this is what
                // tells a slow answer from one that has stopped coming.
                stall.received();
                continue;
            }
            if (raw) |buffer| buffer.appendSlice(self.allocator, avail) catch {};
            // The buffer is walked by the lines it already holds rather than
            // by the byte: a line is appended in one piece, and the whole
            // chunk is handed on without being indexed byte by byte.
            var rest = avail;
            while (true) {
                const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                try appendSseLine(&line, self.allocator, rest[0..end]);
                if (end == rest.len) break;
                try self.handleSseLine(line.items, &data, sink, &state);
                line.clearRetainingCapacity();
                rest = rest[end + 1 ..];
            }
            reader.toss(avail.len);
            body_bytes += avail.len;
            if (body_bytes > max_response_body_bytes) {
                // A reply whose terminal event arrived is whole, and the
                // stream that goes on past the limit after it is not worth
                // losing the reply to. A stream that had not finished its
                // reply by the limit is a body this client will not hold.
                if (streamSettled(self.protocol, &state)) {
                    ended_after_terminal = true;
                    break;
                }
                return error.ResponseTooLarge;
            }
        }
        if (line.items.len > 0 and !ended_after_terminal) {
            try self.handleSseLine(line.items, &data, sink, &state);
        }

        if (data.items.len > 0 and !ended_after_terminal) try self.dispatchSse(data.items, sink, &state);

        // A Responses stream hands over its whole reply in the last event; a
        // Messages stream has to be assembled into the message it described.
        // Either way the reply is already a parsed document, and is read from
        // that one tree rather than written out and parsed back.
        const root: std.json.Value = switch (self.protocol) {
            .responses => state.completed orelse return error.ResponseNotCompleted,
            .messages => try state.messages.finishValue(),
        };
        return self.parseBodyValue(root) catch |err| {
            if (err == error.ApiError) self.recordHttpErrorRoot(response.head.status, null, root);
            return err;
        };
    }

    /// The body, held in memory up to `limit` bytes. One byte past the limit
    /// is read — it is what tells a cut body from a whole one — and nothing
    /// beyond it is ever read or held. Returns whether the body was cut at the
    /// limit. A read or write failure leaves the bytes read so far in `aw` and
    /// is the caller's to report.
    fn readBodyAtMost(reader: *std.Io.Reader, aw: *std.Io.Writer.Allocating, limit: usize) std.Io.Reader.StreamRemainingError!bool {
        while (true) {
            const room = limit + 1 - aw.written().len;
            _ = reader.stream(&aw.writer, .limited(room)) catch |err| switch (err) {
                error.EndOfStream => return false,
                error.ReadFailed, error.WriteFailed => |e| return e,
            };
            if (aw.written().len > limit) return true;
        }
    }

    /// Append one line's bytes to the line being assembled, leaving out the
    /// carriage returns of a `\r\n` ending. A carriage return is not content:
    /// the JSON of an event cannot hold one outside an escape.
    fn appendSseLine(line: *std.ArrayList(u8), allocator: std.mem.Allocator, segment: []const u8) !void {
        var rest = segment;
        while (std.mem.indexOfScalar(u8, rest, '\r')) |at| {
            try line.appendSlice(allocator, rest[0..at]);
            rest = rest[at + 1 ..];
        }
        try line.appendSlice(allocator, rest);
    }

    fn handleSseLine(
        self: *Client,
        line: []const u8,
        data: *std.ArrayList(u8),
        sink: StreamSink,
        state: *StreamState,
    ) !void {
        if (line.len == 0) {
            // A blank line ends the event. Dispatch on the JSON object's own
            // `type` field rather than the SSE `event:` name, which the proxy
            // may not always set.
            if (data.items.len == 0) return;
            defer data.clearRetainingCapacity();
            try self.dispatchSse(data.items, sink, state);
            return;
        }
        if (line[0] == ':') return;
        if (std.mem.startsWith(u8, line, "data:")) {
            var value = line["data:".len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            if (data.items.len > 0) try data.append(self.allocator, '\n');
            try data.appendSlice(self.allocator, value);
        }
        // `event:` and `id:` lines carry nothing the caller needs.
    }

    fn dispatchSse(
        self: *Client,
        data: []const u8,
        sink: StreamSink,
        state: *StreamState,
    ) !void {
        if (self.protocol == .messages) {
            // The events are the answer's own encoding, so the accumulator
            // builds the message that a buffered reply would have carried.
            state.messages.apply(data, sink) catch |err| {
                if (err == error.ApiError) {
                    self.recordApiError(
                        state.messages.error_detail orelse "the stream reported an error",
                        state.messages.transient,
                    );
                }
                return err;
            };
            if (state.messages.takeUsage()) |usage| self.addUsage(usage);
            return;
        }

        // One event's parse goes in the buffer that is emptied for the next:
        // a long answer is thousands of documents, and each is dropped once
        // its deltas have been handed on.
        _ = state.scratch.reset(.retain_capacity);
        const scratch = state.scratch.allocator();
        const root = std.json.parseFromSliceLeaky(std.json.Value, scratch, data, .{}) catch return;
        if (root != .object or state.completed != null) return;

        // An `error` event is how a stream that was opened and then refused
        // says why. Nothing else follows it, so it ends the exchange here with
        // the server's own words rather than leaving the caller to report a
        // stream that merely stopped without a terminal event.
        if (root.object.get("type")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "error")) return self.reportStreamError(root);
        }

        if (root.object.get("type")) |kind| {
            if (kind == .string and (std.mem.eql(u8, kind.string, "response.output_text.delta") or
                std.mem.eql(u8, kind.string, "response.refusal.delta")))
            {
                const delta = root.object.get("delta") orelse return;
                if (delta != .string) return;
                sink.onText(sink.context, delta.string);
                return;
            }
            // The chain of thought, in either of the shapes the Responses
            // protocol narrates it in: the model's own text, or the summary a
            // reasoning request asks for instead. Both read as thinking, so a
            // sink that shows one shows the other the same way.
            if (kind == .string and (std.mem.eql(u8, kind.string, "response.reasoning_text.delta") or
                std.mem.eql(u8, kind.string, "response.reasoning_summary_text.delta")))
            {
                const delta = root.object.get("delta") orelse return;
                if (delta != .string) return;
                if (sink.onReasoning) |onReasoning| onReasoning(sink.context, delta.string);
                return;
            }
        }

        // The terminal events (completed, incomplete, failed) all carry the
        // full `response` object, which is exactly what the buffered parser
        // expects.
        const kind = root.object.get("type") orelse return;
        if (kind != .string or !(std.mem.eql(u8, kind.string, "response.completed") or
            std.mem.eql(u8, kind.string, "response.incomplete") or
            std.mem.eql(u8, kind.string, "response.failed"))) return;
        const response_obj = root.object.get("response") orelse return;
        if (response_obj != .object) return;
        // Persist usage at the terminal event, even if the connection later fails.
        self.addUsage(parseUsage(response_obj));
        // The reply is copied out of the event that carried it and kept as the
        // document it arrived as: the answer is read from this one tree, not
        // from a re-encoding a later parse would have to undo.
        state.completed = parse_common.cloneValue(state.kept.allocator(), response_obj) catch return;
    }

    /// Report an `error` event, which carries the backend's code and message
    /// either beside the event's type or nested under `error`.
    ///
    /// The code is what says whether another attempt may help: the same stream
    /// carries `server_overloaded` and `invalid_request`, and one of them is
    /// worth waiting out. A backend that sends only a message is read for its
    /// words instead.
    fn reportStreamError(self: *Client, root: std.json.Value) error{ApiError} {
        const holder = blk: {
            if (root.object.get("error")) |inner| {
                if (inner == .object) break :blk inner;
            }
            break :blk root;
        };
        var code: ?[]const u8 = null;
        if (holder.object.get("code")) |value| {
            if (value == .string) code = value.string;
        }
        var message: ?[]const u8 = null;
        if (holder.object.get("message")) |value| {
            if (value == .string) message = value.string;
        }
        const transient = (code != null and isTransientErrorCode(code.?)) or
            (message != null and isTransientErrorText(message.?));
        self.recordApiError(message orelse "the stream reported an error", transient);
        return error.ApiError;
    }

    /// Keep what the server said, for the caller to report once no animation is
    /// using the terminal's line. The message is the server's own text when
    /// there is one, since "HTTP error: 429" alone is less useful than
    /// "rate limit reached".
    fn setHttpError(self: *Client, message: []const u8) void {
        if (self.http_error) |previous| self.allocator.free(previous);
        self.http_error = self.allocator.dupe(u8, message) catch null;
        self.retryable_status = false;
    }

    /// Keep what a stream said when it failed after the response headers. The
    /// status was fine, so the event's own message is all a reader can act on,
    /// and the event's type decides whether another attempt may help.
    fn recordApiError(self: *Client, message: []const u8, transient: bool) void {
        if (self.http_error) |previous| self.allocator.free(previous);
        self.http_error = std.fmt.allocPrint(self.allocator, "API error: {s}", .{message}) catch null;
        self.retryable_status = transient;
    }

    /// Keep what the server said about a failed request, and decide there
    /// whether another attempt may help.
    ///
    /// The status alone is not enough to answer that: the ChatGPT backend sheds
    /// a request it has already accepted, so the answer is a 200 and the
    /// refusal is in the body. The body is parsed once here: its words are
    /// scanned first, and its code and message come out of that one parse.
    fn recordHttpError(self: *Client, status: std.http.Status, body: []const u8) void {
        var parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{}) catch null;
        defer if (parsed) |*value| value.deinit();
        self.recordHttpErrorRoot(status, body, if (parsed) |value| value.value else .{ .null = {} });
    }

    /// The same decision for a body the caller has already parsed: `body` is
    /// its text when there is text to scan, and `root` is the one parse of it
    /// the code and the message are read from.
    fn recordHttpErrorRoot(self: *Client, status: std.http.Status, body: ?[]const u8, root: std.json.Value) void {
        const transient = isTransientStatus(status) or blk: {
            // A refusal is a short answer at the front of the body, and the
            // words of a web page are not the backend's: a proxy's challenge
            // says "try again later" about itself, and retrying a turn against
            // it fixes nothing.
            const text = body orelse break :blk transient_mod.isTransientErrorRoot(root);
            const head = text[0..@min(text.len, transient_mod.max_scanned_error_bytes)];
            if (looksLikeHtml(head)) break :blk false;
            if (isTransientErrorText(head)) break :blk true;
            break :blk transient_mod.isTransientErrorRoot(root);
        };
        self.recordHttpFailure(status, apiErrorMessage(self.allocator, root), transient);
    }

    /// Keep the failure in the shape the caller reports, with the answer to
    /// whether another attempt may help. Takes over `detail`.
    fn recordHttpFailure(self: *Client, status: std.http.Status, detail: ?[]u8, transient: bool) void {
        // A failure overwrites the one before it: only the newest request's
        // outcome is being reported.
        if (self.http_error) |previous| self.allocator.free(previous);
        defer if (detail) |message| self.allocator.free(message);
        self.retryable_status = transient;
        self.http_error = if (detail) |message|
            std.fmt.allocPrint(
                self.allocator,
                "API error (HTTP {d}): {s}",
                .{ @backingInt(status), message },
            ) catch null
        else
            std.fmt.allocPrint(
                self.allocator,
                "HTTP error: {d}",
                .{@backingInt(status)},
            ) catch null;
    }
};

/// Heterogeneous Responses items serialize as their payload, not a union tag.
const InputItem = union(enum) {
    replay: std.json.Value,
    output: struct { type: []const u8 = "function_call_output", call_id: []const u8, output: []const u8 },
    message: struct { role: []const u8, content: MessageContent },
    call: struct { type: []const u8 = "function_call", call_id: []const u8, name: []const u8, arguments: []const u8 },

    pub fn jsonStringify(self: InputItem, json: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self) {
            inline else => |item| try json.write(item),
        }
    }
};

/// A message's content as the Responses API takes it: a plain string while
/// the message is text alone, and the array of parts once a media attachment
/// rides along. It writes itself rather than passing through an intermediate
/// tree, so an attachment's bytes are never held twice on their way out.
const MessageContent = union(enum) {
    text: []const u8,
    parts: []const ContentPart,

    pub fn jsonStringify(self: MessageContent, json: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self) {
            .text => |text| try json.write(text),
            .parts => |parts| try json.write(parts),
        }
    }
};

/// One part of a message's content array: the text part the API names
/// `input_text`, and one attachment as the part its kind takes.
const ContentPart = union(enum) {
    text: []const u8,
    media: parse_common.Media,

    pub fn jsonStringify(self: ContentPart, json: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self) {
            .text => |text| {
                try json.beginObject();
                try json.objectField("type");
                try json.write("input_text");
                try json.objectField("text");
                try json.write(text);
                try json.endObject();
            },
            .media => |media| try writeMediaPart(json, media),
        }
    }
};

/// Whether these recorded items were written by the Messages API rather than
/// by Responses. A session that switched protocols keeps its history, and an
/// item of the other protocol has to be left behind rather than replayed as if
/// it were one of these.
fn recordedByMessages(parsed: std.json.Value) bool {
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string) continue;
        for ([_][]const u8{ "tool_use", "thinking", "redacted_thinking" }) |foreign| {
            if (std.mem.eql(u8, kind.string, foreign)) return true;
        }
    }
    return false;
}

/// All allocations belong to the caller's request-scoped arena.
fn buildInput(
    arena: std.mem.Allocator,
    messages: []const Message,
    /// Where the standing instructions go, when this request carries them in a
    /// member of their own instead of in the input.
    instructions: ?*std.Io.Writer.Allocating,
    /// Where recorded turns are read from when the caller keeps them parsed.
    items_cache: ?*parse_common.ItemsCache,
) ![]const InputItem {
    var input: std.ArrayList(InputItem) = .empty;
    for (messages) |message| {
        if (message.response_items) |items| {
            // Replay opaque items intact, including encrypted reasoning and IDs.
            const parsed = try parse_common.itemsValue(arena, items_cache, items);
            if (parsed != .array) return error.InvalidResponseItems;
            // Content blocks from the other protocol are not Responses items,
            // so such a turn is rebuilt from its summary fields instead.
            if (recordedByMessages(parsed)) {
                try appendTurn(arena, &input, instructions, message);
                continue;
            }
            for (parsed.array.items) |item| {
                if (item != .object) return error.InvalidResponseItems;
                if (instructions) |sink| {
                    if (try takeInstructions(sink, item)) continue;
                }
                try input.append(arena, .{ .replay = item });
            }
            continue;
        }
        try appendTurn(arena, &input, instructions, message);
    }
    return input.items;
}

/// Append one message the way this protocol sends it: a tool's result as the
/// answer to its call, and anything else as a message with the calls it made.
fn appendTurn(
    arena: std.mem.Allocator,
    input: *std.ArrayList(InputItem),
    instructions: ?*std.Io.Writer.Allocating,
    message: Message,
) !void {
    if (std.mem.eql(u8, message.role, "tool")) {
        const call_id = message.tool_call_id orelse return error.MissingCallId;
        const result = message.tool_result orelse return error.MissingToolResult;
        const output = try search_tools.formatToolOutput(arena, result);
        try input.append(arena, .{ .output = .{ .call_id = call_id, .output = output } });
        return;
    }
    if (instructions) |sink| {
        if (carriesInstructions(message.role)) {
            // Standing instructions belong in the member this request has for
            // them, not in the input it replays.
            if (message.content) |content| {
                try sink.writer.writeAll(content);
                try sink.writer.writeByte('\n');
            }
            return;
        }
    }
    if (message.content != null or (message.images != null and message.images.?.len > 0)) {
        try input.append(arena, .{ .message = .{ .role = message.role, .content = try messageContent(arena, message) } });
    }
    if (message.tool_calls) |calls| for (calls) |call| {
        try input.append(arena, .{ .call = .{ .call_id = call.id, .name = call.name, .arguments = call.arguments } });
    };
}

/// The message content as the Responses API takes it: a plain string while
/// the message is text alone, and the array of parts once a media attachment
/// rides along — the media first, then the text.
fn messageContent(arena: std.mem.Allocator, message: Message) !MessageContent {
    const text = message.content orelse "";
    const images = message.images orelse return .{ .text = text };
    if (images.len == 0) return .{ .text = text };
    var parts: std.ArrayList(ContentPart) = .empty;
    for (images) |image| try parts.append(arena, .{ .media = image });
    if (text.len > 0) try parts.append(arena, .{ .text = text });
    return .{ .parts = try parts.toOwnedSlice(arena) };
}

/// One attachment as a Responses part. Images go as the `input_image` part
/// the API defines around a data URL; audio and video go as the
/// `input_audio` and `input_video` parts the full-modality backends (MiMo
/// and kin) define, each around a data URL the same way. A plain OpenAI
/// endpoint carries no video and spells its audio parts otherwise: this is
/// the shape the openai-compatible backends that see audio and video take.
///
/// The data URL is written in three pieces straight into the body. Building
/// it as one string first would hold a second copy of every attachment in
/// memory for the length of every request that replays it: the base64 of a
/// single photo runs to megabytes, and every request sends every one of them
/// back.
fn writeMediaPart(json: *std.json.Stringify, media: parse_common.Media) !void {
    const part_type: []const u8, const url_key: []const u8 = switch (media.kind()) {
        .image => .{ "input_image", "image_url" },
        .audio => .{ "input_audio", "audio_url" },
        .video => .{ "input_video", "video_url" },
    };
    try json.beginObject();
    try json.objectField("type");
    try json.write(part_type);
    try json.objectField(url_key);
    // The URL is one JSON string: the scheme and media type may need the
    // escapes any string does, while the payload is the standard base64
    // alphabet, which no JSON escape touches, and is written as it stands.
    try json.beginWriteRaw();
    try json.writer.writeAll("\"data:");
    try std.json.Stringify.encodeJsonStringChars(media.media_type, json.options, json.writer);
    try json.writer.writeAll(";base64,");
    try json.writer.writeAll(media.data);
    try json.writer.writeByte('"');
    json.endWriteRaw();
    try json.endObject();
}

/// Whether a role carries the request's standing instructions rather than the
/// conversation. The same judgment `anthropic.zig` hoists its system text by.
const carriesInstructions = parse_common.carriesInstructions;

/// Move an item that carries standing instructions into the request's
/// `instructions` text, which is where the ChatGPT backend reads it. Answers
/// whether the item was one of those: such an item is not sent in the input.
///
/// Its text is its content, whichever shape the protocol gave it — a string, or
/// the blocks a replayed item carries.
fn takeInstructions(sink: *std.Io.Writer.Allocating, item: std.json.Value) !bool {
    if (item != .object) return false;
    const role = item.object.get("role") orelse return false;
    if (role != .string or !carriesInstructions(role.string)) return false;
    if (item.object.get("content")) |content| {
        switch (content) {
            .string => |text| try sink.writer.writeAll(text),
            .array => |blocks| for (blocks.items) |block| {
                if (block != .object) continue;
                const text = block.object.get("text") orelse continue;
                if (text == .string) try sink.writer.writeAll(text.string);
            },
            else => {},
        }
        try sink.writer.writeByte('\n');
    }
    return true;
}

/// Whether this block, on its own, says nothing: a text block with no words in
/// it, or one whose only words are whitespace, which the endpoint trims away
/// before it decides whether there is anything to read.
fn saysNothing(block: std.json.Value) bool {
    if (block != .object) return false;
    const text = block.object.get("text") orelse return false;
    if (text != .string) return false;
    return std.mem.trim(u8, text.string, " \t\r\n").len == 0;
}

/// A reply's own items as they may be kept, with the parts that say nothing
/// left out — or null when nothing is left to keep.
///
/// A backend can answer a tool-only turn with an empty `output_text` block
/// beside its calls, and then refuse to read that block back: Kimi answers the
/// next request with `400 Invalid request: text content is empty`. A reply
/// becomes the conversation here, at the one moment it arrives, so the empty
/// part is dropped there and every later request sends back exactly what was
/// stored. Both wire shapes are handled by the one pass: a Responses `message`
/// item carries its blocks under `content`, a Messages `text` block carries its
/// own. Everything else — encrypted reasoning, signatures, call IDs — is kept
/// as it came.
///
/// Allocations belong to `arena`.
pub fn withoutEmptyText(arena: std.mem.Allocator, items: std.json.Value) !?std.json.Value {
    if (items != .array) return items;
    var kept: std.json.Array = .init(arena);
    for (items.array.items) |item| {
        if (saysNothing(item)) continue;
        const content = if (item == .object) item.object.get("content") else null;
        if (content == null or content.? != .array) {
            try kept.append(item);
            continue;
        }
        // A `message` item left without blocks says nothing either.
        const blocks = (try withoutEmptyText(arena, content.?)) orelse continue;
        var object = item.object;
        try object.put(arena, "content", blocks);
        try kept.append(.{ .object = object });
    }
    if (kept.items.len == 0) return null;
    return .{ .array = kept };
}

const Request = struct {
    model: []const u8,
    /// The output limit. The ChatGPT backend takes none on a streamed request.
    max_output_tokens: ?u32 = null,
    store: bool = false,
    stream: bool,
    include: [1][]const u8 = .{"reasoning.encrypted_content"},
    /// What the ChatGPT backend reads in place of the system messages its
    /// `input` no longer carries.
    instructions: ?[]const u8 = null,
    input: []const InputItem,
    tools: ?[]const tool_schema.Function,
    reasoning: ?Reasoning = null,
    thinking: ?Thinking = null,
    /// Codex's fast mode. No other backend has one.
    service_tier: ?[]const u8 = null,
    prompt_cache_retention: ?[]const u8 = null,
};

/// `reasoning.effort`, and whether the thinking is asked to be narrated.
const Reasoning = struct {
    effort: []const u8,
    summary: ?[]const u8 = null,
};

/// `thinking`, as a backend spells a mode it can be told to take.
const Thinking = struct {
    type: []const u8,
};

/// Everything one request body is built from.
const Body = struct {
    model: []const u8,
    max_tokens: u32,
    messages: []const Message,
    /// null omits the tools member.
    selection: ?ToolSelection = null,
    stream: bool = true,
    search: search_tools.SearchBackends = .{},
    /// Where the tools are taken from when a client keeps them built between
    /// requests. Null builds them for this request alone.
    tools_cache: ?*tools_cache.ToolsCache = null,
    tools_generation: u64 = 0,
    /// Where recorded turns are read from when a client keeps them parsed
    /// between requests.
    items_cache: ?*parse_common.ItemsCache = null,
    extras: Extras = .{},
};

/// The members a client's settings add beside the conversation itself. They are
/// rendered with it rather than spliced into it afterwards.
const Extras = struct {
    /// The ChatGPT backend: the system text moves to `instructions`, and no
    /// output limit is sent.
    codex: bool = false,
    reasoning_effort: ?[]const u8 = null,
    reasoning_summary: bool = false,
    thinking: ThinkingMode = .omit,
    service_tier: ?[]const u8 = null,
    prompt_cache_retention: ?[]const u8 = null,
};

/// Built-in definitions can be any slice (including a runtime ArrayList's
/// items). Extra entries retain the existing MCP JSON schema interface.
pub const ToolSelection = struct {
    /// null selects startup defaults; an explicit slice is used unchanged.
    builtin: ?[]const ToolDefinition = null,
    /// Tool names dropped from the startup defaults. A role that must not have
    /// every tool is then described by the few names it lacks, rather than by
    /// every combination of the startup search programs. Applies to the
    /// default set only: an explicit `builtin` is still used unchanged.
    omit: []const []const u8 = &.{},
    extra: []const []const u8 = &.{},
};

/// null omits the tools member; an empty selection emits an empty array.
/// Startup preferences select independent search definitions, never MCP entries.
pub fn buildRequestWithToolSelection(
    allocator: std.mem.Allocator,
    model: []const u8,
    messages: []const Message,
    max_tokens: u32,
    selection: ?ToolSelection,
    stream: bool,
    search: search_tools.SearchBackends,
) ![]u8 {
    return buildRequestBody(allocator, .{
        .model = model,
        .max_tokens = max_tokens,
        .messages = messages,
        .selection = selection,
        .stream = stream,
        .search = search,
    });
}

/// Render one request body in a single pass: the conversation, the tools it is
/// offered, and the settings that ride with them.
///
/// Nothing here reads the body back. It is the whole history, so a second parse
/// of it would cost more than the request itself, on every round of a session.
fn buildRequestBody(allocator: std.mem.Allocator, body: Body) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The system text the ChatGPT backend wants in `instructions` is collected
    // while the input is built, from the messages it is not sent in.
    var instructions: std.Io.Writer.Allocating = .init(arena);
    const input = try buildInput(arena, body.messages, if (body.extras.codex) &instructions else null, body.items_cache);
    const functions = if (body.tools_cache) |cache|
        try cache.functionsFor(body.tools_generation, body.selection, body.search)
    else
        try buildFunctions(arena, body.selection, body.search);
    return std.json.Stringify.valueAlloc(allocator, Request{
        .model = body.model,
        .max_output_tokens = if (body.extras.codex) null else body.max_tokens,
        .stream = body.stream,
        .instructions = if (body.extras.codex) instructions.written() else null,
        .input = input,
        .tools = if (body.selection != null) functions else null,
        .reasoning = if (nonEmpty(body.extras.reasoning_effort)) |effort| .{
            .effort = effort,
            // Told to summarize, the backend narrates what it is thinking as
            // reasoning-summary deltas, which is what the live panel shows. It
            // is only asked for alongside an effort, so a model that does not
            // reason is never sent a member it would reject.
            .summary = if (body.extras.reasoning_summary) "auto" else null,
        } else null,
        .thinking = if (body.extras.thinking.wireValue()) |value| .{ .type = value } else null,
        .service_tier = nonEmpty(body.extras.service_tier),
        .prompt_cache_retention = body.extras.prompt_cache_retention,
    }, .{ .emit_null_optional_fields = false });
}

/// Resolve a tool selection into the definitions a request carries, in the
/// request-scoped arena. Both protocols offer the same tools; only the spelling
/// of a definition differs.
pub fn buildFunctions(
    arena: std.mem.Allocator,
    selection: ?ToolSelection,
    search: search_tools.SearchBackends,
) ![]const tool_schema.Function {
    var functions: std.ArrayList(tool_schema.Function) = .empty;
    const selected = selection orelse return functions.items;
    for (selected.builtin orelse &tool_schema.builtin) |tool| {
        if (selected.builtin == null) {
            if (std.mem.eql(u8, tool.name, "rg") and !search.rg) continue;
            if (std.mem.eql(u8, tool.name, "grep") and search.rg) continue;
            if (std.mem.eql(u8, tool.name, "fd") and !search.fd) continue;
            if (std.mem.eql(u8, tool.name, "find") and search.fd) continue;
            if (isOmitted(selected.omit, tool.name)) continue;
        }
        try functions.append(arena, try tool.function(arena));
    }
    const builtin_count = functions.items.len;
    for (selected.extra) |entry| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, entry, .{});
        try functions.append(arena, try readFunction(parsed));
    }
    std.mem.sort(tool_schema.Function, functions.items[builtin_count..], {}, struct {
        fn lessThan(_: void, a: tool_schema.Function, b: tool_schema.Function) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    // One pass to reject a duplicated name: the names are sorted once and
    // compared side by side, rather than every name against all before it.
    const names = try arena.alloc([]const u8, functions.items.len);
    for (functions.items, names) |function, *name| name.* = function.name;
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var i: usize = 1;
    while (i < names.len) : (i += 1) {
        if (std.mem.eql(u8, names[i - 1], names[i])) return error.DuplicateToolName;
    }
    return functions.items;
}

/// Whether `name` is one of the tool names `omit` lists.
fn isOmitted(omit: []const []const u8, name: []const u8) bool {
    for (omit) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

/// A string member of a reply, or `error.InvalidResponse` for one that is
/// missing or not a string; the shared reader both protocols use.
const stringField = parse_common.stringField;

fn readFunction(tool: std.json.Value) !tool_schema.Function {
    if (tool != .object) return error.InvalidToolSchema;
    const function = tool.object.get("function") orelse tool;
    if (function != .object) return error.InvalidToolSchema;
    const name = try stringField(function, "name");
    const parameters = function.object.get("parameters") orelse return error.InvalidToolSchema;
    if (parameters != .object) return error.InvalidToolSchema;
    const description: ?[]const u8 = if (function.object.get("description")) |value| switch (value) {
        .string => |text| text,
        else => return error.InvalidToolSchema,
    } else null;
    return .{ .name = name, .description = description, .parameters = parameters };
}

/// The plain chain-of-thought text from a response's completed reasoning
/// items, or null when there is none. DeepSeek's thinking mode requires the
/// reasoning to be passed back on later tool-carrying turns, even when the
/// reply that followed it was cut off by the token limit.
fn reasoningText(allocator: std.mem.Allocator, output: std.json.Value) !?[]u8 {
    if (output != .array) return null;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    var first = true;
    for (output.array.items) |item| {
        if (item != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "reasoning")) continue;
        if (item.object.get("status")) |status| {
            if (status != .string or !std.mem.eql(u8, status.string, "completed")) continue;
        }
        const blocks = item.object.get("content") orelse continue;
        if (blocks != .array) continue;
        for (blocks.array.items) |block| {
            if (block != .object) continue;
            const block_type = block.object.get("type") orelse continue;
            if (block_type != .string or !std.mem.eql(u8, block_type.string, "reasoning_text")) continue;
            const text = block.object.get("text") orelse continue;
            if (text != .string) continue;
            if (!first) try w.writeByte('\n');
            first = false;
            try w.writeAll(text.string);
        }
    }
    if (first) {
        aw.deinit();
        return null;
    }
    return try aw.toOwnedSlice();
}

/// Missing or malformed counters are zero, not estimates. A report needs at
/// least one explicit nonnegative integer counter; an empty object is not one.
const usageCounter = parse_common.usageCounter;

fn parseUsage(root: std.json.Value) ?Usage {
    if (root != .object) return null;
    const usage = root.object.get("usage") orelse return null;
    if (usage != .object) return null;
    const input = usageCounter(usage, "input_tokens");
    const output = usageCounter(usage, "output_tokens");
    const total = usageCounter(usage, "total_tokens");
    const cached = usageCounter(usage.object.get("input_tokens_details") orelse .null, "cached_tokens");
    const reasoning = usageCounter(usage.object.get("output_tokens_details") orelse .null, "reasoning_tokens");
    if (input == null and output == null and total == null and cached == null and reasoning == null) return null;
    return .{
        .input_tokens = input orelse 0,
        .output_tokens = output orelse 0,
        .total_tokens = total orelse 0,
        .cached_tokens = cached orelse 0,
        .cache_usage_reported = cached != null,
        .reasoning_tokens = reasoning orelse 0,
    };
}

/// Parse only terminal Responses objects. Incomplete tool calls never execute.
pub fn parseResponse(allocator: std.mem.Allocator, body: []const u8) !ApiResponse {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    return parseResponseValue(allocator, parsed.value);
}

/// The same read from an answer already parsed to a document: the text, the
/// calls and the reason it stopped, as this protocol spells them.
///
/// What the two protocols share — reading a string, a counter, the calls and
/// their uniqueness, the finish reason — is read by `parse_common`; only the
/// mapping of output items to content is this protocol's own.
pub fn parseResponseValue(allocator: std.mem.Allocator, root: std.json.Value) !ApiResponse {
    if (root != .object) return error.InvalidResponse;
    if (root.object.get("error")) |api_error| if (api_error != .null) return error.ApiError;
    const status = try stringField(root, "status");
    // A cut-off reply is not a failure: its text is worth keeping so the agent
    // can continue it. Only the token limit is recoverable, and a partial tool
    // call in it is never dispatched or replayed.
    const truncated = std.mem.eql(u8, status, "incomplete");
    if (truncated) {
        const details = root.object.get("incomplete_details") orelse return error.ResponseNotCompleted;
        if (details != .object) return error.ResponseNotCompleted;
        const reason = try stringField(details, "reason");
        if (!std.mem.eql(u8, reason, "max_output_tokens")) return error.ResponseNotCompleted;
    } else if (!std.mem.eql(u8, status, "completed")) return error.ResponseNotCompleted;
    const output = root.object.get("output") orelse return error.InvalidResponse;
    if (output != .array) return error.InvalidResponse;
    var content: std.Io.Writer.Allocating = .init(allocator);
    defer content.deinit();
    var calls: parse_common.CallCollector = .init(allocator);
    defer calls.deinit();
    for (output.array.items) |item| {
        const kind = try stringField(item, "type");
        const is_message = std.mem.eql(u8, kind, "message");
        if (!truncated and (std.mem.eql(u8, kind, "function_call") or is_message)) {
            if (item.object.get("status")) |item_status| {
                if (item_status != .string or !std.mem.eql(u8, item_status.string, "completed")) return error.ResponseNotCompleted;
            }
        }
        if (std.mem.eql(u8, kind, "function_call")) {
            // The arguments of a call cut off by the token limit are not valid
            // JSON, so the call is dropped instead of executed or replayed.
            if (truncated) continue;
            const id = try stringField(item, "call_id");
            const name = try stringField(item, "name");
            const arguments = try stringField(item, "arguments");
            if (id.len == 0 or name.len == 0) return error.InvalidResponse;
            try calls.add(id, name, arguments);
        } else if (is_message) {
            if (!std.mem.eql(u8, try stringField(item, "role"), "assistant")) return error.InvalidResponse;
            const blocks = item.object.get("content") orelse return error.InvalidResponse;
            if (blocks != .array) return error.InvalidResponse;
            for (blocks.array.items) |block| {
                const block_type = try stringField(block, "type");
                if (std.mem.eql(u8, block_type, "output_text")) {
                    try content.writer.writeAll(try stringField(block, "text"));
                } else if (std.mem.eql(u8, block_type, "refusal")) {
                    try content.writer.writeAll(try stringField(block, "refusal"));
                } else return error.UnsupportedOutputItem;
            }
        } else if (!truncated and !std.mem.eql(u8, kind, "reasoning")) return error.UnsupportedOutputItem;
    }
    if (!truncated and calls.count() == 0 and content.written().len == 0) return error.EmptyResponse;
    const text = if (content.written().len > 0) try content.toOwnedSlice() else null;
    errdefer if (text) |value| allocator.free(value);
    // Incomplete output items must not be replayed: a partial call or message
    // would be sent back to the model as if it had been completed.
    //
    // What is complete is stored as it came, apart from the parts that say
    // nothing: the conversation carries this reply from now on, and an empty
    // text block is refused when it comes back (see `withoutEmptyText`).
    var kept_arena = std.heap.ArenaAllocator.init(allocator);
    defer kept_arena.deinit();
    const raw_items = if (truncated) null else blk: {
        const kept = try withoutEmptyText(kept_arena.allocator(), output);
        break :blk if (kept) |value| try std.json.Stringify.valueAlloc(allocator, value, .{}) else null;
    };
    errdefer if (raw_items) |items| allocator.free(items);
    // Keep the chain-of-thought as plain text. Incomplete output items are not
    // replayed, but the reasoning is complete and thinking mode requires it to
    // be passed back when the next request carries tools.
    const reasoning = try reasoningText(allocator, output);
    errdefer if (reasoning) |value| allocator.free(value);
    const reason = try parse_common.finishReason(allocator, truncated, calls.count() > 0);
    errdefer allocator.free(reason);
    return .{
        .content = text,
        .reasoning_content = reasoning,
        .response_items = raw_items,
        .tool_calls = try calls.finish(),
        .finish_reason = reason,
        .usage = parseUsage(root),
    };
}

/// The server's own message for a failed request, as the answer carries it,
/// or null when the answer is not shaped like a failure.
fn apiErrorMessage(allocator: std.mem.Allocator, root: std.json.Value) ?[]u8 {
    if (root != .object) return null;
    const err_val = root.object.get("error") orelse return null;
    if (err_val != .object) return null;
    const msg_val = err_val.object.get("message") orelse return null;
    if (msg_val != .string) return null;
    return allocator.dupe(u8, msg_val.string) catch null;
}

/// Rough token estimate, independent of server-reported accounting.
/// Used only for preflight sizing and trace request metadata:
/// ASCII text is about four bytes per token, and each non-ASCII codepoint
/// (CJK included) counts as one. Never contributes to usage counters.
pub fn estimateTokens(bytes: []const u8) u64 {
    var tokens: u64 = 0;
    var ascii_run: u64 = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (byte < 0x80) {
            ascii_run += 1;
            i += 1;
            continue;
        }
        tokens += (ascii_run + 3) / 4;
        ascii_run = 0;
        const len = std.unicode.utf8ByteSequenceLength(byte) catch {
            tokens += 1;
            i += 1;
            continue;
        };
        if (i + len > bytes.len) {
            tokens += 1;
            i += 1;
            continue;
        }
        tokens += 1;
        i += len;
    }
    tokens += (ascii_run + 3) / 4;
    return @max(tokens, 1);
}

test "extra tool order is stable and every duplicate name is rejected" {
    const a = std.testing.allocator;
    const x = "{\"name\":\"x\",\"parameters\":{}}";
    const y = "{\"name\":\"y\",\"parameters\":{}}";
    const different_x = "{\"name\":\"x\",\"parameters\":{\"type\":\"object\"}}";
    const first = try buildRequestWithToolSelection(a, "m", &.{}, 10, .{ .extra = &.{ x, y } }, false, .{});
    defer a.free(first);
    const second = try buildRequestWithToolSelection(a, "m", &.{}, 10, .{ .extra = &.{ y, x } }, false, .{});
    defer a.free(second);
    try std.testing.expectEqualStrings(first, second);
    for ([_][]const u8{ x, different_x }) |duplicate| {
        try std.testing.expectError(error.DuplicateToolName, buildRequestWithToolSelection(a, "m", &.{}, 10, .{ .extra = &.{ x, duplicate } }, false, .{}));
    }
    try std.testing.expectError(error.DuplicateToolName, buildRequestWithToolSelection(a, "m", &.{}, 10, .{ .extra = &.{"{\"name\":\"read\",\"parameters\":{}}"} }, false, .{}));
    try std.testing.expectError(error.DuplicateToolName, buildRequestWithToolSelection(a, "m", &.{}, 10, .{ .builtin = &.{ tool_schema.read, tool_schema.read } }, false, .{}));
}

test "cache usage distinguishes absent from explicit zero" {
    const a = std.testing.allocator;
    const absent = try std.json.parseFromSlice(std.json.Value, a, "{\"usage\":{\"input_tokens\":1}}", .{});
    defer absent.deinit();
    const zero = try std.json.parseFromSlice(std.json.Value, a, "{\"usage\":{\"input_tokens_details\":{\"cached_tokens\":0}}}", .{});
    defer zero.deinit();
    try std.testing.expect(!parseUsage(absent.value).?.cache_usage_reported);
    try std.testing.expect(parseUsage(zero.value).?.cache_usage_reported);
}

test "cache retention is borrowed and projected identically for ordinary and Codex requests" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    // Restore the borrowed test values before Config frees its owned strings.
    const original_retention = config.prompt_cache_retention;
    defer config.prompt_cache_retention = original_retention;
    const retentions = [_]?[]const u8{ null, "", "in_memory", "24h" };
    for ([_]bool{ false, true }) |codex| {
        for (retentions) |retention| {
            config.prompt_cache_retention = retention;
            var client = Client.init(a, std.testing.io, config);
            defer client.deinit();
            if (retention) |value| {
                try std.testing.expect(client.prompt_cache_retention.?.ptr == value.ptr);
            } else try std.testing.expect(client.prompt_cache_retention == null);
            client.codex_auth_path = if (codex) "unused" else null;
            const request = try client.buildWireRequest(&.{}, &.{});
            defer a.free(request);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, request, .{});
            defer parsed.deinit();
            if (retention) |value| {
                try std.testing.expectEqualStrings(value, parsed.value.object.get("prompt_cache_retention").?.string);
            } else try std.testing.expect(!parsed.value.object.contains("prompt_cache_retention"));
            if (retention == null) {
                // With no setting of its own, the body holds the plain request
                // and nothing else, apart from the one adaptation the ChatGPT
                // backend asks for.
                const ordinary = try buildRequestWithToolSelection(a, client.model, &.{}, client.max_tokens, .{}, true, client.search);
                defer a.free(ordinary);
                var expected = try std.json.parseFromSlice(std.json.Value, a, ordinary, .{});
                defer expected.deinit();
                if (codex) {
                    _ = expected.value.object.swapRemove("max_output_tokens");
                    try expected.value.object.put(expected.arena.allocator(), "instructions", .{ .string = "" });
                }
                try std.testing.expectEqual(expected.value.object.count(), parsed.value.object.count());
                for (expected.value.object.keys()) |member| {
                    const wanted = try std.json.Stringify.valueAlloc(a, expected.value.object.get(member).?, .{});
                    defer a.free(wanted);
                    const found = try std.json.Stringify.valueAlloc(a, parsed.value.object.get(member) orelse return error.TestExpectedEqual, .{});
                    defer a.free(found);
                    try std.testing.expectEqualStrings(wanted, found);
                }
            }
        }
    }
}

test "a failed request is sent again only when that can work" {
    // A connection the server closed under a pooled request, and the statuses
    // that say the server was busy, are worth another attempt.
    try std.testing.expect(isTransientNetworkError(error.HttpConnectionClosing));
    try std.testing.expect(isTransientNetworkError(error.ConnectionResetByPeer));
    try std.testing.expect(isTransientNetworkError(error.BrokenPipe));
    try std.testing.expect(isTransientNetworkError(error.ConnectionTimedOut));
    // The names a buffered writer and reader fail under stand for the same
    // transport failures, so a failed write is worth another connection too.
    try std.testing.expect(isTransientNetworkError(error.WriteFailed));
    try std.testing.expect(isTransientNetworkError(error.ReadFailed));
    // A lookup no nameserver answered is the network's failure, not the
    // request's: the retry resolves the name again.
    try std.testing.expect(isTransientNetworkError(error.NameServerFailure));
    try std.testing.expect(isTransientStatus(.too_many_requests));
    try std.testing.expect(isTransientStatus(.service_unavailable));
    try std.testing.expect(isTransientStatus(.gateway_timeout));
    // A request the server refused, and a status that says it was wrong, are
    // not: they fail the same way however often they are sent. Neither is a
    // name that does not exist, which no number of lookups will find.
    try std.testing.expect(!isTransientNetworkError(error.ApiError));
    try std.testing.expect(!isTransientNetworkError(error.ConnectionRefused));
    try std.testing.expect(!isTransientNetworkError(error.UnknownHostName));
    try std.testing.expect(!isTransientStatus(.bad_request));
    try std.testing.expect(!isTransientStatus(.unauthorized));
    // A body that names a full queue or an overloaded model is worth another
    // attempt whatever number it arrived under: the ChatGPT backend sheds a
    // request it has already accepted, so that answer is a 200.
    try std.testing.expect(isTransientErrorBody(std.testing.allocator, "{\"error\":{\"code\":\"server_overloaded\",\"message\":\"Our servers are currently overloaded. Please try again later.\"}}"));
    try std.testing.expect(isTransientErrorBody(std.testing.allocator, "{\"status\":\"failed\",\"error\":{\"code\":\"queue_full\"}}"));
    // The server's own words, when it sends no code at all.
    try std.testing.expect(isTransientErrorBody(std.testing.allocator, "Selected model is at capacity. Please try a different model."));
    // A model that does not exist, and a request that was wrong, fail the same
    // way however often they are sent.
    try std.testing.expect(!isTransientErrorBody(std.testing.allocator, "{\"error\":{\"code\":\"model_not_found\",\"message\":\"The 'gpt-5.4' model is not supported when using Codex with a ChatGPT account.\"}}"));
    try std.testing.expect(!isTransientErrorBody(std.testing.allocator, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad request\"}}"));
    // A proxy's challenge page says "try again later" about itself; the model
    // was never asked.
    try std.testing.expect(!isTransientErrorBody(std.testing.allocator, "<html><head><title>403</title></head><body>Please try again later.</body></html>"));

    try std.testing.expect(shouldRetry(0, false, true));
    try std.testing.expect(shouldRetry(1, false, true));
    try std.testing.expect(shouldRetry(2, false, true));
    try std.testing.expect(shouldRetry(3, false, true));
    // The fifth attempt is the last one.
    try std.testing.expect(!shouldRetry(4, false, true));
    // Text that already reached the screen must never arrive twice.
    try std.testing.expect(!shouldRetry(0, true, true));
    // A failure a retry cannot fix is reported as it is.
    try std.testing.expect(!shouldRetry(0, false, false));
}

/// A transport whose first attempts fail the way a lookup does when no
/// nameserver answers before the timeout, and which then answers.
const LookupTransport = struct {
    lookups_lost: usize,
    attempts: usize = 0,

    fn send(context: *anyopaque, allocator: std.mem.Allocator, _: []const u8) ![]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.attempts += 1;
        if (self.lookups_lost > 0) {
            self.lookups_lost -= 1;
            return error.NameServerFailure;
        }
        return allocator.dupe(u8,
            \\{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"recovered"}]}]}
        );
    }

    fn onText(_: *anyopaque, _: []const u8) void {}
};

test "a request whose name lookup reached no nameserver is sent again" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(a, std.testing.io, config);
    defer client.deinit();
    var transport = LookupTransport{ .lookups_lost = 1 };
    client.transport = .{ .context = &transport, .send = LookupTransport.send };
    const sink = StreamSink{ .context = &transport, .onText = LookupTransport.onText };
    // However the request failed, the turn has an answer: the name that went
    // unanswered is looked up again on a fresh attempt.
    const response = try client.respondStreaming(&.{}, &.{}, sink);
    defer response.deinit(a);
    try std.testing.expectEqualStrings("recovered", response.content.?);
    try std.testing.expectEqual(@as(usize, 2), transport.attempts);
}

test "an http failure is kept until the caller asks for it" {
    const allocator = std.testing.allocator;

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const config = try Config.load(allocator, std.testing.io, &env);
    defer config.deinit();

    var client = Client.init(allocator, std.testing.io, config);
    defer client.deinit();

    try std.testing.expectEqual(@as(?[]u8, null), client.takeHttpError());

    client.recordHttpError(.too_many_requests, "{\"error\":{\"message\":\"rate limit reached\"}}");
    // Recording a second failure drops the one before it rather than stacking:
    // only the newest request's outcome is worth reporting.
    client.recordHttpError(.internal_server_error, "{}");
    const reported = client.takeHttpError() orelse return error.TestUnexpectedResult;
    defer allocator.free(reported);
    try std.testing.expectEqualStrings("HTTP error: 500", reported);
    // Taking it clears it, so one failure is reported once.
    try std.testing.expectEqual(@as(?[]u8, null), client.takeHttpError());

    // The server's own words are what makes a failure actionable.
    client.recordHttpError(.too_many_requests, "{\"error\":{\"message\":\"rate limit reached\"}}");
    const message = client.takeHttpError() orelse return error.TestUnexpectedResult;
    defer allocator.free(message);
    try std.testing.expectEqualStrings("API error (HTTP 429): rate limit reached", message);

    // A failure the backend delivers inside a successful answer: the status
    // says nothing, and the body says the model is busy. It is worth another
    // attempt, and the wait it asked for is kept with it.
    client.recordHttpError(
        .ok,
        "{\"error\":{\"code\":\"server_overloaded\",\"message\":\"Our servers are currently overloaded. Please try again later.\"}}",
    );
    const busy = client.takeHttpError() orelse return error.TestUnexpectedResult;
    defer allocator.free(busy);
    try std.testing.expectEqualStrings("API error (HTTP 200): Our servers are currently overloaded. Please try again later.", busy);
    try std.testing.expect(client.retryable_status);
    // The same status with a request the backend refused is the end of the
    // turn, not a wait.
    client.recordHttpError(.ok, "{\"error\":{\"code\":\"invalid_request\",\"message\":\"bad input\"}}");
    try std.testing.expect(!client.retryable_status);
}

test "a retry waits the server's own time when it gave one" {
    // This client's backoff, for an answer that said nothing.
    try std.testing.expectEqual(@as(i64, 1000), retryDelayMs(0, null));
    try std.testing.expectEqual(@as(i64, 2000), retryDelayMs(1, null));
    try std.testing.expectEqual(@as(i64, 8000), retryDelayMs(3, null));
    // Capped: a turn is not worth waiting minutes out, however busy the model.
    try std.testing.expectEqual(@as(i64, 30_000), retryDelayMs(6, null));
    // The server's own hint wins, and the cap applies to it too.
    try std.testing.expectEqual(@as(i64, 5000), retryDelayMs(0, 5000));
    try std.testing.expectEqual(@as(i64, 30_000), retryDelayMs(0, 600_000));

    try std.testing.expectEqual(@as(?i64, 2000), parseRetryAfter("2"));
    try std.testing.expectEqual(@as(?i64, 2000), parseRetryAfter(" 2 "));
    // A count past the cap is the cap, and the largest number a header can
    // carry does not overflow its way there: the far end writes this value.
    try std.testing.expectEqual(@as(?i64, 30_000), parseRetryAfter("31"));
    try std.testing.expectEqual(@as(?i64, 30_000), parseRetryAfter("9223372036854775807"));
    // A date names a maintenance window rather than a wait, a zero says "now",
    // and a negative count is not a delay at all.
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("Wed, 21 Oct 2015 07:28:00 GMT"));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("0"));
    try std.testing.expectEqual(@as(?i64, null), parseRetryAfter("-5"));
}

test "the codex model list is asked for as the configured client version" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const url = try modelsUrl(a, "https://chatgpt.com/backend-api/codex/models", "0.170.0");
    defer a.free(url);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/models?client_version=0.170.0", url);

    try env.put("AI_CODEX_CLIENT_VERSION", "9.9.9");
    const config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    try std.testing.expectEqualStrings("9.9.9", config.codex_client_version.?);
    var client = Client.init(a, std.testing.io, config);
    defer client.deinit();
    // The client asks as the configured version, which is what decides how much
    // of the catalogue the backend offers.
    try std.testing.expectEqualStrings("9.9.9", (client.codex_client_version orelse codex_auth.client_version));
    // With nothing configured it asks as the CLI version this build was written
    // against, which is dotted the way the backend expects.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, codex_auth.client_version, "."));
}

test "an error event ends the stream with the server's own words" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(a, std.testing.io, config);
    defer client.deinit();
    var context: u8 = 0;
    const sink = StreamSink{ .context = &context, .onText = UsageTestTransport.onText };
    var state: StreamState = .init(a);
    defer state.deinit();

    // A stream that was opened and then shed says so in an event of its own.
    const overloaded = "{\"type\":\"error\",\"error\":{\"code\":\"server_overloaded\",\"message\":\"Our servers are currently overloaded. Please try again later.\"}}";
    try std.testing.expectError(error.ApiError, client.dispatchSse(overloaded, sink, &state));
    const message = client.takeHttpError() orelse return error.TestUnexpectedResult;
    defer a.free(message);
    try std.testing.expectEqualStrings("API error: Our servers are currently overloaded. Please try again later.", message);
    // The code decides whether the turn waits the stream out or ends on it.
    try std.testing.expect(client.retryable_status);
    // Nothing completed, so the caller is never handed a half-built answer.
    try std.testing.expect(state.completed == null);

    // The same shape with a request the backend refused outright.
    try std.testing.expectError(error.ApiError, client.dispatchSse(
        "{\"type\":\"error\",\"code\":\"invalid_request\",\"message\":\"bad input\"}",
        sink,
        &state,
    ));
    try std.testing.expect(!client.retryable_status);
}

test "only a refused credential is worth refreshing and sending again" {
    const allocator = std.testing.allocator;

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const config = try Config.load(allocator, std.testing.io, &env);
    defer config.deinit();

    var client = Client.init(allocator, std.testing.io, config);
    defer client.deinit();

    client.last_status = .unauthorized;
    // Nothing to refresh without a credential file to refresh from.
    try std.testing.expect(!client.shouldReauthenticate(error.ApiError, false));

    client.codex_auth_path = "/tmp/codex-auth.json";
    try std.testing.expect(client.shouldReauthenticate(error.ApiError, false));
    // One new token per request: a second refusal is the sign-in's, not the
    // clock's, and is reported.
    try std.testing.expect(!client.shouldReauthenticate(error.ApiError, true));
    // Other failures are not the credential's.
    try std.testing.expect(!client.shouldReauthenticate(error.OutOfMemory, false));
    client.last_status = .too_many_requests;
    try std.testing.expect(!client.shouldReauthenticate(error.ApiError, false));

    // When the refresh fails instead, its message is the one the turn reports:
    // it says what the reader has to do, which the 401 cannot.
    client.discardHttpError();
    client.setHttpError("Codex sign-in expired and could not be refreshed: run `zagent login`");
    const reported = client.takeHttpError() orelse return error.TestUnexpectedResult;
    defer allocator.free(reported);
    try std.testing.expectEqualStrings("Codex sign-in expired and could not be refreshed: run `zagent login`", reported);
}

test "Responses request uses typed items and flat non-strict function schemas" {
    const a = std.testing.allocator;
    var calls = [_]ToolCallData{.{ .id = "call_1", .name = "shell", .arguments = "{}" }};
    const messages = [_]Message{
        .{ .role = "system", .content = "instructions", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
        .{ .role = "assistant", .content = "working", .reasoning_content = "legacy", .tool_calls = &calls, .tool_call_id = null },
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = "call_1", .tool_result = .{ .output = "result", .is_error = false } },
    };
    const borrowed = [_][]const u8{"{\"type\":\"function\",\"function\":{\"name\":\"mcp__test__search\",\"parameters\":{\"type\":\"object\",\"properties\":{}}}}"};
    const encoded = try buildRequestWithToolSelection(a, "provider/model-name", &messages, 1234, .{ .extra = &borrowed }, false, .{});
    defer a.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(root.get("messages") == null and root.get("max_tokens") == null and root.get("thinking") == null);
    try std.testing.expectEqualStrings("provider/model-name", root.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 1234), root.get("max_output_tokens").?.integer);
    try std.testing.expect(!root.get("store").?.bool);
    const input = root.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), input.len);
    // Reasoning is replayed only through exact Responses output items.
    try std.testing.expectEqualStrings("assistant", input[1].object.get("role").?.string);
    try std.testing.expect(input[1].object.get("reasoning_content") == null);
    try std.testing.expectEqualStrings("function_call", input[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("call_1", input[2].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("function_call_output", input[3].object.get("type").?.string);
    try std.testing.expectEqualStrings("call_1", input[3].object.get("call_id").?.string);
    const tools = root.get("tools").?.array.items;
    for (tools) |tool| {
        try std.testing.expect(tool.object.get("function") == null);
        try std.testing.expect(tool.object.get("name").? == .string);
        try std.testing.expect(!tool.object.get("strict").?.bool);
    }
    try std.testing.expectEqualStrings("mcp__test__search", tools[tools.len - 1].object.get("name").?.string);
}

test "Responses request escapes strings and rejects malformed replay" {
    const a = std.testing.allocator;
    const tricky = "quote\" backslash\\ newline\n测试";
    var calls = [_]ToolCallData{.{ .id = tricky, .name = tricky, .arguments = "{\"path\":\"a\\\"b\"}" }};
    const messages = [_]Message{
        .{ .role = "user", .content = tricky, .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
        .{ .role = "assistant", .content = tricky, .reasoning_content = tricky, .tool_calls = &calls, .tool_call_id = null },
        .{ .role = "tool", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = tricky, .tool_result = .{ .output = tricky, .is_error = true, .exit_code = 7, .timed_out = true, .ccr_id = "abcdef012345".* } },
    };
    const encoded = try buildRequestWithToolSelection(a, tricky, &messages, 32, null, false, .{});
    defer a.free(encoded);
    const parsed = try std.json.parseFromSlice(struct {
        model: []const u8,
        max_output_tokens: u32,
        store: bool,
        stream: bool,
        include: []const []const u8,
        input: []const struct {
            type: ?[]const u8 = null,
            role: ?[]const u8 = null,
            content: ?std.json.Value = null,
            call_id: ?[]const u8 = null,
            name: ?[]const u8 = null,
            arguments: ?[]const u8 = null,
            output: ?[]const u8 = null,
        },
    }, a, encoded, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings(tricky, parsed.value.model);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.include.len);
    const items = parsed.value.input;
    try std.testing.expectEqualStrings(tricky, items[0].content.?.string);
    try std.testing.expectEqualStrings(tricky, items[1].content.?.string);
    try std.testing.expectEqualStrings(tricky, items[2].call_id.?);
    try std.testing.expectEqualStrings(tricky, items[2].name.?);
    const tool_output = try std.json.parseFromSlice(std.json.Value, a, items[3].output.?, .{});
    defer tool_output.deinit();
    try std.testing.expectEqualStrings(tricky, tool_output.value.object.get("output").?.string);
    try std.testing.expectEqualStrings("abcdef012345", tool_output.value.object.get("ccr_id").?.string);
    try std.testing.expect(tool_output.value.object.get("is_error").?.bool);
    try std.testing.expectEqual(@as(i64, 7), tool_output.value.object.get("exit_code").?.integer);
    try std.testing.expect(tool_output.value.object.get("timed_out").?.bool);
    try std.testing.expect(tool_output.value.object.get("termination").? == .null);
    try std.testing.expect(tool_output.value.object.get("content") == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, encoded, '\n') == null);

    // Replayed items must be a JSON array of objects, never a splice point.
    const broken = [_]Message{.{ .role = "assistant", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = null, .response_items = "{\"type\":\"message\"}" }};
    try std.testing.expectError(error.InvalidResponseItems, buildRequestWithToolSelection(a, "m", &broken, 8, null, false, .{}));
    const garbage = [_]Message{.{ .role = "assistant", .content = null, .reasoning_content = null, .tool_calls = null, .tool_call_id = null, .response_items = "[] , \"injected\":true" }};
    try std.testing.expectError(error.SyntaxError, buildRequestWithToolSelection(a, "m", &garbage, 8, null, false, .{}));
}

test "Responses parsing keeps call_id separate from item IDs and replays all output" {
    const a = std.testing.allocator;
    const body =
        \\{"status":"completed","error":null,"output":[
        \\ {"id":"rs_1","type":"reasoning","summary":[],"encrypted_content":"opaque-token"},
        \\ {"id":"msg_1","type":"message","role":"assistant","content":[{"type":"output_text","text":"First "},{"type":"output_text","text":"second"}]},
        \\ {"id":"fc_1","type":"function_call","call_id":"call_1","name":"shell","arguments":"{}"},
        \\ {"id":"fc_2","type":"function_call","call_id":"call_2","name":"read_file","arguments":"{}"}]}
    ;
    const response = try parseResponse(a, body);
    defer response.deinit(a);
    try std.testing.expectEqualStrings("First second", response.content.?);
    try std.testing.expectEqualStrings("tool_calls", response.finish_reason);
    try std.testing.expectEqual(@as(usize, 2), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("call_1", response.tool_calls.?[0].id);
    const messages = [_]Message{.{ .role = "assistant", .content = response.content, .reasoning_content = null, .tool_calls = response.tool_calls, .tool_call_id = null, .response_items = response.response_items }};
    const request = try buildRequestWithToolSelection(a, "model", &messages, 1000, null, false, .{});
    defer a.free(request);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, request, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("tools") == null);
    const replayed = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), replayed.len);
    try std.testing.expectEqualStrings("opaque-token", replayed[0].object.get("encrypted_content").?.string);
    try std.testing.expectEqualStrings("fc_1", replayed[2].object.get("id").?.string);
}

test "a reply is recorded without the text blocks that say nothing" {
    const a = std.testing.allocator;
    // What Kimi writes for a turn that only calls tools: an assistant message
    // whose only block is empty, beside the call. Sending that block back is
    // what the endpoint refuses with "Invalid request: text content is empty",
    // so the reply is stored without it — and only it.
    const body =
        \\{"status":"completed","output":[
        \\ {"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"opaque"},
        \\ {"type":"message","id":"msg_1","status":"completed","role":"assistant","content":[{"type":"output_text","text":"","annotations":[]}]},
        \\ {"type":"function_call","id":"fc_1","status":"completed","call_id":"call_1","name":"shell","arguments":"{}"},
        \\ {"type":"message","id":"msg_2","status":"completed","role":"assistant","content":[{"type":"output_text","text":"kept"}]}]}
    ;
    const response = try parseResponse(a, body);
    defer response.deinit(a);
    try std.testing.expectEqualStrings("kept", response.content.?);
    const items = response.response_items.?;
    try std.testing.expect(std.mem.indexOf(u8, items, "msg_1") == null);
    try std.testing.expect(std.mem.indexOf(u8, items, "\"text\":\"\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, items, "opaque") != null);
    try std.testing.expect(std.mem.indexOf(u8, items, "call_1") != null);
    // The request carries exactly what was kept, in the order it arrived.
    const messages = [_]Message{.{ .role = "assistant", .content = response.content, .reasoning_content = null, .tool_calls = response.tool_calls, .tool_call_id = null, .response_items = items }};
    const encoded = try buildRequestWithToolSelection(a, "m", &messages, 8, null, false, .{});
    defer a.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), input.len);
    try std.testing.expectEqualStrings("reasoning", input[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call", input[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("msg_2", input[2].object.get("id").?.string);

    // A message whose only words are whitespace says nothing either.
    const blank = try parseResponse(a, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"msg_3\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\" \\n\"}]},{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\",\"arguments\":\"{}\"}]}");
    defer blank.deinit(a);
    const blank_items = blank.response_items.?;
    try std.testing.expect(std.mem.indexOf(u8, blank_items, "msg_3") == null);
    try std.testing.expect(std.mem.indexOf(u8, blank_items, "\"c\"") != null);
}

test "Responses refuses nonterminal, malformed and ambiguous outputs" {
    const a = std.testing.allocator;
    const incomplete = try parseResponse(a, "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[{\"type\":\"function_call\"}]}");
    defer incomplete.deinit(a);
    try std.testing.expectEqualStrings("length", incomplete.finish_reason);
    try std.testing.expect(incomplete.tool_calls == null);
    try std.testing.expect(incomplete.content == null);
    try std.testing.expect(incomplete.response_items == null);
    // The text a truncated reply did produce is kept, while its incomplete
    // message is never replayed as if it had been completed.
    const partial = try parseResponse(a, "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"incomplete\",\"content\":[{\"type\":\"output_text\",\"text\":\"half an ans\"}]}]}");
    defer partial.deinit(a);
    try std.testing.expectEqualStrings("length", partial.finish_reason);
    try std.testing.expectEqualStrings("half an ans", partial.content.?);
    try std.testing.expect(partial.response_items == null);
    try std.testing.expect(partial.tool_calls == null);
    try std.testing.expectError(error.ResponseNotCompleted, parseResponse(a, "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"},\"output\":[]}"));
    try std.testing.expectError(error.ResponseNotCompleted, parseResponse(a, "{\"status\":\"incomplete\",\"output\":[]}"));
    try std.testing.expectError(error.ApiError, parseResponse(a, "{\"status\":\"failed\",\"error\":{\"message\":\"failure\"}}"));
    try std.testing.expectError(error.ResponseNotCompleted, parseResponse(a, "{\"status\":\"in_progress\",\"output\":[]}"));
    try std.testing.expectError(error.EmptyResponse, parseResponse(a, "{\"status\":\"completed\",\"output\":[]}"));
    try std.testing.expectError(error.InvalidResponse, parseResponse(a, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"id\":\"wrong-id\",\"name\":\"shell\",\"arguments\":\"{}\"}]}"));
    try std.testing.expectError(error.DuplicateCallId, parseResponse(a, "{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"same\",\"name\":\"shell\",\"arguments\":\"{}\"},{\"type\":\"function_call\",\"call_id\":\"same\",\"name\":\"shell\",\"arguments\":\"{}\"}]}"));
    const refusal = try parseResponse(a, "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"Cannot do that\"}]}]}");
    defer refusal.deinit(a);
    try std.testing.expectEqualStrings("Cannot do that", refusal.content.?);
}

test "sse reasoning deltas reach the sink without counting as answer text" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const config = try Config.load(allocator, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(allocator, std.testing.io, config);
    defer client.deinit();

    const Capture = struct {
        allocator: std.mem.Allocator,
        text: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,
        fn onText(context: *anyopaque, delta: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.text.appendSlice(self.allocator, delta) catch {};
        }
        fn onReasoning(context: *anyopaque, delta: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reasoning.appendSlice(self.allocator, delta) catch {};
        }
    };
    var capture = Capture{ .allocator = allocator };
    defer capture.text.deinit(allocator);
    defer capture.reasoning.deinit(allocator);
    const sink = StreamSink{ .context = &capture, .onText = Capture.onText, .onReasoning = Capture.onReasoning };

    var state: StreamState = .init(allocator);
    defer state.deinit();

    // Both shapes the protocol narrates thinking in: the model's own text and
    // the summary a reasoning request asks for.
    try client.dispatchSse("{\"type\":\"response.reasoning_text.delta\",\"delta\":\"weigh \",\"item_id\":\"rs_1\",\"output_index\":0}", sink, &state);
    try client.dispatchSse("{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"the options\",\"item_id\":\"rs_1\",\"output_index\":0}", sink, &state);
    try client.dispatchSse("{\"type\":\"response.output_text.delta\",\"delta\":\"answer\"}", sink, &state);

    try std.testing.expectEqualStrings("weigh the options", capture.reasoning.items);
    try std.testing.expectEqualStrings("answer", capture.text.items);

    // A sink that shows only the answer simply gets none of it.
    const Anonymous = struct {
        fn onText(_: *anyopaque, _: []const u8) void {}
    };
    var nothing: u8 = 0;
    const plain = StreamSink{ .context = &nothing, .onText = Anonymous.onText };
    try client.dispatchSse("{\"type\":\"response.reasoning_text.delta\",\"delta\":\"ignored\"}", plain, &state);
    try std.testing.expectEqualStrings("weigh the options", capture.reasoning.items);
}

test "a reasoning summary is requested only where the backend needs asking" {
    const a = std.testing.allocator;
    const cases = [_]struct { effort: ?[]const u8, summary: bool, expected: bool }{
        .{ .effort = "high", .summary = true, .expected = true },
        // Without an effort no reasoning object is sent at all, so a model that
        // does not reason is never handed a member it would reject.
        .{ .effort = null, .summary = true, .expected = false },
        // A backend that narrates its own reasoning is not asked for a summary.
        .{ .effort = "high", .summary = false, .expected = false },
    };
    for (cases) |case| {
        var client: Client = .{
            .allocator = a,
            .io = std.testing.io,
            .http_client = .{ .allocator = a, .io = std.testing.io },
            .api_key = "unused",
            .base_url = "https://example.invalid",
            .model = "test",
            .max_tokens = 512,
            .http_error = null,
            .reasoning_effort = case.effort,
            .reasoning_summary = case.summary,
        };
        defer client.deinit();
        const request = try client.buildWireRequest(&.{}, &.{});
        defer a.free(request);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, request, .{});
        defer parsed.deinit();
        const reasoning = parsed.value.object.get("reasoning");
        if (case.expected) {
            try std.testing.expectEqualStrings("auto", reasoning.?.object.get("summary").?.string);
        } else if (reasoning) |object| {
            try std.testing.expect(object.object.get("summary") == null);
        }
    }
}

test "sse deltas stream to the sink and the final event is captured" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const config = try Config.load(allocator, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(allocator, std.testing.io, config);
    defer client.deinit();

    const Capture = struct {
        allocator: std.mem.Allocator,
        seen: std.ArrayList(u8),
        fn onText(context: *anyopaque, delta: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.seen.appendSlice(self.allocator, delta) catch {};
        }
    };
    var capture = Capture{ .allocator = allocator, .seen = .empty };
    defer capture.seen.deinit(allocator);
    const sink = StreamSink{ .context = &capture, .onText = Capture.onText };

    var state: StreamState = .init(allocator);
    defer state.deinit();

    try client.dispatchSse("{\"type\":\"response.output_text.delta\",\"delta\":\"Hello \"}", sink, &state);
    try client.dispatchSse("{\"type\":\"response.output_text.delta\",\"delta\":\"world\"}", sink, &state);
    try client.dispatchSse("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello world\"}]}],\"usage\":{\"input_tokens\":12,\"output_tokens\":3}}}", sink, &state);

    try std.testing.expectEqualStrings("Hello world", capture.seen.items);
    try std.testing.expect(state.completed != null);
    const parsed = try parseResponseValue(allocator, state.completed.?);
    defer parsed.deinit(allocator);
    try std.testing.expectEqualStrings("Hello world", parsed.content.?);
    try std.testing.expectEqual(@as(u64, 12), parsed.usage.?.input_tokens);
    try std.testing.expectEqual(@as(u64, 3), parsed.usage.?.output_tokens);
}

test "token estimates count cjk and ascii sensibly" {
    try std.testing.expectEqual(@as(u64, 1), estimateTokens(""));
    try std.testing.expectEqual(@as(u64, 1), estimateTokens("abcd"));
    try std.testing.expectEqual(@as(u64, 2), estimateTokens("abcde"));
    // Each CJK codepoint is one token, not the three bytes it encodes as.
    try std.testing.expectEqual(@as(u64, 2), estimateTokens("你好"));
}

test "reasoning effort is an outer field for every provider and service tier stays Codex-only" {
    const a = std.testing.allocator;
    const efforts = [_]?[]const u8{ null, "", "high" };
    const tiers = [_]?[]const u8{ null, "", "fast" };
    for ([_]bool{ false, true }) |codex| {
        for (efforts) |effort| {
            for (tiers) |tier| {
                var client: Client = .{
                    .allocator = a,
                    .io = std.testing.io,
                    .http_client = .{ .allocator = a, .io = std.testing.io },
                    .api_key = "unused",
                    .base_url = "https://example.invalid",
                    .model = "test",
                    .max_tokens = 512,
                    .http_error = null,
                    .codex_auth_path = if (codex) "unused" else null,
                    .reasoning_effort = effort,
                    .service_tier = tier,
                };
                defer client.deinit();
                const request = try client.buildWireRequest(&.{}, &.{});
                defer a.free(request);
                var parsed = try std.json.parseFromSlice(std.json.Value, a, request, .{});
                defer parsed.deinit();
                const reasoning = parsed.value.object.get("reasoning");
                // A blank setting omits the field rather than sending "".
                if (nonEmpty(effort)) |value| {
                    try std.testing.expectEqualStrings(value, reasoning.?.object.get("effort").?.string);
                } else try std.testing.expect(reasoning == null);
                const sent_tier = parsed.value.object.get("service_tier");
                if (codex) {
                    if (nonEmpty(tier)) |value| {
                        try std.testing.expectEqualStrings(value, sent_tier.?.string);
                    } else try std.testing.expect(sent_tier == null);
                } else try std.testing.expect(sent_tier == null);
            }
        }
    }
}

test "thinking is a member of its own, sent only when the request asks for it" {
    const a = std.testing.allocator;
    const cases = [_]struct { mode: ThinkingMode, value: ?[]const u8 }{
        .{ .mode = .omit, .value = null },
        .{ .mode = .enabled, .value = "enabled" },
        .{ .mode = .disabled, .value = "disabled" },
    };
    for ([_]bool{ false, true }) |codex| {
        for (cases) |case| {
            var client: Client = .{
                .allocator = a,
                .io = std.testing.io,
                .http_client = .{ .allocator = a, .io = std.testing.io },
                .api_key = "unused",
                .base_url = "https://example.invalid",
                .model = "test",
                .max_tokens = 512,
                .http_error = null,
                .codex_auth_path = if (codex) "unused" else null,
                .thinking = case.mode,
            };
            defer client.deinit();
            const request = try client.buildWireRequest(&.{}, &.{});
            defer a.free(request);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, request, .{});
            defer parsed.deinit();
            const thinking = parsed.value.object.get("thinking");
            if (case.value) |value| {
                try std.testing.expectEqualStrings(value, thinking.?.object.get("type").?.string);
                // The member is the outer object DeepSeek documents, nothing else.
                try std.testing.expectEqual(@as(usize, 1), thinking.?.object.count());
            } else try std.testing.expect(thinking == null);
        }
    }
}

test "the Codex projection keeps its structural changes" {
    const a = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = "system", .content = "be brief", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
        .{ .role = "user", .content = "hi", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
    };
    const adapted = try buildRequestBody(a, .{
        .model = "test",
        .max_tokens = 100,
        .messages = &messages,
        .stream = true,
        .extras = .{ .codex = true },
    });
    defer a.free(adapted);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, adapted, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("be brief\n", parsed.value.object.get("instructions").?.string);
    try std.testing.expect(!parsed.value.object.contains("max_output_tokens"));
    try std.testing.expect(!parsed.value.object.contains("reasoning"));
    // The instructions are not replayed in the input as well, and the turn
    // that followed them is.
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("user", input[0].object.get("role").?.string);
}

test "a replayed system item moves to the instructions instead of the input" {
    const a = std.testing.allocator;
    const items = "[{\"role\":\"system\",\"content\":[{\"type\":\"input_text\",\"text\":\"be brief\"},{\"type\":\"input_text\",\"text\":\"and kind\"}]}," ++
        "{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"}]";
    const messages = [_]Message{
        .{ .role = "user", .content = "hi", .reasoning_content = null, .tool_calls = null, .tool_call_id = null, .response_items = items },
    };
    const adapted = try buildRequestBody(a, .{
        .model = "test",
        .max_tokens = 100,
        .messages = &messages,
        .stream = true,
        .extras = .{ .codex = true },
    });
    defer a.free(adapted);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, adapted, .{});
    defer parsed.deinit();
    // An item's own blocks are welded together as they were sent, and each item
    // ends the line it wrote.
    try std.testing.expectEqualStrings("be briefand kind\n", parsed.value.object.get("instructions").?.string);
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("function_call", input[0].object.get("type").?.string);

    // Nothing is moved when the request has no member for it.
    const plain = try buildRequestBody(a, .{ .model = "test", .max_tokens = 100, .messages = &messages, .stream = true });
    defer a.free(plain);
    var plain_parsed = try std.json.parseFromSlice(std.json.Value, a, plain, .{});
    defer plain_parsed.deinit();
    try std.testing.expect(!plain_parsed.value.object.contains("instructions"));
    try std.testing.expectEqual(@as(usize, 2), plain_parsed.value.object.get("input").?.array.items.len);
}

/// The value when it is set and not blank: an empty setting means "leave the
/// field out" rather than sending an empty string the backend has to reject.
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    if (value) |text| {
        if (text.len > 0) return text;
    }
    return null;
}

test "usage parsing is strict safe and never synthesizes total" {
    const a = std.testing.allocator;
    const cases = [_][]const u8{
        "{}",                                                                              "{\"usage\":null}",                                    "{\"usage\":false}", "{\"usage\":{}}",
        "{\"usage\":{\"input_tokens\":-1,\"output_tokens\":\"20\",\"total_tokens\":1.5}}", "{\"usage\":{\"input_tokens\":18446744073709551616}}",
    };
    for (cases) |body| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?Usage, null), parseUsage(parsed.value));
    }
    const parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"usage":{"input_tokens":12,"output_tokens":4,"input_tokens_details":{"cached_tokens":7},"output_tokens_details":{"reasoning_tokens":2}}}
    , .{});
    defer parsed.deinit();
    try std.testing.expectEqual(Usage{ .input_tokens = 12, .output_tokens = 4, .cached_tokens = 7, .cache_usage_reported = true, .reasoning_tokens = 2 }, parseUsage(parsed.value).?);
    const malformed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"usage":{"input_tokens":-2,"output_tokens":0,"total_tokens":99,"input_tokens_details":3,"output_tokens_details":{"reasoning_tokens":-4}}}
    , .{});
    defer malformed.deinit();
    try std.testing.expectEqual(Usage{ .total_tokens = 99 }, parseUsage(malformed.value).?);
}

const UsageTestTransport = struct {
    body: []const u8 = "",
    fail: bool = false,
    fn send(context: *anyopaque, allocator: std.mem.Allocator, _: []const u8) ![]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.fail) return error.TestDisconnect;
        return allocator.dupe(u8, self.body);
    }
    fn onText(_: *anyopaque, _: []const u8) void {}
};

test "buffered exchanges account usage before business errors and count every attempt" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(a, std.testing.io, config);
    defer client.deinit();
    var transport = UsageTestTransport{};
    client.transport = .{ .context = &transport, .send = UsageTestTransport.send };
    const sink = StreamSink{ .context = &transport, .onText = UsageTestTransport.onText };
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"status\":\"failed\",\"error\":{},\"usage\":{\"input_tokens\":9,\"output_tokens\":3,\"total_tokens\":12,\"input_tokens_details\":{\"cached_tokens\":4},\"output_tokens_details\":{\"reasoning_tokens\":2}}}", .err = error.ApiError },
        .{ .body = "{\"status\":\"incomplete\",\"usage\":{\"input_tokens\":1}}", .err = error.ResponseNotCompleted },
        .{ .body = "{\"status\":\"completed\",\"output\":[],\"usage\":{\"output_tokens\":2}}", .err = error.EmptyResponse },
        .{ .body = "{\"status\":\"failed\",\"error\":{}}", .err = error.ApiError },
    };
    // Nothing is dialled: the transport stands in for the exchange, so only
    // the request body and the answer it returns matter here.
    var wire: Client.Wire = .{ .url = @constCast(@as([]const u8, "")) };
    for (cases) |case| {
        transport.body = case.body;
        try std.testing.expectError(case.err, client.exchangeStreaming(&wire, "{}", sink, null));
    }
    transport.fail = true;
    try std.testing.expectError(error.TestDisconnect, client.exchangeStreaming(&wire, "{}", sink, null));
    const counts = client.tokenCounts();
    try std.testing.expectEqual(@as(u64, 10), counts.input);
    try std.testing.expectEqual(@as(u64, 5), counts.output);
    try std.testing.expectEqual(@as(u64, 12), counts.total);
    try std.testing.expectEqual(@as(u64, 4), counts.cached);
    try std.testing.expectEqual(@as(u64, 1), counts.cache_usage_reports);
    try std.testing.expectEqual(@as(u64, 2), counts.reasoning);
    try std.testing.expectEqual(@as(u64, 5), counts.requests);
    try std.testing.expectEqual(@as(u64, 3), counts.usage_reports);
    var parent = Client.init(a, std.testing.io, config);
    defer parent.deinit();
    parent.absorbUsage(&client);
    try std.testing.expectEqualDeep(counts, parent.tokenCounts());
    client.resetTokenCounters();
    const zero = client.tokenCounts();
    inline for (.{ "input", "output", "total", "cached", "reasoning", "requests", "usage_reports", "cache_usage_reports" }) |field| {
        try std.testing.expectEqual(@as(u64, 0), @field(zero, field));
    }
}

test "SSE counts only first terminal usage immediately even when output is invalid" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(a, std.testing.io, config);
    defer client.deinit();
    var context: u8 = 0;
    const sink = StreamSink{ .context = &context, .onText = UsageTestTransport.onText };
    for ([_][]const u8{ "response.completed", "response.incomplete", "response.failed" }) |kind| {
        client.resetTokenCounters();
        var state: StreamState = .init(a);
        defer state.deinit();
        try client.dispatchSse("{\"type\":\"response.created\",\"response\":{\"usage\":{\"input_tokens\":900}}}", sink, &state);
        try client.dispatchSse("{\"type\":\"response.in_progress\",\"response\":{\"usage\":{\"input_tokens\":900}}}", sink, &state);
        try client.dispatchSse("{\"type\":\"response.output_text.delta\",\"delta\":\"long text not estimated\"}", sink, &state);
        try std.testing.expect(state.completed == null);
        try std.testing.expectEqual(@as(u64, 0), client.tokenCounts().input);
        try std.testing.expectEqual(@as(u64, 0), client.tokenCounts().output);
        const event = try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"response\":{{\"usage\":{{\"input_tokens\":5,\"total_tokens\":8}}}}}}", .{kind});
        defer a.free(event);
        try client.dispatchSse(event, sink, &state);
        // Accounting has already happened; no final parse or clean EOF needed.
        try std.testing.expectEqual(@as(u64, 5), client.tokenCounts().input);
        try std.testing.expectEqual(@as(u64, 8), client.tokenCounts().total);
        try std.testing.expectEqual(@as(u64, 1), client.tokenCounts().usage_reports);
        try client.dispatchSse(event, sink, &state);
        try std.testing.expectEqual(@as(u64, 1), client.tokenCounts().usage_reports);
        try std.testing.expectError(error.InvalidResponse, parseResponseValue(a, state.completed.?));
    }
}

test "public streaming buffered response preserves full usage and missing usage stays unknown" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config = try Config.load(a, std.testing.io, &env);
    defer config.deinit();
    var client = Client.init(a, std.testing.io, config);
    defer client.deinit();
    var transport = UsageTestTransport{ .body =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}],"usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15,"input_tokens_details":{"cached_tokens":6},"output_tokens_details":{"reasoning_tokens":3}}}
    };
    client.transport = .{ .context = &transport, .send = UsageTestTransport.send };
    const sink = StreamSink{ .context = &transport, .onText = UsageTestTransport.onText };
    const response = try client.respondStreaming(&.{}, &.{}, sink);
    defer response.deinit(a);
    try std.testing.expectEqual(Usage{ .input_tokens = 10, .output_tokens = 5, .total_tokens = 15, .cached_tokens = 6, .cache_usage_reported = true, .reasoning_tokens = 3 }, response.usage.?);
    const before = client.tokenCounts();
    transport.body =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"not estimated"}]}]}
    ;
    const unknown = try client.respondStreaming(&.{}, &.{}, sink);
    defer unknown.deinit(a);
    try std.testing.expect(unknown.usage == null);
    const after = client.tokenCounts();
    try std.testing.expectEqual(before.input, after.input);
    try std.testing.expectEqual(before.output, after.output);
    try std.testing.expectEqual(@as(u64, 2), after.requests);
    try std.testing.expectEqual(@as(u64, 1), after.usage_reports);
}

/// A stream the watch holds but never reads, for the tests that only ask it
/// when it would have given up: that decision is about the clock, not about the
/// connection.
fn silentStream() std.Io.net.Stream {
    return .{ .socket = .{ .handle = 0, .address = .{ .ip4 = .unspecified(0) } } };
}

test "a request that goes quiet is given up on once the limit has run out" {
    const io = std.testing.io;
    var expired: std.atomic.Value(bool) = .init(false);
    var stall: Stall = .{ .io = io, .stream = silentStream(), .expired = &expired, .idle_ms = 60_000 };
    defer stall.stop();

    const start = std.Io.Timestamp.now(io, .awake);
    var deadline = std.Io.Timestamp.addDuration(start, .fromMilliseconds(stall.idle_ms));
    // The watch is armed with one limit's worth of patience the moment it
    // starts, and spends it on its first look. The test spends it here, so the
    // arithmetic below is the one a request that has gone quiet goes through.
    stall.bytes.store(false, .release);
    // Nothing arrives, so the watch holds out for exactly the limit it was
    // armed with and no longer.
    try std.testing.expect(!stall.ranOut(std.Io.Timestamp.addDuration(start, .fromMilliseconds(1)), &deadline));
    try std.testing.expect(!stall.ranOut(std.Io.Timestamp.addDuration(start, .fromMilliseconds(stall.idle_ms - 1)), &deadline));
    try std.testing.expect(stall.ranOut(std.Io.Timestamp.addDuration(start, .fromMilliseconds(stall.idle_ms)), &deadline));
}

test "a request that is still receiving starts its limit again" {
    const io = std.testing.io;
    var expired: std.atomic.Value(bool) = .init(false);
    var stall: Stall = .{ .io = io, .stream = silentStream(), .expired = &expired, .idle_ms = 60_000 };
    defer stall.stop();

    const start = std.Io.Timestamp.now(io, .awake);
    var deadline = std.Io.Timestamp.addDuration(start, .fromMilliseconds(stall.idle_ms));
    // Bytes arrive just before the limit would have run out, and the count
    // starts again from there: an answer that keeps coming is never given up
    // on, however long it takes.
    stall.received();
    try std.testing.expect(!stall.ranOut(std.Io.Timestamp.addDuration(start, .fromMilliseconds(stall.idle_ms)), &deadline));
    try std.testing.expect(!stall.ranOut(std.Io.Timestamp.addDuration(start, .fromMilliseconds(2 * stall.idle_ms - 1)), &deadline));
    try std.testing.expect(stall.ranOut(std.Io.Timestamp.addDuration(start, .fromMilliseconds(2 * stall.idle_ms)), &deadline));
}

test "a request the person stopped is one the watch ends instead of waiting out" {
    const io = std.testing.io;
    var expired: std.atomic.Value(bool) = .init(false);
    var stopped: std.atomic.Value(bool) = .init(false);
    var stop: std.atomic.Value(bool) = .init(false);
    var stall: Stall = .{
        .io = io,
        .stream = silentStream(),
        .expired = &expired,
        .abort = &stop,
        .stopped = &stopped,
    };
    defer stall.stop();

    // Nobody has asked for the work to stop, so the watch has no reason to
    // end anything: what it does then is wait out the limit below.
    try std.testing.expect(!stall.stoppedByUser());
    // Esc is read here, on the watch's thread, while the request it belongs to
    // is still inside a read the stop cannot reach any other way.
    stop.store(true, .release);
    try std.testing.expect(stall.stoppedByUser());
    // The shutdown itself needs a connection, so the watch's own thread does it
    // in `run`; what the retry loop ends the turn on is recorded here.
    stall.recordStop();
    try std.testing.expect(stopped.load(.acquire));
    // A stop is not a silence: no limit was spent on it.
    try std.testing.expect(!expired.load(.acquire));
}

test "a request with no stop flag is judged on its silence alone" {
    const io = std.testing.io;
    var expired: std.atomic.Value(bool) = .init(false);
    var stall: Stall = .{ .io = io, .stream = silentStream(), .expired = &expired, .idle_ms = 60_000 };
    defer stall.stop();

    try std.testing.expect(!stall.stoppedByUser());
}

test "a user message's images become input_image parts before the text" {
    const a = std.testing.allocator;
    var images = [_]parse_common.Media{.{
        .media_type = "image/png",
        .data = "aGVsbG8=",
        .name = "shot.png",
        .bytes = 5,
    }};
    const messages = [_]Message{
        .{ .role = "user", .content = "look at [image: shot.png]", .reasoning_content = null, .tool_calls = null, .tool_call_id = null, .images = &images },
    };
    const encoded = try buildRequestWithToolSelection(a, "provider/model", &messages, 32, null, false, .{});
    defer a.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    const parts = input[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("input_image", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,aGVsbG8=", parts[0].object.get("image_url").?.string);
    try std.testing.expectEqualStrings("input_text", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("look at [image: shot.png]", parts[1].object.get("text").?.string);
}

test "audio and video become input_audio and input_video parts around data URLs" {
    const a = std.testing.allocator;
    var images = [_]parse_common.Media{
        .{ .media_type = "audio/mpeg", .data = "aWQz", .name = "clip.mp3", .bytes = 3 },
        .{ .media_type = "video/mp4", .data = "ZnR5cA==", .name = "reel.mp4", .bytes = 4 },
    };
    const messages = [_]Message{
        .{ .role = "user", .content = "hear [audio: clip.mp3] and watch [video: reel.mp4]", .reasoning_content = null, .tool_calls = null, .tool_call_id = null, .images = &images },
    };
    const encoded = try buildRequestWithToolSelection(a, "provider/model", &messages, 32, null, false, .{});
    defer a.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    const parts = input[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("input_audio", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:audio/mpeg;base64,aWQz", parts[0].object.get("audio_url").?.string);
    try std.testing.expectEqualStrings("input_video", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:video/mp4;base64,ZnR5cA==", parts[1].object.get("video_url").?.string);
    try std.testing.expectEqualStrings("input_text", parts[2].object.get("type").?.string);
}

test "a text-only message still travels as a plain string" {
    const a = std.testing.allocator;
    const messages = [_]Message{
        .{ .role = "user", .content = "hello", .reasoning_content = null, .tool_calls = null, .tool_call_id = null },
    };
    const encoded = try buildRequestWithToolSelection(a, "provider/model", &messages, 32, null, false, .{});
    defer a.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("hello", input[0].object.get("content").?.string);
}

test "a body is held to its limit and one byte past it says it was cut" {
    const a = std.testing.allocator;

    // A body that ends at the limit is whole, and arrives whole.
    var whole: std.Io.Reader = .fixed("hello");
    var kept: std.Io.Writer.Allocating = .init(a);
    defer kept.deinit();
    try std.testing.expect(!try Client.readBodyAtMost(&whole, &kept, 5));
    try std.testing.expectEqualStrings("hello", kept.written());

    // A body past the limit is kept to one byte more — the byte that told it
    // was cut — and nothing beyond that is read or held.
    var long: std.Io.Reader = .fixed("hello world");
    var cut: std.Io.Writer.Allocating = .init(a);
    defer cut.deinit();
    try std.testing.expect(try Client.readBodyAtMost(&long, &cut, 5));
    try std.testing.expectEqualStrings("hello ", cut.written());

    // An empty body is a whole one, and says so.
    var empty: std.Io.Reader = .fixed("");
    var none: std.Io.Writer.Allocating = .init(a);
    defer none.deinit();
    try std.testing.expect(!try Client.readBodyAtMost(&empty, &none, 5));
    try std.testing.expectEqualStrings("", none.written());
}
