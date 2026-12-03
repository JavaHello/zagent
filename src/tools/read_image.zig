//! The `read_image` tool: read one image file and attach it to the turn.
//!
//! A tool result is text, and only text: the bytes of a picture cannot travel
//! in it, and a base64 payload long enough to hold one would cost the context
//! the picture is supposed to save. So this tool does not answer with the
//! picture. It reads the file the call names, hands the bytes to the agent,
//! and the tool loop appends them as a user message of their own once the
//! batch of results is in the history. What the result carries is the news
//! that the picture is there: its name, its format and its size, and the
//! placeholder the message that follows it is named by.
//!
//! The file is recognised the way an image named in a prompt is recognised —
//! by its magic bytes rather than its extension, and refused with the reason
//! in the result when it is not one of the formats both protocols send. The
//! reading, the attaching and the refusals are shared with the two tools that
//! read audio and video; this file holds the name, the description and the
//! tests of the image one.
const std = @import("std");
const read_media = @import("read_media.zig");
const tool = @import("tool.zig");

pub const spec: tool.Tool = .{
    .name = "read_image",
    .description = "Read an image file and attach it to the conversation so you can look at it. A tool result carries text only, so the picture is not in this result: it follows in a user message of its own, named by a `[image: name]` placeholder, at the end of this batch of calls. The file is recognised by its magic bytes; PNG, JPEG, GIF and WebP are read. `read` would hand back the bytes as text — this is the tool that reads a picture.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the image file, relative to the working directory or absolute"}},"required":["path"]}
    ,
    .label = "reading image…",
    .summary = read_media.writeSummary,
    .run = run,
};

fn run(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return execute(ctx, arguments);
}

pub fn execute(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return read_media.execute(ctx, arguments, .image);
}

const testing = std.testing;

// A call whose arguments hold no path, and a call that names a file which is
// not an image, are refusals the model reads: no agent state is needed to
// answer either of them.
test "a call with no path, or a file that is not an image, is refused" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "plain text, not a picture" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const notes = try std.fs.path.join(allocator, &.{ directory, "notes.txt" });
    defer allocator.free(notes);

    const ctx: tool.Context = .{ .io = io, .allocator = allocator };

    var missing = try execute(ctx, "{}");
    defer missing.deinit(allocator);
    try testing.expect(missing.is_error);
    try testing.expectEqualStrings("Error: read_image needs a non-empty 'path' string naming the image file.", missing.output);

    const named = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{notes});
    defer allocator.free(named);
    var refused = try execute(ctx, named);
    defer refused.deinit(allocator);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.endsWith(u8, refused.output, "not a recognised image format; PNG, JPEG, GIF and WebP are read"));

    // A path that is there but is no file says so, rather than claiming a
    // format it never saw.
    const dir_args = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{directory});
    defer allocator.free(dir_args);
    var directory_refused = try execute(ctx, dir_args);
    defer directory_refused.deinit(allocator);
    try testing.expect(directory_refused.is_error);
    try testing.expect(std.mem.endsWith(u8, directory_refused.output, "not a file"));
}

// A call that names a real image is refused only for want of an agent to
// attach it to: the reading itself succeeded, and nothing was leaked.
test "a real image has nowhere to go without an agent" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\npayload" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const shot = try std.fs.path.join(allocator, &.{ directory, "shot.png" });
    defer allocator.free(shot);
    const arguments = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{shot});
    defer allocator.free(arguments);

    const ctx: tool.Context = .{ .io = io, .allocator = allocator };
    var refused = try execute(ctx, arguments);
    defer refused.deinit(allocator);
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings("Error: this tool requires an agent context.", refused.output);
}
