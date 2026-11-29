//! Whether a failure is one a retry can fix.
//!
//! Both protocols answer with the same conditions under different spellings:
//! the ChatGPT backend names a busy server by code (`server_overloaded`) or by
//! words ("try again later"), and the Messages API names it by error type
//! (`overloaded_error`). The vocabularies live here together so that "worth
//! sending again" is one judgment, read from whichever shape a protocol's
//! failure arrives in.
const std = @import("std");

/// The codes the backends use for "not now, but again in a moment".
///
/// They are read from the answer's body because the answer is so often a
/// successful one: the ChatGPT backend accepts the request, opens the stream,
/// and only then sheds it, so the status alone (200) says nothing about
/// whether the model was busy. Every code here is one where sending the same
/// request again can work; usage and quota limits are not, because waiting out
/// a billing window is not a retry.
pub const transient_error_codes = [_][]const u8{
    "server_overloaded",
    "queue_full",
    "policy_capacity_unavailable",
    "flex_unavailable",
    "rate_limit_exceeded",
    "rate_limit",
    "retryable_api_error",
    "connection_timeout",
    "internal_server_error",
    "response_stream_disconnected",
    "overloaded",
    "timeout",
};

/// The same failures in the words of a backend that sends no code. Matched
/// without regard to case: the phrasing is the server's, not this client's.
pub const transient_error_phrases = [_][]const u8{
    "try again later",
    "at capacity",
    "overloaded",
    "temporarily unavailable",
    "queue is full",
    "server is busy",
};

/// How much of a failure body is searched for those words. A backend's refusal
/// is a line or two; anything longer is not one, and scanning all of it would
/// cost a request's worth of time on a body that cannot say anything new.
pub const max_scanned_error_bytes: usize = 4096;

/// The error types the Messages API sends when the server is busy or briefly
/// broken. They name the same conditions the codes above do — `api_error` is
/// its spelling of a plain server error, beside `internal_server_error` here —
/// but arrive as a type of their own, so that shape keeps its own list.
pub const transient_error_kinds = [_][]const u8{
    "overloaded_error",
    "rate_limit_error",
    "api_error",
};

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn isTransientErrorCode(code: []const u8) bool {
    for (transient_error_codes) |known| {
        if (std.ascii.eqlIgnoreCase(code, known)) return true;
    }
    return false;
}

pub fn isTransientErrorText(text: []const u8) bool {
    for (transient_error_phrases) |phrase| {
        if (containsIgnoreCase(text, phrase)) return true;
    }
    return false;
}

/// Whether an error `type` as the Messages API spells it says the server was
/// busy rather than the request wrong.
pub fn isTransientErrorKind(kind: []const u8) bool {
    for (transient_error_kinds) |known| {
        if (std.mem.eql(u8, kind, known)) return true;
    }
    return false;
}

/// Whether the body is a web page rather than the API's own answer.
pub fn looksLikeHtml(body: []const u8) bool {
    const head = body[0..@min(body.len, 256)];
    return containsIgnoreCase(head, "<html") or containsIgnoreCase(head, "<!doctype html");
}

/// Whether a failure's body says the server was busy rather than the request
/// wrong, and is therefore worth sending again.
///
/// The prose is searched before the JSON is parsed, so a body that is not JSON
/// at all is still read for its words. A code is looked for in both shapes the
/// backends use: an `error` object beside the type, and a whole failed
/// response whose `error` member is that same object.
pub fn isTransientErrorBody(allocator: std.mem.Allocator, body: []const u8) bool {
    // A refusal is a short answer at the front of the body, and the words of a
    // web page are not the backend's: a proxy's challenge says "try again
    // later" about itself, and retrying a turn against it fixes nothing.
    const head = body[0..@min(body.len, max_scanned_error_bytes)];
    if (looksLikeHtml(head)) return false;
    if (isTransientErrorText(head)) return true;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return false;
    defer parsed.deinit();
    return isTransientErrorRoot(parsed.value);
}

/// The same judgment for an answer already parsed: whether its `error` says
/// the server was busy.
pub fn isTransientErrorRoot(root: std.json.Value) bool {
    if (root != .object) return false;
    const holder = blk: {
        if (root.object.get("error")) |inner| {
            if (inner == .object) break :blk inner;
        }
        break :blk root;
    };
    for ([_][]const u8{ "code", "type" }) |field| {
        const value = holder.object.get(field) orelse continue;
        if (value == .string and isTransientErrorCode(value.string)) return true;
    }
    if (holder.object.get("message")) |message| {
        if (message == .string and isTransientErrorText(message.string)) return true;
    }
    return false;
}
