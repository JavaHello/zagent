//! Media attachments: recognising an image, audio or video file a line of
//! input names, and reading it into the form the protocols send.
//!
//! A line the user typed may name media files. `@path` names one to attach,
//! and a bare token that ends in a media extension is read when a file of
//! that name answers for it — prose that merely mentions `shot.png` is prose.
//! What is attached is recognised by its magic bytes rather than by the
//! extension that pointed at it: a `.png` that is not a PNG is refused, with
//! the reason written back into the text where the user and the model both
//! read it. Nothing is dropped silently.
const std = @import("std");
const parse_common = @import("parse_common.zig");

/// The largest file of each kind accepted, in bytes. A larger one is refused
/// with its size named rather than read and carried. Video carries the
/// largest ceiling because a clip is the largest thing a prompt names;
/// audio sits between it and an image.
pub const max_image_bytes: usize = 50 * 1024 * 1024;
pub const max_audio_bytes: usize = 100 * 1024 * 1024;
pub const max_video_bytes: usize = 300 * 1024 * 1024;

/// The largest any file may be before its kind is known: the bound the read
/// itself is given, above which nothing is carried whatever it turns out to
/// be.
pub const max_media_bytes: usize = max_video_bytes;

/// The ceiling one kind of media falls under, for the size check and for the
/// refusal that quotes it.
pub fn maxBytes(kind: parse_common.Kind) usize {
    return switch (kind) {
        .image => max_image_bytes,
        .audio => max_audio_bytes,
        .video => max_video_bytes,
    };
}

/// Past this many bytes the provider may refuse a file, though this reader
/// still carries it. Named here with the ceilings above so every warning
/// quotes one number: a prompt's attachment and a `read_image` call alike.
pub const warn_media_bytes: usize = 5 * 1024 * 1024;

/// How many attachments one message may carry. The naming beyond this stays
/// text and says so.
pub const max_media_per_message: usize = 16;

/// A file the line named to attach that is not attached, and why. The reason
/// is the one the text carries as well, so the terminal shows the user what
/// the model was told.
pub const Refusal = struct {
    /// The file name the line named.
    name: []u8,
    /// Why it is not attached.
    reason: []u8,
};

/// What `extract` finds in one line of input.
pub const Attachment = struct {
    /// The input with every attached token replaced by its placeholder.
    text: []u8,
    /// The media the named files held, in the order they were named. The
    /// name says images because that is what it began with; audio and video
    /// files ride here too, and `Message.images` is the field they land in.
    images: []parse_common.Media,
    /// The explicit `@` names that attached nothing, for the terminal.
    refusals: []Refusal,

    pub fn deinit(self: Attachment, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        for (self.images) |image| image.deinit(allocator);
        allocator.free(self.images);
        for (self.refusals) |refusal| {
            allocator.free(refusal.name);
            allocator.free(refusal.reason);
        }
        allocator.free(self.refusals);
    }
};

/// Find the media files a line of input names. The returned text is the input
/// with each attached token replaced by its `[image: name]`, `[audio: name]`
/// or `[video: name]` placeholder and each refused one by a note saying why;
/// the files are read and encoded, ready for a message. All of it belongs to
/// `allocator`. A file of a kind `caps` does not enable is refused like any
/// other file that cannot be attached, with the reason in the text.
pub fn extract(io: std.Io, allocator: std.mem.Allocator, input: []const u8, caps: parse_common.Caps) !Attachment {
    return extractLimited(io, allocator, input, null, caps);
}

/// `extract` with the size ceiling given: one number every kind falls under
/// instead of the per-kind table, so the refusal of a file over it is cheap
/// to test.
fn extractLimited(io: std.Io, allocator: std.mem.Allocator, input: []const u8, limit: ?usize, caps: parse_common.Caps) !Attachment {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    var images: std.ArrayList(parse_common.Media) = .empty;
    errdefer {
        for (images.items) |image| image.deinit(allocator);
        images.deinit(allocator);
    }
    var refusals: std.ArrayList(Refusal) = .empty;
    errdefer {
        for (refusals.items) |refusal| {
            allocator.free(refusal.name);
            allocator.free(refusal.reason);
        }
        refusals.deinit(allocator);
    }

    var i: usize = 0;
    while (i < input.len) {
        const start = i;
        i = tokenEnd(input, i);
        if (i > start) try writeToken(io, allocator, &text, &images, &refusals, input[start..i], limit, caps);
        const blanks = i;
        while (i < input.len and std.ascii.isWhitespace(input[i])) : (i += 1) {}
        try text.writer.writeAll(input[blanks..i]);
    }

    const owned_refusals = try refusals.toOwnedSlice(allocator);
    errdefer {
        for (owned_refusals) |refusal| {
            allocator.free(refusal.name);
            allocator.free(refusal.reason);
        }
        allocator.free(owned_refusals);
    }
    const owned_images = try images.toOwnedSlice(allocator);
    errdefer {
        for (owned_images) |image| image.deinit(allocator);
        allocator.free(owned_images);
    }
    const owned_text = try text.toOwnedSlice();
    return .{ .text = owned_text, .images = owned_images, .refusals = owned_refusals };
}

/// Where the token that starts at `start` ends: at the whitespace that follows
/// it, or past the quote that closes it — a path with spaces in it is named the
/// way a shell names one, `@"my shot.png"`, and its spaces are part of the
/// name rather than the end of it.
fn tokenEnd(input: []const u8, start: usize) usize {
    var quote_at = start;
    if (input[quote_at] == '@') quote_at += 1;
    if (quote_at < input.len and (input[quote_at] == '"' or input[quote_at] == '\'')) {
        const quote = input[quote_at];
        if (std.mem.indexOfScalarPos(u8, input, quote_at + 1, quote)) |close| {
            // A quote ends a token only where a token would end: one inside a
            // word is prose, and the word goes on to its whitespace.
            if (close + 1 == input.len or std.ascii.isWhitespace(input[close + 1])) return close + 1;
        }
    }
    var i = start;
    while (i < input.len and !std.ascii.isWhitespace(input[i])) : (i += 1) {}
    return i;
}

/// The path a name stands for, with the quotes a shell would strip taken off.
/// An opening quote with no closing one is stripped too: the name the user
/// meant is the one after it, and a path that starts with a quote is not a
/// name anyone types to attach a picture.
fn unquoted(named: []const u8) []const u8 {
    if (named.len < 2) return named;
    if (named[0] != '"' and named[0] != '\'') return named;
    if (named[named.len - 1] == named[0]) return named[1 .. named.len - 1];
    return named[1..];
}

/// One token, written out as the placeholder of the file it names or as
/// itself. `@` marks a file the user means to attach, and its absence is
/// written back as a note; a bare name is only a candidate, and one whose
/// file is simply not there stays the prose it is.
fn writeToken(
    io: std.Io,
    allocator: std.mem.Allocator,
    text: *std.Io.Writer.Allocating,
    images: *std.ArrayList(parse_common.Media),
    refusals: *std.ArrayList(Refusal),
    token: []const u8,
    limit: ?usize,
    caps: parse_common.Caps,
) !void {
    const explicit = token.len > 1 and token[0] == '@';
    const path = unquoted(if (explicit) token[1..] else token);
    if (!explicit and !endsWithMediaExtension(path)) {
        try text.writer.writeAll(token);
        return;
    }
    if (images.items.len >= max_media_per_message) {
        if (explicit) {
            try refuse(allocator, text, refusals, std.fs.path.basename(path), "the message already carries {d} attachments", .{max_media_per_message});
        } else {
            try text.writer.writeAll(token);
        }
        return;
    }
    var tripped: usize = 0;
    const attached = readMediaLimited(io, allocator, path, limit, &tripped) catch |err| {
        if (!explicit and (err == error.FileNotFound or err == error.NotDir)) {
            try text.writer.writeAll(token);
            return;
        }
        const name = std.fs.path.basename(path);
        switch (err) {
            error.TooBig, error.StreamTooLong => try refuse(allocator, text, refusals, name, "larger than the {d} byte limit", .{tripped}),
            error.NotRecognised => try refuse(allocator, text, refusals, name, "not a recognised image, audio or video format", .{}),
            else => try refuse(allocator, text, refusals, name, "{s}", .{reasonText(err)}),
        }
        return;
    };
    // The kind is known now that the magic bytes spoke, and a kind the
    // configuration turned off is refused here rather than carried — the
    // words a disabled tool refuses a call with, so a name of that kind meets
    // one answer either way.
    if (!caps.enabled(attached.kind())) {
        defer attached.deinit(allocator);
        try refuse(allocator, text, refusals, attached.name, "{s} attachments are turned off in the configuration", .{@tagName(attached.kind())});
        return;
    }
    // Freed on any failure below this point; once the entry joins the list,
    // the list owns it and frees it with the rest of the attachment.
    errdefer attached.deinit(allocator);
    try text.writer.print("[{s}: {s}]", .{ @tagName(attached.kind()), attached.name });
    try images.append(allocator, attached);
}

/// The words a failure is named by, for the ones a user meets: an error name
/// is what the program calls it, not what the file did.
/// Why a file was not read, in the words the text and the tool's refusal both
/// write. Shared so a prompt's attachment and a `read_image` call name the
/// same failure the same way.
pub fn reasonText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file",
        error.NotDir => "a directory on the way is not one",
        error.AccessDenied => "permission denied",
        error.NameTooLong => "the path is too long",
        error.NotAFile => "not a file",
        else => @errorName(err),
    };
}

/// Leave the note a refusal writes into the text, and keep the same words for
/// the terminal: a name the user typed to attach is not one to answer with
/// silence.
fn refuse(
    allocator: std.mem.Allocator,
    text: *std.Io.Writer.Allocating,
    refusals: *std.ArrayList(Refusal),
    name: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    var reason: std.Io.Writer.Allocating = .init(allocator);
    defer reason.deinit();
    try reason.writer.print(fmt, args);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_reason = try allocator.dupe(u8, reason.written());
    errdefer allocator.free(owned_reason);
    try refusals.append(allocator, .{ .name = owned_name, .reason = owned_reason });
    try text.writer.print("[media {s} not attached: {s}]", .{ name, reason.written() });
}

/// Read one media file into the shape a message carries: the bytes as base64,
/// the media type its magic bytes name, and the file's own name. This is the
/// same reading a file named in a prompt goes through, asked by a tool that
/// reads one on its own; the entry it returns is the caller's to free. A file
/// over its ceiling sets `tripped` to the number the refusal quotes.
pub fn readMedia(io: std.Io, allocator: std.mem.Allocator, path: []const u8, tripped: *usize) !parse_common.Media {
    return readMediaLimited(io, allocator, path, null, tripped);
}

/// `readMedia` with the size ceiling given: one number every kind falls
/// under instead of the per-kind table, so the refusal of a file over it is
/// cheap to test.
fn readMediaLimited(io: std.Io, allocator: std.mem.Allocator, path: []const u8, limit: ?usize, tripped: *usize) !parse_common.Media {
    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(io, path, .{});
    // A directory, a socket or a device is not media: the read that would
    // follow is a failure dressed as one, and saying so here is cheaper.
    if (stat.kind != .file) return error.NotAFile;
    // Before the magic bytes speak the largest ceiling is all that is known,
    // so that is what the read is bounded by.
    const bound = limit orelse max_media_bytes;
    if (stat.size > bound) {
        tripped.* = bound;
        return error.TooBig;
    }
    const bytes = cwd.readFileAlloc(io, path, allocator, .limited(bound)) catch |err| {
        if (err == error.StreamTooLong) tripped.* = bound;
        return err;
    };
    defer allocator.free(bytes);
    const media_type = sniff(bytes) orelse return error.NotRecognised;
    // Once the kind is known it is the kind's ceiling that decides, unless
    // the caller named one number for every kind.
    const ceiling = limit orelse maxBytes(parse_common.kindOf(media_type));
    if (bytes.len > ceiling) {
        tripped.* = ceiling;
        return error.TooBig;
    }
    const encoder = std.base64.standard.Encoder;
    const data = try allocator.alloc(u8, encoder.calcSize(bytes.len));
    errdefer allocator.free(data);
    _ = encoder.encode(data, bytes);
    const name = try allocator.dupe(u8, std.fs.path.basename(path));
    errdefer allocator.free(name);
    const owned_type = try allocator.dupe(u8, media_type);
    errdefer allocator.free(owned_type);
    return .{
        .media_type = owned_type,
        .data = data,
        .name = name,
        .bytes = bytes.len,
    };
}

/// The media type the magic bytes name, or null when the file is not one of
/// the formats this recognises: PNG, JPEG, GIF and WebP for images, WAV, MP3,
/// FLAC, OGG and M4A for audio, MP4, MOV, WebM/Matroska and AVI for video.
/// The strings are static: `load` copies what it keeps, and every `Media`
/// owns its strings alike.
pub fn sniff(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xFF\xD8\xFF")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return "image/gif";
    if (std.mem.startsWith(u8, bytes, "RIFF") and bytes.len >= 12) {
        if (std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
        if (std.mem.eql(u8, bytes[8..12], "WAVE")) return "audio/wav";
        if (std.mem.eql(u8, bytes[8..12], "AVI ")) return "video/x-msvideo";
    }
    if (std.mem.startsWith(u8, bytes, "ID3")) return "audio/mpeg";
    // An MP3 without an ID3 tag begins at a frame header: eleven set bits.
    if (bytes.len >= 2 and bytes[0] == 0xFF and (bytes[1] & 0xE0) == 0xE0) return "audio/mpeg";
    if (std.mem.startsWith(u8, bytes, "fLaC")) return "audio/flac";
    if (std.mem.startsWith(u8, bytes, "OggS")) return "audio/ogg";
    // MP4, MOV and M4A all begin with a `ftyp` box: the brand inside tells
    // the family apart.
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[4..8], "ftyp")) {
        const brand = bytes[8..12];
        if (std.mem.eql(u8, brand, "M4A ") or std.mem.eql(u8, brand, "M4B ")) return "audio/mp4";
        if (std.mem.startsWith(u8, brand, "qt")) return "video/quicktime";
        return "video/mp4";
    }
    // Matroska and WebM share their EBML opening; the DocType in the first
    // bytes says which of the two the file is.
    if (std.mem.startsWith(u8, bytes, "\x1A\x45\xDF\xA3")) {
        const head = bytes[0..@min(bytes.len, 128)];
        if (std.mem.indexOf(u8, head, "webm") != null) return "video/webm";
        return "video/x-matroska";
    }
    return null;
}

const media_extensions = [_][]const u8{
    ".png", ".jpg", ".jpeg", ".gif", ".webp",
    ".wav", ".mp3", ".flac", ".ogg", ".m4a",
    ".mp4", ".mov", ".webm", ".mkv", ".avi",
};

fn endsWithMediaExtension(path: []const u8) bool {
    for (media_extensions) |extension| {
        if (path.len >= extension.len and std.ascii.eqlIgnoreCase(path[path.len - extension.len ..], extension)) return true;
    }
    return false;
}

const testing = std.testing;

/// Every kind on, for the tests that attach whatever they name: the switches
/// themselves are what a test of one kind turns down.
const all_caps: parse_common.Caps = .{ .image = true, .audio = true, .video = true };

test "sniff names the image formats by their magic bytes" {
    try std.testing.expectEqualStrings("image/png", sniff("\x89PNG\r\n\x1a\nrest").?);
    try std.testing.expectEqualStrings("image/jpeg", sniff("\xFF\xD8\xFF\xE0rest").?);
    try std.testing.expectEqualStrings("image/gif", sniff("GIF87apixels").?);
    try std.testing.expectEqualStrings("image/gif", sniff("GIF89apixels").?);
    try std.testing.expectEqualStrings("image/webp", sniff("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try std.testing.expect(sniff("GIF90apixels") == null);
    try std.testing.expect(sniff("plain text") == null);
    try std.testing.expect(sniff("") == null);
}

test "sniff names the audio and video formats by their magic bytes" {
    try std.testing.expectEqualStrings("audio/wav", sniff("RIFF\x00\x00\x00\x00WAVEfmt ").?);
    try std.testing.expectEqualStrings("audio/mpeg", sniff("ID3\x04\x00tags").?);
    try std.testing.expectEqualStrings("audio/mpeg", sniff("\xFF\xFB\x90\x00frame").?);
    try std.testing.expectEqualStrings("audio/flac", sniff("fLaC\x00\x00\x00\x22").?);
    try std.testing.expectEqualStrings("audio/ogg", sniff("OggS\x00\x02page").?);
    try std.testing.expectEqualStrings("audio/mp4", sniff("\x00\x00\x00\x18ftypM4A \x00").?);
    try std.testing.expectEqualStrings("video/quicktime", sniff("\x00\x00\x00\x14ftypqt  \x00").?);
    try std.testing.expectEqualStrings("video/mp4", sniff("\x00\x00\x00\x18ftypisom\x00").?);
    try std.testing.expectEqualStrings("video/x-msvideo", sniff("RIFF\x00\x00\x00\x00AVI LIST").?);
    try std.testing.expectEqualStrings("video/webm", sniff("\x1A\x45\xDF\xA3\x01\x00\x00\x00\x00\x00\x00\x1Fwebm").?);
    try std.testing.expectEqualStrings("video/x-matroska", sniff("\x1A\x45\xDF\xA3\x01\x00\x00\x00\x00\x00\x00\x23matroska").?);
}

test "the kind a carried file is read off its media type" {
    const image: parse_common.Media = .{ .media_type = "image/png", .data = "", .name = "a", .bytes = 0 };
    const audio: parse_common.Media = .{ .media_type = "audio/wav", .data = "", .name = "b", .bytes = 0 };
    const video: parse_common.Media = .{ .media_type = "video/mp4", .data = "", .name = "c", .bytes = 0 };
    try testing.expectEqual(parse_common.Kind.image, image.kind());
    try testing.expectEqual(parse_common.Kind.audio, audio.kind());
    try testing.expectEqual(parse_common.Kind.video, video.kind());
}

test "extract reads a named file and writes its placeholder" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.PNG", .data = "\x89PNG\r\n\x1a\npayload" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "shot.PNG" });
    defer allocator.free(path);

    const input = try std.fmt.allocPrint(allocator, "look at {s} please", .{path});
    defer allocator.free(input);
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("look at [image: shot.PNG] please", attachment.text);
    try testing.expectEqual(@as(usize, 1), attachment.images.len);
    try testing.expectEqualStrings("image/png", attachment.images[0].media_type);
    try testing.expectEqualStrings("shot.PNG", attachment.images[0].name);
    try testing.expectEqual(@as(usize, 15), attachment.images[0].bytes);
    const expected = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(15));
    defer allocator.free(expected);
    _ = std.base64.standard.Encoder.encode(expected, "\x89PNG\r\n\x1a\npayload");
    try testing.expectEqualStrings(expected, attachment.images[0].data);
}

test "extract reads an explicit @ name and refuses what it finds" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real.png", .data = "\x89PNG\r\n\x1a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake.png", .data = "not an image at all" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const real = try std.fs.path.join(allocator, &.{ directory, "real.png" });
    defer allocator.free(real);
    const fake = try std.fs.path.join(allocator, &.{ directory, "fake.png" });
    defer allocator.free(fake);
    const missing = try std.fs.path.join(allocator, &.{ directory, "missing.png" });
    defer allocator.free(missing);

    const input = try std.fmt.allocPrint(allocator, "@{s} @{s} @{s}", .{ real, fake, missing });
    defer allocator.free(input);
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("[image: real.png] [media fake.png not attached: not a recognised image, audio or video format] [media missing.png not attached: no such file]", attachment.text);
    try testing.expectEqual(@as(usize, 1), attachment.images.len);
}

test "extract leaves prose and an unfound bare name alone" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    const input = "read notes.txt about diagram.png and https://example.com/a.png, then run ./plot.png.sh";
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings(input, attachment.text);
    try testing.expectEqual(@as(usize, 0), attachment.images.len);
}

test "extract refuses a file over the limit it is given" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.png", .data = "\x89PNG\r\n\x1a\n0123456789" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "big.png" });
    defer allocator.free(path);

    const input = try std.fmt.allocPrint(allocator, "@{s}", .{path});
    defer allocator.free(input);
    var attachment = try extractLimited(io, allocator, input, 8, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("[media big.png not attached: larger than the 8 byte limit]", attachment.text);
    try testing.expectEqual(@as(usize, 0), attachment.images.len);
}

test "extract reads a name quoted for the space it holds" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shot one.png", .data = "\x89PNG\r\n\x1a\npayload" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "shot one.png" });
    defer allocator.free(path);

    const input = try std.fmt.allocPrint(allocator, "look at \"{s}\" and @'{s}' please", .{ path, path });
    defer allocator.free(input);
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("look at [image: shot one.png] and [image: shot one.png] please", attachment.text);
    try testing.expectEqual(@as(usize, 2), attachment.images.len);
    try testing.expectEqualStrings("shot one.png", attachment.images[0].name);
    try testing.expectEqual(@as(usize, 0), attachment.refusals.len);
}

test "extract leaves quoted prose alone" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    const input = "the words \"hello world\" and 'notes.txt' name no picture";
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings(input, attachment.text);
    try testing.expectEqual(@as(usize, 0), attachment.images.len);
    try testing.expectEqual(@as(usize, 0), attachment.refusals.len);
}

test "a refused name is kept for the terminal as well as written into the text" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    const input = "@\"missing shot.png\" and a note";
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("[media missing shot.png not attached: no such file] and a note", attachment.text);
    try testing.expectEqual(@as(usize, 0), attachment.images.len);
    try testing.expectEqual(@as(usize, 1), attachment.refusals.len);
    try testing.expectEqualStrings("missing shot.png", attachment.refusals[0].name);
    try testing.expectEqualStrings("no such file", attachment.refusals[0].reason);
}

test "readMedia hands back one file the tool that asked owns" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\npayload" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "plain text" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const shot = try std.fs.path.join(allocator, &.{ directory, "shot.png" });
    defer allocator.free(shot);
    const notes = try std.fs.path.join(allocator, &.{ directory, "notes.txt" });
    defer allocator.free(notes);

    var tripped: usize = 0;
    const image = try readMedia(io, allocator, shot, &tripped);
    defer image.deinit(allocator);
    try testing.expectEqualStrings("image/png", image.media_type);
    try testing.expectEqualStrings("shot.png", image.name);
    try testing.expectEqual(@as(usize, 15), image.bytes);
    const expected = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(15));
    defer allocator.free(expected);
    _ = std.base64.standard.Encoder.encode(expected, "\x89PNG\r\n\x1a\npayload");
    try testing.expectEqualStrings(expected, image.data);

    // A file that is not recognised media, and a name that is no file at all,
    // are told apart from each other: the tool that asked says which one it
    // met.
    try testing.expectError(error.NotRecognised, readMedia(io, allocator, notes, &tripped));
    try testing.expectError(error.NotAFile, readMedia(io, allocator, directory, &tripped));
}

test "each kind of media falls under its own ceiling" {
    try testing.expectEqual(@as(usize, 50 * 1024 * 1024), maxBytes(.image));
    try testing.expectEqual(@as(usize, 100 * 1024 * 1024), maxBytes(.audio));
    try testing.expectEqual(@as(usize, 300 * 1024 * 1024), maxBytes(.video));
    // The read is bounded before the kind is known, by the largest ceiling.
    try testing.expectEqual(max_video_bytes, max_media_bytes);
}

test "extract writes the placeholder the kind of the file names" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp3", .data = "ID3\x04\x00tags" });
    try tmp.dir.writeFile(io, .{ .sub_path = "reel.mp4", .data = "\x00\x00\x00\x18ftypisom\x00" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const clip = try std.fs.path.join(allocator, &.{ directory, "clip.mp3" });
    defer allocator.free(clip);
    const reel = try std.fs.path.join(allocator, &.{ directory, "reel.mp4" });
    defer allocator.free(reel);

    const input = try std.fmt.allocPrint(allocator, "hear @{s} and watch @{s}", .{ clip, reel });
    defer allocator.free(input);
    var attachment = try extract(io, allocator, input, all_caps);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("hear [audio: clip.mp3] and watch [video: reel.mp4]", attachment.text);
    try testing.expectEqual(@as(usize, 2), attachment.images.len);
    try testing.expectEqual(parse_common.Kind.audio, attachment.images[0].kind());
    try testing.expectEqual(parse_common.Kind.video, attachment.images[1].kind());
}

test "a kind the caps turn off is refused with the reason in the text" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp3", .data = "ID3\x04\x00tags" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const shot = try std.fs.path.join(allocator, &.{ directory, "shot.png" });
    defer allocator.free(shot);
    const clip = try std.fs.path.join(allocator, &.{ directory, "clip.mp3" });
    defer allocator.free(clip);

    // Images on, audio off: the picture attaches and the clip is refused the
    // way a file that cannot be attached always is.
    const input = try std.fmt.allocPrint(allocator, "@{s} @{s}", .{ shot, clip });
    defer allocator.free(input);
    var attachment = try extract(io, allocator, input, .{ .image = true });
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("[image: shot.png] [media clip.mp3 not attached: audio attachments are turned off in the configuration]", attachment.text);
    try testing.expectEqual(@as(usize, 1), attachment.images.len);
    try testing.expectEqual(parse_common.Kind.image, attachment.images[0].kind());
    try testing.expectEqual(@as(usize, 1), attachment.refusals.len);
    try testing.expectEqualStrings("clip.mp3", attachment.refusals[0].name);
    try testing.expectEqualStrings("audio attachments are turned off in the configuration", attachment.refusals[0].reason);
}
