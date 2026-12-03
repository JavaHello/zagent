//! The `read_audio` tool: read one audio file and attach it to the turn.
//!
//! The image tool's twin for sound: a tool result carries text only, so the
//! bytes are handed to the agent instead and arrive as a user message of
//! their own once the batch of results is in the history, named by a
//! `[audio: name]` placeholder. The file is recognised by its magic bytes
//! rather than by its extension, and refused with the reason in the result
//! when it is not one of the audio formats the full-modality backends take.
//! The reading, the attaching and the refusals are shared with `read_image`
//! and `read_video`; this file holds the name, the description and the tests
//! of the audio one.
const std = @import("std");
const read_media = @import("read_media.zig");
const tool = @import("tool.zig");

pub const spec: tool.Tool = .{
    .name = "read_audio",
    .description = "Read an audio file and attach it to the conversation so you can listen to it. A tool result carries text only, so the audio is not in this result: it follows in a user message of its own, named by a `[audio: name]` placeholder, at the end of this batch of calls. The file is recognised by its magic bytes; WAV, MP3, FLAC, OGG and M4A are read. `read` would hand back the bytes as text — this is the tool that reads a sound.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the audio file, relative to the working directory or absolute"}},"required":["path"]}
    ,
    .label = "reading audio…",
    .summary = read_media.writeSummary,
    .run = run,
};

fn run(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return execute(ctx, arguments);
}

pub fn execute(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return read_media.execute(ctx, arguments, .audio);
}

const testing = std.testing;

// No path, a file that is not audio, and a file of another kind this tool
// names over are all refusals the model reads without any agent state.
test "a call with no path, or a file that is not audio, is refused" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "plain text, not a sound" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\n" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const notes = try std.fs.path.join(allocator, &.{ directory, "notes.txt" });
    defer allocator.free(notes);
    const shot = try std.fs.path.join(allocator, &.{ directory, "shot.png" });
    defer allocator.free(shot);

    const ctx: tool.Context = .{ .io = io, .allocator = allocator };

    var missing = try execute(ctx, "{}");
    defer missing.deinit(allocator);
    try testing.expect(missing.is_error);
    try testing.expectEqualStrings("Error: read_audio needs a non-empty 'path' string naming the audio file.", missing.output);

    const named = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{notes});
    defer allocator.free(named);
    var refused = try execute(ctx, named);
    defer refused.deinit(allocator);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.endsWith(u8, refused.output, "not a recognised audio format; WAV, MP3, FLAC, OGG and M4A are read"));

    // A picture named to this tool is refused with both kinds named, and the
    // bytes are not attached behind the model's back.
    const wrong = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{shot});
    defer allocator.free(wrong);
    var wrong_kind = try execute(ctx, wrong);
    defer wrong_kind.deinit(allocator);
    const wrong_expected = try std.fmt.allocPrint(allocator, "Error: {s}: read_audio reads audio files, and this one is image", .{shot});
    defer allocator.free(wrong_expected);
    try testing.expect(wrong_kind.is_error);
    try testing.expectEqualStrings(wrong_expected, wrong_kind.output);
}

// A call that names real audio is refused only for want of an agent to attach
// it to: the reading itself succeeded, and nothing was leaked.
test "real audio has nowhere to go without an agent" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp3", .data = "ID3\x04\x00tags" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const clip = try std.fs.path.join(allocator, &.{ directory, "clip.mp3" });
    defer allocator.free(clip);
    const arguments = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{clip});
    defer allocator.free(arguments);

    const ctx: tool.Context = .{ .io = io, .allocator = allocator };
    var refused = try execute(ctx, arguments);
    defer refused.deinit(allocator);
    try testing.expect(refused.is_error);
    try testing.expectEqualStrings("Error: this tool requires an agent context.", refused.output);
}
