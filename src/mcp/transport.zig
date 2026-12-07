//! The wire under the MCP client: JSON-RPC envelopes, and the transports that
//! carry them — a server subprocess on stdio, a Streamable HTTP endpoint, and
//! the deprecated HTTP+SSE binding a `2024-11-05` server still speaks.
//!
//! Nothing here knows what an MCP method means. A method name and its
//! already-rendered params go in, and the message that answers them comes back.
//! The envelope is understood here all the same, because finding the answer
//! means finding the message whose `id` matches — and on stdio that is the same
//! parse that tells a notification from a response.

const std = @import("std");
const deadline_mod = @import("../util/deadline.zig");

/// Longest single message read from a server. A tool result can be large, but
/// a server that never sends a newline must not be able to grow this process
/// without bound.
pub const max_message_bytes = 4 * 1024 * 1024;

/// How many lines that are not JSON-RPC messages are stepped over before the
/// server is given up on. A banner on stdout — npm's, when it downloads a
/// package — is normal; a stream of them means this is not an MCP server.
const max_garbage_lines = 64;

/// How many messages that belong to somebody else — notifications, mostly —
/// one request steps over while it waits for its answer.
const max_skipped_messages = 4096;

/// How much of a refused response's body is kept for the caller: enough for the
/// JSON-RPC error a modern server returns with a `400 Bad Request`, and no more.
const max_error_body_bytes = 4 * 1024;

/// Bytes read from a server pipe at a time. As large as one host tool's chunk
/// (`host/exec.zig`), so a big message arrives in a handful of reads.
const read_chunk_bytes = 64 * 1024;

/// Past this much retained capacity a line buffer gives its memory back
/// instead of holding it for the next message: capacity is what the largest
/// message so far cost, and most connections never send another like it.
const shrink_threshold_bytes = 1024 * 1024;

/// The buffer a response body is read through. It is the reader's whole window,
/// so it is also the longest single SSE frame this client can survive.
const transfer_buffer_bytes = 64 * 1024;

/// What this layer raises on its own. Errors from the operating system and from
/// `std.http` are passed through as they are: the caller reports them by name.
pub const Error = error{
    /// The server did not answer within the time the request was given.
    McpTimeout,
    /// The server's side of the stream ended before it answered.
    McpClosed,
    /// The stream carried something this client cannot follow, and its framing
    /// can no longer be trusted.
    McpProtocol,
    /// A single message was longer than this client reads.
    McpMessageTooLong,
    /// The server's `url` is not a URL.
    McpBadEndpoint,
    /// A variable in a server's `env` cannot be written as one.
    McpInvalidEnvKey,
    /// The server refused the HTTP request.
    McpRefused,
};

/// Build a JSON-RPC request around params that are being rendered anyway.
///
/// The envelope and the params are written together, in one pass: a `tools/call`
/// carries a call's whole arguments, and handing them over as JSON text for this
/// layer to read back would copy them a second time before the request that
/// carries them was even written. What comes out is JSON this process wrote, so
/// the binding that reads one message per line still holds.
pub fn buildRequestWith(
    allocator: std.mem.Allocator,
    id: i64,
    method: []const u8,
    params: anytype,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = method,
        .params = params,
    }, .{ .emit_null_optional_fields = false });
}

/// A notification: JSON-RPC with a method and no id. `notifications/initialized`
/// is one, and nothing is supposed to answer it.
pub fn buildNotification(allocator: std.mem.Allocator, method: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .method = method,
    }, .{});
}

/// Build an error response, which is how a request *from* a server is refused.
pub fn buildErrorResponse(
    allocator: std.mem.Allocator,
    id: i64,
    code: i64,
    message: []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
}

/// A JSON-RPC error a server sent back. Owns its strings.
pub const RpcError = struct {
    code: i64,
    message: []u8,
    /// The `data` member, when the error carried one: the protocol versions a
    /// server supports are named there.
    data_json: ?[]u8,

    pub fn deinit(self: RpcError, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        if (self.data_json) |data| allocator.free(data);
    }
};

/// What one message from a server turned out to be, from the point of view of a
/// request carrying `want_id`. What this hands back is owned, because a caller
/// reports it after the raw line is gone.
pub const Verdict = union(enum) {
    /// The answer: its `result` member, read out of the tree the message was
    /// parsed into.
    result: Result,
    err: RpcError,
    /// An unsupported request from the server, explicitly refused rather than
    /// dispatched. Input requests use `input_required` results in this revision.
    server_request: struct { id: i64 },
    /// Somebody else's traffic: a notification, or an answer to a request that
    /// is no longer in flight.
    ignore,
    /// Not a JSON-RPC object at all — a banner line, half a message.
    garbage,

    pub fn deinit(self: Verdict, allocator: std.mem.Allocator) void {
        switch (self) {
            .result => |result| result.deinit(),
            .err => |err| err.deinit(allocator),
            else => {},
        }
    }
};

/// A `result` member, with the tree it was read out of.
///
/// The tree is handed to the caller whole rather than re-rendered as JSON text
/// for it to parse again: a tool result can be a large document, and rendering
/// and re-reading it copied every byte of it twice before anything was done
/// with it. What the caller gets is owned until `deinit`.
pub const Result = struct {
    /// The parsed message; owns the memory `value` reads.
    parsed: std.json.Parsed(std.json.Value),
    /// The `result` member of that message.
    value: std.json.Value,

    pub fn deinit(self: Result) void {
        self.parsed.deinit();
    }
};

/// Read one message and decide what it is.
pub fn interpret(allocator: std.mem.Allocator, raw: []const u8, want_id: i64) !Verdict {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return .garbage;
    // Kept only when the answer is this request's: the tree outlives this call
    // as part of the result it carries, and every other verdict drops it.
    var kept = false;
    defer if (!kept) parsed.deinit();

    const object = switch (parsed.value) {
        .object => |object| object,
        else => return .garbage,
    };

    // A message carrying a method is a request or a notification, whichever
    // side sent it. Servers are not supposed to initiate requests, but the id
    // is what tells the two apart, so it is read either way.
    if (object.get("method")) |method_value| {
        if (method_value != .string) return .garbage;
        const id_value = object.get("id") orelse return .ignore;
        if (id_value != .integer) return .garbage;
        return .{ .server_request = .{ .id = id_value.integer } };
    }

    // With no method this is a response, and only its id can say whose. An id
    // that is not an integer is not one this client ever sends.
    const id_value = object.get("id") orelse return .garbage;
    if (id_value != .integer or id_value.integer != want_id) return .ignore;

    if (object.get("error")) |error_value| {
        if (error_value != .object) return .garbage;
        const code: i64 = if (error_value.object.get("code")) |code_value|
            (if (code_value == .integer) code_value.integer else 0)
        else
            0;
        const message = if (error_value.object.get("message")) |message_value|
            (if (message_value == .string) message_value.string else "")
        else
            "";

        var data_json: ?[]u8 = null;
        errdefer if (data_json) |data| allocator.free(data);
        if (error_value.object.get("data")) |data_value| {
            var aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer aw.deinit();
            try std.json.Stringify.value(data_value, .{}, &aw.writer);
            data_json = try aw.toOwnedSlice();
        }

        return .{ .err = .{
            .code = code,
            .message = try allocator.dupe(u8, message),
            .data_json = data_json,
        } };
    }

    const result_value = object.get("result") orelse return .garbage;

    kept = true;
    return .{ .result = .{ .parsed = parsed, .value = result_value } };
}

/// What a server answered, or what the HTTP layer refused to pass on.
pub const Response = union(enum) {
    /// The answer's `result` member, in the tree the message was parsed into.
    result: Result,
    err: RpcError,
    /// A refusal from the HTTP layer rather than from the protocol. Kept whole
    /// — status and body — because the era probe is the one caller that has to
    /// read it, and the status is what it reads.
    http_error: struct { status: u16, body: []u8 },
    /// `202 Accepted`: a notification was taken, and nothing is coming back.
    accepted,

    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        switch (self) {
            .result => |result| result.deinit(),
            .err => |err| err.deinit(allocator),
            .http_error => |refusal| allocator.free(refusal.body),
            .accepted => {},
        }
    }
};

/// One request, as the transports need to see it.
pub const Call = struct {
    /// The whole JSON-RPC request: one line, with no newline of its own.
    message: []const u8,
    /// The id it carries. The answer is the message with this id.
    id: i64,
    /// Mirrored into `Mcp-Method` on Streamable HTTP. Empty for a notification,
    /// whose headers this revision does not define.
    method: []const u8,
    /// `params.name`, mirrored into `Mcp-Name` on Streamable HTTP.
    name: ?[]const u8 = null,
    /// The revision declared by this request.
    protocol_version: []const u8,
    /// How long to wait for the answer. A subprocess is read with a deadline,
    /// and the HTTP transport bounds its socket operations with one; anything
    /// that cannot be bounded is left to block, as it did before.
    timeout_ms: i64,
    /// False for a handshake revision. `Mcp-Method` and `Mcp-Name` belong to
    /// the stateless revision; an older server has no rule for them.
    routing_headers: bool = true,
};

pub const Transport = union(enum) {
    stdio: Stdio,
    http: Http,
    /// Scripted responses for deterministic discovery, refusal and timeout tests.
    scripted: Scripted,

    /// Send one request and return the message that answers it.
    pub fn request(self: *Transport, allocator: std.mem.Allocator, call: Call) !Response {
        return switch (self.*) {
            .stdio => |*stdio| stdio.request(allocator, call),
            .http => |*http| http.request(allocator, call),
            .scripted => |*scripted| scripted.request(allocator, call),
        };
    }

    /// Send a notification. Nothing comes back; a transport that would wait
    /// for an answer must not.
    pub fn notify(self: *Transport, allocator: std.mem.Allocator, call: Call) !void {
        return switch (self.*) {
            .stdio => |*stdio| stdio.notify(call),
            .http => |*http| http.notify(allocator, call),
            .scripted => |*scripted| scripted.notify(call),
        };
    }

    /// Open the deprecated HTTP+SSE binding: GET the endpoint, read the
    /// `endpoint` event, and keep that stream for later answers. Stdio has
    /// no such binding.
    pub fn openLegacySse(self: *Transport, timeout_ms: i64) !void {
        return switch (self.*) {
            .http => |*http| http.openLegacySse(timeout_ms),
            else => Error.McpProtocol,
        };
    }

    /// Whether `openLegacySse` has already taken this connection over.
    pub fn sseOpen(self: *const Transport) bool {
        return switch (self.*) {
            .http => |*http| http.sse != null,
            else => false,
        };
    }

    /// Shut the server down. Idempotent.
    pub fn close(self: *Transport) void {
        switch (self.*) {
            .stdio => |*stdio| stdio.close(),
            .http => |*http| http.close(),
            .scripted => {},
        }
    }

    pub fn deinit(self: *Transport) void {
        switch (self.*) {
            .stdio => |*stdio| stdio.deinit(),
            .http => |*http| http.deinit(),
            .scripted => |*scripted| scripted.deinit(),
        }
    }
};

/// Bytes read from a server, handed out a line at a time. A pipe delivers
/// whatever it has, so one read can carry three messages and half of a fourth;
/// what is left over waits here for the rest of it.
const LineBuffer = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    /// Where the next unread line starts.
    start: usize = 0,
    /// How far the search for a newline has already looked. Everything before
    /// it is known to hold none, so a message that arrives in many chunks is
    /// scanned once instead of again from the start of every chunk.
    search_from: usize = 0,

    fn deinit(self: *LineBuffer) void {
        self.bytes.deinit(self.allocator);
    }

    fn push(self: *LineBuffer, chunk: []const u8) !void {
        try self.bytes.appendSlice(self.allocator, chunk);
    }

    /// The next complete line without its line ending, or null when the buffer
    /// holds no complete line yet. The slice is valid until the next read.
    fn next(self: *LineBuffer, max: usize) !?[]const u8 {
        const end = std.mem.indexOfScalarPos(u8, self.bytes.items, self.search_from, '\n') orelse {
            self.search_from = self.bytes.items.len;
            if (self.bytes.items.len - self.start >= max) return Error.McpMessageTooLong;
            return null;
        };
        var line: []const u8 = self.bytes.items[self.start..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        self.start = end + 1;
        self.search_from = end + 1;
        return line;
    }

    /// Drop the part of the buffer that has been handed out already — but only
    /// once the spent part outweighs the live one, so a stream of small
    /// messages does not move the tail a chunk at a time. The scan frontier
    /// moves with the bytes; what it had already cleared is not looked at
    /// again.
    fn compact(self: *LineBuffer) void {
        if (self.start == 0) return;
        const remaining = self.bytes.items.len - self.start;
        if (self.start < remaining) return;
        std.mem.copyForwards(u8, self.bytes.items[0..remaining], self.bytes.items[self.start..]);
        self.bytes.shrinkRetainingCapacity(remaining);
        self.search_from -= self.start;
        self.start = 0;
        // What one large message cost is not the steady state of this buffer,
        // and a capacity that remembers it is memory nothing will use again.
        if (self.bytes.capacity > shrink_threshold_bytes) {
            self.bytes.shrinkAndFree(self.allocator, self.bytes.items.len);
        }
    }
};

/// How a server subprocess is launched on the host.
pub const StdioSpec = struct {
    argv: []const []const u8,
    /// Variables overriding the inherited host environment.
    env: []const [2][]const u8 = &.{},
};

/// How much of a message one write step carries: one atomic write to a pipe,
/// which is the room `POLLOUT` promises. The write that follows a poll is
/// therefore one that cannot block, and the deadline is looked at between steps.
const write_step_bytes = 512;

/// How long a server is given to end on the close of its input before SIGKILL
/// ends it, and how often that ending is looked for.
const close_grace_ms = 1_000;
const close_poll_ms = 25;

/// A server spoken to over its standard streams: one JSON-RPC message per line,
/// which is the whole of the stdio binding.
pub const Stdio = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    child: std.process.Child,
    inbox: LineBuffer,
    /// Set once the framing can no longer be trusted — a timeout, a closed
    /// stream, noise nobody can parse past. What is left in the pipe is not
    /// necessarily the answer to the *next* request, so the connection is not
    /// used again: every later call says what went wrong, instead of pairing a
    /// stale response with a fresh request.
    poisoned: bool = false,
    /// Lines that were not JSON-RPC messages, counted over the whole
    /// connection.
    garbage: usize = 0,

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        spec: StdioSpec,
        parent_env: *const std.process.Environ.Map,
    ) !Stdio {
        const workspace = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
        defer allocator.free(workspace);
        var env = try parent_env.clone(allocator);
        defer env.deinit();
        for (spec.env) |pair| {
            if (!std.process.Environ.Map.validateKeyForPut(pair[0])) return Error.McpInvalidEnvKey;
            try env.put(pair[0], pair[1]);
        }
        const child = try std.process.spawn(io, .{
            .argv = spec.argv,
            .cwd = .{ .path = workspace },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = &env,
        });

        return .{
            .io = io,
            .allocator = allocator,
            .child = child,
            .inbox = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *Stdio) void {
        self.inbox.deinit();
    }

    /// Close the server's input, then make sure it is gone — and never let a
    /// server that will not go hold the agent on its way out.
    ///
    /// Closing stdin is what the binding calls for, and the only portable
    /// shutdown signal there is: a server that reads end-of-file exits by
    /// itself. The kill that follows is for one that does not, and it reaps
    /// the process either way, so a server never outlives the agent as a
    /// zombie.
    pub fn close(self: *Stdio) void {
        if (self.child.stdin) |stdin| {
            stdin.close(self.io);
            self.child.stdin = null;
        }
        if (self.child.id == null) return;
        if (@import("builtin").os.tag == .windows) {
            // `TerminateProcess` is already the forceful end `kill` reaches
            // for, and nothing can hold it up.
            self.child.kill(self.io);
            return;
        }
        self.closePosix();
    }

    /// The kill, timed. `std`'s `Child.kill` is SIGTERM and then a wait with
    /// no timeout and no SIGKILL after it, so a server that ignores SIGTERM —
    /// or takes its time dying — hangs the very exit it was killed for. So the
    /// end is made here instead: one grace period to end on the end-of-file
    /// that has just been sent, SIGKILL for one that does not, and a reap
    /// either way.
    fn closePosix(self: *Stdio) void {
        const posix = std.posix;
        const builtin = @import("builtin");
        const pid = self.child.id.?;
        var status: if (builtin.link_libc) c_int else i32 = undefined;

        var waited_ms: i64 = 0;
        wait: while (waited_ms < close_grace_ms) {
            // `waitpid` with `WNOHANG` reports a reaped child by its pid, zero
            // for one still running, and minus one where there is nothing of
            // ours left to wait for.
            const gone = posix.system.waitpid(pid, &status, posix.W.NOHANG);
            if (gone > 0) return self.reap();
            if (gone < 0) switch (posix.errno(gone)) {
                .INTR => continue :wait,
                else => return self.reap(),
            };
            self.io.sleep(.fromMilliseconds(close_poll_ms), .awake) catch break;
            waited_ms += close_poll_ms;
        }

        // SIGKILL cannot be ignored or delayed, so the wait after it ends.
        posix.kill(pid, .KILL) catch {};
        while (true) {
            const gone = posix.system.waitpid(pid, &status, 0);
            if (gone >= 0) break;
            if (posix.errno(gone) != .INTR) break;
        }
        self.reap();
    }

    /// What `std`'s own kill does once the process is gone: close what is left
    /// of its streams and mark it waited for, so `close` stays idempotent.
    fn reap(self: *Stdio) void {
        if (self.child.stdout) |stdout| {
            stdout.close(self.io);
            self.child.stdout = null;
        }
        self.child.id = null;
    }

    /// Write one message. Nothing is buffered in this process: a request sitting
    /// in a buffer is a request the server has not been given yet.
    fn write(self: *Stdio, message: []const u8, timeout_ms: i64) !void {
        const stdin = self.child.stdin orelse {
            self.poisoned = true;
            return Error.McpClosed;
        };
        try self.writeAll(stdin, &.{ message, "\n" }, timeout_ms);
    }

    /// Write these chunks within `timeout_ms`.
    ///
    /// A write gets no deadline from this runtime — `operateTimeout` bounds a
    /// read and leaves a write waiting — and a request larger than the pipe's
    /// buffer, sent to a server that is not reading because its own output is
    /// full, would otherwise wait for ever: the timeout on the read that follows
    /// cannot help with a write that never returns. So the wait is made of one
    /// poll against the deadline and one write no larger than a pipe takes
    /// without blocking, over and over until the message is out or the deadline
    /// passes.
    fn writeAll(self: *Stdio, stdin: std.Io.File, chunks: []const []const u8, timeout_ms: i64) !void {
        if (@import("builtin").os.tag == .windows) {
            // The pipe poll below is POSIX; a Windows write keeps the plain
            // one, undeadlined, which is what it had before.
            for (chunks) |chunk| stdin.writeStreamingAll(self.io, chunk) catch |err| {
                self.poisoned = true;
                return err;
            };
            return;
        }
        const deadline = std.Io.Timestamp.addDuration(std.Io.Timestamp.now(self.io, .awake), .fromMilliseconds(timeout_ms));
        for (chunks) |chunk| {
            var written: usize = 0;
            while (written < chunk.len) {
                const left_ms = -deadline.untilNow(self.io, .awake).toMilliseconds();
                if (left_ms <= 0) {
                    // The server may hold half a line, which nothing after it
                    // could be framed against: the connection is done.
                    self.poisoned = true;
                    return Error.McpTimeout;
                }
                var fds = [_]std.posix.pollfd{.{ .fd = stdin.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
                const ready = std.posix.poll(&fds, @intCast(@min(left_ms, std.math.maxInt(i32)))) catch |err| {
                    self.poisoned = true;
                    return err;
                };
                if (ready == 0) {
                    self.poisoned = true;
                    return Error.McpTimeout;
                }
                const take = @min(chunk.len - written, write_step_bytes);
                const outcome = self.io.operate(.{ .file_write_streaming = .{
                    .file = stdin,
                    .data = &.{chunk[written..][0..take]},
                } }) catch |err| {
                    self.poisoned = true;
                    return err;
                };
                const wrote = outcome.file_write_streaming catch |err| {
                    self.poisoned = true;
                    return err;
                };
                if (wrote == 0) {
                    self.poisoned = true;
                    return Error.McpClosed;
                }
                written += wrote;
            }
        }
    }

    fn notify(self: *Stdio, call: Call) !void {
        if (self.poisoned) return Error.McpProtocol;
        try self.write(call.message, call.timeout_ms);
    }

    fn request(self: *Stdio, allocator: std.mem.Allocator, call: Call) !Response {
        if (self.poisoned) return Error.McpProtocol;
        try self.write(call.message, call.timeout_ms);

        // One deadline for the whole wait — the write above carries its own —
        // rather than one per message: give every line a fresh timeout and a
        // server that keeps sending, a notification here or a request of its
        // own there, holds this request open for ever while never answering.
        const deadline = std.Io.Timestamp.addDuration(std.Io.Timestamp.now(self.io, .awake), .fromMilliseconds(call.timeout_ms));

        var skipped: usize = 0;
        while (true) {
            const left_ms = -deadline.untilNow(self.io, .awake).toMilliseconds();
            // The same error a read that ran out of time gives, and the
            // connection is left alone for the same reason: a timeout says
            // nothing about the stream, and the answer may still be on its way.
            if (left_ms <= 0) return Error.McpTimeout;

            const line = try self.readLine(left_ms);
            var verdict = try interpret(allocator, line, call.id);
            switch (verdict) {
                .result => |answer| {
                    verdict = .ignore; // Ownership goes to the caller.
                    return .{ .result = answer };
                },
                .err => |err| {
                    verdict = .ignore;
                    return .{ .err = err };
                },
                .server_request => |from_server| {
                    verdict.deinit(allocator);
                    // Explicitly refuse unsupported server-initiated requests.
                    const refusal = try buildErrorResponse(allocator, from_server.id, -32601, "Method not found");
                    defer allocator.free(refusal);
                    self.write(refusal, left_ms) catch {};
                },
                .ignore => verdict.deinit(allocator),
                .garbage => {
                    verdict.deinit(allocator);
                    self.garbage += 1;
                    if (self.garbage > max_garbage_lines) {
                        self.poisoned = true;
                        return Error.McpProtocol;
                    }
                    continue;
                },
            }
            // Traffic that is not the answer holds this request open just the
            // same — a notification, or a request of the server's that was
            // refused above — so both count against one cap that stops a
            // chatty server from ever crowding out its own response.
            skipped += 1;
            if (skipped > max_skipped_messages) {
                self.poisoned = true;
                return Error.McpProtocol;
            }
        }
    }

    /// The next line of a message, waiting no longer than `timeout_ms` for it.
    fn readLine(self: *Stdio, timeout_ms: i64) ![]const u8 {
        while (true) {
            if (try self.inbox.next(max_message_bytes)) |line| return line;
            self.inbox.compact();
            try self.fill(timeout_ms);
        }
    }

    fn fill(self: *Stdio, timeout_ms: i64) !void {
        var chunk: [read_chunk_bytes]u8 = undefined;
        const stdout = self.child.stdout orelse {
            self.poisoned = true;
            return Error.McpClosed;
        };

        // A timed read rather than a plain one: a server that has gone quiet
        // must not be able to hang the agent, and a deadline is the only way to
        // tell "still thinking" from "gone". The descriptor is polled before it
        // is read, so a timeout leaves nothing half-done: whatever arrives
        // later is read by whoever asks next.
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        } };
        const outcome = self.io.operateTimeout(.{ .file_read_streaming = .{
            .file = stdout,
            .data = &.{&chunk},
        } }, timeout) catch |err| switch (err) {
            // A timeout says nothing about the stream: the descriptor is polled
            // before it is read, so a line that was only half delivered is
            // still waiting in `inbox` and the rest of it arrives later. Only
            // the framing being lost — end of stream, noise nobody can parse
            // past, a write that fails — makes the connection unusable.
            error.Timeout => return Error.McpTimeout,
            else => |other| return other,
        };

        const read = outcome.file_read_streaming catch |err| switch (err) {
            error.EndOfStream => {
                self.poisoned = true;
                return Error.McpClosed;
            },
            else => |other| return other,
        };
        try self.inbox.push(chunk[0..read]);
    }
};

/// Where a Streamable HTTP server lives, and what to send it besides the
/// protocol's own headers.
pub const HttpSpec = struct {
    url: []const u8,
    /// Sent as they are. This is where a token goes.
    headers: []const [2][]const u8 = &.{},
};

/// The client one `Http` sends its requests on: a `std.http.Client` and the
/// deadline-aware `Io` it reads through, in one allocation whose address stays
/// put. The client is what carries the pool of open sockets, so the requests of
/// a conversation reuse their connections instead of handshaking anew for
/// every message.
const PooledClient = struct {
    wrapper: deadline_mod.Wrapper,
    client: std.http.Client,

    fn create(allocator: std.mem.Allocator, io: std.Io) !*PooledClient {
        const pooled = try allocator.create(PooledClient);
        errdefer allocator.destroy(pooled);
        pooled.wrapper = .init(io);
        pooled.client = .{ .allocator = allocator, .io = pooled.wrapper.io() };
        return pooled;
    }

    fn destroy(self: *PooledClient, allocator: std.mem.Allocator) void {
        self.client.deinit();
        allocator.destroy(self);
    }
};

/// A server spoken to over HTTP. The current revision is one POST per message.
/// A handshake revision may answer `initialize` with an `Mcp-Session-Id`, which
/// is then sent on every later request and deleted when the connection closes.
/// A `2024-11-05` server that will not take POST is spoken to over HTTP+SSE:
/// one long-lived GET, and POSTs to the URI that stream names.
///
/// `std.http` reads with no timeout of its own, so every request is made on an
/// `Io` that gives socket operations the deadline the call asked for: a server
/// that takes a request and never answers is waited out, not held for ever.
pub const Http = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const [2][]const u8,
    /// Copied off an `initialize` response. Owned.
    session_id: ?[]u8 = null,
    /// Where HTTP+SSE says to POST. Owned. Null until that binding is open.
    sse_endpoint: ?[]u8 = null,
    /// The GET that carries HTTP+SSE answers. Heap-allocated: its deadline's
    /// vtable is what the socket reads through, and that pointer must not move.
    sse: ?*SseSession = null,
    /// Set once the SSE stream can no longer be read. Later calls fail at once.
    sse_broken: bool = false,
    /// The client every request of this connection is made on, kept for as
    /// long as the connection is. Made on the first request, in an allocation
    /// of its own: the deadline table its `Io` names by pointer must not move
    /// with `Http`, the same reason `SseSession` is heap-allocated.
    client: ?*PooledClient = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, spec: HttpSpec) Http {
        return .{
            .io = io,
            .allocator = allocator,
            .url = spec.url,
            .headers = spec.headers,
        };
    }

    /// The client this connection's requests are made on, built when the first
    /// one asks. Each request enters its own deadline around the call, and the
    /// `Io` this client reads through waits under whichever deadline the
    /// calling thread has entered.
    fn sharedClient(self: *Http) !*std.http.Client {
        if (self.client == null) self.client = try PooledClient.create(self.allocator, self.io);
        return &self.client.?.client;
    }

    pub fn close(self: *Http) void {
        if (self.session_id) |id| {
            self.deleteSession(id);
            self.allocator.free(id);
            self.session_id = null;
        }
        if (self.sse) |session| session.shutdown();
    }

    pub fn deinit(self: *Http) void {
        self.close();
        if (self.sse_endpoint) |endpoint| self.allocator.free(endpoint);
        self.sse_endpoint = null;
        if (self.sse) |session| {
            session.deinit(self.allocator);
            self.allocator.destroy(session);
            self.sse = null;
        }
        // Last: `close` still posts its goodbye through this client.
        if (self.client) |pooled| {
            pooled.destroy(self.allocator);
            self.client = null;
        }
    }

    fn request(self: *Http, allocator: std.mem.Allocator, call: Call) !Response {
        // The deadline is one for the whole request — send, head and body —
        // and is reached through a thread-local, so the client below is built
        // on a wrapper `Io` and installed here.
        const duration: std.Io.Duration = if (call.timeout_ms > 0)
            .fromMilliseconds(call.timeout_ms)
        else
            .fromSeconds(deadline_mod.default_seconds);
        var deadline: deadline_mod.Deadline = .initDuration(self.io, duration);
        const outer = deadline.enter();
        defer deadline_mod.Deadline.exit(outer);

        if (self.sse_broken) return Error.McpProtocol;
        const answered = if (self.sse != null)
            self.requestViaSse(allocator, &deadline, call)
        else
            self.post(allocator, &deadline, call);
        return answered catch |err| switch (err) {
            // A deadline that has passed is the timeout it stands for; one
            // cut short by anything else is passed on as it came.
            error.Canceled => if (deadline.passed()) Error.McpTimeout else error.Canceled,
            else => err,
        };
    }

    fn notify(self: *Http, allocator: std.mem.Allocator, call: Call) !void {
        if (self.sse_broken) return Error.McpProtocol;
        const duration: std.Io.Duration = if (call.timeout_ms > 0)
            .fromMilliseconds(call.timeout_ms)
        else
            .fromSeconds(deadline_mod.default_seconds);
        var deadline: deadline_mod.Deadline = .initDuration(self.io, duration);
        const outer = deadline.enter();
        defer deadline_mod.Deadline.exit(outer);

        const response = self.post(allocator, &deadline, call) catch |err| switch (err) {
            error.Canceled => return if (deadline.passed()) Error.McpTimeout else error.Canceled,
            else => |other| return other,
        };
        defer response.deinit(allocator);
        // A notification has no answer. `202` is what the binding asks for; a
        // server that answers with a result anyway has still taken it.
        if (response == .http_error) return Error.McpProtocol;
    }

    /// Send one message and read the message that answers it.
    ///
    /// A socket the server closed while it sat in the pool fails before its
    /// application ever saw this request: the kernel answers a write to a
    /// closed socket with a reset and drops the message. One more attempt on a
    /// fresh connection is then safe, and is made only when this request could
    /// have been handed a pooled socket and no answer began to arrive. A
    /// failure of a connection just opened is a failure of the server itself,
    /// and one after the head is a message the server may already have acted
    /// on: both are passed on as they came.
    fn post(self: *Http, allocator: std.mem.Allocator, deadline: *deadline_mod.Deadline, call: Call) !Response {
        const may_reuse = self.poolHoldsSocket();
        var got_head = false;
        return self.postOnce(allocator, call, &got_head) catch |err| {
            const stale = may_reuse and !got_head and switch (err) {
                // What a socket closed while it sat idle says: no answer at
                // all, or a write or read that the reset ended.
                error.HttpConnectionClosing, error.WriteFailed, error.ReadFailed => true,
                else => false,
            };
            if (!stale) return err;
            self.dropIdle(deadline);
            return self.postOnce(allocator, call, &got_head);
        };
    }

    /// Whether the next request can be handed a socket this connection has
    /// already used: the pool holds this server's sockets, so one waiting in it
    /// is the one the request takes.
    fn poolHoldsSocket(self: *Http) bool {
        const pooled = self.client orelse return false;
        return pooled.client.connection_pool.free_len > 0;
    }

    /// Empty the pool of the sockets it holds idle: the one a request just
    /// failed on was closed by the server, and others left from the same idle
    /// spell may be closed with it. The retry then opens a fresh one.
    fn dropIdle(self: *Http, deadline: *deadline_mod.Deadline) void {
        const pooled = self.client orelse return;
        const pool = &pooled.client.connection_pool;
        const size = pool.free_size;
        pool.resize(deadline.io(), 0) catch return;
        pool.resize(deadline.io(), size) catch {};
    }

    /// One attempt at what `post` may repeat: `got_head` says whether the
    /// server began to answer, which is what tells a closed-while-idle socket
    /// from a failure of the server.
    fn postOnce(self: *Http, allocator: std.mem.Allocator, call: Call, got_head: *bool) !Response {
        const target = self.sse_endpoint orelse self.url;
        const uri = std.Uri.parse(target) catch return Error.McpBadEndpoint;

        const client = try self.sharedClient();

        // The headers a request carries have to outlive it, and the ones built
        // here are strings: an arena keeps the bookkeeping to one line.
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var headers: std.ArrayList(std.http.Header) = .empty;
        // The items were allocated from the arena, so it owns the list as well.
        defer headers.deinit(arena);
        // Either answer is acceptable, and a server picks per request.
        try headers.append(arena, .{ .name = "Accept", .value = "application/json, text/event-stream" });
        try headers.append(arena, .{ .name = "MCP-Protocol-Version", .value = call.protocol_version });
        if (self.session_id) |id| {
            try headers.append(arena, .{ .name = "Mcp-Session-Id", .value = id });
        }
        // Absent on a notification, and absent on a handshake revision: those
        // headers are how the stateless revision is routed.
        if (call.routing_headers and call.method.len > 0) {
            try appendRoutingHeaders(arena, &headers, call.method, call.name);
        }
        for (self.headers) |header| {
            try headers.append(arena, .{ .name = header[0], .value = header[1] });
        }

        var req = client.request(.POST, uri, .{
            // A redirect would leave the body behind, and an MCP endpoint does
            // not redirect: what the server says is what the caller reads.
            .redirect_behavior = .unhandled,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = headers.items,
        }) catch |err| return err;
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = call.message.len };
        var body_writer = req.sendBodyUnflushed(&.{}) catch |err| return err;
        body_writer.writer.writeAll(call.message) catch |err| return err;
        body_writer.end() catch |err| return err;
        const connection = req.connection orelse return Error.McpProtocol;
        connection.flush() catch |err| return err;

        var head_buffer: [16 * 1024]u8 = undefined;
        var response = req.receiveHead(&head_buffer) catch |err| return err;
        got_head.* = true;

        // The head's strings point into `head_buffer` and are invalidated the
        // moment the body is read, so everything wanted from it is taken now.
        const status = response.head.status;
        var content_type: []const u8 = "";
        var session_value: ?[]const u8 = null;
        var iterator = response.head.iterateHeaders();
        while (iterator.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "content-type")) content_type = header.value;
            if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id") and header.value.len > 0) {
                session_value = header.value;
            }
        }
        // The head is invalidated by the body read below, so the session id is
        // copied before that. A server may mint one on `initialize` and expect
        // it back on every later request.
        if (session_value) |value| try self.rememberSession(value);

        if (status == .accepted) {
            // Nothing will drain the body, and deinit's own drain would block
            // on a response whose framing never ends. The connection is not
            // reused, so closing it costs nothing.
            connection.closing = true;
            return .accepted;
        }

        if (status != .ok) {
            // The status is what a caller reads this for; the body is a bonus,
            // and a body that cannot be read is worth less than the status.
            const body = readBody(allocator, &response, max_error_body_bytes) catch
                try allocator.dupe(u8, "");
            return .{ .http_error = .{ .status = @backingInt(status), .body = body } };
        }

        if (std.mem.indexOf(u8, content_type, "text/event-stream") != null) {
            return readEvents(allocator, &response, call.id);
        }

        const body = try readBody(allocator, &response, max_message_bytes);
        defer allocator.free(body);

        // A server answering with a JSON body answers with one message.
        var verdict = try interpret(allocator, body, call.id);
        switch (verdict) {
            .result => |answer| {
                verdict = .ignore; // Ownership goes to the caller.
                return .{ .result = answer };
            },
            .err => |err| {
                verdict = .ignore;
                return .{ .err = err };
            },
            else => {
                verdict.deinit(allocator);
                return Error.McpProtocol;
            },
        }
    }

    /// POST, and when the server accepts it without a body, read the answer
    /// off the HTTP+SSE stream instead. A server that puts the JSON-RPC
    /// response in the POST body is answered from that.
    fn requestViaSse(self: *Http, allocator: std.mem.Allocator, deadline: *deadline_mod.Deadline, call: Call) !Response {
        const posted = try self.post(allocator, deadline, call);
        switch (posted) {
            .accepted => {
                posted.deinit(allocator);
                return self.readSseAnswer(allocator, call.id);
            },
            else => return posted,
        }
    }

    fn readSseAnswer(self: *Http, allocator: std.mem.Allocator, want_id: i64) !Response {
        const session = self.sse orelse return Error.McpProtocol;
        return session.readAnswer(allocator, want_id) catch |err| {
            if (breaksSseStream(err)) self.sse_broken = true;
            return err;
        };
    }

    fn rememberSession(self: *Http, value: []const u8) !void {
        if (self.session_id) |current| {
            if (std.mem.eql(u8, current, value)) return;
            self.allocator.free(current);
            self.session_id = null;
        }
        self.session_id = try self.allocator.dupe(u8, value);
    }

    /// Best-effort. A server that does not answer must not hold shutdown.
    fn deleteSession(self: *Http, id: []const u8) void {
        var deadline: deadline_mod.Deadline = .initDuration(self.io, .fromSeconds(2));
        const outer = deadline.enter();
        defer deadline_mod.Deadline.exit(outer);

        const uri = std.Uri.parse(self.url) catch return;
        const client = self.sharedClient() catch return;
        var req = client.request(.DELETE, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = &.{.{ .name = "Mcp-Session-Id", .value = id }},
        }) catch return;
        defer req.deinit();
        req.sendBodiless() catch return;
        const connection = req.connection orelse return;
        connection.flush() catch return;
        connection.closing = true;
    }

    /// GET the server URL and wait for the `endpoint` event. Later requests
    /// POST there and read their answers from this stream.
    fn openLegacySse(self: *Http, timeout_ms: i64) !void {
        if (self.sse != null) return;
        const duration: std.Io.Duration = if (timeout_ms > 0)
            .fromMilliseconds(timeout_ms)
        else
            .fromSeconds(deadline_mod.default_seconds);

        const session = try self.allocator.create(SseSession);
        errdefer self.allocator.destroy(session);
        session.* = .{
            .deadline = .initDuration(self.io, duration),
            .client = undefined,
            .request = undefined,
            .response = undefined,
            .reader = undefined,
            .events = .init(self.allocator),
            .decompress_buffer = &.{},
        };
        errdefer session.events.deinit();

        const outer = session.deadline.enter();
        defer deadline_mod.Deadline.exit(outer);

        session.client = .{ .allocator = self.allocator, .io = session.deadline.io() };
        errdefer session.client.deinit();

        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(arena);
        try headers.append(arena, .{ .name = "Accept", .value = "text/event-stream" });
        // The binding this opens is the 2024-11-05 one. A later revision that
        // still answers GET this way ignores a version header it does not know.
        try headers.append(arena, .{ .name = "MCP-Protocol-Version", .value = "2024-11-05" });
        for (self.headers) |header| {
            try headers.append(arena, .{ .name = header[0], .value = header[1] });
        }

        const uri = std.Uri.parse(self.url) catch return Error.McpBadEndpoint;
        session.request = session.client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = headers.items,
        }) catch |err| switch (err) {
            error.Canceled => return if (session.deadline.passed()) Error.McpTimeout else error.Canceled,
            else => |other| return other,
        };
        // Registered first so it runs after the stream is marked closed: a
        // GET that has already started must not be drained on the way out.
        errdefer session.request.deinit();
        errdefer if (session.request.connection) |connection| {
            connection.closing = true;
        };
        session.request.sendBodiless() catch |err| return err;

        var head_buffer: [16 * 1024]u8 = undefined;
        session.response = session.request.receiveHead(&head_buffer) catch |err| switch (err) {
            error.Canceled => return if (session.deadline.passed()) Error.McpTimeout else error.Canceled,
            else => |other| return other,
        };
        if (session.response.head.status != .ok) {
            if (session.request.connection) |connection| connection.closing = true;
            return Error.McpRefused;
        }
        var content_type: []const u8 = "";
        var head_headers = session.response.head.iterateHeaders();
        while (head_headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "content-type")) content_type = header.value;
        }
        if (std.mem.indexOf(u8, content_type, "text/event-stream") == null) {
            if (session.request.connection) |connection| connection.closing = true;
            return Error.McpProtocol;
        }

        session.decompress_buffer = try allocDecompressBuffer(self.allocator, session.response.head.content_encoding);
        errdefer if (session.decompress_buffer.len > 0) self.allocator.free(session.decompress_buffer);
        session.reader = session.response.readerDecompressing(&session.transfer_buffer, &session.decompress, session.decompress_buffer);

        var skipped: usize = 0;
        while (skipped < max_skipped_messages) : (skipped += 1) {
            const event = try session.nextEvent() orelse return Error.McpClosed;
            if (!std.mem.eql(u8, event.name, "endpoint")) continue;
            self.sse_endpoint = try resolveEndpoint(self.allocator, self.url, event.data);
            self.sse = session;
            return;
        }
        return Error.McpProtocol;
    }
};

/// Read the events of a response stream until the message that answers this
/// request arrives. The stream ends with that answer, so there is nothing left
/// to drain.
fn readEvents(
    allocator: std.mem.Allocator,
    response: *std.http.Client.Response,
    want_id: i64,
) !Response {
    const decompress_buffer = try allocDecompressBuffer(allocator, response.head.content_encoding);
    defer allocator.free(decompress_buffer);

    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    var events: Sse = .init(allocator);
    defer events.deinit();

    var chunk: [read_chunk_bytes]u8 = undefined;
    var empty_reads: usize = 0;
    while (true) {
        var writer: std.Io.Writer = .fixed(&chunk);
        const read = reader.stream(&writer, .limited(chunk.len)) catch |err| switch (err) {
            error.EndOfStream => break,
            // The writer offers exactly the room the stream was told it could
            // fill, so a write that does not fit is this client's bug rather
            // than the server's, and is reported as one.
            error.WriteFailed => return Error.McpProtocol,
            else => |other| return other,
        };
        if (read == 0) {
            // A short read is not the end of a stream, so a run of empty ones
            // is treated as a stream that has stopped moving.
            empty_reads += 1;
            if (empty_reads > 64) return Error.McpProtocol;
            continue;
        }
        empty_reads = 0;

        try events.push(writer.buffered());
        while (try events.next()) |event| {
            // Notifications ride in front of the answer and are dropped here;
            // anything unparseable is stepped over rather than failing the
            // request, because a stream is the one place a server's own
            // chatter can appear.
            var verdict = try interpret(allocator, event.data, want_id);
            switch (verdict) {
                .result => |answer| {
                    verdict = .ignore; // Ownership goes to the caller.
                    return .{ .result = answer };
                },
                .err => |err| {
                    verdict = .ignore;
                    return .{ .err = err };
                },
                else => verdict.deinit(allocator),
            }
        }
    }

    // The stream ended without an answer. Whatever was on its way is lost with
    // it, and re-issuing the request is the caller's to decide.
    return Error.McpClosed;
}

/// Server-Sent Events, as far as this client needs them: the name and `data`
/// of each event. Comments and ids are dropped. A Streamable HTTP answer is
/// the data; HTTP+SSE also names its first event `endpoint`.
const Sse = struct {
    allocator: std.mem.Allocator,
    lines: LineBuffer,
    data: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    /// Whether `data` holds any `data:` line of the current event. It tells a
    /// keep-alive (no data at all) from an event whose payload is empty, and
    /// it decides whether the next line needs a separating newline.
    has_data: bool = false,
    /// Whether the last event is still handed out. It is cleared on the next
    /// ask, so a caller may read what it was given until then.
    delivered: bool = false,

    const Event = struct {
        name: []const u8,
        data: []const u8,
    };

    fn init(allocator: std.mem.Allocator) Sse {
        return .{ .allocator = allocator, .lines = .{ .allocator = allocator } };
    }

    fn deinit(self: *Sse) void {
        self.lines.deinit();
        self.data.deinit(self.allocator);
        self.event.deinit(self.allocator);
    }

    fn push(self: *Sse, bytes: []const u8) !void {
        try self.lines.push(bytes);
    }

    /// The next completed event, or null when no event is complete yet. The
    /// slices are valid until the next call.
    fn next(self: *Sse) !?Event {
        if (self.delivered) {
            self.data.clearRetainingCapacity();
            self.event.clearRetainingCapacity();
            self.has_data = false;
            self.delivered = false;
        }

        while (try self.lines.next(max_message_bytes)) |line| {
            if (line.len == 0) {
                // A blank line ends an event. One carrying no data at all is a
                // keep-alive, and is not an event: the lines it held are
                // dropped, and its payload is not what the next one continues.
                if (!self.has_data) {
                    self.event.clearRetainingCapacity();
                    continue;
                }
                self.delivered = true;
                return .{ .name = self.event.items, .data = self.data.items };
            }
            if (line[0] == ':') continue;
            if (std.mem.startsWith(u8, line, "event:")) {
                var value: []const u8 = line["event:".len..];
                if (value.len > 0 and value[0] == ' ') value = value[1..];
                self.event.clearRetainingCapacity();
                try self.event.appendSlice(self.allocator, value);
                continue;
            }
            if (!std.mem.startsWith(u8, line, "data:")) continue;

            var value: []const u8 = line["data:".len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            const separator: usize = @intFromBool(self.has_data);
            const remaining = max_message_bytes - self.data.items.len;
            if (separator > remaining or value.len > remaining - separator)
                return Error.McpMessageTooLong;
            if (self.has_data) try self.data.append(self.allocator, '\n');
            try self.data.appendSlice(self.allocator, value);
            self.has_data = true;
        }

        self.lines.compact();
        return null;
    }
};

/// The long-lived GET of an HTTP+SSE server. Heap-allocated so the deadline
/// vtable the socket reads through does not move when the connection does.
const SseSession = struct {
    deadline: deadline_mod.Deadline,
    client: std.http.Client,
    request: std.http.Client.Request,
    response: std.http.Client.Response,
    reader: *std.Io.Reader,
    events: Sse,
    transfer_buffer: [transfer_buffer_bytes]u8 = undefined,
    decompress_buffer: []u8,
    decompress: std.http.Decompress = undefined,

    fn shutdown(self: *SseSession) void {
        if (self.request.connection) |connection| connection.closing = true;
    }

    fn deinit(self: *SseSession, allocator: std.mem.Allocator) void {
        self.shutdown();
        self.events.deinit();
        if (self.decompress_buffer.len > 0) allocator.free(self.decompress_buffer);
        self.request.deinit();
        self.client.deinit();
    }

    fn nextEvent(self: *SseSession) !?Sse.Event {
        var chunk: [read_chunk_bytes]u8 = undefined;
        var empty_reads: usize = 0;
        while (true) {
            if (try self.events.next()) |event| return event;
            var writer: std.Io.Writer = .fixed(&chunk);
            const read = self.reader.stream(&writer, .limited(chunk.len)) catch |err| switch (err) {
                error.EndOfStream => return null,
                error.WriteFailed => return Error.McpProtocol,
                else => |other| return other,
            };
            if (read == 0) {
                empty_reads += 1;
                if (empty_reads > 64) return Error.McpProtocol;
                continue;
            }
            empty_reads = 0;
            try self.events.push(writer.buffered());
        }
    }

    fn readAnswer(self: *SseSession, allocator: std.mem.Allocator, want_id: i64) !Response {
        var skipped: usize = 0;
        while (skipped < max_skipped_messages) : (skipped += 1) {
            const event = try self.nextEvent() orelse return Error.McpClosed;
            // The opening `endpoint` event is consumed while the stream is
            // opened. Anything else on this stream is a server message.
            if (std.mem.eql(u8, event.name, "endpoint")) continue;
            var verdict = try interpret(allocator, event.data, want_id);
            switch (verdict) {
                .result => |answer| {
                    verdict = .ignore;
                    return .{ .result = answer };
                },
                .err => |err| {
                    verdict = .ignore;
                    return .{ .err = err };
                },
                else => verdict.deinit(allocator),
            }
        }
        return Error.McpProtocol;
    }
};

/// Whether an error that came off the HTTP+SSE stream costs the framing. A
/// timeout does not: the stream is untouched and the answer that arrives late
/// is stepped over by its id, exactly as on stdio. Memory pressure is not the
/// stream's fault either.
fn breaksSseStream(err: anyerror) bool {
    return switch (err) {
        error.Canceled, error.OutOfMemory => false,
        else => true,
    };
}

/// Join an HTTP+SSE `endpoint` event to the URL the GET was opened on.
/// Absolute `http` and `https` URIs are kept; an absolute path replaces the
/// base path. Anything else is not a URI this client can POST to.
fn resolveEndpoint(allocator: std.mem.Allocator, base: []const u8, endpoint: []const u8) ![]u8 {
    const ref = std.mem.trim(u8, endpoint, " \t\r\n");
    if (ref.len == 0) return Error.McpBadEndpoint;
    if (std.mem.startsWith(u8, ref, "https://") or std.mem.startsWith(u8, ref, "http://")) {
        return allocator.dupe(u8, ref);
    }
    if (ref[0] != '/') return Error.McpBadEndpoint;
    const origin = originOf(base) orelse return Error.McpBadEndpoint;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ origin, ref });
}

fn originOf(url: []const u8) ?[]const u8 {
    const scheme = std.mem.indexOf(u8, url, "://") orelse return null;
    const host = scheme + "://".len;
    if (host >= url.len) return null;
    const slash = std.mem.indexOfScalarPos(u8, url, host, '/') orelse return url;
    if (slash == host) return null;
    return url[0..slash];
}

/// A value as an `Mcp-*` header may carry it.
///
/// Printable ASCII goes through as it is. Everything else — a name with a space
/// or a non-ASCII character in it — is wrapped in the base64 sentinel the
/// specification defines, so a name can never be read as header syntax. A value
/// that already looks like the sentinel is encoded too, or it would be decoded
/// back into something it never was.
pub fn encodeHeaderValue(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    if (isPlainHeaderValue(value)) return allocator.dupe(u8, value);

    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(value.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, value);

    return std.fmt.allocPrint(allocator, "=?base64?{s}?=", .{encoded});
}

const base64_prefix = "=?base64?";
const base64_suffix = "?=";

fn isPlainHeaderValue(value: []const u8) bool {
    if (value.len == 0) return false;
    if (value[0] == ' ' or value[0] == '\t') return false;
    if (value[value.len - 1] == ' ' or value[value.len - 1] == '\t') return false;
    if (std.mem.startsWith(u8, value, base64_prefix) and std.mem.endsWith(u8, value, base64_suffix)) {
        return false;
    }
    for (value) |byte| {
        const printable = byte >= 0x21 and byte <= 0x7e;
        if (!printable and byte != ' ' and byte != '\t') return false;
    }
    return true;
}

/// The headers a Streamable HTTP request is routed on.
///
/// A gateway reads these instead of the body, and a server checks that the two
/// agree — a mismatch is refused with `-32020` — so they are built from the
/// same values the message carries. Values are owned by `allocator`; the names
/// are literals.
pub fn appendRoutingHeaders(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(std.http.Header),
    method: []const u8,
    name: ?[]const u8,
) !void {
    try out.append(allocator, .{ .name = "Mcp-Method", .value = method });
    if (name) |tool| {
        const value = try encodeHeaderValue(allocator, tool);
        errdefer allocator.free(value);
        try out.append(allocator, .{ .name = "Mcp-Name", .value = value });
    }
}

/// The buffer a decompressing reader needs. Empty for an uncompressed body,
/// which is the usual case.
fn allocDecompressBuffer(allocator: std.mem.Allocator, encoding: std.http.ContentEncoding) ![]u8 {
    return switch (encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => error.UnsupportedCompressionMethod,
    };
}

/// Read a response body into memory, stopping at `limit` rather than failing,
/// so an oversized body still shows its beginning.
fn readBody(
    allocator: std.mem.Allocator,
    response: *std.http.Client.Response,
    limit: usize,
) ![]u8 {
    const decompress_buffer = try allocDecompressBuffer(allocator, response.head.content_encoding);
    defer allocator.free(decompress_buffer);

    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    while (aw.written().len < limit) {
        // A short read is not the end of the body: only EndOfStream or the
        // limit ends this loop. Stopping at the limit leaves the rest unread,
        // which closing the connection deals with rather than draining it.
        _ = reader.stream(&aw.writer, .limited(limit - aw.written().len)) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |other| return other,
        };
    }
    return aw.toOwnedSlice();
}

/// One scripted answer.
pub const Answer = union(enum) {
    /// The JSON text of a `result`.
    result: []const u8,
    err: struct {
        code: i64,
        message: []const u8,
        /// The JSON text of the error's `data`, where a server names the
        /// protocol versions it does support.
        data: ?[]const u8 = null,
    },
    /// Nothing at all: the request times out.
    silence,
};

/// A transport that answers from a script, for tests that need a server saying
/// something specific — a version it does not support, a method it does not
/// have, or nothing at all for a while.
pub const Scripted = struct {
    allocator: std.mem.Allocator,
    script: []const Answer,
    index: usize = 0,
    /// Every message this transport was handed, in order.
    sent: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, script: []const Answer) Scripted {
        return .{ .allocator = allocator, .script = script };
    }

    pub fn deinit(self: *Scripted) void {
        for (self.sent.items) |message| self.allocator.free(message);
        self.sent.deinit(self.allocator);
    }

    fn request(self: *Scripted, allocator: std.mem.Allocator, call: Call) !Response {
        {
            const message = try self.allocator.dupe(u8, call.message);
            errdefer self.allocator.free(message);
            try self.sent.append(self.allocator, message);
        }

        if (self.index >= self.script.len) return Error.McpTimeout;
        const answer = self.script[self.index];
        self.index += 1;

        return switch (answer) {
            .silence => Error.McpTimeout,
            .err => |err| result: {
                const message = try allocator.dupe(u8, err.message);
                errdefer allocator.free(message);
                break :result .{ .err = .{
                    .code = err.code,
                    .message = message,
                    .data_json = if (err.data) |data| try allocator.dupe(u8, data) else null,
                } };
            },
            .result => |result| try frameResult(allocator, call.id, result),
        };
    }

    /// A notification has no answer, so it is recorded and does not consume
    /// the next scripted one.
    fn notify(self: *Scripted, call: Call) !void {
        const message = try self.allocator.dupe(u8, call.message);
        errdefer self.allocator.free(message);
        try self.sent.append(self.allocator, message);
    }
};

/// Wrap a scripted `result` in a response and read it back the way a real one
/// would be read, so a test exercises the same path a server's answer takes.
fn frameResult(allocator: std.mem.Allocator, id: i64, result: []const u8) !Response {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result, .{});
    defer parsed.deinit();
    const raw = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = parsed.value,
    }, .{});
    defer allocator.free(raw);

    var verdict = try interpret(allocator, raw, id);
    switch (verdict) {
        .result => |answer| {
            verdict = .ignore;
            return .{ .result = answer };
        },
        else => {
            verdict.deinit(allocator);
            return Error.McpProtocol;
        },
    }
}

test "SSE cumulative data limit includes inserted newlines and resets per event" {
    var events = Sse.init(std.testing.allocator);
    defer events.deinit();
    // Each line is small; only their combined payload reaches the limit.
    const block = @import("../util/text.zig").repeat("x", 1023);
    for (0..4096) |_| {
        try events.push("data: " ++ block ++ "\n");
        try std.testing.expect((try events.next()) == null);
    }
    try std.testing.expectEqual(max_message_bytes - 1, events.data.items.len);
    try events.push("data:\n\n");
    try std.testing.expectEqual(max_message_bytes, (try events.next()).?.data.len);
    try events.push("data: ok\n\n");
    try std.testing.expectEqualStrings("ok", (try events.next()).?.data);

    // Fill again, then exceed by the separator alone.
    for (0..4096) |_| {
        try events.push("data: " ++ block ++ "\n");
        try std.testing.expect((try events.next()) == null);
    }
    try events.push("data:\n");
    _ = try events.next();
    try events.push("data:\n");
    try std.testing.expectError(error.McpMessageTooLong, events.next());
    try std.testing.expectEqual(max_message_bytes, events.data.items.len);
}

fn checkSseAllocationFailures(allocator: std.mem.Allocator) !void {
    var events = Sse.init(allocator);
    defer events.deinit();
    try events.push("data:\ndata: x\ndata:\n\n");
    try std.testing.expectEqualStrings("\nx\n", (try events.next()).?.data);
}

test "SSE allocation failures clean up partial framing and payload" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSseAllocationFailures, .{});
}

test "SSE rejects an oversized completed data line before growing payload" {
    var events = Sse.init(std.testing.allocator);
    defer events.deinit();
    const value = try std.testing.allocator.alloc(u8, max_message_bytes + 1);
    defer std.testing.allocator.free(value);
    @memset(value, 'x');
    try events.push("data:");
    try events.push(value);
    try events.push("\n\n");
    try std.testing.expectError(error.McpMessageTooLong, events.next());
    try std.testing.expectEqual(@as(usize, 0), events.data.items.len);
}

test "a request renders params it was handed without reading them back" {
    const a = std.testing.allocator;
    const name = "echo\"\\\n测试";
    const arguments = try std.json.parseFromSlice(std.json.Value, a, "{\n \"text\": \"line\\nquote\\\"\", \"nested\":{\"value\":null}}", .{});
    defer arguments.deinit();
    const message = try buildRequestWith(a, 7, "tools/call", .{
        .name = name,
        .arguments = arguments.value,
        ._meta = .{ .revision = "2026-01-01" },
    });
    defer a.free(message);
    // One message per line, whatever the arguments looked like when they came.
    try std.testing.expect(std.mem.indexOfScalar(u8, message, '\n') == null);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, message, .{});
    defer parsed.deinit();
    const params = parsed.value.object.get("params").?.object;
    try std.testing.expectEqualStrings(name, params.get("name").?.string);
    try std.testing.expectEqualStrings("line\nquote\"", params.get("arguments").?.object.get("text").?.string);
    try std.testing.expect(params.get("arguments").?.object.get("nested").?.object.get("value").? == .null);
    try std.testing.expectEqualStrings("2026-01-01", params.get("_meta").?.object.get("revision").?.string);
}

test "build request carries the id, the method and the params" {
    const allocator = std.testing.allocator;
    const message = try buildRequestWith(allocator, 7, "tools/call", .{ .name = "echo" });
    defer allocator.free(message);

    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\"}}",
        message,
    );
    // The stdio binding is one message per line, so a message must not carry a
    // line ending of its own.
    try std.testing.expect(std.mem.indexOfScalar(u8, message, '\n') == null);
}

test "build error response names the code" {
    const allocator = std.testing.allocator;
    const message = try buildErrorResponse(allocator, 3, -32601, "Method not found");
    defer allocator.free(message);

    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
        message,
    );

    // A refusal repeats the request's own words, so a message carrying quotes
    // or a line ending is escaped rather than breaking the envelope.
    const method = "tools/\"echo\\\n测试";
    const refusal = try buildErrorResponse(allocator, 9, -32601, method);
    defer allocator.free(refusal);
    try std.testing.expect(std.mem.indexOfScalar(u8, refusal, '\n') == null);
    const error_response = try std.json.parseFromSlice(std.json.Value, allocator, refusal, .{});
    defer error_response.deinit();
    try std.testing.expectEqualStrings(method, error_response.value.object.get("error").?.object.get("message").?.string);
}

/// The JSON text of a value, for tests that read a result as text.
fn renderedJson(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

test "an answer is read by its id" {
    const allocator = std.testing.allocator;

    var verdict = try interpret(allocator, "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"tools\":[]}}", 4);
    defer verdict.deinit(allocator);
    const text = try renderedJson(allocator, verdict.result.value);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{\"tools\":[]}", text);

    // An answer to somebody else's request is not ours to read.
    const other = try interpret(allocator, "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{}}", 4);
    defer other.deinit(allocator);
    try std.testing.expectEqual(Verdict.ignore, std.meta.activeTag(other));
}

test "an error answer keeps its code, message and data" {
    const allocator = std.testing.allocator;
    const raw =
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32022,"message":"Unsupported protocol version",
        \\ "data":{"supported":["2026-07-28"]}}}
    ;

    const verdict = try interpret(allocator, raw, 1);
    defer verdict.deinit(allocator);

    try std.testing.expectEqual(@as(i64, -32022), verdict.err.code);
    try std.testing.expectEqualStrings("Unsupported protocol version", verdict.err.message);
    // The versions a server supports are named in `data`, which is why it comes
    // out whole rather than dropped.
    try std.testing.expectEqualStrings("{\"supported\":[\"2026-07-28\"]}", verdict.err.data_json.?);
}

test "notifications, server requests and noise are told apart" {
    const allocator = std.testing.allocator;

    const notification = try interpret(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"}", 1);
    defer notification.deinit(allocator);
    try std.testing.expectEqual(Verdict.ignore, std.meta.activeTag(notification));

    const request = try interpret(allocator, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"roots/list\"}", 1);
    defer request.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 9), request.server_request.id);

    // A string id is not one this client ever sends, so the message is not an
    // answer to anything it asked.
    const string_id = try interpret(allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{}}", 1);
    defer string_id.deinit(allocator);
    try std.testing.expectEqual(Verdict.ignore, std.meta.activeTag(string_id));

    for ([_][]const u8{ "", "npm warn using --force", "[1,2]", "{\"id\":1}" }) |raw| {
        const verdict = try interpret(allocator, raw, 1);
        defer verdict.deinit(allocator);
        try std.testing.expectEqual(Verdict.garbage, std.meta.activeTag(verdict));
    }
}

test "header values are encoded only when they have to be" {
    const allocator = std.testing.allocator;

    const plain = try encodeHeaderValue(allocator, "search");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("search", plain);

    // A space between words is a header value like any other — this is the
    // example the specification gives — but a name that would arrive trimmed is
    // encoded, because the space at its edge means something.
    const inside = try encodeHeaderValue(allocator, "find all");
    defer allocator.free(inside);
    try std.testing.expectEqualStrings("find all", inside);

    const unicode = try encodeHeaderValue(allocator, "天气");
    defer allocator.free(unicode);

    const decoded = try allocator.alloc(u8, "天气".len);
    defer allocator.free(decoded);
    _ = try std.base64.standard.Decoder.decode(
        decoded,
        unicode[base64_prefix.len .. unicode.len - base64_suffix.len],
    );
    try std.testing.expectEqualStrings("天气", decoded);

    // A value that looks like the sentinel would be decoded back into something
    // else, so it is encoded as well — and with no leading space kept either.
    const sentinel = try encodeHeaderValue(allocator, "=?base64?literal?=");
    defer allocator.free(sentinel);
    try std.testing.expect(std.mem.startsWith(u8, sentinel, base64_prefix));
    try std.testing.expect(sentinel.len > "=?base64?literal?=".len);

    const padded = try encodeHeaderValue(allocator, " padded ");
    defer allocator.free(padded);
    try std.testing.expectEqualStrings("=?base64?IHBhZGRlZCA=?=", padded);
}

test "routing headers mirror the body" {
    const allocator = std.testing.allocator;

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);

    try appendRoutingHeaders(allocator, &headers, "tools/list", null);
    try std.testing.expectEqual(@as(usize, 1), headers.items.len);
    try std.testing.expectEqualStrings("Mcp-Method", headers.items[0].name);
    try std.testing.expectEqualStrings("tools/list", headers.items[0].value);

    try appendRoutingHeaders(allocator, &headers, "tools/call", "echo");
    try std.testing.expectEqual(@as(usize, 3), headers.items.len);
    try std.testing.expectEqualStrings("Mcp-Name", headers.items[2].name);
    try std.testing.expectEqualStrings("echo", headers.items[2].value);
    allocator.free(headers.items[2].value);
}

test "a line buffer hands out whole messages however they arrive" {
    const allocator = std.testing.allocator;
    var buffer: LineBuffer = .{ .allocator = allocator };
    defer buffer.deinit();

    // One read carrying a whole line and a fragment of the next.
    try buffer.push("first\nsec");
    try std.testing.expectEqualStrings("first", (try buffer.next(max_message_bytes)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try buffer.next(max_message_bytes));

    buffer.compact();
    try buffer.push("ond\n");
    try std.testing.expectEqualStrings("second", (try buffer.next(max_message_bytes)).?);

    // A carriage return before the newline belongs to the framing, not the line.
    buffer.compact();
    try buffer.push("third\r\n");
    try std.testing.expectEqualStrings("third", (try buffer.next(max_message_bytes)).?);

    // An unterminated line that runs past the cap is refused rather than held.
    buffer.compact();
    try buffer.push(@import("../util/text.zig").repeat("x", 64));
    try std.testing.expectError(Error.McpMessageTooLong, buffer.next(64));
}

test "sse events are assembled from their data lines" {
    const allocator = std.testing.allocator;
    var events: Sse = .init(allocator);
    defer events.deinit();

    // A comment, then an event whose payload arrives in two data lines.
    try events.push(": keep-alive\nevent: message\ndata: {\"a\":\ndata: 1}\n\n");
    const message = (try events.next()).?;
    try std.testing.expectEqualStrings("message", message.name);
    try std.testing.expectEqualStrings("{\"a\":\n1}", message.data);
    // The payload stays readable until the next event is asked for.
    try std.testing.expect((try events.next()) == null);

    try events.push("data: {\"id\":1}\n\n");
    try std.testing.expectEqualStrings("{\"id\":1}", (try events.next()).?.data);

    // A blank line carrying no data at all is not an event.
    try events.push("\n\n");
    try std.testing.expect((try events.next()) == null);
}

test "an HTTP+SSE endpoint is resolved against the URL it was opened on" {
    const allocator = std.testing.allocator;
    const absolute = try resolveEndpoint(allocator, "http://127.0.0.1:9/sse", "https://example.com/messages");
    defer allocator.free(absolute);
    try std.testing.expectEqualStrings("https://example.com/messages", absolute);

    const path = try resolveEndpoint(allocator, "http://127.0.0.1:9/sse", "/messages/?sessionId=abc");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/messages/?sessionId=abc", path);

    try std.testing.expectError(error.McpBadEndpoint, resolveEndpoint(allocator, "http://127.0.0.1:9/sse", "messages"));
}

test "a timeout does not break the HTTP+SSE stream" {
    // A timeout leaves the stream untouched — the late answer is stepped over
    // by its id — so it must not take the connection down with it.
    try std.testing.expect(!breaksSseStream(error.Canceled));
    try std.testing.expect(!breaksSseStream(error.OutOfMemory));
    try std.testing.expect(breaksSseStream(Error.McpClosed));
    try std.testing.expect(breaksSseStream(Error.McpProtocol));
    try std.testing.expect(breaksSseStream(Error.McpMessageTooLong));
    try std.testing.expect(breaksSseStream(error.ReadFailed));
}

test "a scripted transport answers in order and remembers what it was sent" {
    const allocator = std.testing.allocator;
    // The script lives in the union rather than beside it: a Scripted copied in
    // by value would keep the recorded messages where nobody frees them.
    var transport: Transport = .{ .scripted = .init(allocator, &.{
        .{ .err = .{ .code = -32601, .message = "Method not found" } },
        .{ .result = "{\"ok\":true}" },
        .silence,
    }) };
    defer transport.deinit();

    const call = struct {
        fn at(id: i64, method: []const u8) Call {
            return .{ .message = "{\"jsonrpc\":\"2.0\"}", .id = id, .method = method, .protocol_version = "2026-07-28", .timeout_ms = 50 };
        }
    };

    {
        const refusal = try transport.request(allocator, call.at(1, "server/discover"));
        defer refusal.deinit(allocator);
        try std.testing.expectEqual(@as(i64, -32601), refusal.err.code);
    }
    {
        const answer = try transport.request(allocator, call.at(2, "initialize"));
        defer answer.deinit(allocator);
        const text = try renderedJson(allocator, answer.result.value);
        defer allocator.free(text);
        try std.testing.expectEqualStrings("{\"ok\":true}", text);
    }
    try std.testing.expectError(Error.McpTimeout, transport.request(allocator, call.at(3, "tools/list")));

    try std.testing.expectEqual(@as(usize, 3), transport.scripted.sent.items.len);
}

test "a message reaches a server that is reading, and a full pipe stops at the deadline" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    // The bytes go out as the line they are, and the newline that frames them
    // is part of the same write.
    var echo = try Stdio.start(a, io, .{ .argv = &.{"/bin/cat"} }, &env);
    defer {
        echo.close();
        echo.deinit();
    }
    try echo.write("{\"id\":1}", 5_000);
    try std.testing.expectEqualStrings("{\"id\":1}", try echo.readLine(5_000));

    // A process that reads nothing: the pipe fills, and the deadline — not the
    // child's exit — is what the write ends on.
    var silent = try Stdio.start(a, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30" } }, &env);
    defer {
        silent.close();
        silent.deinit();
    }
    const big = try a.alloc(u8, 1 << 20);
    defer a.free(big);
    @memset(big, 'x');
    const started = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(Error.McpTimeout, silent.write(big, 250));
    try std.testing.expect(silent.poisoned);
    // Far short of the thirty seconds the child would have held it for.
    try std.testing.expect(started.untilNow(io, .awake).toMilliseconds() < 5_000);
}

test "a server that keeps sending requests cannot hold a request past its deadline" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    // A server that never answers and instead sends a request of its own every
    // ten milliseconds, for ever. Each line used to be worth a fresh timeout,
    // so a request sent here did not come back at all.
    var noisy = try Stdio.start(a, io, .{ .argv = &.{
        "/bin/sh", "-c",
        \\while :; do echo '{"jsonrpc":"2.0","id":9,"method":"ping"}'; sleep 0.01; done
    } }, &env);
    defer {
        noisy.close();
        noisy.deinit();
    }

    const call: Call = .{
        .id = 1,
        .method = "tools/list",
        .protocol_version = "2026-07-28",
        .timeout_ms = 250,
        .message = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
    };
    const started = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(Error.McpTimeout, noisy.request(a, call));
    // The deadline is what ends it — far short of the forever the child above
    // offers — and the connection is not poisoned: a timeout is not a verdict
    // on the stream.
    try std.testing.expect(started.untilNow(io, .awake).toMilliseconds() < 2_000);
    try std.testing.expect(!noisy.poisoned);
}

test "a server that ignores the end of its input cannot hold the agent on the way out" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    // Nothing reads this one's input and nothing ends it early: the thirty
    // seconds it runs for are thirty seconds a close that waited for the
    // child to agree would sit through.
    var stubborn = try Stdio.start(a, io, .{ .argv = &.{ "/bin/sh", "-c", "exec sleep 30" } }, &env);
    defer stubborn.deinit();
    const started = std.Io.Timestamp.now(io, .awake);
    stubborn.close();
    // The end-of-file is given one grace period, then SIGKILL: far short of
    // the thirty seconds the child was prepared to run for.
    try std.testing.expect(started.untilNow(io, .awake).toMilliseconds() < 5_000);
    // And it is reaped either way, so no server outlives the agent as a
    // zombie: closing again finds nothing to do.
    try std.testing.expect(stubborn.child.id == null);
    stubborn.close();
}

// ---------------------------------------------------------------------------
// HTTP connection reuse
// ---------------------------------------------------------------------------

/// What one connection of the test server does with the requests it reads.
const Service = struct {
    /// How many requests this connection reads before it is closed.
    requests: usize,
    /// Whether those requests are answered. One that answers nothing reads a
    /// request and closes: the socket a server dropped without a reply.
    answer: bool = true,
};

/// A TCP server that speaks just enough HTTP to answer `testCall` with the one
/// JSON-RPC response it expects, following a plan of services — one entry per
/// connection, the last holding for every connection after it. `stop` ends it
/// and joins its thread, after which its counts are final.
const TestServer = struct {
    listener: std.Io.net.Server,
    address: std.Io.net.IpAddress,
    plan: []const Service,
    thread: std.Thread,
    stopped: std.atomic.Value(bool) = .init(false),
    /// Connections accepted, and whole requests read off them.
    connections: usize = 0,
    requests: usize = 0,

    /// Serve in a thread of its own, filling in the caller's `server` — the
    /// thread points into it, so the caller's own storage is what must hold
    /// it. Binds 127.0.0.1, the first free port from `first_port` up.
    fn start(server: *TestServer, io: std.Io, first_port: u16, plan: []const Service) !void {
        const opened = try listenOn(io, first_port);
        server.* = .{
            .listener = opened.server,
            .address = opened.address,
            .plan = plan,
            .thread = undefined,
        };
        server.thread = try std.Thread.spawn(.{}, run, .{server});
    }

    fn stop(self: *TestServer, io: std.Io) void {
        if (self.stopped.swap(true, .seq_cst)) return;
        // A connection of its own is what wakes an accept that is waiting:
        // shutting the listening socket down does not do it on every platform.
        // It arrives after `stopped` was set, so the serving loop closes it
        // and ends without reading a request off it.
        if (self.address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        self.thread.join();
        self.listener.deinit(io);
    }

    fn run(self: *TestServer) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        while (true) {
            var stream = self.listener.accept(io) catch return;
            defer stream.close(io);
            if (self.stopped.load(.seq_cst)) return;
            const index = self.connections;
            self.connections += 1;
            const service = self.plan[@min(index, self.plan.len - 1)];
            for (0..service.requests) |_| {
                if (!self.readRequest(io, &stream)) return;
                self.requests += 1;
                if (!service.answer) break;
                self.answer(io, &stream) catch return;
            }
        }
    }

    /// Read one whole request — the head and the body its Content-Length
    /// names — off the connection. False when the connection ends first.
    fn readRequest(self: *TestServer, io: std.Io, stream: *std.Io.net.Stream) bool {
        _ = self;
        var buffer: [16 * 1024]u8 = undefined;
        var used: usize = 0;
        while (true) {
            var slice = [_][]u8{buffer[used..]};
            const read = stream.read(io, &slice) catch return false;
            if (read == 0) return false;
            used += read;
            const head_end = std.mem.indexOf(u8, buffer[0..used], "\r\n\r\n") orelse continue;
            const length = contentLength(buffer[0..head_end]) orelse return false;
            return used >= head_end + 4 + length;
        }
    }

    /// Answer as JSON-RPC: whatever was asked, the result is `{}`.
    fn answer(self: *TestServer, io: std.Io, stream: *std.Io.net.Stream) !void {
        _ = self;
        const body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}";
        var buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        try writer.interface.flush();
    }
};

/// Listen on 127.0.0.1, taking the first free port from `first_port` up, and
/// answer with the server and the address it is bound to.
fn listenOn(io: std.Io, first_port: u16) !struct { server: std.Io.net.Server, address: std.Io.net.IpAddress } {
    var port = first_port;
    while (port < first_port + 100) : (port += 1) {
        var text: [32]u8 = undefined;
        const literal = try std.fmt.bufPrint(&text, "127.0.0.1:{d}", .{port});
        var address = try std.Io.net.IpAddress.parseLiteral(literal);
        // Reused so a connection left in its wait state by an earlier test
        // does not hold the port against this one.
        if (std.Io.net.IpAddress.listen(&address, io, .{ .reuse_address = true })) |server| {
            return .{ .server = server, .address = address };
        } else |err| switch (err) {
            error.AddressInUse => continue,
            else => return err,
        }
    }
    return error.AddressInUse;
}

/// The Content-Length a head names, or null when it names none.
fn contentLength(head: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        if (!std.ascii.eqlIgnoreCase(name, "content-length")) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch null;
    }
    return null;
}

/// The one request these servers answer: id 7, to `{"result":{}}`.
fn testCall() Call {
    return .{
        .id = 7,
        .method = "tools/call",
        .protocol_version = "2025-06-18",
        .timeout_ms = 5_000,
        .message = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{}}",
    };
}

test "the requests of one connection share one socket" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // One connection that answers two requests: the second request travels a
    // socket the pool already held, not a fresh handshake.
    var server: TestServer = undefined;
    try TestServer.start(&server, io, 23456, &.{.{ .requests = 2 }});
    defer server.stop(io);

    var url_text: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_text, "http://127.0.0.1:{d}/mcp", .{23456});
    var http = Http.init(a, io, .{ .url = url, .headers = &.{} });
    defer http.deinit();

    for (0..2) |_| {
        var response = try http.request(a, testCall());
        defer response.deinit(a);
        try std.testing.expect(response == .result);
    }

    server.stop(io);
    try std.testing.expectEqual(@as(usize, 1), server.connections);
    try std.testing.expectEqual(@as(usize, 2), server.requests);
}

test "a request that finds its pooled socket closed is made again on a fresh one" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // Every connection answers one request and closes — the close standing in
    // for the one a server does to a connection that sat idle. The second
    // request reuses the first connection, finds it closed, and is safe to
    // make again: the closed socket never took it to the server.
    var server: TestServer = undefined;
    try TestServer.start(&server, io, 23556, &.{.{ .requests = 1 }});
    defer server.stop(io);

    var url_text: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_text, "http://127.0.0.1:{d}/mcp", .{23556});
    var http = Http.init(a, io, .{ .url = url, .headers = &.{} });
    defer http.deinit();

    for (0..2) |_| {
        var response = try http.request(a, testCall());
        defer response.deinit(a);
        try std.testing.expect(response == .result);
    }

    server.stop(io);
    try std.testing.expectEqual(@as(usize, 2), server.connections);
}

test "a request on a connection just opened is not made again when it fails" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // The first connection carries no earlier socket to blame: a request that
    // fails on one the client opened itself is not sent again — the server
    // may have acted on it and lost only its answer.
    var server: TestServer = undefined;
    try TestServer.start(&server, io, 23656, &.{.{ .requests = 1, .answer = false }});
    defer server.stop(io);

    var url_text: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_text, "http://127.0.0.1:{d}/mcp", .{23656});
    var http = Http.init(a, io, .{ .url = url, .headers = &.{} });
    defer http.deinit();

    try std.testing.expectError(error.HttpConnectionClosing, http.request(a, testCall()));

    server.stop(io);
    try std.testing.expectEqual(@as(usize, 1), server.connections);
    try std.testing.expectEqual(@as(usize, 1), server.requests);
}
