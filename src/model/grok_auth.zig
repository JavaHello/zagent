//! Grok device authorization (RFC 8628), without a Grok CLI dependency.
//!
//! The flow is the one the Grok CLI drives against the same accounts service:
//! `POST <issuer>/oauth2/device/code` hands out a user code to enter in a
//! browser, and `POST <issuer>/oauth2/token` is polled until the sign-in is
//! approved. Tokens are stored beside the config file, refreshed near
//! expiration and replaced in place when the grant rotates.
const std = @import("std");
const paths = @import("../util/paths.zig");

/// The xAI Responses API this provider talks to, which is what a signed-in
/// subscription sends its model requests to.
pub const base_url = "https://api.x.ai/v1";
/// Where the subscription's credit usage is read from: the CLI proxy that
/// fronts the billing backend (`GET /billing?format=credits`).
pub const quota_url = "https://cli-chat-proxy.grok.com/v1/billing?format=credits";
/// The accounts service that issues the device grant and the tokens.
pub const default_issuer = "https://auth.x.ai";
const client_id = "b1a00492-073a-47ea-816f-4c329264a828";
/// `grok-cli:access` authorizes the token for the CLI proxy (billing), and
/// `api:access` for the model API. The rest is what the sign-in page grants.
const scopes = "openid profile email offline_access grok-cli:access api:access";
const device_grant_type = "urn:ietf:params:oauth:grant-type:device_code";

const Tokens = struct {
    access_token: []const u8,
    refresh_token: []const u8 = "",
    id_token: []const u8 = "",
};
pub const Credentials = struct {
    parsed: std.json.Parsed(Tokens),
    /// The `sub` of the ID token, which the quota endpoint wants as
    /// `x-userid`. Empty when the sign-in carried no readable subject.
    user_id: []u8,
    /// When the access token stops working, read off the token itself in the
    /// same parse that took the subject. Null when the claim cannot be read,
    /// which counts as already expired — the file is read again then.
    expires_at: ?i64 = null,
    pub fn deinit(self: Credentials, a: std.mem.Allocator) void {
        self.parsed.deinit();
        a.free(self.user_id);
    }
};
pub fn path(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (paths.envValue(env, "AI_GROK_AUTH_FILE")) |configured| return try a.dupe(u8, configured);
    // Beside the config file, so the credentials belong to the same
    // installation the rest of the Grok settings came from.
    return (try paths.configPath(a, env, "zagent/grok-auth.json")) orelse error.HomeNotSet;
}

/// The accounts service to sign in against: `AI_GROK_AUTH_ISSUER` when it says
/// one, the production issuer otherwise. The caller owns the returned string.
pub fn issuerOf(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    const chosen = paths.envValue(env, "AI_GROK_AUTH_ISSUER") orelse default_issuer;
    return try a.dupe(u8, chosen);
}

/// Where `zagent`'s `/status` reads subscription usage from. The caller owns
/// the returned string.
pub fn quotaURLOf(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    const chosen = paths.envValue(env, "AI_GROK_QUOTA_URL") orelse quota_url;
    return try a.dupe(u8, chosen);
}

fn field(value: std.json.Value, name: []const u8) ![]const u8 {
    if (value != .object) return error.InvalidAuthResponse;
    const v = value.object.get(name) orelse return error.InvalidAuthResponse;
    if (v != .string or v.string.len == 0) return error.InvalidAuthResponse;
    return v.string;
}
fn jwt(a: std.mem.Allocator, token: []const u8) !std.json.Parsed(std.json.Value) {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const payload = parts.next() orelse return error.InvalidToken;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(payload));
    defer a.free(bytes);
    try decoder.decode(bytes, payload);
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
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
fn save(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, tokens: Tokens) !void {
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
const Reply = struct {
    status: std.http.Status,
    body: []u8,
};
/// The token endpoint speaks OAuth's form encoding, on every one of its paths.
fn postForm(a: std.mem.Allocator, http: *std.http.Client, url: []const u8, pairs: []const [2][]const u8) !Reply {
    var form: std.Io.Writer.Allocating = .init(a);
    defer form.deinit();
    for (pairs, 0..) |pair, i| {
        if (i != 0) try form.writer.writeByte('&');
        try form.writer.writeAll(pair[0]);
        try form.writer.writeByte('=');
        for (pair[1]) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                try form.writer.writeByte(c);
            } else {
                const hex = "0123456789ABCDEF";
                try form.writer.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
            }
        }
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const result = try http.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .headers = .{ .content_type = .{ .override = "application/x-www-form-urlencoded" } },
        .redirect_behavior = .unhandled,
        .payload = form.written(),
        .response_writer = &out.writer,
    });
    return .{ .status = result.status, .body = try a.dupe(u8, out.written()) };
}
fn joinUrl(a: std.mem.Allocator, issuer: []const u8, suffix: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ std.mem.trimEnd(u8, issuer, "/"), suffix });
}

/// Run the whole device flow: hand out a code, wait for the browser step, save
/// the tokens. The sign-in page URL and code are written to stderr; nothing
/// else reads this flow's intermediate state.
pub fn login(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, issuer: []const u8) !void {
    var http: std.http.Client = .{ .allocator = a, .io = io };
    defer http.deinit();
    const code_url = try joinUrl(a, issuer, "/oauth2/device/code");
    defer a.free(code_url);
    const start = try postForm(a, &http, code_url, &.{
        .{ "client_id", client_id },
        .{ "scope", scopes },
        .{ "referrer", "zagent" },
    });
    defer a.free(start.body);
    if (start.status != .ok) return error.DeviceLoginUnavailable;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, start.body, .{});
    defer parsed.deinit();
    const device_code = try field(parsed.value, "device_code");
    const code = try field(parsed.value, "user_code");
    // Whatever is printed came from the server; a terminal must not be handed
    // control characters on the strength of it.
    for (code) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-')) return error.InvalidAuthResponse;
    const verification = field(parsed.value, "verification_uri_complete") catch
        try field(parsed.value, "verification_uri");
    if (!std.mem.startsWith(u8, verification, "https://") and !std.mem.startsWith(u8, verification, "http://"))
        return error.InvalidAuthResponse;
    var seconds: i64 = 5;
    var lifetime: i64 = 600;
    if (parsed.value != .object) return error.InvalidAuthResponse;
    if (parsed.value.object.get("interval")) |v| seconds = try smallInt(v, 5);
    if (parsed.value.object.get("expires_in")) |v| lifetime = try smallInt(v, 600);
    seconds = std.math.clamp(seconds, 1, 60);
    lifetime = std.math.clamp(lifetime, 30, 1800);
    const prompt = try std.fmt.allocPrint(a, "Sign in with Grok\nOpen {s} in a browser.\nEnter code: {s}\nWaiting for authorization...\n", .{ verification, code });
    defer a.free(prompt);
    try std.Io.File.stderr().writeStreamingAll(io, prompt);
    const token_url = try joinUrl(a, issuer, "/oauth2/token");
    defer a.free(token_url);
    var deadline: i64 = lifetime;
    while (deadline > 0) : (deadline -= seconds) {
        try io.sleep(.fromMilliseconds(seconds * 1000), .awake);
        const poll = try postForm(a, &http, token_url, &.{
            .{ "grant_type", device_grant_type },
            .{ "device_code", device_code },
            .{ "client_id", client_id },
        });
        defer a.free(poll.body);
        const parsed_poll = std.json.parseFromSlice(std.json.Value, a, poll.body, .{}) catch return error.TokenExchangeFailed;
        defer parsed_poll.deinit();
        // The pending states come as an error document, on a 400 or — on
        // deployments that answer 200 to everything — on a 200. The body is
        // what tells them apart from the grant itself.
        if (parsed_poll.value == .object and parsed_poll.value.object.get("error") != null) {
            const code_name = field(parsed_poll.value, "error") catch return error.TokenExchangeFailed;
            if (std.mem.eql(u8, code_name, "authorization_pending")) continue;
            if (std.mem.eql(u8, code_name, "slow_down")) {
                seconds = @min(seconds + 5, 60);
                continue;
            }
            if (std.mem.eql(u8, code_name, "access_denied")) return error.DeviceLoginDenied;
            if (std.mem.eql(u8, code_name, "expired_token")) return error.DeviceLoginTimedOut;
            return error.TokenExchangeFailed;
        }
        if (poll.status != .ok) return error.TokenExchangeFailed;
        const tokens = Tokens{
            .access_token = try field(parsed_poll.value, "access_token"),
            .refresh_token = field(parsed_poll.value, "refresh_token") catch "",
            .id_token = field(parsed_poll.value, "id_token") catch "",
        };
        try save(a, io, auth_path, tokens);
        try std.Io.File.stderr().writeStreamingAll(io, "Signed in. Use AI_PROVIDER=grok.\n");
        return;
    }
    return error.DeviceLoginTimedOut;
}

/// A device-code reply number: an integer, or a string holding one.
fn smallInt(value: std.json.Value, fallback: i64) !i64 {
    return switch (value) {
        .integer => |number| number,
        .string => |text| std.fmt.parseInt(i64, text, 10) catch fallback,
        else => fallback,
    };
}

/// Read what the file holds, without contacting the server.
fn read(a: std.mem.Allocator, io: std.Io, auth_path: []const u8) !std.json.Parsed(Tokens) {
    const data = std.Io.Dir.cwd().readFileAlloc(io, auth_path, a, .limited(128 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.GrokLoginRequired,
        else => return err,
    };
    defer a.free(data);
    return std.json.parseFromSlice(Tokens, a, data, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

/// When the access token stops working, from claims already parsed — the same
/// parse the subject comes out of, so one token is decoded once.
fn expirationOf(claims: std.json.Parsed(std.json.Value)) ?i64 {
    if (claims.value != .object) return null;
    const expiration = claims.value.object.get("exp") orelse return null;
    return if (expiration == .integer) expiration.integer else null;
}

/// When the access token stops working, from the token itself. A token whose
/// claim cannot be read is treated as expired.
fn expiresAt(a: std.mem.Allocator, access_token: []const u8) ?i64 {
    const claims = jwt(a, access_token) catch return null;
    defer claims.deinit();
    return expirationOf(claims);
}

/// The subject the quota endpoint wants beside the token, out of the ID token
/// the sign-in answered with. Empty when there is none to read.
fn userFrom(a: std.mem.Allocator, id_token: []const u8) ![]u8 {
    if (id_token.len == 0) return try a.dupe(u8, "");
    const claims = jwt(a, id_token) catch return try a.dupe(u8, "");
    defer claims.deinit();
    if (claims.value != .object) return try a.dupe(u8, "");
    const subject = claims.value.object.get("sub") orelse return try a.dupe(u8, "");
    if (subject != .string) return try a.dupe(u8, "");
    return try a.dupe(u8, subject.string);
}

/// The credentials out of tokens read from the file. `claims` is the parse of
/// the access token the caller already made for its expiration; when it has
/// none — a token that was just refreshed — it is parsed here, once.
fn wrap(a: std.mem.Allocator, tokens: std.json.Parsed(Tokens), claims: ?std.json.Parsed(std.json.Value)) !Credentials {
    errdefer tokens.deinit();
    const parsed = claims orelse try jwt(a, tokens.value.access_token);
    defer if (claims == null) parsed.deinit();
    return .{
        .parsed = tokens,
        .user_id = try userFrom(a, tokens.value.id_token),
        .expires_at = expirationOf(parsed),
    };
}

/// Exchange the refresh token for a new pair, and save it.
///
/// `error.RefreshRejected` is the server refusing the grant itself, which no
/// further attempt with the same token can repair.
fn refreshTokens(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, issuer: []const u8, current: Tokens) !std.json.Parsed(Tokens) {
    var http: std.http.Client = .{ .allocator = a, .io = io };
    defer http.deinit();
    const token_url = try joinUrl(a, issuer, "/oauth2/token");
    defer a.free(token_url);
    const reply = try postForm(a, &http, token_url, &.{
        .{ "grant_type", "refresh_token" },
        .{ "refresh_token", current.refresh_token },
        .{ "client_id", client_id },
    });
    defer a.free(reply.body);
    if (reply.status != .ok) return error.RefreshRejected;
    const value = try std.json.parseFromSlice(std.json.Value, a, reply.body, .{});
    defer value.deinit();
    const updated = Tokens{
        .access_token = try field(value.value, "access_token"),
        // A rotated grant comes with a new refresh token; one that does not
        // still leaves the old token as the one to use next time.
        .refresh_token = field(value.value, "refresh_token") catch current.refresh_token,
        .id_token = field(value.value, "id_token") catch current.id_token,
    };
    try save(a, io, auth_path, updated);
    const encoded = try std.json.Stringify.valueAlloc(a, updated, .{});
    defer a.free(encoded);
    return std.json.parseFromSlice(Tokens, a, encoded, .{ .allocate = .alloc_always });
}

/// One exchange at a time in this process.
///
/// A sub-agent holds its own credentials but shares the file with its caller,
/// and a refresh token can be spent only once: two turns refreshing at the same
/// moment would retire each other's. Whoever waits finds the new token in the
/// file instead of spending the old one.
var refresh_lock: std.Io.Mutex = .init;

/// Whether the file's token has to be exchanged before it can be sent.
///
/// A token a request was just refused with is no longer worth sending, whatever
/// its clock says; otherwise the token is refreshed a minute early, so that a
/// request starting now cannot expire while it is in flight.
fn needsRefresh(a: std.mem.Allocator, io: std.Io, access_token: []const u8, rejected: ?[]const u8) bool {
    if (rejected) |refused| return std.mem.eql(u8, access_token, refused);
    const claims = jwt(a, access_token) catch return true;
    defer claims.deinit();
    return needsRefreshClaims(io, claims);
}

/// The same question for a token whose claims are already in hand — `resolve`
/// parses them once for this and for the subject alike.
fn needsRefreshClaims(io: std.Io, claims: ?std.json.Parsed(std.json.Value)) bool {
    const expiration = if (claims) |parsed| expirationOf(parsed) else null;
    const exp = expiration orelse return true;
    return exp <= std.Io.Timestamp.now(io, .real).toSeconds() + 60;
}

/// The credentials to use, refreshed only when the file's own token cannot be
/// sent.
///
/// `rejected` is the token a request was just refused with: a different token
/// in the file was written after that request left, which is the refresh some
/// other turn — or another zagent — already made, and it is used as it is.
fn resolve(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, issuer: []const u8, rejected: ?[]const u8) !Credentials {
    refresh_lock.lockUncancelable(io);
    defer refresh_lock.unlock(io);

    const tokens = try read(a, io, auth_path);
    // A token the backend has just refused is exchanged whatever its clock
    // says, and its claims are not worth parsing to learn that. Any other
    // token's claims are parsed once here, and that one parse is what both
    // readings take from: whether it can still be sent, and the subject the
    // quota endpoint wants beside it.
    const refused = if (rejected) |r| std.mem.eql(u8, tokens.value.access_token, r) else false;
    const claims: ?std.json.Parsed(std.json.Value) = if (refused) null else jwt(a, tokens.value.access_token) catch null;
    defer if (claims) |parsed| parsed.deinit();
    if (!refused and !needsRefreshClaims(io, claims)) return wrap(a, tokens, claims);

    // Every path below owns the tokens it read and frees them exactly once:
    // `wrap` takes them over, and an error on the way out frees them here.
    const refreshed = refreshTokens(a, io, auth_path, issuer, tokens.value) catch |err| {
        if (err != error.RefreshRejected) {
            tokens.deinit();
            return err;
        }
        // Another process of zagent may have won this same exchange: its token
        // is in the file a moment from now.
        const won = awaitAnotherRefresh(a, io, auth_path, tokens.value.access_token) catch |waited_err| {
            tokens.deinit();
            return waited_err;
        };
        tokens.deinit();
        return won;
    };
    tokens.deinit();
    return wrap(a, refreshed, null);
}

/// A refused exchange ends the sign-in unless a second client of the same file
/// won the same race: a token this request did not send is that client's
/// refresh, and using it costs nothing.
fn awaitAnotherRefresh(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, sent: []const u8) !Credentials {
    var attempt: usize = 0;
    while (attempt < 5) : (attempt += 1) {
        if (attempt > 0) io.sleep(.fromMilliseconds(150), .awake) catch {};
        const tokens = try read(a, io, auth_path);
        if (!std.mem.eql(u8, tokens.value.access_token, sent)) return wrap(a, tokens, null);
        tokens.deinit();
    }
    return error.GrokLoginRequired;
}

pub fn load(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, issuer: []const u8) !Credentials {
    return resolve(a, io, auth_path, issuer, null);
}

/// Replace an access token the backend has just rejected with a fresh one.
///
/// `rejected` is the token the failed request carried. A token the server
/// refuses while its clock still says it is valid usually means the same
/// sign-in was refreshed by another turn, so the file is read again before the
/// refresh token is spent: whoever refreshed it last has already written out
/// the token to use.
pub fn refresh(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, issuer: []const u8, rejected: []const u8) !Credentials {
    return resolve(a, io, auth_path, issuer, rejected);
}

pub fn logout(io: std.Io, auth_path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io, auth_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

test "the subject and its expiration are read from the tokens" {
    const a = std.testing.allocator;
    const payload =
        \\{"exp":1700000000,"sub":"user-1"}
    ;
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(encoded);
    _ = encoder.encode(encoded, payload);
    const token = try std.fmt.allocPrint(a, "header.{s}.signature", .{encoded});
    defer a.free(token);

    try std.testing.expectEqual(@as(?i64, 1700000000), expiresAt(a, token));
    const user = try userFrom(a, token);
    defer a.free(user);
    try std.testing.expectEqualStrings("user-1", user);

    // A token whose claims cannot be read is treated as expired, so it is
    // refreshed instead of being sent, and it belongs to no subject.
    try std.testing.expectEqual(@as(?i64, null), expiresAt(a, "not-a-token"));
    const missing = try userFrom(a, "");
    defer a.free(missing);
    try std.testing.expectEqualStrings("", missing);
}

/// A signed-looking token that carries an expiration, which is all this module
/// reads before it sends one.
fn testToken(a: std.mem.Allocator, expiration: i64) ![]u8 {
    const payload = try std.fmt.allocPrint(a, "{{\"exp\":{d}}}", .{expiration});
    defer a.free(payload);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(encoded);
    _ = encoder.encode(encoded, payload);
    return std.fmt.allocPrint(a, "header.{s}.signature", .{encoded});
}

/// A credential file of the shape `login` writes, in a directory of its own.
fn testAuthFile(a: std.mem.Allocator, expiration: i64) !struct { tmp: std.testing.TmpDir, path: []u8, access: []u8 } {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    const auth_path = try std.fs.path.join(a, &.{ directory, "grok-auth.json" });
    errdefer a.free(auth_path);
    const access = try testToken(a, expiration);
    errdefer a.free(access);
    const file = try std.Io.Dir.createFileAbsolute(std.testing.io, auth_path, .{ .permissions = .fromMode(0o600) });
    defer file.close(std.testing.io);
    const body = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt.1.test\",\"id_token\":\"\"}}", .{access});
    defer a.free(body);
    try file.writeStreamingAll(std.testing.io, body);
    return .{ .tmp = tmp, .path = auth_path, .access = access };
}

test "a token that is still good is used without an exchange" {
    const a = std.testing.allocator;
    const now = std.Io.Timestamp.now(std.testing.io, .real).toSeconds();
    var file = try testAuthFile(a, now + 3600);
    defer a.free(file.path);
    defer a.free(file.access);
    defer file.tmp.cleanup();

    const credentials = try load(a, std.testing.io, file.path, default_issuer);
    defer credentials.deinit(a);
    // The token the file holds is the one handed out: no exchange was made,
    // and the quota endpoint has no subject to send — this one carries no ID
    // token.
    try std.testing.expectEqualStrings(file.access, credentials.parsed.value.access_token);
    try std.testing.expectEqualStrings("", credentials.user_id);

    // No credential file at all is a sign-in that has to be made, not a fault.
    const missing = try std.fs.path.join(a, &.{ std.fs.path.dirname(file.path).?, "absent.json" });
    defer a.free(missing);
    try std.testing.expectError(error.GrokLoginRequired, load(a, std.testing.io, missing, default_issuer));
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
    // says; the same token in the file is that one, another is a refresh
    // someone else already made.
    try std.testing.expect(needsRefresh(a, io, good, good));
    try std.testing.expect(!needsRefresh(a, io, good, spent));
}

test "a refused exchange waits for the refresh another process already made" {
    const a = std.testing.allocator;
    const now = std.Io.Timestamp.now(std.testing.io, .real).toSeconds();
    var file = try testAuthFile(a, now + 3600);
    defer a.free(file.path);
    defer a.free(file.access);
    defer file.tmp.cleanup();

    // The file holds a token this request did not send, so it is another
    // writer's refresh: it is worth more than the refusal, and costs nothing.
    const stale = try testToken(a, now + 60);
    defer a.free(stale);
    const credentials = try awaitAnotherRefresh(a, std.testing.io, file.path, stale);
    defer credentials.deinit(a);
    try std.testing.expectEqualStrings(file.access, credentials.parsed.value.access_token);

    // The token the request sent is still the only one there is: the sign-in
    // itself is gone, which is the one thing waiting cannot fix.
    try std.testing.expectError(error.GrokLoginRequired, awaitAnotherRefresh(a, std.testing.io, file.path, file.access));
}
