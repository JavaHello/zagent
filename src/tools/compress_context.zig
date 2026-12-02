//! The `compress_context` tool: hand the settled conversation to a short-lived
//! compression agent, which edits a JSON copy of it with RFC 6902 patches, then
//! reload that copy as the conversation the caller continues from.
//!
//! It is shaped like `subagent` — one child run, two clocks, one final report —
//! but the child's task is not open-ended work: it reads one file, shrinks it
//! in place, and stops. The caller's system prompt is written beside the
//! messages and is structurally off limits, so it survives the round trip.

const std = @import("std");
const Agent = @import("../agent/mod.zig").Agent;
const prompt = @import("../agent/prompt.zig");
const session = @import("../state/session.zig");
const tool = @import("tool.zig");

pub const spec: tool.Tool = .{
    .name = "compress_context",
    .description = "Compress the settled conversation to save context. It serializes the conversation (system prompt plus settled messages) to a JSON file, runs a compression agent that edits that file with RFC 6902 JSON Patch operations, then reloads the compressed messages and continues. The system prompt is never compressed. The turn that made this call is left intact. Give optional 'task' guidance about what must be preserved, and optional 'self_check_seconds' (default 60) and 'deadline_seconds' (default 300) for the compression run.",
    .parameters_json =
    \\{"type":"object","properties":{"task":{"type":"string","description":"Optional guidance for the compression agent: what must be preserved exactly, and what can be summarized or dropped."},"self_check_seconds":{"type":"integer","minimum":0,"maximum":3600,"description":"How long the compression agent works between self-checks, default 60."},"deadline_seconds":{"type":"integer","minimum":1,"maximum":86400,"description":"How long the compression agent may run, default 300."}},"required":[]}
    ,
    .summary = writeSummary,
    .progress = writeProgress,
    .delegated = true,
    .run = run,
};

fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    _ = ctx;
    _ = arguments;
    try w.writeAll("context");
    return true;
}

fn writeProgress(ctx: tool.Context, buf: *std.Io.Writer.Allocating, arguments: []const u8) !?[]const u8 {
    _ = ctx;
    _ = arguments;
    try buf.writer.writeAll("compressing context…");
    return buf.written();
}

fn run(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    const agent = ctx.agent orelse return ctx.refuse("Error: this tool requires an agent context.");
    return execute(agent, arguments);
}

pub fn execute(self: *Agent, arguments: []const u8) anyerror!tool.ToolResult {
    if (self.role == .subagent) return .{
        .output = try self.allocator.dupe(u8, "A sub-agent cannot compress its own context: do this task yourself and report back."),
        .is_error = true,
    };
    const Arguments = struct {
        task: ?[]const u8 = null,
        self_check_seconds: ?u32 = null,
        deadline_seconds: ?u32 = null,
    };
    const parsed = std.json.parseFromSlice(Arguments, self.allocator, arguments, .{}) catch {
        return .{
            .output = try self.allocator.dupe(u8, "Error: compress_context takes optional 'task', 'self_check_seconds' (0-3600) and 'deadline_seconds' (1-86400)."),
            .is_error = true,
        };
    };
    defer parsed.deinit();

    const self_check = parsed.value.self_check_seconds orelse prompt.default_compress_self_check_seconds;
    if (self_check > prompt.max_compress_self_check_seconds) return .{
        .output = try std.fmt.allocPrint(self.allocator, "Error: self_check_seconds must be between 0 and {d}.", .{prompt.max_compress_self_check_seconds}),
        .is_error = true,
    };
    const deadline = parsed.value.deadline_seconds orelse prompt.default_compress_deadline_seconds;
    if (deadline == 0 or deadline > prompt.max_compress_deadline_seconds) return .{
        .output = try std.fmt.allocPrint(self.allocator, "Error: deadline_seconds must be between 1 and {d}.", .{prompt.max_compress_deadline_seconds}),
        .is_error = true,
    };
    const guidance = std.mem.trim(u8, parsed.value.task orelse "", " \t\r\n");
    if (guidance.len > prompt.max_compress_task_bytes or !std.unicode.utf8ValidateSlice(guidance)) return .{
        .output = try std.fmt.allocPrint(self.allocator, "Error: the compression guidance must be UTF-8 of at most {d} bytes.", .{prompt.max_compress_task_bytes}),
        .is_error = true,
    };

    const turn_start = self.inflightTurnStart();
    if (turn_start <= 1) return .{
        .output = try self.allocator.dupe(u8, "Error: there is no settled conversation to compress yet."),
        .is_error = true,
    };

    const path = try std.fmt.allocPrint(self.allocator, "{s}/compress-context.json", .{self.scratch.path});
    defer self.allocator.free(path);
    const system = self.currentSystemPrompt();
    session.writeCompressionFile(self.io, self.allocator, path, system, self.history.items[1..turn_start]) catch |err| {
        return .{
            .output = try std.fmt.allocPrint(self.allocator, "The conversation could not be serialized for compression: {s}. Nothing was changed.", .{@errorName(err)}),
            .is_error = true,
        };
    };
    // The file is this call's working copy and goes with it, whichever way the
    // call ends: only the reloaded history outlives a compression.
    defer std.Io.Dir.cwd().deleteFile(self.io, path) catch {};

    const task = try buildCompressionTask(self.allocator, path);
    defer self.allocator.free(task);
    const child = self.startRun(task, guidance, "compressing context", self_check) catch |err| {
        return .{
            .output = try std.fmt.allocPrint(self.allocator, "The compression agent could not start: {s}. Nothing was changed.", .{@errorName(err)}),
            .is_error = true,
        };
    };
    var report = self.waitRun(child, self_check, deadline) catch |err| {
        return .{
            .output = try std.fmt.allocPrint(self.allocator, "Context compression was interrupted: {s}. Nothing was changed.", .{@errorName(err)}),
            .is_error = true,
        };
    };
    if (report.is_error) return report;
    defer report.deinit(self.allocator);

    var compressed = session.readCompressionFile(self.io, self.allocator, path) catch |err| {
        return .{
            .output = try std.fmt.allocPrint(self.allocator, "Compression finished but the compressed conversation was rejected: {s}. The rules the compressor must follow: every assistant tool call is answered in order by one tool message, and a message that keeps its response_items keeps its content and tool_calls unchanged (to compress such a message, set response_items to null). The context was left unchanged.", .{@errorName(err)}),
            .is_error = true,
        };
    };
    defer compressed.deinit(self.allocator);
    if (!std.mem.eql(u8, compressed.system, system)) {
        return .{
            .output = try self.allocator.dupe(u8, "The compressor modified the system prompt, so the compression was rejected and the context was left unchanged."),
            .is_error = true,
        };
    }
    const owned = try compressed.messages.toOwnedSlice(self.allocator);
    try self.replaceSettledHistory(owned);

    return .{
        .output = try std.fmt.allocPrint(self.allocator, "Context compressed and reloaded. The compressor reported:\n{s}", .{report.output}),
        .is_error = false,
    };
}

fn buildCompressionTask(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\You are compressing the conversation history of the agent that called you, to save context. The full settled request is the JSON file at:
        \\{s}
        \\
        \\Read it with the read tool. It is indented JSON, one field per line, so page through it with 'offset' and 'limit' rather than reading it all at once. It has exactly this shape: {{"system":"<caller system prompt>","messages":[...]}}.
        \\Edit that file so its messages carry the same information in far fewer tokens, using the json_patch tool (RFC 6902 JSON Patch, applied to the file in place).
        \\
        \\Rules:
        \\- NEVER modify the "system" field. It is the caller's system prompt and must stay byte-for-byte unchanged.
        \\- Each message has role, content, reasoning_content, tool_calls (array of id/name/arguments), tool_call_id, response_items, and tool_result (output/is_error/exit_code/timed_out/termination/ccr_id).
        \\- Preserve the tool-call protocol exactly: an assistant message with tool_calls must be followed, in order, by one tool message per call whose tool_call_id matches the call id. If you remove a tool result, also remove its call; if you remove a call, remove that result. Never leave an unmatched call or result.
        \\- Compress a tool result by replacing its tool_result.output with a short summary; keep tool_call_id and the other tool_result fields.
        \\- Compress assistant text by replacing content with a summary AND setting response_items to null. If you keep response_items, leave content and tool_calls unchanged — the loader verifies this and rejects the whole compression otherwise.
        \\- Keep every user message's actual request; compress long user text only into a faithful summary.
        \\- Prefer replace operations on long strings; remove a whole message only when it is safe to forget. Do not reorder messages and do not change roles.
        \\
        \\When done, read the file once more to confirm it is valid JSON and system is unchanged, then answer with a one-paragraph report: what you summarized or removed, and roughly how much shorter the messages became. Your final answer is that report.
    , .{path});
}
