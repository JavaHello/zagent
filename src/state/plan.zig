//! The plan the agent keeps for work that takes more than one step.
//!
//! The checklist lives in memory for the life of the process and is written
//! into the session snapshot — it is not a file of its own. The conversation
//! and the plan travel together: a cleared history keeps the plan, a resumed
//! session brings it back, and a new session starts without one.
const std = @import("std");

pub const max_steps: usize = 50;
pub const max_title_bytes: usize = 200;
pub const max_note_bytes: usize = 300;

pub const Status = enum {
    pending,
    in_progress,
    completed,
    blocked,

    /// Accept the spelling a model is likely to send, exactly or in any case.
    pub fn parse(name: []const u8) ?Status {
        var buf: [16]u8 = undefined;
        if (name.len > buf.len) return null;
        return std.meta.stringToEnum(Status, std.ascii.lowerString(&buf, name));
    }

    /// The mark this status is rendered with.
    pub fn mark(self: Status) []const u8 {
        return switch (self) {
            .pending => "[ ]",
            .in_progress => "[~]",
            .completed => "[x]",
            .blocked => "[!]",
        };
    }
};

pub const Step = struct {
    title: []u8,
    status: Status = .pending,
    /// One optional line, kept under the step: why it is blocked, what was
    /// decided, what is left.
    note: ?[]u8 = null,
};

/// A step as a caller hands it over: borrowed strings, status optional.
pub const NewStep = struct {
    title: []const u8,
    status: ?Status = null,
    note: ?[]const u8 = null,
};

/// A step as a session snapshot stores it: borrowed strings, both ways. It is
/// the wire shape of a plan, so the session module never has to know how a
/// step is held in memory.
pub const Stored = struct {
    title: []const u8,
    status: Status = .pending,
    note: ?[]const u8 = null,
};

pub const Tally = struct {
    total: usize = 0,
    done: usize = 0,
    blocked: usize = 0,
    /// 1-based number of the step to take next: the first in_progress one, else the
    /// first pending one, and null when no step is open.
    next: ?usize = null,
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    steps: std.ArrayList(Step) = .empty,

    pub fn init(allocator: std.mem.Allocator) Plan {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Plan) void {
        freeSteps(self.allocator, self.steps.items);
        self.steps.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn tally(self: *const Plan) Tally {
        var result: Tally = .{ .total = self.steps.items.len };
        for (self.steps.items, 0..) |step, i| {
            switch (step.status) {
                .completed => result.done += 1,
                .blocked => result.blocked += 1,
                .in_progress => if (result.next == null) {
                    result.next = i + 1;
                },
                .pending => {},
            }
        }
        if (result.next == null) {
            for (self.steps.items, 0..) |step, i| {
                if (step.status == .pending) {
                    result.next = i + 1;
                    break;
                }
            }
        }
        return result;
    }

    /// Replace the whole plan. The new list is built before the old one is
    /// dropped, so a rejected step leaves the plan as it was.
    pub fn setSteps(self: *Plan, raw: []const NewStep) !void {
        if (raw.len > max_steps) return error.TooManySteps;
        var staged: std.ArrayList(Step) = .empty;
        errdefer {
            freeSteps(self.allocator, staged.items);
            staged.deinit(self.allocator);
        }
        for (raw) |item| {
            const step = try allocStep(self.allocator, item);
            errdefer freeStep(self.allocator, step);
            try staged.append(self.allocator, step);
        }
        freeSteps(self.allocator, self.steps.items);
        self.steps.deinit(self.allocator);
        self.steps = staged;
    }

    /// Change one step by its 1-based number, keeping the rest untouched. The
    /// strings of the other steps are not copied: only the named step moves.
    pub fn update(self: *Plan, index: usize, status: ?Status, note: ?[]const u8) !void {
        if (index == 0 or index > self.steps.items.len) return error.NoSuchStep;
        const target = &self.steps.items[index - 1];
        if (status) |value| target.status = value;
        if (note) |value| {
            if (std.mem.trim(u8, value, " \t\r\n").len == 0) {
                // An empty note is how a note is taken off a step: the reason
                // no longer holds, and leaving the old text would say it does.
                if (target.note) |old| self.allocator.free(old);
                target.note = null;
            } else {
                // Text that carries a reason is kept, cut to the note's length
                // at worst: what the cut leaves is a shortened note, never a
                // step whose old reason was silently taken off it.
                const cleaned = try normalize(self.allocator, value, max_note_bytes);
                if (target.note) |old| self.allocator.free(old);
                target.note = cleaned;
            }
        }
    }

    pub fn clear(self: *Plan) void {
        freeSteps(self.allocator, self.steps.items);
        self.steps.clearRetainingCapacity();
    }

    /// The plan as a session snapshot writes it: an array of borrowed views,
    /// freed by the caller once the snapshot is on disk.
    pub fn stored(self: *const Plan, allocator: std.mem.Allocator) ![]Stored {
        const view = try allocator.alloc(Stored, self.steps.items.len);
        for (self.steps.items, 0..) |step, i| {
            view[i] = .{ .title = step.title, .status = step.status, .note = step.note };
        }
        return view;
    }

    /// Replace the plan with what a session snapshot holds. The steps are
    /// cleaned the way a tool call is, and a step this program cannot use is
    /// skipped rather than failing the whole resume.
    pub fn restore(self: *Plan, items: []const Stored) !void {
        var staged: std.ArrayList(Step) = .empty;
        errdefer {
            freeSteps(self.allocator, staged.items);
            staged.deinit(self.allocator);
        }
        for (items) |item| {
            if (staged.items.len == max_steps) break;
            const step = allocStep(self.allocator, .{ .title = item.title, .status = item.status, .note = item.note }) catch |err| switch (err) {
                error.EmptyStepTitle => continue,
                else => return err,
            };
            errdefer freeStep(self.allocator, step);
            try staged.append(self.allocator, step);
        }
        freeSteps(self.allocator, self.steps.items);
        self.steps.deinit(self.allocator);
        self.steps = staged;
    }

    /// The checklist as the model reads it back: what it is working through,
    /// where it is, and which step comes next.
    pub fn writeChecklist(self: *const Plan, w: *std.Io.Writer) !void {
        // Where the work stands comes first: a result is previewed on the
        // terminal by its opening bytes, and the steps themselves are long.
        if (self.steps.items.len == 0) {
            try w.writeAll("No plan saved yet. Save one with one short line per verifiable step.\n");
            return;
        }
        const progress = self.tally();
        if (progress.next) |next| {
            try w.print("Plan {d}/{d} done. Next: {d}. {s}\n", .{ progress.done, progress.total, next, self.steps.items[next - 1].title });
        } else if (progress.blocked > 0) {
            try w.print("Plan {d}/{d} done. No open step; {d} blocked.\n", .{ progress.done, progress.total, progress.blocked });
        } else {
            try w.print("Plan {d}/{d} done. All steps complete.\n", .{ progress.done, progress.total });
        }
        for (self.steps.items, 0..) |step, i| {
            try w.print("{d}. {s} {s}\n", .{ i + 1, step.status.mark(), step.title });
            if (step.note) |note| try w.print("   note: {s}\n", .{note});
        }
    }

    pub fn describe(self: *const Plan, allocator: std.mem.Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try self.writeChecklist(&aw.writer);
        return aw.toOwnedSlice();
    }
};

fn freeStep(a: std.mem.Allocator, step: Step) void {
    a.free(step.title);
    if (step.note) |note| a.free(note);
}

fn freeSteps(a: std.mem.Allocator, steps: []const Step) void {
    for (steps) |step| freeStep(a, step);
}

fn allocStep(a: std.mem.Allocator, raw: NewStep) !Step {
    const title = try normalize(a, raw.title, max_title_bytes);
    errdefer a.free(title);
    if (title.len == 0) return error.EmptyStepTitle;
    var note: ?[]u8 = null;
    if (raw.note) |value| {
        const cleaned = try normalize(a, value, max_note_bytes);
        if (cleaned.len == 0) {
            a.free(cleaned);
        } else {
            note = cleaned;
        }
    }
    return .{ .title = title, .status = raw.status orelse .pending, .note = note };
}

/// One line, trimmed, whitespace collapsed into single spaces, and cut to
/// `limit` bytes on a character boundary. A title with a newline would become
/// two lines in a rendering, so it is flattened here. The cut keeps the
/// beginning of the line instead of dropping the word it stopped in: a long
/// URL or path is one word, and losing it whole would leave nothing where its
/// opening would still say something. The result is one that normalising again
/// leaves unchanged, so a snapshot read back and written again is stable.
fn normalize(a: std.mem.Allocator, raw: []const u8, limit: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var words = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (words.next()) |word| {
        if (aw.written().len > 0) {
            // A separator only where a byte of the word can follow it: a cut
            // on the space itself would leave the line trailing with one, and
            // a trailing space is what "trimmed" rules out.
            if (aw.written().len + 1 >= limit) break;
            try aw.writer.writeByte(' ');
        }
        const room = limit - aw.written().len;
        if (word.len > room) {
            try aw.writer.writeAll(word[0..charBoundary(word, room)]);
            break;
        }
        try aw.writer.writeAll(word);
    }
    return aw.toOwnedSlice();
}

/// The longest prefix of `text` at most `bytes` long that ends on a character
/// boundary: a multi-byte character the cut lands inside is left out whole
/// rather than half written.
fn charBoundary(text: []const u8, bytes: usize) usize {
    if (bytes >= text.len) return text.len;
    var end = bytes;
    if (end > 0 and (text[end] & 0xC0) == 0x80) {
        // The cut stands inside a character; back up to where it started.
        while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    }
    return end;
}

test "a step longer than its limit is cut to it, not dropped" {
    const a = std.testing.allocator;

    // A long unspaced URL is one word: the cut keeps its opening instead of
    // emptying the line it could not fit into.
    var long_url: [420]u8 = undefined;
    @memcpy(long_url[0..20], "https://example.com/");
    @memset(long_url[20..], 'a');
    var long_note: [400]u8 = undefined;
    @memset(&long_note, 'n');

    var plan = Plan.init(a);
    defer plan.deinit();
    try plan.setSteps(&.{.{ .title = &long_url, .note = &long_note }});
    try std.testing.expectEqual(max_title_bytes, plan.steps.items[0].title.len);
    try std.testing.expect(std.mem.startsWith(u8, plan.steps.items[0].title, "https://example.com/"));
    try std.testing.expectEqual(max_note_bytes, plan.steps.items[0].note.?.len);

    // A note the cut shortened updates the step: text that carries a reason is
    // never read as the note being taken off it.
    var replacement: [400]u8 = undefined;
    @memset(&replacement, 'b');
    try plan.update(1, null, &replacement);
    try std.testing.expectEqual(max_note_bytes, plan.steps.items[0].note.?.len);
    try std.testing.expectEqual(@as(u8, 'b'), plan.steps.items[0].note.?[0]);
    try std.testing.expectEqual(@as(u8, 'b'), plan.steps.items[0].note.?[max_note_bytes - 1]);

    // The cut steps back off a character's second byte, so what it leaves is
    // valid text a rendering can draw.
    var chinese: [300]u8 = undefined;
    for (0..100) |i| @memcpy(chinese[i * 3 ..][0..3], "中");
    const title = try normalize(a, &chinese, max_title_bytes);
    defer a.free(title);
    try std.testing.expectEqual(@as(usize, 198), title.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));

    // And it leaves no separator behind: a cut is trimmed like everything else.
    const cut = try normalize(a, "aaa bb", 4);
    defer a.free(cut);
    try std.testing.expectEqualStrings("aaa", cut);

    // Normalising is stable, so a snapshot written, read back and written
    // again carries the same strings.
    var padded: [400]u8 = undefined;
    @memcpy(padded[0..20], "a note   with  gaps ");
    @memset(padded[19..], 'z');
    const first = try normalize(a, &padded, max_note_bytes);
    defer a.free(first);
    const second = try normalize(a, first, max_note_bytes);
    defer a.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(!std.mem.endsWith(u8, first, " "));
}

test "plan statuses are exactly four values, parsed case-insensitively" {
    try std.testing.expectEqual(@as(usize, 4), @typeInfo(Status).@"enum".field_names.len);
    inline for (.{ "pending", "in_progress", "completed", "blocked" }) |name| {
        const status = Status.parse(name).?;
        try std.testing.expectEqualStrings(name, @tagName(status));
        const parsed = try std.json.parseFromSlice(Status, std.testing.allocator, "\"" ++ name ++ "\"", .{});
        defer parsed.deinit();
        try std.testing.expectEqual(status, parsed.value);
    }
    try std.testing.expectEqual(Status.in_progress, Status.parse("IN_PROGRESS").?);
    try std.testing.expectEqual(Status.completed, Status.parse("COMPLETED").?);
    for ([_][]const u8{ "active", "ACTIVE", "done", "DONE", "working" }) |name| {
        try std.testing.expectEqual(@as(?Status, null), Status.parse(name));
    }
    try std.testing.expectEqualStrings("[~]", Status.parse("in_progress").?.mark());
}

test "steps are normalised, marked and tallied" {
    const a = std.testing.allocator;
    var plan = Plan.init(a);
    defer plan.deinit();

    try plan.setSteps(&.{
        .{ .title = "  read\tthe  schemas ", .status = .completed },
        .{ .title = "write plan.zig", .status = .in_progress },
        .{ .title = "wire the tool", .note = "  after   the schema  " },
        .{ .title = "blocked step", .status = .blocked },
    });
    try std.testing.expectEqualStrings("read the schemas", plan.steps.items[0].title);
    try std.testing.expectEqualStrings("after the schema", plan.steps.items[2].note.?);
    const progress = plan.tally();
    try std.testing.expectEqual(@as(usize, 4), progress.total);
    try std.testing.expectEqual(@as(usize, 1), progress.done);
    try std.testing.expectEqual(@as(usize, 1), progress.blocked);
    // An in_progress step outranks an earlier pending one: it is the work in hand.
    try std.testing.expectEqual(@as(?usize, 2), progress.next);

    // A rejected step leaves the plan the model already has.
    try std.testing.expectError(error.EmptyStepTitle, plan.setSteps(&.{.{ .title = "   " }}));
    try std.testing.expectEqual(@as(usize, 4), plan.steps.items.len);

    const rendered = try plan.describe(a);
    defer a.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "2. [~] write plan.zig\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Plan 1/4 done. Next: 2. write plan.zig\n") != null);
}

test "a plan is stepped, cleared and restored from its stored form" {
    const a = std.testing.allocator;
    var plan = Plan.init(a);
    defer plan.deinit();
    try plan.setSteps(&.{
        .{ .title = "read the code", .status = .completed },
        .{ .title = "write the module", .status = .in_progress },
        .{ .title = "run the tests" },
    });
    try std.testing.expectError(error.NoSuchStep, plan.update(9, .completed, null));
    try std.testing.expectError(error.NoSuchStep, plan.update(0, .completed, null));

    try plan.update(2, .completed, "compiles");
    try plan.update(3, .blocked, "waits for the fixture");
    try std.testing.expectEqualStrings("compiles", plan.steps.items[1].note.?);

    // The stored form is the one a session snapshot carries, and it comes back
    // with titles, statuses and notes intact.
    const stored = try plan.stored(a);
    defer a.free(stored);
    var restored = Plan.init(a);
    defer restored.deinit();
    try restored.restore(stored);
    try std.testing.expectEqual(@as(usize, 3), restored.steps.items.len);
    try std.testing.expectEqual(Status.completed, restored.steps.items[1].status);
    try std.testing.expectEqualStrings("waits for the fixture", restored.steps.items[2].note.?);

    restored.clear();
    try std.testing.expectEqual(@as(usize, 0), restored.tally().total);
    // Clearing a note empties it, rather than keeping the old text.
    try restored.setSteps(&.{.{ .title = "one", .note = "why" }});
    try restored.update(1, null, "");
    try std.testing.expectEqual(@as(?[]u8, null), restored.steps.items[0].note);

    // Snapshot data from elsewhere is cleaned like a tool call, and a step
    // this program cannot use is skipped instead of failing the session.
    try restored.restore(&.{
        .{ .title = "  still   here ", .status = .completed },
        .{ .title = "   " },
        .{ .title = "blocked", .status = .blocked, .note = " reason " },
    });
    try std.testing.expectEqual(@as(usize, 2), restored.steps.items.len);
    try std.testing.expectEqualStrings("still here", restored.steps.items[0].title);
    try std.testing.expectEqualStrings("reason", restored.steps.items[1].note.?);
}

test "mutation acknowledgements are compact while reads keep the full plan" {
    const a = std.testing.allocator;
    // The one-line acknowledgement is the plan tool's wording, not the plan's
    // own: the state keeps no view of it, so this test reaches across to the
    // tool that writes it.
    const plan_tool = @import("../tools/plan.zig");
    var plan = Plan.init(a);
    defer plan.deinit();
    try plan.setSteps(&.{
        .{ .title = "first private title", .status = .completed },
        .{ .title = "second private title", .status = .in_progress },
    });
    const saved = try plan_tool.describeChange(&plan, a, null, null, false);
    defer a.free(saved);
    try std.testing.expectEqualStrings("Plan saved: 2 steps, 1 completed, 0 blocked.\n", saved);
    const previous = plan.steps.items[1].status;
    try plan.update(2, .blocked, "needs fixture");
    const changed = try plan_tool.describeChange(&plan, a, 2, previous, true);
    defer a.free(changed);
    try std.testing.expectEqualStrings("Step 2: in_progress -> blocked; note updated.\n", changed);
    try plan.update(2, null, "");
    const note = try plan_tool.describeChange(&plan, a, 2, null, true);
    defer a.free(note);
    try std.testing.expectEqualStrings("Step 2: blocked; note updated.\n", note);
    const read = try plan.describe(a);
    defer a.free(read);
    try std.testing.expect(std.mem.indexOf(u8, read, "1. [x] first private title\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, read, "2. [!] second private title\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, read, "needs fixture") == null);
    try std.testing.expectEqual(Status.blocked, plan.steps.items[1].status);
    try std.testing.expectError(error.NoSuchStep, plan_tool.describeChange(&plan, a, 0, null, false));
    try std.testing.expectError(error.NoSuchStep, plan_tool.describeChange(&plan, a, 3, null, false));
    plan.clear();
    const cleared = try plan_tool.describeChange(&plan, a, null, null, false);
    defer a.free(cleared);
    try std.testing.expectEqualStrings("Plan cleared.\n", cleared);
}

test "a plan call is summarised for the terminal on one line" {
    const a = std.testing.allocator;
    const plan_tool = @import("../tools/plan.zig");
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();

    // A title arrives as model text: a newline in it is flattened, not drawn.
    try std.testing.expect(try plan_tool.writeCallSummary(&aw.writer, a, "{\"steps\":[{\"title\":\"one\\ntwo\"},{\"title\":\"b\"}]}"));
    try std.testing.expectEqualStrings("2 steps: one two, b", aw.written());
    aw.clearRetainingCapacity();
    try std.testing.expect(try plan_tool.writeCallSummary(&aw.writer, a, "{\"index\":2,\"status\":\"completed\",\"note\":\"ok\"}"));
    try std.testing.expectEqualStrings("step 2 → completed · ok", aw.written());
    aw.clearRetainingCapacity();
    try std.testing.expect(try plan_tool.writeCallSummary(&aw.writer, a, "{}"));
    try std.testing.expectEqualStrings("read", aw.written());
    aw.clearRetainingCapacity();
    // Not a plan call this program can read: the caller shows what came in.
    try std.testing.expect(!try plan_tool.writeCallSummary(&aw.writer, a, "{\"title\":\"x\"}"));
}
