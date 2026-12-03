//! The `read_video` tool: read one video file and attach it to the turn.
//!
//! The image tool's twin for a clip: a tool result carries text only, so the
//! bytes are handed to the agent instead and arrive as a user message of
//! their own once the batch of results is in the history, named by a
//! `[video: name]` placeholder. The file is recognised by its magic bytes
//! rather than by its extension, and refused with the reason in the result
//! when it is not one of the video formats the full-modality backends take.
//! The reading, the attaching and the refusals are shared with `read_image`
//! and `read_audio`; this file holds the name, the description and the tests
//! of the video one.
const std = @import("std");
const read_media = @import("read_media.zig");
const tool = @import("tool.zig");

pub const spec: tool.Tool = .{
    .name = "read_video",
    .description = "Read a video file and attach it to the conversation so you can watch it. A tool result carries text only, so the video is not in this result: it follows in a user message of its own, named by a `[video: name]` placeholder, at the end of this batch of calls. The file is recognised by its magic bytes; MP4, MOV, WebM/Matroska and AVI are read. `read` would hand back the bytes as text — this is the tool that reads a clip.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the video file, relative to the working directory or absolute"}},"required":["path"]}
    ,
    .label = "reading video…",
    .summary = read_media.writeSummary,
    .run = run,
};

fn run(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return execute(ctx, arguments);
}

pub fn execute(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return read_media.execute(ctx, arguments, .video);
}

const testing = std.testing;

// No path, a file that is not video, and a file of another kind this tool
// names over are all refusals the model reads without any agent state.
test "a call with no path, or a file that is not video, is refused" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "plain text, not a clip" });
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp3", .data = "ID3\x04\x00tags" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const notes = try std.fs.path.join(allocator, &.{ directory, "notes.txt" });
    defer allocator.free(notes);
    const clip = try std.fs.path.join(allocator, &.{ directory, "clip.mp3" });
    defer allocator.free(clip);

    const ctx: tool.Context = .{ .io = io, .allocator = allocator };

    var missing = try execute(ctx, "{}");
    defer missing.deinit(allocator);
    try testing.expect(missing.is_error);
    try testing.expectEqualStrings("Error: read_video needs a non-empty 'path' string naming the video file.", missing.output);

    const named = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{notes});
    defer allocator.free(named);
    var refused = try execute(ctx, named);
    defer refused.deinit(allocator);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.endsWith(u8, refused.output, "not a recognised video format; MP4, MOV, WebM/Matroska and AVI are read"));

    // A sound named to this tool is refused with both kinds named, and the
    // bytes are not attached behind the model's back.
    const wrong = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{clip});
    defer allocator.free(wrong);
    var wrong_kind = try execute(ctx, wrong);
    defer wrong_kind.deinit(allocator);
    const wrong_expected = try std.fmt.allocPrint(allocator, "Error: {s}: read_video reads video files, and this one is audio", .{clip});
    defer allocator.free(wrong_expected);
    try testing.expect(wrong_kind.is_error);
    try testing.expectEqualStrings(wrong_expected, wrong_kind.output);
}

// A call that names a real clip is refused only for want of an agent to
// attach it to: the reading itself succeeded, and nothing was leaked.
test "a real clip has nowhere to go without an agent" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "reel.mp4", .data = "\x00\x00\x00\x18ftypisom\x00" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const reel = try std.fs.path.join(allocator, &.{ directory, "reel.mp4" });
    defer allocator.free(reel);
    const arguments = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{reel});
    defer allocator.free(arguments);

    const ctx: tool.Context = .{ .io = io, .allocator = allocator };
    var refused = try execute(ctx, arguments);
    defer refused.deinit(allocator);
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings("Error: this tool requires an agent context.", refused.output);
}
