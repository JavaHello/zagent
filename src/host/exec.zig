//! Running a host program while it is still running.
//!
//! A tool that runs another program — `bash`, the searches — reads what it says
//! as it arrives rather than waiting for it to finish: what a program prints is
//! the sink's to keep or drop, chunk by chunk, and one that hangs must not be
//! able to hold the session. So the output goes to a sink as it comes off the
//! pipes, the deadline is set once for the whole run, and when it passes the
//! program's whole process group is killed — background children included,
//! which is what a plain `kill` of the program would leave behind.
const std = @import("std");
const builtin = @import("builtin");
const signals = @import("../util/signals.zig");

/// Which of a program's two output streams a chunk came from.
pub const Stream = enum(u1) { stdout, stderr };

/// How one run ended.
pub const Run = struct {
    term: std.process.Child.Term,
    /// The deadline passed and the group was killed; `term` is then what the
    /// wait reported, which is not an exit the program chose.
    timed_out: bool = false,
    /// The caller's cancel flag asked for the stop (or its task was cancelled)
    /// and the group was killed. Unlike a deadline, this keeps what the
    /// program had printed: stopping early is a decision, not a failure that
    /// makes the output worthless.
    canceled: bool = false,

    /// The exit code, when the program exited rather than being killed.
    pub fn exitCode(self: Run) ?u8 {
        return switch (self.term) {
            .exited => |code| code,
            else => null,
        };
    }

    /// The signal that ended the program, named as a shell names it, when it
    /// did not exit of its own accord. Null for a program that exited: its
    /// status is what ended it, and `exitCode` says so.
    pub fn termination(self: Run) ?[]const u8 {
        return switch (self.term) {
            .exited => null,
            .signal => |signal| signals.name(signal),
            .stopped => |signal| signals.name(signal),
            .unknown => signals.fallback,
        };
    }
};

test "a run that is killed names the signal that killed it" {
    // A program that exited chose its own status: there is no signal to name,
    // and the status is what says how it ended.
    const exited: Run = .{ .term = .{ .exited = 3 } };
    try std.testing.expect(exited.termination() == null);
    try std.testing.expectEqual(@as(?u8, 3), exited.exitCode());
    // A program killed from outside is named the way the shell that ran it
    // would have named it.
    const killed: Run = .{ .term = .{ .signal = .TERM } };
    try std.testing.expectEqualStrings("SIGTERM", killed.termination().?);
    try std.testing.expect(killed.exitCode() == null);
}

pub const Options = struct {
    argv: []const []const u8,
    /// The environment the program runs with; null inherits this process's.
    env: ?*const std.process.Environ.Map = null,
    /// Where the program runs. A caller that names a directory hands over an
    /// open handle rather than a path, so the program starts in the directory
    /// that was checked, whatever happens to the path in between.
    cwd: std.process.Child.Cwd = .inherit,
    /// How long the program may run before its group is killed.
    timeout_seconds: u32,
    /// The flag that says the caller wants this run to stop now, wherever it
    /// is. Null runs uncancellable, on the one deadline above alone. The flag
    /// is a plain atomic rather than a task cancellation, so it reaches a run
    /// that is blocked on a silent program's pipes.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// Bytes asked of the pipes in one read: large enough that an ordinary command
/// costs a handful of reads, small enough that one chunk is cheap to hold.
pub const read_chunk: usize = 64 * 1024;

/// Run `options.argv`, passing each piece of its output to
/// `sink.feed(io, stream, bytes)` as it arrives, and kill its process group when
/// the deadline passes.
///
/// An error from `feed` stops the run and is returned unchanged. It is the
/// sink's judgement — too much output, a failed write — rather than a failure of
/// the program, and only the sink knows what to say about it.
pub fn run(io: std.Io, allocator: std.mem.Allocator, options: Options, sink: anytype) !Run {
    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .environ_map = options.env,
        .cwd = options.cwd,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // A process group of its own: the deadline has to reach what the
        // program started, or a command that only backgrounds its work would
        // outlive the call that made it.
        .pgid = 0,
    });
    defer _ = killGroup(&child, io);
    // What the program's own exit and the group's remains are keyed on: its
    // pid, held here because the child forgets it once it is reaped.
    const child_pid = child.id.?;

    var multi_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi: std.Io.File.MultiReader = undefined;
    multi.init(allocator, io, multi_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();

    // One deadline for the whole run, not one per read: a program that keeps
    // talking must not be able to push it back a chunk at a time.
    const deadline = (std.Io.Timeout{ .duration = .{
        .raw = std.Io.Duration.fromSeconds(@intCast(options.timeout_seconds)),
        .clock = .awake,
    } }).toDeadline(io);

    while (true) {
        // A cancellable run waits in short slices and looks at the flag
        // between them: the flag is a plain atomic, and a silent program would
        // otherwise hold the pipes until the run's whole deadline before
        // anyone could notice. A run nobody can cancel waits on its one
        // deadline, exactly as long as it takes.
        const slice = if (options.cancel != null)
            (std.Io.Timeout{ .duration = .{
                .raw = std.Io.Duration.fromMilliseconds(cancel_poll_ms),
                .clock = .awake,
            } }).toDeadline(io)
        else
            deadline;
        multi.fill(read_chunk, slice) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {
                if (isCanceled(options.cancel)) return canceledRun(&child, io);
                if (expired(deadline, io)) return .{ .term = .{ .unknown = 0 }, .timed_out = true };
                continue;
            },
            // A cancelled task reads `error.Canceled` at its next cancelation
            // point. The caller is stopping this run either way, so it ends
            // the same as a run that saw the flag.
            error.Canceled => return canceledRun(&child, io),
            else => |other| return other,
        };
        try drain(io, &multi, sink);
        // A command that never stops printing keeps a pipe ready every time it
        // is polled, so the deadline is not what ends the wait: it has to be
        // looked at here, between one chunk and the next.
        if (isCanceled(options.cancel)) return canceledRun(&child, io);
        if (expired(deadline, io)) return .{ .term = .{ .unknown = 0 }, .timed_out = true };
    }

    // The program is done when its output is done: everything that had the
    // pipes has closed them. What it has to say for itself is its exit, and
    // that is taken before any signal goes out — see `reapByDeadline`. What
    // else is left in the group is work the program backgrounded: it cannot
    // report anything, and it must not outlive the call that made it.
    if (reapByDeadline(&child, io, deadline)) |term| {
        std.posix.kill(-child_pid, .KILL) catch {};
        return .{ .term = term };
    }
    return .{ .term = killGroup(&child, io) orelse .{ .unknown = 1 } };
}

/// Whether the deadline has passed, asked of the clock rather than waited out.
fn expired(deadline: std.Io.Timeout, io: std.Io) bool {
    const remaining = deadline.toDurationFromNow(io) orelse return false;
    return remaining.raw.nanoseconds <= 0;
}

/// Whether the caller has asked for this run to stop.
fn isCanceled(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

/// The run was stopped at the caller's request: kill the group and report the
/// end of it, keeping what the sink has already collected.
fn canceledRun(child: *std.process.Child, io: std.Io) Run {
    return .{ .term = killGroup(child, io) orelse .{ .unknown = 1 }, .canceled = true };
}

/// How long a cancellable run sleeps before it looks at the flag again: small
/// enough that a stop is felt at once, large enough to cost nothing.
const cancel_poll_ms: i64 = 100;

/// Hand every byte the reader is holding to the sink, then let the reader
/// forget about it.
fn drain(io: std.Io, multi: *std.Io.File.MultiReader, sink: anytype) !void {
    const streams = [_]struct { index: usize, stream: Stream }{
        .{ .index = 0, .stream = .stdout },
        .{ .index = 1, .stream = .stderr },
    };
    for (streams) |entry| {
        const reader = multi.reader(entry.index);
        const data = reader.buffered();
        if (data.len == 0) continue;
        try sink.feed(io, entry.stream, data);
        reader.tossBuffered();
    }
}

/// Kill and reap the program and whatever is left of its group. The kill goes
/// out first, while the child's pid is still held by its corpse and cannot
/// have been given to anyone else; then the child is reaped and marked as
/// such. Marking is what makes a caller's clean-up pass safe — every run ends
/// with one — because a pid is free once its child is reaped, and a second
/// kill of "its" group could reach whatever process the kernel has since
/// handed that number to.
fn killGroup(child: *std.process.Child, io: std.Io) ?std.process.Child.Term {
    const pid = child.id orelse return null;
    std.posix.kill(-pid, .KILL) catch {};
    const term = child.wait(io) catch null;
    child.id = null;
    return term;
}

/// The program's own exit, taken as soon as it is there and no later than the
/// deadline. The call is over when the program's output is over, but the exit
/// it is on its way to is the status worth reporting: a kill that lands
/// between the last write and the exit is what the kernel reports, turning a
/// fast program's clean exit into "killed". So the exit is waited for here
/// without blocking — a program that closed its output and kept running is
/// still running, and the deadline is what ends it — and only a deadline that
/// passed gives up and lets the caller kill.
fn reapByDeadline(child: *std.process.Child, io: std.Io, deadline: std.Io.Timeout) ?std.process.Child.Term {
    while (true) {
        if (reapNoHang(child, io)) |term| return term;
        if (expired(deadline, io)) return null;
        // Woken by the clock or cancelled outright; a cancelled wait still
        // leaves the kill to the caller, which is where it belongs.
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch return null;
    }
}

/// The exit, if the program has had one: `null` says it is still going. A
/// reap this way leaves the pipe handles to close here too, since the wait
/// that would have closed them on the way out is the one being replaced.
fn reapNoHang(child: *std.process.Child, io: std.Io) ?std.process.Child.Term {
    const pid = child.id orelse return null;
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .INTR => return null,
        // The child is gone from under us; say nothing rather than guess.
        else => {
            child.id = null;
            return .{ .unknown = 1 };
        },
    }
    // Zero from `W.NOHANG` is not an exit: the program has not had one yet.
    if (rc == 0) return null;
    if (child.stdin) |stdin| stdin.close(io);
    child.stdin = null;
    if (child.stdout) |stdout| stdout.close(io);
    child.stdout = null;
    if (child.stderr) |stderr| stderr.close(io);
    child.stderr = null;
    child.id = null;
    return std.Io.Threaded.statusToTerm(@bitCast(status));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Collects what a run says, for the tests below.
const Catcher = struct {
    allocator: std.mem.Allocator,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    /// Stop the run once a stream holds more than this.
    limit: usize = std.math.maxInt(usize),

    fn feed(self: *Catcher, io: std.Io, stream: Stream, data: []const u8) !void {
        _ = io;
        const list = switch (stream) {
            .stdout => &self.stdout,
            .stderr => &self.stderr,
        };
        if (list.items.len + data.len > self.limit) return error.StreamTooLong;
        try list.appendSlice(self.allocator, data);
    }

    fn deinit(self: *Catcher) void {
        self.stdout.deinit(self.allocator);
        self.stderr.deinit(self.allocator);
    }
};

test "a program's output arrives with its status and its stderr apart" {
    const a = std.testing.allocator;
    var catcher: Catcher = .{ .allocator = a };
    defer catcher.deinit();

    const run_result = try run(std.testing.io, a, .{
        .argv = &.{ "sh", "-c", "printf out; printf err >&2; exit 3" },
        .timeout_seconds = 10,
    }, &catcher);

    try std.testing.expect(!run_result.timed_out);
    try std.testing.expectEqual(@as(?u8, 3), run_result.exitCode());
    try std.testing.expectEqualStrings("out", catcher.stdout.items);
    try std.testing.expectEqualStrings("err", catcher.stderr.items);
}

test "the deadline kills the run and answers before the program would have" {
    const a = std.testing.allocator;
    var catcher: Catcher = .{ .allocator = a };
    defer catcher.deinit();

    const started = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    // The shell waits on a background child that ignores nothing: killing only
    // the shell would leave that child holding the pipes.
    const run_result = try run(std.testing.io, a, .{
        .argv = &.{ "sh", "-c", "sleep 30 & wait" },
        .timeout_seconds = 1,
    }, &catcher);

    try std.testing.expect(run_result.timed_out);
    try std.testing.expectEqual(@as(?u8, null), run_result.exitCode());
    const elapsed = started.untilNow(std.testing.io).raw.toSeconds();
    try std.testing.expect(elapsed < 10);
}

test "the deadline ends a run whose output never stops arriving" {
    const a = std.testing.allocator;
    var catcher: Catcher = .{ .allocator = a };
    defer catcher.deinit();

    // Every read finds something waiting, so nothing about this run ever waits
    // out a deadline: only the clock can end it.
    const run_result = try run(std.testing.io, a, .{
        .argv = &.{ "sh", "-c", "yes" },
        .timeout_seconds = 1,
    }, &catcher);
    try std.testing.expect(run_result.timed_out);
    try std.testing.expect(catcher.stdout.items.len > 0);
}

test "a sink that has read enough stops the run" {
    const a = std.testing.allocator;
    var catcher: Catcher = .{ .allocator = a, .limit = 1024 };
    defer catcher.deinit();

    // `yes` prints without end: nothing but the sink's own limit ends this.
    try std.testing.expectError(error.StreamTooLong, run(std.testing.io, a, .{
        .argv = &.{"yes"},
        .timeout_seconds = 30,
    }, &catcher));
    try std.testing.expect(catcher.stdout.items.len <= 1024);
}

test "a program that cannot be started reports why" {
    const a = std.testing.allocator;
    var catcher: Catcher = .{ .allocator = a };
    defer catcher.deinit();

    try std.testing.expectError(error.FileNotFound, run(std.testing.io, a, .{
        .argv = &.{"zagent-definitely-not-here"},
        .timeout_seconds = 10,
    }, &catcher));
}
