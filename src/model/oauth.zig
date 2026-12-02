//! What both subscription sign-ins share.
//!
//! Codex and Grok ask for different grants and read different claims. The file
//! they keep, the clock they trust, and the race in which a refresh token can
//! be spent only once are the same, so they live here. A provider supplies the
//! exchange (`refresh`) and what a token is worth (`wrap`).

const std = @import("std");

/// A response body the caller owns. Free `body`; `status` is the HTTP status.
pub const Reply = struct {
    status: std.http.Status,
    body: []u8,
};

/// A non-empty string member, or `error.InvalidAuthResponse` when the value is
/// missing, blank, or not a string. An auth reply that does not shape up is
/// refused rather than read field by field with a different error each time.
pub fn field(value: std.json.Value, name: []const u8) ![]const u8 {
    if (value != .object) return error.InvalidAuthResponse;
    const v = value.object.get(name) orelse return error.InvalidAuthResponse;
    if (v != .string or v.string.len == 0) return error.InvalidAuthResponse;
    return v.string;
}

/// The claims of a JWT, which is where an access token says when it expires
/// and who it belongs to. The signature is not checked: the token was issued
/// to this client, and the claim is only used to decide whether to send it.
pub fn jwt(a: std.mem.Allocator, token: []const u8) !std.json.Parsed(std.json.Value) {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const payload = parts.next() orelse return error.InvalidToken;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(payload));
    defer a.free(bytes);
    try decoder.decode(bytes, payload);
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
}

/// When the token in hand stops working, from claims already parsed.
pub fn expirationOf(claims: std.json.Parsed(std.json.Value)) ?i64 {
    if (claims.value != .object) return null;
    const expiration = claims.value.object.get("exp") orelse return null;
    return if (expiration == .integer) expiration.integer else null;
}

/// Whether a token whose claims are already in hand has to be exchanged before
/// it can be sent. No readable expiration counts as already expired. Otherwise
/// the token is refreshed a minute early, so a request starting now cannot
/// expire while it is in flight.
pub fn needsRefreshClaims(io: std.Io, claims: ?std.json.Parsed(std.json.Value)) bool {
    const expiration = if (claims) |parsed| expirationOf(parsed) else null;
    const exp = expiration orelse return true;
    return exp <= std.Io.Timestamp.now(io, .real).toSeconds() + 60;
}

/// The same question from the token itself. A token a request was just refused
/// with is no longer worth sending, whatever its clock says.
pub fn needsRefresh(a: std.mem.Allocator, io: std.Io, access_token: []const u8, rejected: ?[]const u8) bool {
    if (rejected) |refused| return std.mem.eql(u8, access_token, refused);
    const claims = jwt(a, access_token) catch return true;
    defer claims.deinit();
    return needsRefreshClaims(io, claims);
}

/// Strings the caller can free on their own. `value` was read from a body that
/// is about to be freed, so it is written out and parsed back into storage
/// this parse owns.
pub fn duplicate(comptime T: type, a: std.mem.Allocator, value: T) !std.json.Parsed(T) {
    const encoded = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(encoded);
    return std.json.parseFromSlice(T, a, encoded, .{ .allocate = .alloc_always });
}

/// What the credential file holds, without contacting the server. A missing
/// file is `error.FileNotFound`; the provider decides what that means.
pub fn readTokens(comptime Tokens: type, a: std.mem.Allocator, io: std.Io, auth_path: []const u8) !std.json.Parsed(Tokens) {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, auth_path, a, .limited(128 * 1024));
    defer a.free(data);
    return std.json.parseFromSlice(Tokens, a, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

/// A temporary path no other writer can be using: two turns that refresh at
/// the same moment each save to their own file, and one left behind by a crash
/// never stops the next save. Exclusive creation still keeps the write off a
/// pre-existing path.
var save_sequence: std.atomic.Value(u64) = .init(0);

fn temporaryPath(a: std.mem.Allocator, io: std.Io, auth_path: []const u8) ![]u8 {
    const stamp = std.Io.Timestamp.now(io, .real);
    const sequence = save_sequence.fetchAdd(1, .monotonic);
    return std.fmt.allocPrint(a, "{s}.{d}.{d}.tmp", .{ auth_path, stamp.nanoseconds, sequence });
}

/// Replace the credential file with `tokens`. The write lands in a new file
/// and is renamed over the old one, so a reader never sees a half-written
/// sign-in and a crash never leaves the next save with nowhere to go.
pub fn save(comptime Tokens: type, a: std.mem.Allocator, io: std.Io, auth_path: []const u8, tokens: Tokens) !void {
    const data = try std.json.Stringify.valueAlloc(a, tokens, .{});
    defer a.free(data);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(auth_path)) |parent| try cwd.createDirPath(io, parent);
    const temporary = try temporaryPath(a, io, auth_path);
    defer a.free(temporary);
    const file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    errdefer cwd.deleteFile(io, temporary) catch {};
    try file.writeStreamingAll(io, data);
    try cwd.rename(temporary, cwd, auth_path, io);
}

pub fn logout(io: std.Io, auth_path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io, auth_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn writeForm(w: *std.Io.Writer, pairs: []const [2][]const u8) !void {
    for (pairs, 0..) |pair, i| {
        if (i != 0) try w.writeByte('&');
        try w.writeAll(pair[0]);
        try w.writeByte('=');
        try writeFormValue(w, pair[1]);
    }
}

/// OAuth's form encoding: unreserved characters as themselves, everything else
/// as a percent-escape. A token or a code can carry a character the form
/// grammar would otherwise split on.
fn writeFormValue(w: *std.Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try w.writeByte(c);
        } else {
            try w.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
}

/// POST `application/x-www-form-urlencoded`. The caller frees `body`.
pub fn postForm(a: std.mem.Allocator, http: *std.http.Client, url: []const u8, pairs: []const [2][]const u8) !Reply {
    var form: std.Io.Writer.Allocating = .init(a);
    defer form.deinit();
    try writeForm(&form.writer, pairs);
    return post(a, http, url, "application/x-www-form-urlencoded", form.written());
}

/// POST a JSON body. The caller frees `body`.
pub fn postJson(a: std.mem.Allocator, http: *std.http.Client, url: []const u8, payload: anytype) !Reply {
    const data = try std.json.Stringify.valueAlloc(a, payload, .{});
    defer a.free(data);
    return post(a, http, url, "application/json", data);
}

fn post(a: std.mem.Allocator, http: *std.http.Client, url: []const u8, content_type: []const u8, payload: []const u8) !Reply {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const result = try http.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .headers = .{ .content_type = .{ .override = content_type } },
        .redirect_behavior = .unhandled,
        .payload = payload,
        .response_writer = &out.writer,
    });
    return .{ .status = result.status, .body = try a.dupe(u8, out.written()) };
}

/// The credentials to send, refreshed only when the file's own token cannot be.
///
/// `rejected` is the token a request was just refused with: a different token
/// in the file was written after that request left, which is the refresh some
/// other turn — or another process — already made, and it is used as it is.
/// `lock` is the provider's own, so two of its turns cannot spend the same
/// refresh token; Codex and Grok do not wait on each other.
///
/// `ctx.refresh` exchanges the grant and saves the pair it gets back. It
/// reports `error.RefreshRejected` when the server refused the grant itself.
/// `ctx.wrap` takes ownership of the parse it is given. `login_required` is
/// what a missing file, or a refresh nobody else won, means for this provider.
///
/// `Tokens` is the JSON object the file holds, and it has an `access_token`.
pub fn resolve(
    comptime Tokens: type,
    comptime Credentials: type,
    lock: *std.Io.Mutex,
    a: std.mem.Allocator,
    io: std.Io,
    auth_path: []const u8,
    rejected: ?[]const u8,
    comptime login_required: anyerror,
    ctx: anytype,
) !Credentials {
    lock.lockUncancelable(io);
    defer lock.unlock(io);

    const tokens = readTokens(Tokens, a, io, auth_path) catch |err| switch (err) {
        error.FileNotFound => return login_required,
        else => return err,
    };
    // A token the backend has just refused is exchanged whatever its clock
    // says, and its claims are not worth parsing to learn that. Any other
    // token's claims are parsed once here, and that one parse is what both
    // readings take from: whether it can still be sent, and whatever the
    // provider reads out of it beside that.
    const refused = if (rejected) |r| std.mem.eql(u8, tokens.value.access_token, r) else false;
    const claims: ?std.json.Parsed(std.json.Value) = if (refused) null else jwt(a, tokens.value.access_token) catch null;
    defer if (claims) |parsed| parsed.deinit();
    if (!refused and !needsRefreshClaims(io, claims)) return ctx.wrap(a, tokens, claims);

    // Every path below owns the tokens it read and frees them exactly once:
    // `wrap` takes them over, and an error on the way out frees them here.
    const refreshed = ctx.refresh(a, io, auth_path, tokens.value) catch |err| {
        if (err != error.RefreshRejected) {
            tokens.deinit();
            return err;
        }
        // Another process may have won this same exchange: its token is in
        // the file a moment from now.
        const won = awaitReplacement(Tokens, Credentials, a, io, auth_path, tokens.value.access_token, login_required, ctx) catch |waited_err| {
            tokens.deinit();
            return waited_err;
        };
        tokens.deinit();
        return won;
    };
    tokens.deinit();
    return ctx.wrap(a, refreshed, null);
}

/// A refused exchange ends the sign-in unless a second client of the same file
/// won the same race: a token this request did not send is that client's
/// refresh, and using it costs nothing.
///
/// Does not take `lock`. `resolve` calls it while holding the lock; a test
/// calls it on a file nothing else is writing.
pub fn awaitReplacement(
    comptime Tokens: type,
    comptime Credentials: type,
    a: std.mem.Allocator,
    io: std.Io,
    auth_path: []const u8,
    sent: []const u8,
    comptime login_required: anyerror,
    ctx: anytype,
) !Credentials {
    var attempt: usize = 0;
    while (attempt < 5) : (attempt += 1) {
        if (attempt > 0) io.sleep(.fromMilliseconds(150), .awake) catch {};
        const tokens = readTokens(Tokens, a, io, auth_path) catch |err| switch (err) {
            error.FileNotFound => return login_required,
            else => return err,
        };
        if (!std.mem.eql(u8, tokens.value.access_token, sent)) return ctx.wrap(a, tokens, null);
        tokens.deinit();
    }
    return login_required;
}

fn testToken(a: std.mem.Allocator, expiration: i64) ![]u8 {
    const payload = try std.fmt.allocPrint(a, "{{\"exp\":{d}}}", .{expiration});
    defer a.free(payload);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(encoded);
    _ = encoder.encode(encoded, payload);
    return std.fmt.allocPrint(a, "header.{s}.signature", .{encoded});
}

test "a token is exchanged when its clock or the server says it is spent" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const good = try testToken(a, now + 3600);
    defer a.free(good);
    const spent = try testToken(a, now - 1);
    defer a.free(spent);

    // A token that has expired, or one whose expiration cannot be read, is
    // exchanged before it is sent.
    try std.testing.expect(needsRefresh(a, io, spent, null));
    try std.testing.expect(needsRefresh(a, io, "not-a-token", null));
    // So is one that is about to expire, rather than one that expires after
    // the request it is sent with.
    const nearly = try testToken(a, now + 30);
    defer a.free(nearly);
    try std.testing.expect(needsRefresh(a, io, nearly, null));
    try std.testing.expect(!needsRefresh(a, io, good, null));

    // A token a request was just refused with is exchanged whatever its clock
    // says; a different token is a refresh someone else already made.
    try std.testing.expect(needsRefresh(a, io, good, good));
    try std.testing.expect(!needsRefresh(a, io, good, spent));
}

test "duplicate owns strings the body they were read from is about to free" {
    const a = std.testing.allocator;
    const Token = struct { access_token: []const u8, refresh_token: []const u8 = "" };
    const parsed = try std.json.parseFromSlice(Token, a, "{\"access_token\":\"one\",\"refresh_token\":\"two\"}", .{});
    const owned = try duplicate(Token, a, parsed.value);
    parsed.deinit();
    defer owned.deinit();
    try std.testing.expectEqualStrings("one", owned.value.access_token);
    try std.testing.expectEqualStrings("two", owned.value.refresh_token);
}

test "a form body leaves unreserved characters and escapes the rest" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeForm(&out.writer, &.{
        .{ "grant_type", "refresh_token" },
        .{ "code", "a b/c" },
    });
    try std.testing.expectEqualStrings("grant_type=refresh_token&code=a%20b%2Fc", out.written());
}
