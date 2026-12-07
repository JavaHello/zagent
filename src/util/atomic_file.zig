//! Replacing a file atomically: the saves that publish a file by renaming a
//! temporary over it all name that temporary here.
//!
//! A fixed temporary name is shared by every writer of the file, and two
//! saves that overlap — the sub-agents run concurrently and share one
//! `memory.md` — open the same temporary and truncate each other's bytes
//! before either rename lands. A name no other writer can be using keeps each
//! save in a file of its own: the writes interleave, the renames are atomic,
//! and the file that results is one save's whole output rather than a weave of
//! two. A name left behind by a crash never stops the next save either, and
//! exclusive creation still keeps the write off a path that somehow exists.
const std = @import("std");

/// A temporary path beside `path` that no other writer is using: 16 hex
/// digits of randomness from the host, so two saves in the same nanosecond
/// across two processes still save to their own files. The caller owns the
/// name and frees it once the rename is done.
pub fn temporaryPath(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var bytes: [8]u8 = undefined;
    std.Io.random(io, &bytes);
    return std.fmt.allocPrint(a, "{s}.{s}.tmp", .{ path, std.fmt.bytesToHex(bytes, .lower) });
}

test "temporary names are their own every time and never the file they replace" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const first = try temporaryPath(a, io, "/state/memory.md");
    defer a.free(first);
    const second = try temporaryPath(a, io, "/state/memory.md");
    defer a.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(!std.mem.eql(u8, first, "/state/memory.md"));
    try std.testing.expect(std.mem.startsWith(u8, first, "/state/memory.md."));
    try std.testing.expect(std.mem.endsWith(u8, first, ".tmp"));
}
