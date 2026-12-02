//! Image attachments: recognising an image file a line of input names, and
//! reading it into the form the protocols send.
//!
//! A line the user typed may name image files. `@path` names one to attach,
//! and a bare token that ends in an image extension is read when a file of
//! that name answers for it — prose that merely mentions `shot.png` is prose.
//! What is attached is recognised by its magic bytes rather than by the
//! extension that pointed at it: a `.png` that is not a PNG is refused, with
//! the reason written back into the text where the user and the model both
//! read it. Nothing is dropped silently.
const std = @import("std");
const parse_common = @import("parse_common.zig");

/// The largest image file accepted, in bytes. A larger file is refused with
/// its size named rather than read and carried.
pub const max_image_bytes: usize = 50 * 1024 * 1024;

/// How many images one message may carry. The naming beyond this stays text
/// and says so.
pub const max_images_per_message: usize = 16;

/// What `extract` finds in one line of input.
pub const Attachment = struct {
    /// The input with every attached token replaced by its placeholder.
    text: []u8,
    /// The images the named files held, in the order they were named.
    images: []parse_common.Image,

    pub fn deinit(self: Attachment, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        for (self.images) |image| image.deinit(allocator);
        allocator.free(self.images);
    }
};

/// Find the image files a line of input names. The returned text is the input
/// with each attached token replaced by `[image: name]` and each refused one
/// by a note saying why; the images are read and encoded, ready for a message.
/// All of it belongs to `allocator`.
pub fn extract(io: std.Io, allocator: std.mem.Allocator, input: []const u8) !Attachment {
    return extractLimited(io, allocator, input, max_image_bytes);
}

/// `extract` with the size ceiling named, so the refusal of a file over it is
/// cheap to test.
fn extractLimited(io: std.Io, allocator: std.mem.Allocator, input: []const u8, limit: usize) !Attachment {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    var images: std.ArrayList(parse_common.Image) = .empty;
    errdefer {
        for (images.items) |image| image.deinit(allocator);
        images.deinit(allocator);
    }

    var i: usize = 0;
    while (i < input.len) {
        const start = i;
        while (i < input.len and !std.ascii.isWhitespace(input[i])) : (i += 1) {}
        if (i > start) try writeToken(io, allocator, &text, &images, input[start..i], limit);
        const blanks = i;
        while (i < input.len and std.ascii.isWhitespace(input[i])) : (i += 1) {}
        try text.writer.writeAll(input[blanks..i]);
    }

    const owned_images = try images.toOwnedSlice(allocator);
    errdefer {
        for (owned_images) |image| image.deinit(allocator);
        allocator.free(owned_images);
    }
    const owned_text = try text.toOwnedSlice();
    return .{ .text = owned_text, .images = owned_images };
}

/// One token, written out as the placeholder of the image it names or as
/// itself. `@` marks a file the user means to attach, and its absence is
/// written back as a note; a bare name is only a candidate, and one whose
/// file is simply not there stays the prose it is.
fn writeToken(
    io: std.Io,
    allocator: std.mem.Allocator,
    text: *std.Io.Writer.Allocating,
    images: *std.ArrayList(parse_common.Image),
    token: []const u8,
    limit: usize,
) !void {
    const explicit = token.len > 1 and token[0] == '@';
    const path = if (explicit) token[1..] else token;
    if (!explicit and !endsWithImageExtension(path)) {
        try text.writer.writeAll(token);
        return;
    }
    if (images.items.len >= max_images_per_message) {
        if (explicit) {
            try text.writer.print("[image {s} not attached: the message already carries {d} images]", .{ std.fs.path.basename(path), max_images_per_message });
        } else {
            try text.writer.writeAll(token);
        }
        return;
    }
    load(io, allocator, images, path, limit) catch |err| {
        if (!explicit and (err == error.FileNotFound or err == error.NotDir)) {
            try text.writer.writeAll(token);
            return;
        }
        const name = std.fs.path.basename(path);
        switch (err) {
            error.TooBig => try text.writer.print("[image {s} not attached: larger than the {d} byte limit]", .{ name, limit }),
            error.NotAnImage => try text.writer.print("[image {s} not attached: not a recognised image format]", .{name}),
            else => try text.writer.print("[image {s} not attached: {s}]", .{ name, @errorName(err) }),
        }
        return;
    };
    const attached = images.items[images.items.len - 1];
    try text.writer.print("[image: {s}]", .{attached.name});
}

/// Read one image file into `images`, recognised by its magic bytes. The
/// entry is appended only once the whole file is read and encoded.
fn load(io: std.Io, allocator: std.mem.Allocator, images: *std.ArrayList(parse_common.Image), path: []const u8, limit: usize) !void {
    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(io, path, .{});
    if (stat.kind != .file) return error.NotAnImage;
    if (stat.size > limit) return error.TooBig;
    const bytes = try cwd.readFileAlloc(io, path, allocator, .limited(limit));
    defer allocator.free(bytes);
    const media_type = sniff(bytes) orelse return error.NotAnImage;
    const encoder = std.base64.standard.Encoder;
    const data = try allocator.alloc(u8, encoder.calcSize(bytes.len));
    errdefer allocator.free(data);
    _ = encoder.encode(data, bytes);
    const name = try allocator.dupe(u8, std.fs.path.basename(path));
    errdefer allocator.free(name);
    const owned_type = try allocator.dupe(u8, media_type);
    errdefer allocator.free(owned_type);
    try images.append(allocator, .{
        .media_type = owned_type,
        .data = data,
        .name = name,
        .bytes = bytes.len,
    });
}

/// The media type the magic bytes name, or null when the file is not one of
/// the images this recognises. The strings are static: `load` copies what it
/// keeps, and every `Image` owns its strings alike.
pub fn sniff(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

const image_extensions = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" };

fn endsWithImageExtension(path: []const u8) bool {
    for (image_extensions) |extension| {
        if (path.len >= extension.len and std.ascii.eqlIgnoreCase(path[path.len - extension.len ..], extension)) return true;
    }
    return false;
}

const testing = std.testing;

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
    var attachment = try extract(io, allocator, input);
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
    var attachment = try extract(io, allocator, input);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("[image: real.png] [image fake.png not attached: not a recognised image format] [image missing.png not attached: FileNotFound]", attachment.text);
    try testing.expectEqual(@as(usize, 1), attachment.images.len);
}

test "extract leaves prose and an unfound bare name alone" {
    const io = std.testing.io;
    const allocator = testing.allocator;
    const input = "read notes.txt about diagram.png and https://example.com/a.png, then run ./plot.png.sh";
    var attachment = try extract(io, allocator, input);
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
    var attachment = try extractLimited(io, allocator, input, 8);
    defer attachment.deinit(allocator);

    try testing.expectEqualStrings("[image big.png not attached: larger than the 8 byte limit]", attachment.text);
    try testing.expectEqual(@as(usize, 0), attachment.images.len);
}
