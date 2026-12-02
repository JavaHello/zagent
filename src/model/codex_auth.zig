//! ChatGPT device authorization, without a Codex executable dependency.
//!
//! The grant this issuer speaks is its own. The credential file, the JWT and
//! the rule that a refresh token is spent once live in `oauth.zig`.
const std = @import("std");
const oauth = @import("oauth.zig");
const paths = @import("../util/paths.zig");
pub const base_url = "https://chatgpt.com/backend-api/codex";

/// The Codex CLI version this client reports to the backend when
/// `AI_CODEX_CLIENT_VERSION` sets nothing else.
///
/// `/models` requires the parameter and answers only with the models whose own
/// `minimal_client_version` such a client satisfies. A stale value here does
/// not fail: the list quietly shrinks — at 0.101.0 it held one hidden
/// auto-review model — and a name picked from it is one the backend then
/// refuses with `model_not_in_accessible_catalog`. Bump this when the installed
/// CLI moves on (`codex --version`); it only affects model discovery, because
/// the request itself is sent without it.
pub const client_version = "0.172.0";
const issuer = "https://auth.openai.com";
const client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
const Tokens = struct {
    access_token: []const u8,
    refresh_token: []const u8,
    id_token: []const u8 = "",
};
pub const Credentials = struct {
    parsed: std.json.Parsed(Tokens),
    account_id: []u8,
    /// When the access token stops working, read off the token itself in the
    /// same parse that took the account. Null when the claim cannot be read,
    /// which counts as already expired — the file is read again then.
    expires_at: ?i64 = null,
    pub fn deinit(self: Credentials, a: std.mem.Allocator) void {
        self.parsed.deinit();
        a.free(self.account_id);
    }
};

/// One exchange at a time in this process.
///
/// A sub-agent holds its own credentials but shares the file with its caller,
/// and a refresh token can be spent only once: two turns refreshing at the same
/// moment would retire each other's. Whoever waits finds the new token in the
/// file instead of spending the old one.
var refresh_lock: std.Io.Mutex = .init;

pub fn path(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (paths.envValue(env, "AI_CODEX_AUTH_FILE")) |configured| return try a.dupe(u8, configured);
    // Beside the config file, so the credentials belong to the same
    // installation the rest of the Codex settings came from.
    return (try paths.configPath(a, env, "zagent/codex-auth.json")) orelse error.HomeNotSet;
}

pub fn login(a: std.mem.Allocator, io: std.Io, auth_path: []const u8) !void {
    var http: std.http.Client = .{ .allocator = a, .io = io };
    defer http.deinit();
    const start = try oauth.postJson(a, &http, issuer ++ "/api/accounts/deviceauth/usercode", .{ .client_id = client_id });
    defer a.free(start.body);
    if (start.status != .ok) return error.DeviceLoginUnavailable;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, start.body, .{});
    defer parsed.deinit();
    const id = try oauth.field(parsed.value, "device_auth_id");
    const code = oauth.field(parsed.value, "user_code") catch try oauth.field(parsed.value, "usercode");
    var seconds: i64 = 5;
    if (parsed.value.object.get("interval")) |v| {
        if (v == .string) seconds = std.fmt.parseInt(i64, v.string, 10) catch 5;
        if (v == .integer) seconds = v.integer;
    }
    seconds = std.math.clamp(seconds, 1, 60);
    const prompt = try std.fmt.allocPrint(a, "Sign in with ChatGPT\nOpen https://auth.openai.com/codex/device on any device.\nEnter code: {s}\nWaiting up to 15 minutes...\n", .{code});
    defer a.free(prompt);
    try std.Io.File.stderr().writeStreamingAll(io, prompt);
    var elapsed: i64 = 0;
    while (elapsed < 900) : (elapsed += seconds) {
        const poll = try oauth.postJson(a, &http, issuer ++ "/api/accounts/deviceauth/token", .{ .device_auth_id = id, .user_code = code });
        defer a.free(poll.body);
        if (poll.status == .forbidden or poll.status == .not_found) {
            try io.sleep(.fromMilliseconds(seconds * 1000), .awake);
            continue;
        }
        if (poll.status != .ok) return error.DeviceLoginFailed;
        const grant = try std.json.parseFromSlice(std.json.Value, a, poll.body, .{});
        defer grant.deinit();
        // The authorization-code exchange uses OAuth's form encoding.
        const exchange = try oauth.postForm(a, &http, issuer ++ "/oauth/token", &.{
            .{ "grant_type", "authorization_code" },
            .{ "client_id", client_id },
            .{ "redirect_uri", issuer ++ "/deviceauth/callback" },
            .{ "code", try oauth.field(grant.value, "authorization_code") },
            .{ "code_verifier", try oauth.field(grant.value, "code_verifier") },
        });
        defer a.free(exchange.body);
        if (exchange.status != .ok) return error.TokenExchangeFailed;
        const tokens = try std.json.parseFromSlice(Tokens, a, exchange.body, .{ .ignore_unknown_fields = true });
        defer tokens.deinit();
        try oauth.save(Tokens, a, io, auth_path, tokens.value);
        try std.Io.File.stderr().writeStreamingAll(io, "Signed in. Use AI_PROVIDER=codex.\n");
        return;
    }
    return error.DeviceLoginTimedOut;
}

/// The account a token belongs to, which the Codex backend wants beside the
/// token on every request.
fn accountOf(a: std.mem.Allocator, access_token: []const u8) ![]u8 {
    const claims = try oauth.jwt(a, access_token);
    defer claims.deinit();
    return accountFrom(a, claims);
}

/// The same account, out of claims the caller has already parsed.
fn accountFrom(a: std.mem.Allocator, claims: std.json.Parsed(std.json.Value)) ![]u8 {
    if (claims.value != .object) return error.InvalidToken;
    const auth = claims.value.object.get("https://api.openai.com/auth") orelse return error.InvalidToken;
    return a.dupe(u8, try oauth.field(auth, "chatgpt_account_id"));
}

/// The credentials out of tokens read from the file. `claims` is the parse
/// of the access token the caller already made for its expiration; when it
/// has none — a token that was just refreshed — it is parsed here, once.
fn credentialsOf(a: std.mem.Allocator, tokens: std.json.Parsed(Tokens), claims: ?std.json.Parsed(std.json.Value)) !Credentials {
    errdefer tokens.deinit();
    const parsed = claims orelse try oauth.jwt(a, tokens.value.access_token);
    defer if (claims == null) parsed.deinit();
    return .{
        .parsed = tokens,
        .account_id = try accountFrom(a, parsed),
        .expires_at = oauth.expirationOf(parsed),
    };
}

/// Exchange the refresh token for a new pair, and save it.
///
/// `error.RefreshRejected` is the server refusing the grant itself, which no
/// further attempt with the same token can repair.
fn refreshTokens(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, current: Tokens) !std.json.Parsed(Tokens) {
    var http: std.http.Client = .{ .allocator = a, .io = io };
    defer http.deinit();
    const reply = try oauth.postJson(a, &http, issuer ++ "/oauth/token", .{
        .grant_type = "refresh_token",
        .client_id = client_id,
        .refresh_token = current.refresh_token,
    });
    defer a.free(reply.body);
    if (reply.status != .ok) return error.RefreshRejected;
    const value = try std.json.parseFromSlice(std.json.Value, a, reply.body, .{});
    defer value.deinit();
    const updated = Tokens{
        .access_token = try oauth.field(value.value, "access_token"),
        // A rotated grant comes with a new refresh token; one that does not
        // still leaves the old token as the one to use next time.
        .refresh_token = oauth.field(value.value, "refresh_token") catch current.refresh_token,
        .id_token = oauth.field(value.value, "id_token") catch current.id_token,
    };
    try oauth.save(Tokens, a, io, auth_path, updated);
    return oauth.duplicate(Tokens, a, updated);
}

const Ctx = struct {
    pub fn refresh(_: @This(), a: std.mem.Allocator, io: std.Io, auth_path: []const u8, current: Tokens) !std.json.Parsed(Tokens) {
        return refreshTokens(a, io, auth_path, current);
    }
    pub fn wrap(_: @This(), a: std.mem.Allocator, tokens: std.json.Parsed(Tokens), claims: ?std.json.Parsed(std.json.Value)) !Credentials {
        return credentialsOf(a, tokens, claims);
    }
};

pub fn load(a: std.mem.Allocator, io: std.Io, auth_path: []const u8) !Credentials {
    return oauth.resolve(Tokens, Credentials, &refresh_lock, a, io, auth_path, null, error.CodexLoginRequired, Ctx{});
}

/// Replace an access token the backend has just rejected with a fresh one.
///
/// `rejected` is the token the failed request carried. A token the server
/// refuses while its clock still says it is valid usually means the same
/// sign-in was refreshed by another turn, so the file is read again before the
/// refresh token is spent: whoever refreshed it last has already written out
/// the token to use.
pub fn refresh(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, rejected: []const u8) !Credentials {
    return oauth.resolve(Tokens, Credentials, &refresh_lock, a, io, auth_path, rejected, error.CodexLoginRequired, Ctx{});
}

pub const logout = oauth.logout;

fn awaitAnotherRefresh(a: std.mem.Allocator, io: std.Io, auth_path: []const u8, sent: []const u8) !Credentials {
    return oauth.awaitReplacement(Tokens, Credentials, a, io, auth_path, sent, error.CodexLoginRequired, Ctx{});
}

test "the account and its expiration are read from the access token" {
    const a = std.testing.allocator;
    const payload =
        \\{"exp":1700000000,"https://api.openai.com/auth":{"chatgpt_account_id":"acct_1"}}
    ;
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(encoded);
    _ = encoder.encode(encoded, payload);
    const token = try std.fmt.allocPrint(a, "header.{s}.signature", .{encoded});
    defer a.free(token);

    const claims = try oauth.jwt(a, token);
    defer claims.deinit();
    try std.testing.expectEqual(@as(?i64, 1700000000), oauth.expirationOf(claims));
    const account = try accountOf(a, token);
    defer a.free(account);
    try std.testing.expectEqualStrings("acct_1", account);

    // A token whose claims cannot be read belongs to no account. The shared
    // clock treats that same token as expired, so it is refreshed instead of
    // being sent.
    try std.testing.expectError(error.InvalidToken, accountOf(a, "not-a-token"));
    try std.testing.expect(oauth.needsRefresh(a, std.testing.io, "not-a-token", null));
}

/// A signed-looking token that carries an expiration and an account, which is
/// all this module reads before it sends one.
fn testToken(a: std.mem.Allocator, expiration: i64) ![]u8 {
    const payload = try std.fmt.allocPrint(a, "{{\"exp\":{d},\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"acct_1\"}}}}", .{expiration});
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
    const auth_path = try std.fs.path.join(a, &.{ directory, "codex-auth.json" });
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

    const credentials = try load(a, std.testing.io, file.path);
    defer credentials.deinit(a);
    // The token the file holds is the one handed out: no exchange was made,
    // and the account the backend needs came with it.
    try std.testing.expectEqualStrings(file.access, credentials.parsed.value.access_token);
    try std.testing.expectEqualStrings("acct_1", credentials.account_id);

    // No credential file at all is a sign-in that has to be made, not a fault.
    const missing = try std.fs.path.join(a, &.{ std.fs.path.dirname(file.path).?, "absent.json" });
    defer a.free(missing);
    try std.testing.expectError(error.CodexLoginRequired, load(a, std.testing.io, missing));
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
    try std.testing.expectError(error.CodexLoginRequired, awaitAnotherRefresh(a, std.testing.io, file.path, file.access));
}
