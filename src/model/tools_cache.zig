//! The tool set a request offers, built once and reused.
//!
//! Every round of a conversation sends the same tools, but building them is
//! not free: each built-in definition parses its JSON schema, each MCP entry
//! parses its own, and the names are checked for duplicates. A session pays
//! that on every request. The built functions are kept here instead and reused
//! while the selection that produced them is unchanged; the definitions the
//! cache holds are its own copies, so nothing it returns borrows from a caller
//! who may replace the slices between requests.
const std = @import("std");
const search_tools = @import("../tools/mod.zig");
const tool_schema = @import("../tools/schema.zig");
const openai = @import("openai.zig");

pub const ToolsCache = struct {
    /// Owns the built functions and the input copies they are built from.
    /// Grown in place across requests; reset only when the selection changes.
    arena: std.heap.ArenaAllocator,
    /// Set when the cache holds a build of one particular selection. The
    /// generation a caller bumps to say the world changed under the cache —
    /// a reloaded registry, a swapped tool list — without comparing contents.
    generation: u64 = 0,
    valid: bool = false,
    /// The selection the cache was built from, as its own copies.
    search: search_tools.SearchBackends = .{},
    builtin: ?[]const tool_schema.ToolDefinition = null,
    omit: []const []const u8 = &.{},
    extra: []const []const u8 = &.{},
    functions: []const tool_schema.Function = &.{},

    pub fn init(allocator: std.mem.Allocator) ToolsCache {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *ToolsCache) void {
        self.arena.deinit();
        self.valid = false;
    }

    /// The functions of this selection: the ones already built while the
    /// selection is unchanged, or a fresh build that replaces them.
    ///
    /// The result borrows from this cache and stays valid until the next call
    /// with a different selection — long enough to render one request.
    pub fn functionsFor(
        self: *ToolsCache,
        generation: u64,
        selection: ?openai.ToolSelection,
        search: search_tools.SearchBackends,
    ) ![]const tool_schema.Function {
        const selected = selection orelse return &.{};
        if (self.valid and self.generation == generation and self.matches(selected, search)) {
            return self.functions;
        }
        return self.rebuild(generation, selected, search);
    }

    /// Whether the cache was built from exactly this selection. Comparing the
    /// definitions themselves is what makes the cache safe to hold across
    /// calls whose slices changed identity or content: a caller may replace
    /// any of them between requests, and nothing says so but the content.
    fn matches(self: *const ToolsCache, selection: openai.ToolSelection, search: search_tools.SearchBackends) bool {
        if (!std.meta.eql(self.search, search)) return false;
        if (!sameNames(self.omit, selection.omit)) return false;
        if (!sameNames(self.extra, selection.extra)) return false;
        const stored = self.builtin orelse return selection.builtin == null;
        const asked = selection.builtin orelse return false;
        if (asked.len != stored.len) return false;
        for (asked, stored) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name)) return false;
            if (!std.mem.eql(u8, a.description, b.description)) return false;
            if (!std.mem.eql(u8, a.parameters_json, b.parameters_json)) return false;
        }
        return true;
    }

    /// Build the selection into an emptied arena, keeping the inputs it was
    /// built from beside the result so later calls can be compared to it.
    fn rebuild(
        self: *ToolsCache,
        generation: u64,
        selection: openai.ToolSelection,
        search: search_tools.SearchBackends,
    ) ![]const tool_schema.Function {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        errdefer self.valid = false;

        var stored_builtin: ?[]const tool_schema.ToolDefinition = null;
        if (selection.builtin) |defs| {
            const copies = try arena.alloc(tool_schema.ToolDefinition, defs.len);
            for (defs, copies) |from, *to| {
                to.* = .{
                    .name = try arena.dupe(u8, from.name),
                    .description = try arena.dupe(u8, from.description),
                    .parameters_json = try arena.dupe(u8, from.parameters_json),
                };
            }
            stored_builtin = copies;
        }
        const stored_omit = try copyNames(arena, selection.omit);
        const stored_extra = try copyNames(arena, selection.extra);

        self.generation = generation;
        self.search = search;
        self.builtin = stored_builtin;
        self.omit = stored_omit;
        self.extra = stored_extra;
        self.functions = try openai.buildFunctions(arena, .{
            .builtin = stored_builtin,
            .omit = stored_omit,
            .extra = stored_extra,
        }, search);
        self.valid = true;
        return self.functions;
    }
};

fn sameNames(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn copyNames(arena: std.mem.Allocator, names: []const []const u8) ![]const []const u8 {
    const copies = try arena.alloc([]const u8, names.len);
    for (names, copies) |from, *to| to.* = try arena.dupe(u8, from);
    return copies;
}
