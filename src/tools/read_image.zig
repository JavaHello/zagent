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
//! in the result when it is not one of the formats both protocols send.
const std = @import("std");
const media = @import("../model/media.zig");
const Agent = @import("../agent/mod.zig").Agent;
const args_mod = @import("args.zig");
const summary = @import("summary.zig");
const tool = @import("tool.zig");

pub const spec: tool.Tool = .{
    .name = "read_image",
    .description = "Read an image file and attach it to the conversation so you can look at it. A tool result carries text only, so the picture is not in this result: it follows in a user message of its own, named by a `[image: name]` placeholder, at the end of this batch of calls. The file is recognised by its magic bytes; PNG, JPEG, GIF and WebP are read. `read` would hand back the bytes as text — this is the tool that reads a picture.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the image file, relative to the working directory or absolute"}},"required":["path"]}
    ,
    .label = "reading image…",
    .summary = writeSummary,
    .run = run,
};

/// The picture is named by its file: the format and the size are in the
/// result, and the path is what tells two reads apart on the call's line.
fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    return summary.writeFields(w, ctx.allocator, arguments, &.{"path"});
}

fn run(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    return execute(ctx, arguments);
}

pub fn execute(ctx: tool.Context, arguments: []const u8) !tool.ToolResult {
    const path = args_mod.requiredString(ctx.allocator, arguments, "path") catch {
        return ctx.refuse("Error: read_image needs a non-empty 'path' string naming the image file.");
    };
    defer ctx.allocator.free(path);
    if (path.len == 0) {
        return ctx.refuse("Error: read_image needs a non-empty 'path' string naming the image file.");
    }
    // The bytes are read before the agent is asked for: a call that names a
    // file which is not an image is refused whether or not there is anywhere
    // to attach one.
    const image = media.readImage(ctx.io, ctx.allocator, path) catch |err| return failure(ctx, path, err);
    // Freed here unless the queue takes it over below: every way out of this
    // function but that hand-over comes through here, success or error alike.
    var handed_over = false;
    defer if (!handed_over) image.deinit(ctx.allocator);
    const agent = ctx.agent orelse return ctx.refuse("Error: this tool requires an agent context.");
    var text: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer text.deinit();
    try text.writer.print(
        "Image read: {s} ({s}, {d} KiB). A tool result carries text only, so the picture is not in this result: it follows in a user message of its own, named [image: {s}], which the next request carries. Analyse it there.",
        .{ image.name, image.media_type, image.bytes / 1024, image.name },
    );
    // The same warning a prompt's own attachment gets: past this the provider
    // decides, and a refusal said quietly is worse than a word.
    if (image.bytes > media.warn_image_bytes) {
        try text.writer.print(" It is over {d} MB, and the provider may refuse it.", .{media.warn_image_bytes / (1024 * 1024)});
    }
    const output = try text.toOwnedSlice();
    errdefer ctx.allocator.free(output);
    // Past this the agent owns the bytes the message will carry.
    try agent.queueImage(image);
    handed_over = true;
    return .{ .output = output, .is_error = false };
}

/// Why a file was not read, in the words the model can act on. The size
/// ceiling is the one in the code, quoted here where it refused a call rather
/// than in the description the model is offered.
fn failure(ctx: tool.Context, path: []const u8, err: anyerror) !tool.ToolResult {
    return switch (err) {
        error.TooBig, error.StreamTooLong => ctx.refuseFmt(
            "Error: {s}: larger than the {d} MB limit; it was not read",
            .{ path, media.max_image_bytes / (1024 * 1024) },
        ),
        error.NotAnImage => ctx.refuseFmt(
            "Error: {s}: not a recognised image format; PNG, JPEG, GIF and WebP are read",
            .{path},
        ),
        // The words a prompt's own attachment writes for the same failure, so
        // a name refused either way is refused the same way.
        else => ctx.refuseFmt("Error: {s}: {s}", .{ path, media.reasonText(err) }),
    };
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
