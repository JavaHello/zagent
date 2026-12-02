//! Formatting for the subscription usage endpoints: ChatGPT's usage windows,
//! and Grok's credit accounting. Unknown fields are ignored so backend
//! additions do not break the command.
const std = @import("std");
const Window = struct {
    used_percent: ?f64 = null,
    limit_window_seconds: ?u64 = null,
    reset_after_seconds: ?u64 = null,
};
const Limits = struct {
    allowed: ?bool = null,
    limit_reached: ?bool = null,
    primary_window: ?Window = null,
    secondary_window: ?Window = null,
};
const Quota = struct {
    plan_type: ?[]const u8 = null,
    rate_limit: ?Limits = null,
};

/// Show requested Codex settings, not a claim about the server's chosen tier.
pub fn formatCodexSettings(a: std.mem.Allocator, service_tier: ?[]const u8, reasoning_effort: ?[]const u8) ![]u8 {
    const tier = nonEmpty(service_tier) orelse "default";
    const effort = nonEmpty(reasoning_effort) orelse "default (server-selected)";
    return std.fmt.allocPrint(a, "Codex fast mode: {s} (service_tier: {s})\nreasoning_effort: {s}\n", .{
        if (std.mem.eql(u8, tier, "fast") or std.mem.eql(u8, tier, "priority")) @as([]const u8, "enabled") else "disabled",
        tier,
        effort,
    });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    if (value) |text| {
        if (text.len > 0) return text;
    }
    return null;
}

pub fn formatQuota(a: std.mem.Allocator, body: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(Quota, a, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.print("ChatGPT plan: {s}\n", .{parsed.value.plan_type orelse "unknown"});
    if (parsed.value.rate_limit) |limits| {
        if (limits.limit_reached == true or limits.allowed == false)
            try w.writeAll("Account quota: limit reached\n");
        if (limits.primary_window) |window| try writeWindow(w, "Primary", window);
        if (limits.secondary_window) |window| try writeWindow(w, "Secondary", window);
        if (limits.primary_window == null and limits.secondary_window == null)
            try w.writeAll("Account quota: usage windows unavailable\n");
    } else try w.writeAll("Account quota: unavailable in server response\n");
    return a.dupe(u8, out.written());
}

fn writeWindow(w: *std.Io.Writer, label: []const u8, window: Window) !void {
    try w.print("  {s}", .{label});
    if (window.limit_window_seconds) |seconds| try w.print(" ({d}s window)", .{seconds});
    if (window.used_percent) |used| {
        if (!std.math.isFinite(used) or used < 0 or used > 100) return error.InvalidQuotaResponse;
        try w.print(": {d:.1}% used, {d:.1}% remaining", .{ used, 100 - used });
    } else try w.writeAll(": usage unavailable");
    if (window.reset_after_seconds) |seconds|
        try w.print("; resets in {d}h {d}m {d}s", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
    try w.writeByte('\n');
}

test "Codex settings show fast mode and reasoning effort" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "fast", "priority" }) |tier| {
        const output = try formatCodexSettings(a, tier, "high");
        defer a.free(output);
        try std.testing.expect(std.mem.indexOf(u8, output, "fast mode: enabled") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, tier) != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "reasoning_effort: high\n") != null);
    }
    for ([_]?[]const u8{ null, "", "default", "flex" }) |tier| {
        const output = try formatCodexSettings(a, tier, if (tier == null) null else "");
        defer a.free(output);
        try std.testing.expect(std.mem.indexOf(u8, output, "fast mode: disabled") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "reasoning_effort: default (server-selected)\n") != null);
        if (tier) |value| {
            if (value.len > 0) try std.testing.expect(std.mem.indexOf(u8, output, value) != null);
        }
    }
}

test "quota formats both windows and ignores new fields" {
    const a = std.testing.allocator;
    const output = try formatQuota(a,
        \\{"plan_type":"plus","extra":true,"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":3661},"secondary_window":{"used_percent":100}}}
    );
    defer a.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "plus") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "25.0% used, 75.0% remaining") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "1h 1m 1s") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "100.0% used, 0.0% remaining") != null);
}

test "missing quota is unavailable rather than zero usage" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "{}", "{\"rate_limit\":{}}", "{\"rate_limit\":null}" }) |body| {
        const output = try formatQuota(a, body);
        defer a.free(output);
        try std.testing.expect(std.mem.indexOf(u8, output, "unavailable") != null);
    }
    try std.testing.expectError(error.InvalidQuotaResponse, formatQuota(a, "{\"rate_limit\":{\"primary_window\":{\"used_percent\":101}}}"));
}

/// The Grok billing backend's answer to `GET /billing?format=credits`: one
/// cent-denominated credit pool per period, beside the plan it belongs to.
/// The names are the server's own, camelCase and all.
const Cent = struct { val: i64 = 0 };
const GrokPeriod = struct {
    type: ?[]const u8 = null,
    start: ?[]const u8 = null,
    end: ?[]const u8 = null,
};
const GrokConfig = struct {
    creditUsagePercent: ?f64 = null,
    currentPeriod: ?GrokPeriod = null,
    /// The deprecated shape: a cent budget and what went out of it. Used only
    /// when `creditUsagePercent` is absent.
    monthlyLimit: ?Cent = null,
    used: ?Cent = null,
    onDemandCap: ?Cent = null,
    onDemandUsed: ?Cent = null,
    prepaidBalance: ?Cent = null,
    billingPeriodStart: ?[]const u8 = null,
    billingPeriodEnd: ?[]const u8 = null,
};
const GrokQuota = struct {
    config: ?GrokConfig = null,
    onDemandEnabled: ?bool = null,
    subscriptionTier: ?[]const u8 = null,
};

pub fn formatGrokQuota(a: std.mem.Allocator, body: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(GrokQuota, a, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    const config = parsed.value.config orelse {
        try w.writeAll("Account quota: unavailable in server response\n");
        return a.dupe(u8, out.written());
    };
    try w.print("Grok plan: {s}\n", .{parsed.value.subscriptionTier orelse "unknown"});
    if (try includedPercent(config)) |used| {
        try w.print("Included credits: {d:.1}% used, {d:.1}% remaining\n", .{ used, 100 - used });
    } else try w.writeAll("Included credits: usage unavailable\n");
    const period = config.currentPeriod;
    const start = (if (period) |p| p.start else null) orelse config.billingPeriodStart;
    const end = (if (period) |p| p.end else null) orelse config.billingPeriodEnd;
    if (start != null or end != null)
        try w.print("Period: {s} to {s}\n", .{ start orelse "?", end orelse "?" });
    if (config.onDemandUsed != null or config.onDemandCap != null) {
        try w.writeAll("On-demand:");
        if (config.onDemandUsed) |spent| {
            try w.writeByte(' ');
            try printMoney(w, spent.val);
            try w.writeAll(" used");
        }
        if (config.onDemandCap) |cap| {
            try w.writeAll(" of ");
            try printMoney(w, cap.val);
            try w.writeAll(" cap");
        }
        try w.writeByte('\n');
    }
    if (config.prepaidBalance) |balance| {
        try w.writeAll("Prepaid balance: ");
        try printMoney(w, balance.val);
        try w.writeByte('\n');
    }
    return a.dupe(u8, out.written());
}

/// What the allowance has spent as a percentage: the backend's own figure, or
/// one derived from the deprecated cent totals when that is all the answer
/// carries.
fn includedPercent(config: GrokConfig) !?f64 {
    const used = config.creditUsagePercent orelse {
        const limit = config.monthlyLimit orelse return null;
        const spent = config.used orelse return null;
        if (limit.val <= 0) return null;
        return @as(f64, @floatFromInt(spent.val)) * 100.0 / @as(f64, @floatFromInt(limit.val));
    };
    if (!std.math.isFinite(used) or used < 0 or used > 100) return error.InvalidQuotaResponse;
    return used;
}

/// A cent amount as the dollars the billing page shows.
fn printMoney(w: *std.Io.Writer, cents: i64) !void {
    try w.print("${d}.", .{@divFloor(cents, 100)});
    const fraction = @mod(cents, 100);
    if (fraction < 10) try w.writeByte('0');
    try w.print("{d}", .{fraction});
}

test "Grok quota shows the plan, the credit window and the extra balances" {
    const a = std.testing.allocator;
    const output = try formatGrokQuota(a,
        \\{"subscriptionTier":"SuperGrok Heavy","onDemandEnabled":true,"config":{"creditUsagePercent":12.5,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-06-01T00:00:00Z","end":"2026-06-08T00:00:00Z"},"onDemandCap":{"val":500},"onDemandUsed":{"val":50},"prepaidBalance":{"val":200},"extra":true}}
    );
    defer a.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "Grok plan: SuperGrok Heavy") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "12.5% used, 87.5% remaining") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Period: 2026-06-01T00:00:00Z to 2026-06-08T00:00:00Z") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "On-demand: $0.50 used of $5.00 cap") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Prepaid balance: $2.00") != null);
}

test "Grok quota derives the percentage from the deprecated cent totals" {
    const a = std.testing.allocator;
    const output = try formatGrokQuota(a,
        \\{"config":{"monthlyLimit":{"val":1000},"used":{"val":250},"billingPeriodStart":"start","billingPeriodEnd":"end"}}
    );
    defer a.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "Grok plan: unknown") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "25.0% used, 75.0% remaining") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Period: start to end") != null);
    // Nothing to say about on-demand or prepaid is left out, not printed empty.
    try std.testing.expect(std.mem.indexOf(u8, output, "On-demand") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Prepaid") == null);
}

test "missing Grok quota is unavailable rather than zero usage" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "{}", "{\"config\":null}", "{\"config\":{\"used\":{\"val\":10}}}" }) |body| {
        const output = try formatGrokQuota(a, body);
        defer a.free(output);
        if (std.mem.eql(u8, body, "{\"config\":{\"used\":{\"val\":10}}}")) {
            // A config without any figure still knows the plan and says the
            // credits are unreadable rather than inventing a number.
            try std.testing.expect(std.mem.indexOf(u8, output, "usage unavailable") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, output, "unavailable") != null);
        }
    }
    try std.testing.expectError(error.InvalidQuotaResponse, formatGrokQuota(a, "{\"config\":{\"creditUsagePercent\":101}}"));
}
