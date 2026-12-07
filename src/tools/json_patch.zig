//! The `json_patch` tool: apply an RFC 6902 JSON Patch to a JSON file in
//! place. It is the editing surface the context compressor uses, so a patch is
//! validated and written atomically rather than left to a text editor's guess.
//!
//! The whole document is held as a `std.json.Value` tree for the length of one
//! call; the arena owns every string the patch introduces and the tree that was
//! read, so a removed value's strings are not freed one by one.

const std = @import("std");
const tool = @import("tool.zig");
const summary = @import("summary.zig");
const atomic_file = @import("../util/atomic_file.zig");
const parse_common = @import("../model/parse_common.zig");

const Value = std.json.Value;
const Array = Value.Array;
const ObjectMap = Value.ObjectMap;

/// The document is held as a `Value` tree while the patch applies, which costs
/// several times the file's size in memory; a file beyond this is refused
/// before it is read rather than taking the process down with it.
const max_json_bytes: usize = 8 * 1024 * 1024;

pub const spec: tool.Tool = .{
    .name = "json_patch",
    .description = "Apply an RFC 6902 JSON Patch to a JSON file in place. Give the file 'path' and either an inline 'patch' array or a 'patch_file' holding that array. Each operation is an object with 'op' (add, remove, replace, move, copy or test), a JSON Pointer 'path' (RFC 6901), and 'value' or 'from' where the operation calls for it. The file is read, patched, and written back atomically; the patch is rejected whole if any operation fails.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path of the JSON file to edit in place."},"patch":{"type":"array","description":"RFC 6902 operations to apply, in order. Each element is an object: op plus path, and value (add/replace/test) or from (move/copy) where needed."},"patch_file":{"type":"string","description":"Path of a JSON file holding the RFC 6902 patch array, instead of an inline 'patch'."}},"required":["path"]}
    ,
    .summary = writeSummary,
    .run = run,
};

fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    return summary.writeFields(w, ctx.allocator, arguments, &.{"path"});
}

fn run(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed_args = std.json.parseFromSlice(std.json.Value, a, arguments, .{}) catch {
        return ctx.refuse("Error: json_patch takes a 'path' and an RFC 6902 'patch' array or a 'patch_file'.");
    };
    const args = parsed_args.value;
    if (args != .object) return ctx.refuse("Error: json_patch takes a 'path' and an RFC 6902 'patch' array or a 'patch_file'.");
    const path = argString(args.object.get("path")) orelse
        return ctx.refuse("Error: missing 'path' argument: the JSON file to edit.");
    if (path.len == 0) return ctx.refuse("Error: 'path' must name the JSON file to edit.");

    const content = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(max_json_bytes)) catch |err| switch (err) {
        error.FileNotFound => return ctx.refuseFmt("Error: no such file: {s}", .{path}),
        error.StreamTooLong => return ctx.refuseFmt("Error: '{s}' is larger than the {d} MB this tool reads", .{ path, max_json_bytes / (1024 * 1024) }),
        else => return ctx.refuseFmt("Error reading '{s}': {s}", .{ path, @errorName(err) }),
    };

    const parsed_doc = std.json.parseFromSlice(std.json.Value, a, content, .{}) catch |err| {
        return ctx.refuseFmt("Error parsing '{s}' as JSON: {s}", .{ path, @errorName(err) });
    };
    var root = parsed_doc.value;

    const patch_value: Value = if (args.object.get("patch")) |inline_patch|
        inline_patch
    else if (argString(args.object.get("patch_file"))) |patch_file| blk: {
        const patch_text = std.Io.Dir.cwd().readFileAlloc(ctx.io, patch_file, a, .limited(max_json_bytes)) catch |err| switch (err) {
            error.FileNotFound => return ctx.refuseFmt("Error: no such patch file: {s}", .{patch_file}),
            error.StreamTooLong => return ctx.refuseFmt("Error: patch file '{s}' is larger than the {d} MB this tool reads", .{ patch_file, max_json_bytes / (1024 * 1024) }),
            else => return ctx.refuseFmt("Error reading patch file '{s}': {s}", .{ patch_file, @errorName(err) }),
        };
        const parsed_patch = std.json.parseFromSlice(std.json.Value, a, patch_text, .{}) catch |err| {
            return ctx.refuseFmt("Error parsing patch file '{s}' as JSON: {s}", .{ patch_file, @errorName(err) });
        };
        break :blk parsed_patch.value;
    } else {
        return ctx.refuse("Error: json_patch needs either an inline 'patch' array or a 'patch_file'.");
    };

    if (patch_value != .array) {
        return ctx.refuse("Error: the RFC 6902 patch must be an array of operations.");
    }
    const patch = patch_value.array;

    for (patch.items) |operation| {
        applyOperation(a, &root, operation) catch |err| {
            return ctx.refuseFmt("Error: patch rejected ({s}); the file was left unchanged.", .{@errorName(err)});
        };
    }

    writeFileAtomic(ctx.io, a, path, root) catch |err| {
        return ctx.refuseFmt("Error writing '{s}': {s}", .{ path, @errorName(err) });
    };
    return .{
        .output = try ctx.allocator.dupe(u8, "Applied JSON patch."),
        .is_error = false,
    };
}

fn argString(value: ?Value) ?[]const u8 {
    const held = value orelse return null;
    return switch (held) {
        .string => |text| text,
        else => null,
    };
}

fn applyOperation(a: std.mem.Allocator, root: *Value, operation: Value) !void {
    if (operation != .object) return error.InvalidPatchOperation;
    const object = operation.object;
    const op = fieldString(object.get("op")) orelse return error.MissingPatchOp;
    const path = fieldString(object.get("path")) orelse return error.MissingPatchPath;
    const path_tokens = try pointerTokens(a, path);

    if (std.mem.eql(u8, op, "add")) {
        const value = object.get("value") orelse return error.MissingPatchValue;
        try addValue(a, root, path_tokens, value);
    } else if (std.mem.eql(u8, op, "remove")) {
        try removeValue(a, root, path_tokens);
    } else if (std.mem.eql(u8, op, "replace")) {
        const value = object.get("value") orelse return error.MissingPatchValue;
        try replaceValue(a, root, path_tokens, value);
    } else if (std.mem.eql(u8, op, "move")) {
        const from = fieldString(object.get("from")) orelse return error.MissingPatchFrom;
        try moveValue(a, root, try pointerTokens(a, from), path_tokens);
    } else if (std.mem.eql(u8, op, "copy")) {
        const from = fieldString(object.get("from")) orelse return error.MissingPatchFrom;
        try copyValue(a, root, try pointerTokens(a, from), path_tokens);
    } else if (std.mem.eql(u8, op, "test")) {
        const value = object.get("value") orelse return error.MissingPatchValue;
        try testValue(a, root, path_tokens, value);
    } else return error.InvalidPatchOp;
}

fn fieldString(value: ?Value) ?[]const u8 {
    const held = value orelse return null;
    return switch (held) {
        .string => |text| text,
        else => null,
    };
}

/// Split an RFC 6901 pointer into unescaped tokens owned by `a`. The empty
/// pointer names the whole document.
fn pointerTokens(a: std.mem.Allocator, pointer: []const u8) ![][]const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    if (pointer.len == 0) return tokens.toOwnedSlice(a);
    if (pointer[0] != '/') return error.InvalidJsonPointer;
    var it = std.mem.splitScalar(u8, pointer[1..], '/');
    while (it.next()) |raw| {
        try tokens.append(a, try unescapeToken(a, raw));
    }
    return tokens.toOwnedSlice(a);
}

fn unescapeToken(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '~') == null) return a.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '~') {
            if (i + 1 >= raw.len) return error.InvalidJsonPointer;
            switch (raw[i + 1]) {
                '0' => try out.append(a, '~'),
                '1' => try out.append(a, '/'),
                else => return error.InvalidJsonPointer,
            }
            i += 2;
        } else {
            try out.append(a, raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn resolve(root: *Value, tokens: []const []const u8) !*Value {
    var current = root;
    for (tokens) |token| {
        switch (current.*) {
            .object => |*object| {
                current = object.getPtr(token) orelse return error.JsonPathNotFound;
            },
            .array => |*array| {
                const index = try arrayIndex(token);
                if (index >= array.items.len) return error.JsonPathNotFound;
                current = &array.items[index];
            },
            else => return error.JsonPathNotFound,
        }
    }
    return current;
}

fn arrayIndex(token: []const u8) !usize {
    if (token.len == 0) return error.InvalidArrayIndex;
    if (token.len > 1 and token[0] == '0') return error.InvalidArrayIndex;
    return std.fmt.parseInt(usize, token, 10) catch error.InvalidArrayIndex;
}

fn addValue(a: std.mem.Allocator, root: *Value, tokens: []const []const u8, value: Value) !void {
    if (tokens.len == 0) {
        root.* = value;
        return;
    }
    const last = tokens[tokens.len - 1];
    const parent = try resolve(root, tokens[0 .. tokens.len - 1]);
    switch (parent.*) {
        .object => |*object| {
            try object.put(a, try a.dupe(u8, last), value);
        },
        .array => |*array| {
            if (std.mem.eql(u8, last, "-")) {
                try array.append(value);
            } else {
                const index = try arrayIndex(last);
                if (index > array.items.len) return error.InvalidArrayIndex;
                try array.insert(index, value);
            }
        },
        else => return error.JsonPathNotFound,
    }
}

fn removeValue(a: std.mem.Allocator, root: *Value, tokens: []const []const u8) !void {
    _ = a;
    if (tokens.len == 0) return error.InvalidJsonPointer;
    const last = tokens[tokens.len - 1];
    const parent = try resolve(root, tokens[0 .. tokens.len - 1]);
    switch (parent.*) {
        .object => |*object| {
            if (!object.orderedRemove(last)) return error.JsonPathNotFound;
        },
        .array => |*array| {
            const index = try arrayIndex(last);
            if (index >= array.items.len) return error.JsonPathNotFound;
            _ = array.orderedRemove(index);
        },
        else => return error.JsonPathNotFound,
    }
}

fn replaceValue(a: std.mem.Allocator, root: *Value, tokens: []const []const u8, value: Value) !void {
    _ = a;
    const target = try resolve(root, tokens);
    target.* = value;
}

fn copyValue(a: std.mem.Allocator, root: *Value, from_tokens: []const []const u8, path_tokens: []const []const u8) !void {
    const from = try resolve(root, from_tokens);
    const cloned = try parse_common.cloneValue(a, from.*);
    try addValue(a, root, path_tokens, cloned);
}

fn moveValue(a: std.mem.Allocator, root: *Value, from_tokens: []const []const u8, path_tokens: []const []const u8) !void {
    if (isProperPrefix(from_tokens, path_tokens)) return error.InvalidJsonPatchMove;
    const value = (try resolve(root, from_tokens)).*;
    try removeValue(a, root, from_tokens);
    try addValue(a, root, path_tokens, value);
}

fn isProperPrefix(prefix: []const []const u8, path: []const []const u8) bool {
    if (prefix.len >= path.len) return false;
    for (prefix, 0..) |token, i| {
        if (!std.mem.eql(u8, token, path[i])) return false;
    }
    return true;
}

fn testValue(a: std.mem.Allocator, root: *Value, tokens: []const []const u8, expected: Value) !void {
    _ = a;
    const actual = try resolve(root, tokens);
    if (!jsonEqual(actual.*, expected)) return error.JsonPatchTestFailed;
}

fn jsonEqual(a: Value, b: Value) bool {
    switch (a) {
        .null => return b == .null,
        .bool => |value| return b == .bool and b.bool == value,
        .integer => |value| switch (b) {
            .integer => |other| return value == other,
            .float => |other| return @as(f64, @floatFromInt(value)) == other,
            else => return false,
        },
        .float => |value| switch (b) {
            .integer => |other| return value == @as(f64, @floatFromInt(other)),
            .float => |other| return value == other,
            else => return false,
        },
        .number_string => |value| return b == .number_string and std.mem.eql(u8, value, b.number_string),
        .string => |value| return b == .string and std.mem.eql(u8, value, b.string),
        .array => |items| {
            if (b != .array) return false;
            if (items.items.len != b.array.items.len) return false;
            for (items.items, b.array.items) |left, right| {
                if (!jsonEqual(left, right)) return false;
            }
            return true;
        },
        .object => |fields| {
            if (b != .object) return false;
            if (fields.count() != b.object.count()) return false;
            var it = fields.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse return false;
                if (!jsonEqual(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
    }
}

fn writeFileAtomic(io: std.Io, a: std.mem.Allocator, path: []const u8, value: Value) !void {
    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(io, path, .{});
    // A temporary name of this save's own: two patches that overlap must not
    // share the file they write before the rename.
    const temporary = try atomic_file.temporaryPath(a, io, path);
    defer a.free(temporary);
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = stat.permissions });
    defer file.close(io);
    errdefer cwd.deleteFile(io, temporary) catch {};
    var buf: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    try std.json.Stringify.value(value, .{}, &file_writer.interface);
    try file_writer.interface.flush();
    try file.sync(io);
    try cwd.rename(temporary, cwd, path, io);
}

test "add, replace, remove, move, copy and test shape a document" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.json", .data = "{\"a\":{\"b\":[1,2,3]},\"x\":true}" });
    const path = try tmp.dir.realPathFileAlloc(io, "doc.json", a);
    defer a.free(path);

    const ctx: tool.Context = .{ .io = io, .allocator = a, .cache_dir = null };
    const arguments = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"patch\":[{{\"op\":\"replace\",\"path\":\"/a/b/1\",\"value\":20}},{{\"op\":\"add\",\"path\":\"/a/c\",\"value\":\"hi\"}},{{\"op\":\"remove\",\"path\":\"/x\"}},{{\"op\":\"move\",\"from\":\"/a/b/0\",\"path\":\"/a/b/2\"}},{{\"op\":\"copy\",\"from\":\"/a\",\"path\":\"/copy\"}}]}}", .{path});
    defer a.free(arguments);
    var result = try run(ctx, arguments);
    defer result.deinit(a);
    try std.testing.expect(!result.is_error);

    const content = try tmp.dir.readFileAlloc(io, "doc.json", a, .unlimited);
    defer a.free(content);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 20), parsed.value.object.get("a").?.object.get("b").?.array.items[0].integer);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("a").?.object.get("b").?.array.items[2].integer);
    try std.testing.expectEqualStrings("hi", parsed.value.object.get("a").?.object.get("c").?.string);
    try std.testing.expect(parsed.value.object.get("x") == null);
    try std.testing.expect(parsed.value.object.get("copy") != null);
}

test "a failing operation rejects the whole patch and leaves the file unchanged" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.json", .data = "{\"keep\":1}" });
    const path = try tmp.dir.realPathFileAlloc(io, "doc.json", a);
    defer a.free(path);

    const ctx: tool.Context = .{ .io = io, .allocator = a, .cache_dir = null };
    const arguments = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"patch\":[{{\"op\":\"replace\",\"path\":\"/keep\",\"value\":2}},{{\"op\":\"remove\",\"path\":\"/missing\"}}]}}", .{path});
    defer a.free(arguments);
    var result = try run(ctx, arguments);
    defer result.deinit(a);
    try std.testing.expect(result.is_error);

    const content = try tmp.dir.readFileAlloc(io, "doc.json", a, .unlimited);
    defer a.free(content);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("keep").?.integer);
}

test "json pointer escapes and root operations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.json", .data = "{\"a/b\":1,\"c~d\":{}}" });
    const path = try tmp.dir.realPathFileAlloc(io, "doc.json", a);
    defer a.free(path);

    const ctx: tool.Context = .{ .io = io, .allocator = a, .cache_dir = null };
    const arguments = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"patch\":[{{\"op\":\"replace\",\"path\":\"/a~1b\",\"value\":3}},{{\"op\":\"add\",\"path\":\"/c~0d/x\",\"value\":4}}]}}", .{path});
    defer a.free(arguments);
    var result = try run(ctx, arguments);
    defer result.deinit(a);
    try std.testing.expect(!result.is_error);

    const content = try tmp.dir.readFileAlloc(io, "doc.json", a, .unlimited);
    defer a.free(content);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("a/b").?.integer);
    try std.testing.expectEqual(@as(i64, 4), parsed.value.object.get("c~d").?.object.get("x").?.integer);
}

test "a document or patch file past the size limit is refused, not read" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const oversized = try a.alloc(u8, max_json_bytes + 1);
    defer a.free(oversized);
    @memset(oversized, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.json", .data = oversized });
    const path = try tmp.dir.realPathFileAlloc(io, "doc.json", a);
    defer a.free(path);

    const ctx: tool.Context = .{ .io = io, .allocator = a, .cache_dir = null };
    const for_doc = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"patch\":[]}}", .{path});
    defer a.free(for_doc);
    var result = try run(ctx, for_doc);
    defer result.deinit(a);
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "larger than") != null);

    // The same refusal for the file the patch itself comes from.
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "patch.json", .data = oversized });
    const patch_path = try tmp.dir.realPathFileAlloc(io, "patch.json", a);
    defer a.free(patch_path);
    const for_patch = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"patch_file\":\"{s}\"}}", .{ path, patch_path });
    defer a.free(for_patch);
    var patch_result = try run(ctx, for_patch);
    defer patch_result.deinit(a);
    try std.testing.expect(patch_result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, patch_result.output, "larger than") != null);
}
