//! What the three media tools share: the call that reads one file and
//! attaches it to the turn.
//!
//! `read_image`, `read_audio` and `read_video` differ in one thing — the kind
//! of file each one reads — so the reading, the attaching and the refusals
//! live here and each tool's own file holds its name, its description and its
//! tests. This is the floor `search.zig` is for the search tools.
//!
//! A tool result is text, and only text: the bytes of a picture, a clip or a
//! sound cannot travel in it, and a base64 payload long enough to hold one
//! would cost the context the file is supposed to save. So none of these
//! tools answers with the file. It reads the file the call names, hands the
//! bytes to the agent, and the tool loop appends them as a user message of
//! their own once the batch of results is in the history. What the result
//! carries is the news that the file is there: its name, its format and its
//! size, and the placeholder the message that follows it is named by.
//!
//! The file is recognised the way a media file named in a prompt is
//! recognised — by its magic bytes rather than its extension, and refused
//! with the reason in the result when it is not one of the formats the
//! protocols send.
const std = @import("std");
const parse_common = @import("../model/parse_common.zig");
const media = @import("../model/media.zig");
const args_mod = @import("args.zig");
const summary = @import("summary.zig");
const tool = @import("tool.zig");

/// The name of the tool that reads this kind of file: the name each tool's
/// own spec declares, spelled here so a refusal can name the call it refused.
pub fn toolName(kind: parse_common.Kind) []const u8 {
    return switch (kind) {
        .image => "read_image",
        .audio => "read_audio",
        .video => "read_video",
    };
}

/// The kind as a user reads it in a sentence.
fn kindName(kind: parse_common.Kind) []const u8 {
    return switch (kind) {
        .image => "image",
        .audio => "audio",
        .video => "video",
    };
}

/// The kind as one result's first word: "Image read: …".
fn kindTitle(kind: parse_common.Kind) []const u8 {
    return switch (kind) {
        .image => "Image",
        .audio => "Audio",
        .video => "Video",
    };
}

/// What the file would be called in the words that follow it.
fn noun(kind: parse_common.Kind) []const u8 {
    return switch (kind) {
        .image => "picture",
        .audio => "audio",
        .video => "video",
    };
}

/// The formats of this kind the reader recognises, for the refusals that say
/// what is read. The same names `media.sniff` knows.
pub fn formats(kind: parse_common.Kind) []const u8 {
    return switch (kind) {
        .image => "PNG, JPEG, GIF and WebP",
        .audio => "WAV, MP3, FLAC, OGG and M4A",
        .video => "MP4, MOV, WebM/Matroska and AVI",
    };
}

/// The file is named by its file: the format and the size are in the result,
/// and the path is what tells two reads apart on the call's line.
pub fn writeSummary(ctx: tool.Context, w: *std.Io.Writer, arguments: []const u8) !bool {
    return summary.writeFields(w, ctx.allocator, arguments, &.{"path"});
}

/// Read one file of `kind` and hand it to the agent. The tool names its own
/// kind and nothing else: a call that names a file of another kind is refused
/// with both kinds named.
pub fn execute(ctx: tool.Context, arguments: []const u8, kind: parse_common.Kind) !tool.ToolResult {
    const name = toolName(kind);
    const path = args_mod.requiredString(ctx.allocator, arguments, "path") catch {
        return ctx.refuseFmt("Error: {s} needs a non-empty 'path' string naming the {s} file.", .{ name, kindName(kind) });
    };
    defer ctx.allocator.free(path);
    if (path.len == 0) {
        return ctx.refuseFmt("Error: {s} needs a non-empty 'path' string naming the {s} file.", .{ name, kindName(kind) });
    }
    // A kind the configuration turned off is refused before the file is read:
    // the tool would have nowhere to attach it, and reading a clip of three
    // hundred megabytes only to say so would be waste. Without an agent there
    // is nothing to read the switches off, and the call is refused below like
    // any other this tool cannot finish.
    if (ctx.agent) |agent| {
        if (!agent.config.media.enabled(kind)) {
            return ctx.refuseFmt(
                "Error: {s} is turned off: the {s} capability is disabled in the configuration.",
                .{ name, kindName(kind) },
            );
        }
    }
    // The bytes are read before the agent is asked for: a call that names a
    // file of the wrong kind is refused whether or not there is anywhere to
    // attach one.
    var tripped: usize = 0;
    const file = media.readMedia(ctx.io, ctx.allocator, path, &tripped) catch |err| return failure(ctx, kind, path, err, tripped);
    // Freed here unless the queue takes it over below: every way out of this
    // function but that hand-over comes through here, success or error alike.
    var handed_over = false;
    defer if (!handed_over) file.deinit(ctx.allocator);
    if (file.kind() != kind) {
        return ctx.refuseFmt(
            "Error: {s}: {s} reads {s} files, and this one is {s}",
            .{ path, name, kindName(kind), @tagName(file.kind()) },
        );
    }
    const agent = ctx.agent orelse return ctx.refuse("Error: this tool requires an agent context.");
    var text: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer text.deinit();
    try text.writer.print(
        "{s} read: {s} ({s}, {d} KiB). A tool result carries text only, so the {s} is not in this result: it follows in a user message of its own, named [{s}: {s}], which the next request carries. Analyse it there.",
        .{ kindTitle(kind), file.name, file.media_type, file.bytes / 1024, noun(kind), kindName(kind), file.name },
    );
    // The same warning a prompt's own attachment gets: past this the provider
    // decides, and a refusal said quietly is worse than a word.
    if (file.bytes > media.warn_media_bytes) {
        try text.writer.print(" It is over {d} MB, and the provider may refuse it.", .{media.warn_media_bytes / (1024 * 1024)});
    }
    const output = try text.toOwnedSlice();
    errdefer ctx.allocator.free(output);
    // Past this the agent owns the bytes the message will carry.
    try agent.queueImage(file);
    handed_over = true;
    return .{ .output = output, .is_error = false };
}

/// Why a file was not read, in the words the model can act on. The size
/// ceiling is the one in the code, quoted here where it refused a call rather
/// than in the description the model is offered: `tripped` is the number that
/// decided it.
fn failure(ctx: tool.Context, kind: parse_common.Kind, path: []const u8, err: anyerror, tripped: usize) !tool.ToolResult {
    return switch (err) {
        error.TooBig, error.StreamTooLong => ctx.refuseFmt(
            "Error: {s}: larger than the {d} MB limit; it was not read",
            .{ path, tripped / (1024 * 1024) },
        ),
        error.NotRecognised => ctx.refuseFmt(
            "Error: {s}: not a recognised {s} format; {s} are read",
            .{ path, kindName(kind), formats(kind) },
        ),
        // The words a prompt's own attachment writes for the same failure, so
        // a name refused either way is refused the same way.
        else => ctx.refuseFmt("Error: {s}: {s}", .{ path, media.reasonText(err) }),
    };
}
