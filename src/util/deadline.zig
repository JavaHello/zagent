//! An `Io` that gives every socket operation a deadline, so a client built on
//! it cannot wait on a server past one.
//!
//! `std.http` reads through whatever `Io` it is given, and the interface hands
//! the deadline down to the poll it waits in — which is the one way to bound a
//! client that has none of its own. The table is the process's own with the one
//! entry that performs socket operations replaced, so everything else behaves
//! as it did. The deadline itself is reached through a thread-local: every
//! other entry of that table expects this process's `Io` state and cannot carry
//! one of ours, and the thread that made the request is the only one that reads
//! it.
//!
//! `tools/web.zig` and the MCP HTTP transport both build their clients on this:
//! a web page that never arrives and an MCP server that takes a request and
//! says nothing must both end at the deadline they were given, not hold the
//! session for ever.
const std = @import("std");

/// What a caller that names no deadline of its own gets: long enough for a
/// slow server to answer, short enough that a silent one cannot hold a turn.
pub const default_seconds: u32 = 180;

pub const Deadline = struct {
    inner: std.Io,
    vtable: std.Io.VTable,
    expires: std.Io.Clock.Timestamp,

    threadlocal var running: ?*Deadline = null;

    /// A deadline `seconds` from now.
    pub fn init(inner: std.Io, seconds: u32) Deadline {
        return initDuration(inner, std.Io.Duration.fromSeconds(seconds));
    }

    /// A deadline one `duration` from now. A duration of `default_seconds` is
    /// what a caller with no opinion passes.
    pub fn initDuration(inner: std.Io, duration: std.Io.Duration) Deadline {
        var deadline: Deadline = .{
            .inner = inner,
            .vtable = inner.vtable.*,
            .expires = .{
                .raw = std.Io.Timestamp.addDuration(.now(inner, .awake), duration),
                .clock = .awake,
            },
        };
        deadline.vtable.operate = &operate;
        return deadline;
    }

    /// The `Io` a client is built with: this process's own, with a deadline on
    /// the operations that wait for a network. `enter` installs the deadline
    /// for the current thread until the matching `exit`.
    pub fn io(self: *Deadline) std.Io {
        return .{ .userdata = self.inner.userdata, .vtable = &self.vtable };
    }

    /// Whether the request has run out of time. An operation that ends with
    /// `error.Canceled` says only that it stopped, and this is what says why.
    pub fn passed(self: *const Deadline) bool {
        return self.expires.untilNow(self.inner).raw.nanoseconds > 0;
    }

    /// Make this deadline the one socket operations on this thread wait for.
    /// Returns the previous one, to be handed to `exit` when the request is
    /// done. Requests do not nest, so the saved outer value is only ever null.
    pub fn enter(self: *Deadline) ?*Deadline {
        const outer = running;
        running = self;
        return outer;
    }

    /// Put the deadline back that `enter` displaced.
    pub fn exit(outer: ?*Deadline) void {
        running = outer;
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        _ = userdata;
        const self = running orelse return error.Canceled;
        return switch (operation) {
            .net_read, .net_write, .net_receive, .net_send => self.inner.operateTimeout(
                operation,
                .{ .deadline = self.expires },
            ) catch |err| switch (err) {
                // The interface has no way to say "too slow" through one
                // operation, and the deadline above says it for the request.
                error.Timeout => error.Canceled,
                error.Canceled => error.Canceled,
                // A platform whose waits cannot be polled is left to block, as
                // it did before: a request that cannot be bounded still works.
                error.ConcurrencyUnavailable => self.inner.operate(operation),
            },
            else => self.inner.operate(operation),
        };
    }
};
