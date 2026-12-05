//! The `memory_save` tool: add, replace or delete one durable note.

const std = @import("std");
const memory_mod = @import("../state/memory.zig");
const Agent = @import("../agent/mod.zig").Agent;
const summary = @import("summary.zig");
const tool = @import("tool.zig");

/// The most notes a failed edit quotes back, so the caller can pick one by
/// number instead of retyping a note it could not reproduce.
const max_suggestions: usize = 3;

pub const spec: tool.Tool = .{
    .name = "memory_save",
    .description = "Save one durable note to memory so it survives this session: add a note, or replace or delete an existing one — named by its number (as /memory and memory_search list it) or by its text, whole or in part.",
    .parameters_json =
    \\{"type":"object","properties":{"text":{"type":"string","description":"Note to add, or the new text of the note being replaced"},"action":{"type":"string","enum":["add","replace","delete"],"description":"Default add"},"index":{"type":"integer","minimum":1,"description":"Number of the note to replace or delete, as /memory and memory_search list it"},"old_text":{"type":"string","description":"The note to replace or delete: its exact text, or a part of it that only one note contains"}},"required":[]}
    ,
    .label = "saving memory…",
    .summary = writeSummary,
    .run = run,
};

const Arguments = struct {
    text: ?[]const u8 = null,
    action: []const u8 = "add",
    old_text: ?[]const u8 = null,
    index: ?usize = null,
};

/// What is being done to memory, and which note: `add` and `delete` are told
/// apart at the first word, and the note itself follows, cut short — it is
/// prose, and a memory line is not the place to read it whole.
fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    return summary.writeFields(w, ctx.allocator, arguments, &.{ "action", "text" });
}

fn run(ctx: tool.Context, args: []const u8) !tool.ToolResult {
    const agent = ctx.agent orelse return ctx.refuse("Error: this tool requires an agent context.");
    return execute(agent, args);
}

pub fn execute(self: *Agent, arguments: []const u8) !tool.ToolResult {
    if (!self.memory.enabled) {
        return .{
            .output = try self.allocator.dupe(u8, "Memory is unavailable: no storage path could be resolved."),
            .is_error = true,
        };
    }
    const parsed = std.json.parseFromSlice(Arguments, self.allocator, arguments, .{}) catch {
        return .{
            .output = try self.allocator.dupe(u8, "Error: memory_save takes {text, action, index, old_text}"),
            .is_error = true,
        };
    };
    defer parsed.deinit();
    const args = parsed.value;
    const text = args.text orelse "";
    const action = args.action;

    const replacing = std.mem.eql(u8, action, "replace");
    const deleting = std.mem.eql(u8, action, "delete");
    if (!std.mem.eql(u8, action, "add") and !replacing and !deleting) {
        return .{
            .output = try std.fmt.allocPrint(
                self.allocator,
                "Error: action must be add, replace or delete, not '{s}'",
                .{action},
            ),
            .is_error = true,
        };
    }
    // A new note needs its text; naming an existing one takes a number or the
    // note itself, and deleting may still name it by `text`, as it always could.
    if (!deleting and std.mem.trim(u8, text, " \t\r\n").len == 0) {
        return .{
            .output = try self.allocator.dupe(u8, "Error: memory_save needs a non-empty 'text' string"),
            .is_error = true,
        };
    }
    if (replacing and args.index != null and args.old_text != null) {
        return .{
            .output = try self.allocator.dupe(u8, "Error: name the note being replaced by 'index' or by 'old_text', not both"),
            .is_error = true,
        };
    }
    if (replacing and args.index == null and args.old_text == null) {
        return .{
            .output = try self.allocator.dupe(u8, "Error: memory_save needs 'index' or 'old_text' to name the note being replaced"),
            .is_error = true,
        };
    }
    const target: memory_mod.Target = if (args.index) |number|
        .{ .index = number }
    else if (args.old_text) |needle|
        .{ .text = needle }
    else
        .none;

    // Stage edits so persistence failure cannot publish an unsaved note.
    var staged = try memory_mod.Memory.initWithPath(self.allocator, self.io, null);
    defer staged.deinit();
    staged.enabled = true;
    if (self.memory.path) |path| staged.path = try self.allocator.dupe(u8, path);
    for (self.memory.entries.items) |entry| _ = try staged.add(entry);
    const added = staged.edit(action, text, target) catch |err| return failedEdit(self, action, args, err);
    if (!added) return .{
        .output = try std.fmt.allocPrint(self.allocator, "Already in memory: {s}", .{text}),
        .is_error = false,
    };
    staged.save() catch |err| {
        return .{ .output = try std.fmt.allocPrint(self.allocator, "Memory save failed: {s}", .{@errorName(err)}), .is_error = true };
    };
    std.mem.swap(memory_mod.Memory, &self.memory, &staged);
    const note = if (deleting) args.old_text orelse text else text;
    return .{
        .output = try std.fmt.allocPrint(self.allocator, "Memory {s}: {s}", .{ action, note }),
        .is_error = false,
    };
}

/// A refused edit, said in a way the caller can act on: the notes nearest what
/// it named — numbered as `/memory` numbers them — are listed, because the
/// usual reason an edit fails is a note that cannot be retyped exactly.
fn failedEdit(self: *Agent, action: []const u8, args: Arguments, err: anyerror) !tool.ToolResult {
    var aw: std.Io.Writer.Allocating = .init(self.allocator);
    defer aw.deinit();
    switch (err) {
        error.EmptyMemory => {
            return .{
                .output = try self.allocator.dupe(u8, "Error: memory_save needs a non-empty 'text' string"),
                .is_error = true,
            };
        },
        error.MissingOldText,
        error.InvalidMemoryAction,
        error.MemoryNotFound,
        error.AmbiguousMemoryMatch,
        => {
            const named = std.mem.trim(u8, args.old_text orelse args.text orelse "", " \t\r\n");
            const unnamed = named.len == 0 and args.index == null;
            if (unnamed) {
                try aw.writer.print("Error: memory_save needs 'index' or 'old_text' to name the note to {s}", .{action});
            } else if (err == error.AmbiguousMemoryMatch) {
                try aw.writer.print("Memory {s} failed: \"{s}\" matches more than one note.", .{ action, named });
            } else if (args.index) |number| {
                // A number that named nothing needs no candidates: the count
                // already says how far the list reaches.
                try aw.writer.print("Memory {s} failed: there is no note {d} (memory holds {d}).", .{
                    action, number, self.memory.count(),
                });
                return .{ .output = try aw.toOwnedSlice(), .is_error = true };
            } else {
                try aw.writer.print("Memory {s} failed: no note matches \"{s}\".", .{ action, named });
            }
            if (unnamed) return .{ .output = try aw.toOwnedSlice(), .is_error = true };
            var suggestions: std.Io.Writer.Allocating = .init(self.allocator);
            defer suggestions.deinit();
            if (try self.memory.writeSuggestions(&suggestions.writer, named, max_suggestions) == 0) {
                try aw.writer.writeAll(" Call memory_search to find the note, then address it by its 'index'.");
            } else {
                try aw.writer.writeAll(" Nearest notes are ");
                try aw.writer.writeAll(suggestions.written());
                try aw.writer.writeAll(" — address one by its 'index'.");
            }
        },
        else => try aw.writer.print("Memory {s} failed: {s}", .{ action, @errorName(err) }),
    }
    return .{ .output = try aw.toOwnedSlice(), .is_error = true };
}
