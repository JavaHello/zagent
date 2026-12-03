//! One tool call, sent to the tool that answers it.
//!
//! The model names a tool and gives it JSON arguments; this is the only place
//! that turns those into a call. The table below is the whole of the dispatch:
//! a comptime array of the built-in tools' own specs, walked by `inline for`, so
//! every name comparison and every call to a `run` is resolved when this program
//! is built rather than looked up from a table at run time. Each tool parses and
//! validates its own arguments where it lives; this file passes the model's JSON
//! on unread and gives the tool's result back.
//!
//! MCP tools are discovered at runtime and forwarded through the agent's
//! registry. Other names must appear in the same specs used by `schema.zig`.
const std = @import("std");
const tool = @import("tool.zig");
const bash = @import("bash.zig");
const read = @import("read.zig");
const read_image = @import("read_image.zig");
const read_audio = @import("read_audio.zig");
const read_video = @import("read_video.zig");
const write = @import("write.zig");
const edit = @import("edit.zig");
const apply_patch = @import("apply_patch.zig");
const ls = @import("ls.zig");
const rg = @import("rg.zig");
const grep = @import("grep.zig");
const fd = @import("fd.zig");
const find = @import("find.zig");
const web_fetch = @import("web_fetch.zig");
const web_search = @import("web_search.zig");
const ccr = @import("ccr.zig");
const json_patch = @import("json_patch.zig");
const compress_context = @import("compress_context.zig");

const ToolResult = tool.ToolResult;

/// Every built-in tool, including tools that operate on agent state.
pub const all = [_]tool.Tool{
    bash.spec,
    read.spec,
    read_image.spec,
    read_audio.spec,
    read_video.spec,
    write.spec,
    edit.spec,
    apply_patch.spec,
    ls.spec,
    rg.spec,
    grep.spec,
    fd.spec,
    find.spec,
    web_fetch.spec,
    web_search.spec,
    ccr.spec,
    json_patch.spec,
    @import("memory_search.zig").spec,
    @import("memory_save.zig").spec,
    @import("ask_user.zig").spec,
    @import("announce_task.zig").spec,
    @import("plan.zig").spec,
    @import("subagent.zig").spec,
    compress_context.spec,
    @import("report.zig").spec,
    @import("load_mcp_tools.zig").spec,
    @import("load_skill.zig").spec,
    @import("read_skill_resource.zig").spec,
};

/// Run one built-in tool. `ctx` carries what a tool needs besides its arguments:
/// where a long output may be cached, and the environment a program it starts is
/// handed. The arguments are the model's JSON, unread: the tool parses them.
pub fn execute(ctx: tool.Context, name: []const u8, arguments: []const u8) !ToolResult {
    return executeWithSpecs(&all, ctx, name, arguments);
}

fn executeWithSpecs(comptime specs: []const tool.Tool, ctx: tool.Context, name: []const u8, arguments: []const u8) !ToolResult {
    if (try ctx.hooks.beforeExecute(ctx, name, arguments)) |result| return result;
    return ctx.hooks.afterExecute(ctx, name, arguments, executeRaw(specs, ctx, name, arguments));
}

fn executeRaw(comptime specs: []const tool.Tool, ctx: tool.Context, name: []const u8, arguments: []const u8) !ToolResult {
    inline for (specs) |spec| {
        if (std.mem.eql(u8, name, spec.name)) return spec.execute(ctx, arguments);
    }
    // MCP names are discovered at runtime; all calls still share this entry.
    if (std.mem.startsWith(u8, name, @import("../mcp/mod.zig").tool_prefix)) {
        const agent = ctx.agent orelse return ctx.refuse("Error: this tool requires an agent context.");
        return agent.mcp_registry.call(ctx.allocator, name, arguments);
    }
    return error.UnknownTool;
}

/// Presentation metadata, without tool-name checks in the host UI.
pub fn presentation(name: []const u8) ?tool.Tool {
    inline for (all) |spec| {
        if (std.mem.eql(u8, name, spec.name)) return spec;
    }
    return null;
}

/// The spec of one built-in tool, by name, at comptime. The definition the
/// model is shown and the label the terminal displays are read from the same
/// spec a call is dispatched through, so neither can name a tool that does not
/// run.
pub fn specOf(comptime name: []const u8) tool.Tool {
    inline for (all) |spec| {
        if (comptime std.mem.eql(u8, spec.name, name)) return spec;
    }
    @compileError("no built-in tool named '" ++ name ++ "'");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "global and local hooks nest, short circuit and propagate errors without clipping" {
    const H = struct {
        events: std.ArrayList(u8) = .empty,
        mode: enum { normal, outer_short, inner_short, outer_before_error, before_error, run_error, after_error, oversized } = .normal,
        fn state(ctx: tool.Context, name: []const u8, args: []const u8) !*@This() {
            try std.testing.expectEqualStrings("test", name);
            try std.testing.expectEqualStrings("raw arguments", args);
            return @ptrCast(@alignCast(ctx.hook_data.?));
        }
        fn value(ctx: tool.Context) !ToolResult {
            return .{ .output = try ctx.allocator.dupe(u8, "result"), .is_error = false };
        }
        fn outerBefore(ctx: tool.Context, name: []const u8, args: []const u8) !?ToolResult {
            const self = try state(ctx, name, args);
            try self.events.append(ctx.allocator, 'A');
            if (self.mode == .outer_before_error) return error.BeforeFailed;
            if (self.mode == .outer_short) return try value(ctx);
            return null;
        }
        fn innerBefore(ctx: tool.Context, name: []const u8, args: []const u8) !?ToolResult {
            const self = try state(ctx, name, args);
            try self.events.append(ctx.allocator, 'B');
            if (self.mode == .before_error) return error.BeforeFailed;
            if (self.mode == .inner_short) return try value(ctx);
            return null;
        }
        fn run(ctx: tool.Context, args: []const u8) !ToolResult {
            const self = try state(ctx, "test", args);
            try self.events.append(ctx.allocator, 'R');
            if (self.mode == .run_error) return error.RunFailed;
            if (self.mode == .oversized) {
                const content = try ctx.allocator.alloc(u8, @import("ccr.zig").max_output_bytes + 100);
                @memset(content, 'x');
                return .{ .output = content, .is_error = false };
            }
            return value(ctx);
        }
        fn innerAfter(ctx: tool.Context, name: []const u8, args: []const u8, outcome: anyerror!ToolResult) !ToolResult {
            const self = try state(ctx, name, args);
            try self.events.append(ctx.allocator, 'b');
            return outcome;
        }
        fn outerAfter(ctx: tool.Context, name: []const u8, args: []const u8, outcome: anyerror!ToolResult) !ToolResult {
            const self = try state(ctx, name, args);
            try self.events.append(ctx.allocator, 'a');
            const result = outcome catch |err| {
                if (self.mode == .run_error) {
                    try std.testing.expectEqual(error.RunFailed, err);
                    return value(ctx);
                }
                return err;
            };
            if (self.mode == .after_error) {
                result.deinit(ctx.allocator);
                return error.AfterFailed;
            }
            if (self.mode == .oversized) {
                defer result.deinit(ctx.allocator);
                try std.testing.expect(result.output.len > @import("ccr.zig").max_output_bytes);
                try std.testing.expect(result.ccr_id == null and !result.is_error);
                // The dispatch must preserve this complete oversized result.
                return .{ .output = try ctx.allocator.dupe(u8, result.output), .is_error = false };
            }
            return result;
        }
    };
    const specs = [_]tool.Tool{.{ .name = "test", .description = "test", .parameters_json = "{}", .run = H.run, .hooks = .{ .before = H.innerBefore, .after = H.innerAfter } }};
    const Case = struct { mode: @FieldType(H, "mode"), events: []const u8, err: ?anyerror = null };
    for ([_]Case{
        .{ .mode = .normal, .events = "ABRba" },
        .{ .mode = .outer_short, .events = "A" },
        .{ .mode = .inner_short, .events = "ABa" },
        .{ .mode = .outer_before_error, .events = "A", .err = error.BeforeFailed },
        .{ .mode = .before_error, .events = "ABa", .err = error.BeforeFailed },
        .{ .mode = .run_error, .events = "ABRba" },
        .{ .mode = .after_error, .events = "ABRba", .err = error.AfterFailed },
        .{ .mode = .oversized, .events = "ABRba" },
    }) |case| {
        var state: H = .{ .mode = case.mode };
        defer state.events.deinit(std.testing.allocator);
        const ctx: tool.Context = .{ .io = std.testing.io, .allocator = std.testing.allocator, .hook_data = &state, .hooks = .{ .before = H.outerBefore, .after = H.outerAfter } };
        const outcome = executeWithSpecs(&specs, ctx, "test", "raw arguments");
        if (case.err) |err| {
            try std.testing.expectError(err, outcome);
        } else {
            const result = try outcome;
            defer result.deinit(ctx.allocator);
            if (case.mode == .oversized) {
                try std.testing.expect(result.ccr_id == null and !result.is_error);
                try std.testing.expect(result.output.len > @import("ccr.zig").max_output_bytes);
            } else try std.testing.expectEqualStrings("result", result.output);
        }
        try std.testing.expectEqualStrings(case.events, state.events.items);
    }
}

test "dynamic MCP prefix passes through global hooks without agent context" {
    const H = struct {
        calls: usize = 0,
        fn before(ctx: tool.Context, name: []const u8, args: []const u8) !?ToolResult {
            try std.testing.expectEqualStrings(@import("../mcp/mod.zig").tool_prefix ++ "dynamic", name);
            try std.testing.expectEqualStrings("{}", args);
            const self: *@This() = @ptrCast(@alignCast(ctx.hook_data.?));
            self.calls += 1;
            return null;
        }
        fn after(ctx: tool.Context, _: []const u8, _: []const u8, outcome: anyerror!ToolResult) !ToolResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.hook_data.?));
            self.calls += 1;
            const result = try outcome;
            errdefer result.deinit(ctx.allocator);
            try std.testing.expect(result.is_error);
            try std.testing.expectEqualStrings("Error: this tool requires an agent context.", result.output);
            return result;
        }
    };
    var state: H = .{};
    const result = try execute(.{ .io = std.testing.io, .allocator = std.testing.allocator, .hook_data = &state, .hooks = .{ .before = H.before, .after = H.after } }, @import("../mcp/mod.zig").tool_prefix ++ "dynamic", "{}");
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), state.calls);
}

/// Run one call the way the agent does, with this process's environment.
fn call(name: []const u8, arguments: []const u8) !ToolResult {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    return execute(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .env = &env,
    }, name, arguments);
}

test "presentation callbacks belong to tool specs and preserve fallback" {
    const ctx: tool.Context = .{ .io = std.testing.io, .allocator = std.testing.allocator };
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer out.deinit();
    const plan = presentation("plan").?;
    try std.testing.expect(try plan.summary.?(ctx, &out.writer, "{\"steps\":[{\"title\":\"a\\nb\\u001b[2J\"}]}"));
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), '\n') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.written(), 0x1b) == null);
    out.clearRetainingCapacity();
    try std.testing.expect(!try plan.summary.?(ctx, &out.writer, "not json"));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    const patch = presentation("apply_patch").?;
    try std.testing.expect(patch.summary_block);
    try std.testing.expect(!try patch.summary.?(ctx, &out.writer, "{}"));
    // An edit's arguments are two blocks of exact text, so its call is drawn as
    // the diff it makes rather than as one line of escaped JSON.
    const block_edit = presentation("edit").?;
    try std.testing.expect(block_edit.summary_block);
    try std.testing.expect(!try block_edit.summary.?(ctx, &out.writer, "{}"));
    try std.testing.expect(presentation("subagent").?.delegated);
    // Every built-in tool names the arguments of its own call, so a call on the
    // terminal is never a JSON dump. Only a tool this program does not describe
    // — an MCP server's — falls back to naming them generically.
    for (all) |spec| try std.testing.expect(spec.summary != null);
    try std.testing.expect(presentation("announce_task").?.summary != null);
    try std.testing.expect(presentation("ask_user").?.summary != null);
    try std.testing.expect(presentation("unknown") == null);
}

test "session and MCP tools require an agent context" {
    const a = std.testing.allocator;
    const names = [_][]const u8{
        "memory_search", "memory_save", "ask_user",       "announce_task",                                 "plan",
        "subagent",      "report",      "load_mcp_tools", @import("../mcp/mod.zig").tool_prefix ++ "test",
    };
    for (names) |name| {
        const result = try call(name, "{}");
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
        try std.testing.expectEqualStrings("Error: this tool requires an agent context.", result.output);
    }
}

test "read dispatch forwards the page the caller asked for" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = "first\nsecond\nthird" });
    const path = try tmp.dir.realPathFileAlloc(io, "lines.txt", a);
    defer a.free(path);
    const defaults = try std.json.Stringify.valueAlloc(a, .{ .path = path }, .{});
    defer a.free(defaults);
    const full = try call("read", defaults);
    defer full.deinit(a);
    try std.testing.expect(!full.is_error);
    try std.testing.expectEqualStrings("1:first\n2:second\n3:third\n", full.output);
    const args = try std.json.Stringify.valueAlloc(a, .{ .path = path, .offset = 2, .limit = 1 }, .{});
    defer a.free(args);
    const page = try call("read", args);
    defer page.deinit(a);
    try std.testing.expect(!page.is_error);
    try std.testing.expectEqualStrings("2:second\n[Output truncated; continue with offset=3 (1-based line number).]", page.output);
    const invalid = try std.json.Stringify.valueAlloc(a, .{ .path = path, .offset = 0 }, .{});
    defer a.free(invalid);
    const rejected = try call("read", invalid);
    defer rejected.deinit(a);
    try std.testing.expect(rejected.is_error);
    try std.testing.expect(std.mem.indexOf(u8, rejected.output, "offset") != null);
    // Both advertised backend names reach their own tool.
    for ([_][]const u8{ "rg", "grep" }) |name| {
        const invalid_search = try call(name, "{\"pattern\":\"x\",\"max_matches\":0}");
        defer invalid_search.deinit(a);
        try std.testing.expect(invalid_search.is_error);
        try std.testing.expect(std.mem.indexOf(u8, invalid_search.output, "max_matches") != null);
    }
}

test "ls and the searches refuse the offset paging they no longer take" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "ls", "rg", "grep", "fd", "find" }) |name| {
        const result = try call(name, "{\"pattern\":\"x\",\"offset\":2}");
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "has no 'offset'") != null);
    }
    // The same call without it is dispatched as usual.
    const listed = try call("ls", "{\"limit\":1}");
    defer listed.deinit(a);
    try std.testing.expect(!listed.is_error);
}

test "write creates overwrites and rejects mixed modes; legacy names are removed" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "new.txt" });
    defer a.free(path);
    for ([_][]const u8{ "created", "overwritten", "" }) |content| {
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = path, .content = content }, .{});
        defer a.free(args);
        const result = try call("write", args);
        defer result.deinit(a);
        try std.testing.expect(!result.is_error);
        const actual = try tmp.dir.readFileAlloc(io, "new.txt", a, .limited(1024));
        defer a.free(actual);
        try std.testing.expectEqualStrings(content, actual);
    }
    const mixed = try std.json.Stringify.valueAlloc(a, .{ .path = path, .output = "bad", .old_text = "old", .new_text = "new" }, .{});
    defer a.free(mixed);
    const rejected = try call("write", mixed);
    defer rejected.deinit(a);
    try std.testing.expect(rejected.is_error);
    const unchanged = try tmp.dir.readFileAlloc(io, "new.txt", a, .limited(1024));
    defer a.free(unchanged);
    try std.testing.expectEqualStrings("", unchanged);
    for ([_][]const u8{ "shell", "read_file", "write_file", "edit_file", "list_dir", "http", "http_request" }) |name| {
        try std.testing.expectError(error.UnknownTool, call(name, "{}"));
    }
}

test "write and edit reject missing or mixed arguments" {
    const a = std.testing.allocator;
    const cases = [_]struct { name: []const u8, args: []const u8 }{
        .{ .name = "write", .args = "{}" },
        .{ .name = "write", .args = "{\"path\":\"unused\"}" },
        .{ .name = "edit", .args = "{}" },
        .{ .name = "edit", .args = "{\"old_text\":\"old\",\"new_text\":\"new\"}" },
        .{ .name = "edit", .args = "{\"path\":\"unused\",\"new_text\":\"new\"}" },
        .{ .name = "edit", .args = "{\"path\":\"unused\",\"old_text\":\"old\"}" },
        .{ .name = "edit", .args = "{\"path\":\"unused\",\"old_text\":\"old\",\"new_text\":\"new\",\"content\":\"bad\"}" },
    };
    for (cases) |case| {
        const result = try call(case.name, case.args);
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
    }
}

test "an edit reaches every occurrence only when the call asks for it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "tick tock tick\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "note.txt", a);
    defer a.free(path);

    // The flag defaults to false, so a call that does not name it is still the
    // unique-match edit it always was.
    const once = try std.json.Stringify.valueAlloc(a, .{ .path = path, .old_text = "tick", .new_text = "TOCK" }, .{});
    defer a.free(once);
    const refused = try call("edit", once);
    defer refused.deinit(a);
    try std.testing.expect(refused.is_error);

    const every = try std.json.Stringify.valueAlloc(a, .{ .path = path, .old_text = "tick", .new_text = "TOCK", .replace_all = true }, .{});
    defer a.free(every);
    const edited = try call("edit", every);
    defer edited.deinit(a);
    try std.testing.expect(!edited.is_error);
    try std.testing.expect(std.mem.indexOf(u8, edited.output, "Replaced 2 occurrences") != null);
    const content = try tmp.dir.readFileAlloc(io, "note.txt", a, .limited(1024));
    defer a.free(content);
    try std.testing.expectEqualStrings("TOCK tock TOCK\n", content);
}

test "the web tools dispatch to their argument validation" {
    const a = std.testing.allocator;
    const fetch = try call("web_fetch", "{}");
    defer fetch.deinit(a);
    try std.testing.expect(fetch.is_error);
    try std.testing.expect(std.mem.startsWith(u8, fetch.output, "Error: web_fetch arguments are unusable"));

    const search = try call("web_search", "{}");
    defer search.deinit(a);
    try std.testing.expect(search.is_error);
    try std.testing.expect(std.mem.startsWith(u8, search.output, "Error: web_search arguments are unusable"));
}

test "read write and ls operate on an existing file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "before\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "note.txt", a);
    defer a.free(path);
    const args = try std.json.Stringify.valueAlloc(a, .{ .path = path, .old_text = "before", .new_text = "after" }, .{});
    defer a.free(args);
    const before = try call("read", args);
    defer before.deinit(a);
    try std.testing.expectEqualStrings("1:before\n", before.output);
    const legacy = try call("write", args);
    defer legacy.deinit(a);
    try std.testing.expect(legacy.is_error);
    const edited = try call("edit", args);
    defer edited.deinit(a);
    try std.testing.expect(!edited.is_error);
    const after = try call("read", args);
    defer after.deinit(a);
    try std.testing.expectEqualStrings("1:after\n", after.output);
    const dir_args = try std.json.Stringify.valueAlloc(a, .{ .path = std.fs.path.dirname(path).? }, .{});
    defer a.free(dir_args);
    const listed = try call("ls", dir_args);
    defer listed.deinit(a);
    try std.testing.expect(!listed.is_error);
    try std.testing.expect(std.mem.indexOf(u8, listed.output, "note.txt") != null);
}

test "ls defaults to the current directory" {
    const a = std.testing.allocator;
    const result = try call("ls", "{}");
    defer result.deinit(a);
    try std.testing.expect(!result.is_error);
    const explicit = try call("ls", "{\"path\":\".\"}");
    defer explicit.deinit(a);
    try std.testing.expect(!explicit.is_error);
    try std.testing.expectEqualStrings(explicit.output, result.output);
}

test "ls rejects invalid path arguments" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "{\"path\":null}", "{\"path\":42}", "{\"limit\":0}", "{\"limit\":1001}", "[]", "not json" }) |args| {
        const result = try call("ls", args);
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
        try std.testing.expect(std.mem.startsWith(u8, result.output, "Error: ls expects"));
    }
}

test "filesystem tools dispatch without legacy aliases" {
    const a = std.testing.allocator;
    // An invalid path exercises dispatch without changing the workspace.
    for ([_][]const u8{ "read", "ls" }) |name| {
        const result = try call(name, "{\"path\":\"/zagent-missing-test-directory/file\"}");
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
    }
    for ([_][]const u8{"edit"}) |name| {
        const result = try call(name, "{\"path\":\"/zagent-missing-test-directory/file\",\"old_text\":\"old\",\"new_text\":\"new\"}");
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "Error opening") != null);
    }
    for ([_][]const u8{ "rg", "fd", "grep", "find" }) |name| {
        const result = try call(name, "{}");
        defer result.deinit(a);
        try std.testing.expect(result.is_error);
    }
}

test "a shell call that asks for an impossible deadline is refused" {
    const a = std.testing.allocator;
    const result = try call("bash", "{\"command\":\"true\",\"timeout_seconds\":0}");
    defer result.deinit(a);
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.startsWith(u8, result.output, "Invalid timeout_seconds"));
}
