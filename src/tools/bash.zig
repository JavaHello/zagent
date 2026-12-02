//! The `bash` tool: one command run in a shell, with a deadline and bounded
//! output, handed back as text.

const std = @import("std");
const result_mod = @import("result.zig");
const tool = @import("tool.zig");
const args_mod = @import("args.zig");
const summary = @import("summary.zig");
const sanitize = @import("../util/terminal/sanitize.zig");
const normalize = @import("../util/terminal/normalize.zig");
const host_exec = @import("../host/exec.zig");

const ToolResult = result_mod.ToolResult;
const ownedResult = result_mod.ownedResult;
const no_output = result_mod.no_output;

/// How long a shell call may run when it names no limit of its own: ten
/// minutes, which is what a build or a test run of this project can take, so
/// the ordinary long command is not cut short for having said nothing, and a
/// command that hangs is ended soon enough to be worth retrying.
pub const default_timeout_seconds: u32 = 10 * std.time.s_per_min;

/// What a command's two streams are collected into while it runs.
///
/// The body is the text the command printed: the sanitised and normalised
/// stdout, then stderr under a label of its own, so a line read back later is
/// never two streams run together — and a progress bar redrawn in place is not
/// one line per redraw. A long output is trimmed by the cache every tool's
/// result goes through, not here; what is bounded here is only how much this
/// process will hold for a command that never stops printing. Past the ceiling
/// the rest is drained and dropped — the pipe still has to be emptied for the
/// command to end — and the body says where it was cut, so a result that stops
/// early is not read as the command's last word.
const max_body_bytes: usize = 32 * 1024 * 1024;

/// Stands at the end of a body cut at `max_body_bytes`.
const truncated_marker = "\n[Output truncated at 32 MiB.]\n";

const Collector = struct {
    allocator: std.mem.Allocator,
    body: std.ArrayList(u8) = .empty,
    labelled: bool = false,
    /// Whether the ceiling has been reached and everything since dropped.
    truncated: bool = false,
    /// Sanitising state of each stream: text arrives in pieces, and a sequence
    /// or a character cut in half by a chunk boundary is finished by the next.
    sanitizers: [2]sanitize.Chunked = .{ .{}, .{} },
    /// Normalising state of each stream: the line in progress is held back
    /// until the carriage return that may overwrite it, or its end, arrives.
    normalizers: [2]normalize.Normalizer = .{ .{}, .{} },
    scratch: std.ArrayList(u8) = .empty,
    normalized: std.ArrayList(u8) = .empty,

    pub fn feed(self: *Collector, _: std.Io, stream: host_exec.Stream, raw: []const u8) !void {
        if (stream == .stderr and !self.labelled) {
            self.labelled = true;
            // The body's own shape: stdout, a newline if it did not end with
            // one, then the label stderr is read under. What stdout's normaliser
            // is still holding is stdout's last line, so it goes out first.
            try self.flushNormalizer(.stdout);
            const last = self.lastByte();
            if (self.body.items.len > 0 and last != '\n') try self.append("\n");
            try self.append("stderr:\n");
        }
        self.scratch.clearRetainingCapacity();
        var aw = std.Io.Writer.Allocating.fromArrayList(self.allocator, &self.scratch);
        defer self.scratch = aw.toArrayList();
        try self.sanitizers[@backingInt(stream)].feed(&aw.writer, raw);
        try self.emitNormalized(stream, aw.written());
    }

    /// Normalise one sanitised piece of a stream and append what a terminal
    /// would have ended up showing of it.
    fn emitNormalized(self: *Collector, stream: host_exec.Stream, raw: []const u8) !void {
        if (raw.len == 0) return;
        self.normalized.clearRetainingCapacity();
        var aw = std.Io.Writer.Allocating.fromArrayList(self.allocator, &self.normalized);
        defer self.normalized = aw.toArrayList();
        try self.normalizers[@backingInt(stream)].feed(self.allocator, &aw.writer, raw);
        try self.append(aw.written());
    }

    /// Write out the line a stream's normaliser is still holding: its end is
    /// known because nothing more is coming for that stream.
    fn flushNormalizer(self: *Collector, stream: host_exec.Stream) !void {
        self.normalized.clearRetainingCapacity();
        var aw = std.Io.Writer.Allocating.fromArrayList(self.allocator, &self.normalized);
        defer self.normalized = aw.toArrayList();
        try self.normalizers[@backingInt(stream)].finish(&aw.writer);
        try self.append(aw.written());
    }

    fn append(self: *Collector, data: []const u8) !void {
        if (data.len == 0) return;
        if (self.truncated) return;
        const room = max_body_bytes - self.body.items.len;
        if (data.len > room) {
            // Keep the beginning, say where it stops, and let the rest pass:
            // what a caller cannot hold is dropped rather than held anyway.
            try self.body.appendSlice(self.allocator, data[0..room]);
            self.truncated = true;
            try self.body.appendSlice(self.allocator, truncated_marker);
            return;
        }
        try self.body.appendSlice(self.allocator, data);
    }

    fn lastByte(self: Collector) u8 {
        return if (self.body.items.len == 0) 0 else self.body.items[self.body.items.len - 1];
    }

    /// Finish the body: whatever a sanitizer or a normaliser still holds is
    /// written out.
    pub fn finish(self: *Collector) !void {
        for ([_]host_exec.Stream{ .stdout, .stderr }) |stream| {
            self.scratch.clearRetainingCapacity();
            var aw = std.Io.Writer.Allocating.fromArrayList(self.allocator, &self.scratch);
            defer self.scratch = aw.toArrayList();
            try self.sanitizers[@backingInt(stream)].finish(&aw.writer);
            try self.emitNormalized(stream, aw.written());
            try self.flushNormalizer(stream);
        }
    }

    /// The body as a result may own it. A command that printed nothing answers
    /// the one spelling every tool uses for it.
    fn take(self: *Collector) ![]u8 {
        if (self.body.items.len == 0) return self.allocator.dupe(u8, no_output);
        return self.body.toOwnedSlice(self.allocator);
    }

    pub fn deinit(self: *Collector) void {
        self.body.deinit(self.allocator);
        for (&self.normalizers) |*normalizer| normalizer.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.normalized.deinit(self.allocator);
    }
};

/// Run one shell command with a deadline and hand back everything it printed.
/// What a result too long to show becomes is the cache's business: this tool
/// knows how to run a command, not where an oversized answer goes.
///
/// `cancel` is the flag a caller stops the run with: set it and the shell's
/// whole process group is killed at once, while what the command printed up to
/// that point is kept and marked partial. The deadline alone is unchanged — a
/// timeout means the call failed for taking too long, and a half-written
/// answer would read as one the command chose to stop at.
pub fn executeShellTimed(
    io: std.Io,
    allocator: std.mem.Allocator,
    command: []const u8,
    cwd: ?[]const u8,
    env: ?*const std.process.Environ.Map,
    timeout_seconds: u32,
    cancel: ?*const std.atomic.Value(bool),
) !ToolResult {
    var collector: Collector = .{ .allocator = allocator };
    defer collector.deinit();

    // The directory a call names is opened before the shell is started, and
    // handed over as an open handle: a path that is not there is refused as the
    // directory it asked for, rather than reported as a shell that could not be
    // run.
    var dir: ?std.Io.Dir = null;
    defer if (dir) |open| open.close(io);
    if (cwd) |path| {
        dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| return .{
            .output = try std.fmt.allocPrint(
                allocator,
                "Error: '{s}' is not a directory the command can run in ({s}).",
                .{ path, @errorName(err) },
            ),
            .is_error = true,
        };
    }

    const shell = host_exec.run(io, allocator, .{
        .argv = &.{ "bash", "--noprofile", "--norc", "-c", command },
        .env = env,
        .cwd = if (dir) |open| .{ .dir = open } else .inherit,
        .timeout_seconds = timeout_seconds,
        .cancel = cancel,
    }, &collector) catch |err| return .{
        .output = try std.fmt.allocPrint(allocator, "Error: the shell could not be run ({s}).", .{@errorName(err)}),
        .is_error = true,
    };

    if (shell.timed_out) {
        // Nothing of what the command said is worth keeping: the call failed
        // for taking too long, and a half-written answer would read as one the
        // command chose to stop at.
        return .{
            .output = try std.fmt.allocPrint(allocator, "Tool timed out after {d}s.", .{timeout_seconds}),
            .is_error = true,
            .timed_out = true,
        };
    }

    if (shell.canceled) {
        // Stopped early by the caller's choice, not the command's: what it
        // printed before the kill stands, marked as the part of the answer
        // that arrived before the stop.
        try collector.finish();
        const partial = try collector.take();
        defer allocator.free(partial);
        const marker = "[Command interrupted by the caller. The output above is partial.]";
        const output = if (partial.len == 0)
            try allocator.dupe(u8, marker)
        else
            try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ partial, marker });
        return ownedResult(output, .{
            .is_error = true,
            .termination = shell.termination(),
        });
    }

    try collector.finish();
    const exit_code = shell.exitCode();
    const failed = exit_code == null or exit_code.? != 0;
    // How the command ended belongs to the result's status, not to its text:
    // the model reads it in JSON beside the output and the terminal on
    // the line under the call, so nothing the command printed is displaced and
    // nothing is said twice.
    const ending: ToolResult = .{
        .is_error = failed,
        .exit_code = exit_code,
        .termination = shell.termination(),
    };
    return ownedResult(try collector.take(), ending);
}

/// The bash tool: one command, one directory and one deadline. Its output is
/// the command's own, whole; a long one is cached by the hook every tool's
/// result passes through.
pub const spec: tool.Tool = .{
    .name = "bash",
    .description = "Execute a Bash command once. The whole output is returned; one larger than 8 KiB is cached, and the call answers with a preview of it, the cache id, its line count and its size, and ccr_retrieve reads the rest by id.",
    .parameters_json =
    \\{"type":"object","properties":{"command":{"type":"string","description":"The shell command to execute"},"cwd":{"type":"string","description":"Directory to run the command in, absolute or relative to the working directory. Defaults to the working directory; name it here instead of writing 'cd dir && ...'."},"timeout_seconds":{"type":"integer","minimum":1,"description":"Command time limit in seconds, default 600 (ten minutes). Any larger number is honoured, so name the time a long build or test needs when ten minutes are not enough."}},"required":["command"]}
    ,
    .label = "bash…",
    .summary = writeSummary,
    .run = run,
};

/// The command is the whole of what the call says, and it is worth reading to
/// its end: the escaped JSON form of a line carrying quotes and newlines tells
/// nobody what is about to run. The directory follows it, because where a
/// command runs is part of which command it is.
///
/// A call that names no directory runs in the working directory, so its line
/// says `cwd .` rather than nothing: the line answers where this command runs
/// for every call, not only for the ones that took the trouble to say.
fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    return summary.writeFieldsWithDefaults(w, ctx.allocator, arguments, &.{ "command", "cwd", "timeout_seconds" }, &.{
        .{ .field = "cwd", .value = "." },
    });
}

fn run(ctx: tool.Context, arguments: []const u8) !ToolResult {
    const call = Call.parse(ctx.allocator, arguments) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingCommand => return ctx.refuse("Error: missing 'command' argument"),
        error.InvalidCwd => return ctx.refuse("Invalid cwd: it is a directory path, as a string."),
        error.InvalidTimeout => return ctx.refuse("Invalid timeout_seconds: use a whole number of seconds, at least 1."),
    };
    defer call.deinit(ctx.allocator);
    // Esc reaches a running command here: the agent's own stop flag, which a
    // parent's abort sets as well. A call made with no agent behind it runs
    // uncancellable.
    const cancel: ?*const std.atomic.Value(bool) = if (ctx.agent) |agent| &agent.interrupted else null;
    return executeShellTimed(ctx.io, ctx.allocator, call.command, call.cwd, ctx.env, call.timeout_seconds, cancel);
}

/// One call: its command, the directory it runs in and how long it may run,
/// read out of a single parse of the arguments.
///
/// The three fields are questions about one JSON document, and each used to
/// read the document again: a call was parsed three times before anything ran.
/// Which question a bad argument fails is kept distinct, because the message
/// that refuses the call names it.
const Call = struct {
    /// Owned until `deinit`.
    command: []const u8,
    /// Where the command runs; null runs it where this process does.
    cwd: ?[]const u8,
    timeout_seconds: u32,

    fn parse(allocator: std.mem.Allocator, arguments: []const u8) !Call {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments, .{}) catch
            return error.MissingCommand;
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |object| object,
            else => return error.MissingCommand,
        };
        const command = switch (object.get("command") orelse return error.MissingCommand) {
            .string => |text| try allocator.dupe(u8, text),
            else => return error.MissingCommand,
        };
        errdefer allocator.free(command);
        // An empty string counts as no directory, so a model that sends
        // `"cwd": ""` runs in the working directory rather than being refused
        // for it.
        const cwd = args_mod.optionalString(allocator, object.get("cwd")) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidCwd,
        };
        errdefer if (cwd) |path| allocator.free(path);
        return .{
            .command = command,
            .cwd = cwd,
            .timeout_seconds = try parseTimeoutField(object.get("timeout_seconds")),
        };
    }

    fn deinit(self: Call, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
        if (self.cwd) |path| allocator.free(path);
    }
};

/// The deadline a call asked for, in seconds, or the default when it names
/// none. A number that is not a whole number of seconds at least one, and a
/// number of seconds this cannot hold, are refused rather than defaulted: a
/// command that runs longer than the caller meant is worse than a failed call.
///
/// The tool sets no ceiling of its own — a call may wait as long as it says it
/// needs, since only the caller knows whether a build outlasts the default.
/// What is left is the width of the field: a number of seconds this cannot
/// hold is refused like any other, and no one reaches it.
fn parseTimeoutField(value: ?std.json.Value) !u32 {
    const field = value orelse return default_timeout_seconds;
    if (field != .integer or field.integer < 1) return error.InvalidTimeout;
    return std.math.cast(u32, field.integer) orelse error.InvalidTimeout;
}

/// One command run at the default deadline, in the working directory: what the
/// tests below assert on.
fn runShell(io: std.Io, allocator: std.mem.Allocator, command: []const u8) !ToolResult {
    return executeShellTimed(io, allocator, command, null, null, default_timeout_seconds, null);
}

test "a call's cwd is read from its arguments and shown on its line" {
    const a = std.testing.allocator;
    const arguments = "{\"command\":\"pwd\",\"cwd\":\"src\",\"timeout_seconds\":30}";

    const cwd = (try cwdOf(a, arguments)).?;
    defer a.free(cwd);
    try std.testing.expectEqualStrings("src", cwd);
    // An empty string is no directory, not one called "": the command runs
    // where this process does.
    try std.testing.expect((try cwdOf(a, "{\"command\":\"pwd\",\"cwd\":\"\"}")) == null);
    // A cwd that is not a string is refused rather than guessed at.
    try std.testing.expectError(error.InvalidCwd, cwdOf(a, "{\"command\":\"pwd\",\"cwd\":7}"));

    // Where a command runs is part of which command it is, so the line says it.
    const ctx: tool.Context = .{ .io = std.testing.io, .allocator = a };
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try std.testing.expect(try writeSummary(ctx, &aw.writer, arguments));
    try std.testing.expectEqualStrings("pwd · cwd src · timeout_seconds 30", aw.written());

    // A call that names no directory runs in the working directory, and its
    // line says where rather than leaving the reader to know the default; an
    // empty string is that same call, so it reads the same way.
    aw.clearRetainingCapacity();
    try std.testing.expect(try writeSummary(ctx, &aw.writer, "{\"command\":\"pwd\"}"));
    try std.testing.expectEqualStrings("pwd · cwd .", aw.written());
    aw.clearRetainingCapacity();
    try std.testing.expect(try writeSummary(ctx, &aw.writer, "{\"command\":\"pwd\",\"cwd\":\"\"}"));
    try std.testing.expectEqualStrings("pwd · cwd .", aw.written());
}

test "a call's deadline is the default when it names none, or whatever longer it named" {
    const a = std.testing.allocator;
    // Silence means the default: the long command is the one that says nothing.
    try std.testing.expectEqual(@as(u32, 600), try timeoutOf(a, "{\"command\":\"pwd\"}"));
    // Nothing above it is the tool's business: a build that outlasts the
    // default says how long it needs, and the call is honoured rather than
    // capped.
    try std.testing.expectEqual(@as(u32, 7200), try timeoutOf(a, "{\"command\":\"pwd\",\"timeout_seconds\":7200}"));
    try std.testing.expectEqual(@as(u32, 604800), try timeoutOf(a, "{\"command\":\"pwd\",\"timeout_seconds\":604800}"));
    // A deadline is a whole number of seconds, and at least one of them.
    for ([_][]const u8{
        "{\"command\":\"pwd\",\"timeout_seconds\":0}",
        "{\"command\":\"pwd\",\"timeout_seconds\":-5}",
        "{\"command\":\"pwd\",\"timeout_seconds\":1.5}",
        "{\"command\":\"pwd\",\"timeout_seconds\":\"30\"}",
        // Wider than the field it is read into: refused like any other.
        "{\"command\":\"pwd\",\"timeout_seconds\":4294967296}",
    }) |arguments| {
        try std.testing.expectError(error.InvalidTimeout, timeoutOf(a, arguments));
    }
}

/// The directory of one call, owned by the caller, read the way `run` reads
/// it: out of a single parse of the arguments.
fn cwdOf(allocator: std.mem.Allocator, arguments: []const u8) !?[]u8 {
    const call = try Call.parse(allocator, arguments);
    defer call.deinit(allocator);
    return if (call.cwd) |path| try allocator.dupe(u8, path) else null;
}

/// The deadline of one call, read the way `run` reads it.
fn timeoutOf(allocator: std.mem.Allocator, arguments: []const u8) !u32 {
    const call = try Call.parse(allocator, arguments);
    defer call.deinit(allocator);
    return call.timeout_seconds;
}

test "a command runs in the directory its call names, and only there" {
    const a = std.testing.allocator;
    // The directory is the shell's own, so `pwd` is the answer to which one it
    // started in: a command that means to work in a subdirectory says so once,
    // instead of carrying `cd ... &&` in front of everything it runs.
    const nested = try executeShellTimed(std.testing.io, a, "pwd", "src/tools", null, default_timeout_seconds, null);
    defer nested.deinit(a);
    try std.testing.expect(!nested.is_error);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, nested.output, "\n"), "/src/tools"));

    // The next call is unaffected: the directory was this call's, not the
    // session's, so there is nothing to undo and nothing to remember.
    const inherited = try executeShellTimed(std.testing.io, a, "pwd", null, null, default_timeout_seconds, null);
    defer inherited.deinit(a);
    const here = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(here);
    try std.testing.expectEqualStrings(here, std.mem.trimEnd(u8, inherited.output, "\n"));

    // A directory that is not there is refused as the directory it named, with
    // the path in the message, and nothing is run.
    const missing = try executeShellTimed(std.testing.io, a, "pwd", "no such directory", null, default_timeout_seconds, null);
    defer missing.deinit(a);
    try std.testing.expect(missing.is_error);
    try std.testing.expect(std.mem.indexOf(u8, missing.output, "no such directory") != null);
    try std.testing.expectEqual(@as(?u8, null), missing.exit_code);
}

test "a long output is handed over whole, and the tool adds nothing to it" {
    const a = std.testing.allocator;
    for ([_]usize{ 8192, 8193, 1024 * 1024 + 1 }) |size| {
        const command = try std.fmt.allocPrint(a, "printf '%{d}s' ''", .{size});
        defer a.free(command);
        const result = try runShell(std.testing.io, a, command);
        defer result.deinit(a);
        try std.testing.expect(!result.is_error);
        // Trimming belongs to the cache: this tool hands on what the command
        // printed, and says nothing about what became of it.
        try std.testing.expectEqual(size, result.output.len);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "ccr") == null);
    }
}

test "shell status survives empty output, stderr and signals" {
    // The content is what the command printed and nothing else; how it ended
    // travels in the status beside it.
    const cases = [_]struct {
        command: []const u8,
        output: ?[]const u8,
        exit_code: ?u8,
        termination: ?[]const u8,
        is_error: bool,
    }{
        .{ .command = "exit 0", .output = no_output, .exit_code = 0, .termination = null, .is_error = false },
        .{ .command = "exit 42", .output = no_output, .exit_code = 42, .termination = null, .is_error = true },
        .{ .command = "printf out; printf err >&2; exit 7", .output = "out\nstderr:\nerr", .exit_code = 7, .termination = null, .is_error = true },
        .{ .command = "printf warning >&2", .output = "stderr:\nwarning", .exit_code = 0, .termination = null, .is_error = false },
        .{ .command = "kill -TERM $$", .output = no_output, .exit_code = null, .termination = "SIGTERM", .is_error = true },
        .{ .command = "printf '%50000s' ''; exit 9", .output = null, .exit_code = 9, .termination = null, .is_error = true },
    };
    for (cases) |case| {
        const result = try runShell(std.testing.io, std.testing.allocator, case.command);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.is_error, result.is_error);
        try std.testing.expectEqual(case.exit_code, result.exit_code);
        try std.testing.expectEqualDeep(case.termination, result.termination);
        if (case.output) |expected| try std.testing.expectEqualStrings(expected, result.output);
        // Nothing the shell reports about itself is left in the text: the
        // model reads the ending from the status, not from a line it would
        // have to parse out of the output.
        try std.testing.expect(std.mem.indexOf(u8, result.output, "Exit code:") == null);
    }
    // The output a command printed is not cut, whatever its size.
    const long = try runShell(std.testing.io, std.testing.allocator, "printf '%50000s' ''");
    defer long.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 50000), long.output.len);
    try std.testing.expect(!long.is_error and long.ccr_id == null);
}

test "output is collected as the screen showed it, not as it was written" {
    const a = std.testing.allocator;
    const cases = [_]struct { command: []const u8, expected: []const u8 }{
        // A progress bar redrawn in place: one line per redraw would be lines
        // of stale percentages read back as if they had all been printed.
        .{ .command = "printf 'one\\rtwo\\rdone\\n'", .expected = "done\n" },
        // A carriage return that ends the line is a line ending like any other.
        .{ .command = "printf 'one\\r\\ntwo\\r\\n'", .expected = "one\ntwo\n" },
        // Blank lines are layout; more than one of them in a row is not.
        .{ .command = "printf 'a\\n\\n\\n\\nb\\n'", .expected = "a\n\nb\n" },
    };
    for (cases) |case| {
        const result = try runShell(std.testing.io, a, case.command);
        defer result.deinit(a);
        try std.testing.expectEqualStrings(case.expected, result.output);
    }
}

test "both streams reach the result in full, stdout before stderr" {
    const a = std.testing.allocator;
    const result = try runShell(
        std.testing.io,
        a,
        "printf START; for ((i=0;i<6000;i++)); do printf '你好'; done; printf OUT_END; printf ERR_START >&2; for ((i=0;i<6000;i++)); do printf '世界' >&2; done; printf ERR_END >&2; exit 7",
    );
    defer result.deinit(a);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqual(@as(?u8, 7), result.exit_code);
    try std.testing.expect(result.ccr_id == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.output));
    // Nothing is missing from either end: no status line of the shell's own
    // comes before the output, and neither stream is cut short.
    try std.testing.expect(std.mem.startsWith(u8, result.output, "START"));
    try std.testing.expect(std.mem.indexOf(u8, result.output, "OUT_END\nstderr:\nERR_START") != null);
    try std.testing.expect(std.mem.endsWith(u8, result.output, "ERR_END"));
}

test "a command that prints without end is ended by its deadline" {
    const a = std.testing.allocator;
    // Printing slowly keeps the test about the deadline rather than about how
    // much the collector keeps: a slow line does not reach the ceiling.
    const result = try executeShellTimed(std.testing.io, a, "while :; do sleep 0.05; printf 'y\\n'; done", null, null, 1, null);
    defer result.deinit(a);
    try std.testing.expect(result.is_error and result.timed_out);
    try std.testing.expectEqualStrings("Tool timed out after 1s.", result.output);
}

test "a cancelled command is killed and keeps what it printed" {
    const a = std.testing.allocator;
    // The flag stands for Esc arriving while the command runs: the group is
    // killed at once, and the output that had arrived is kept and marked
    // partial rather than thrown away with the run.
    var flag = std.atomic.Value(bool).init(true);
    const result = try executeShellTimed(std.testing.io, a, "printf 'first\\n'; sleep 5", null, null, 10, &flag);
    defer result.deinit(a);
    try std.testing.expect(result.is_error and !result.timed_out);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "first") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "[Command interrupted by the caller.") != null);
    try std.testing.expect(result.termination != null);
}
