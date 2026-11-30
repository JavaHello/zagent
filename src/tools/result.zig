//! The shape of a tool result and the wire types it travels with.
//!
//! The implementation lives in `model/parse_common.zig`, the neutral leaf
//! `model/`, `tools/` and `state/` all depend on; this file re-exports it so
//! the rest of the program keeps speaking of `tools.ToolResult` and
//! `tools.formatToolOutput`.

const std = @import("std");
const parse_common = @import("../model/parse_common.zig");

pub const ccr_id_len = parse_common.ccr_id_len;
pub const CcrId = parse_common.CcrId;
pub const no_output = parse_common.no_output;
pub const ToolResult = parse_common.ToolResult;
pub const formatToolOutput = parse_common.formatToolOutput;
pub const ownedResult = parse_common.ownedResult;
pub const toolError = parse_common.toolError;

test "a result hands on the text it was given, whole and unchanged" {
    const a = std.testing.allocator;
    // Larger than anything a terminal preview would show, and carrying bytes a
    // terminal acts on: neither is a reason to change what the model receives.
    const text = try a.alloc(u8, 16 * 1024);
    @memset(text, 'x');
    text[0] = 0x1b;
    text[1] = 0xff;
    // The result takes ownership of the text and frees it as its own.
    const result = ownedResult(text, .{ .is_error = false, .exit_code = 7, .timed_out = true });
    defer result.deinit(a);
    try std.testing.expectEqual(text.ptr, result.output.ptr);
    try std.testing.expectEqual(text.len, result.output.len);
    try std.testing.expect(!result.is_error and result.timed_out and result.ccr_id == null);
    try std.testing.expectEqual(@as(?u8, 7), result.exit_code);
}

test "the JSON result names every field and keeps output separate" {
    const a = std.testing.allocator;
    const printed = try toolError(a, "Error: {s}", .{"nope"});
    defer printed.deinit(a);
    try std.testing.expect(printed.is_error and printed.ccr_id == null);
    try std.testing.expectEqualStrings("Error: nope", printed.output);
    const encoded = try formatToolOutput(a, .{ .output = "body", .is_error = true, .exit_code = 7, .timed_out = true });
    defer a.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"exit_code\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"timed_out\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"output\":\"body\"") != null);
}

test "a killed program says so in the status, not in its output" {
    const a = std.testing.allocator;
    // The content is the program's own text — what it printed, or that it
    // printed nothing — and the signal that ended it travels beside it, where
    // every reader of the status can find it.
    const result = ownedResult(try a.dupe(u8, no_output), .{
        .is_error = true,
        .termination = "SIGTERM",
    });
    defer result.deinit(a);
    try std.testing.expectEqualStrings("", result.output);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqual(@as(?u8, null), result.exit_code);
    try std.testing.expect(!result.timed_out);
    try std.testing.expectEqualStrings("SIGTERM", result.termination.?);
    try std.testing.expectEqual(@as(?CcrId, null), result.ccr_id);
    const encoded = try formatToolOutput(a, result);
    defer a.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"termination\":\"SIGTERM\"") != null);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"is_error\":true,\"exit_code\":null,\"timed_out\":false,\"termination\":\"SIGTERM\",\"ccr_id\":null}",
        encoded,
    );
}
