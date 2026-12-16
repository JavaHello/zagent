//! Full-screen conversation layout.
//!
//! The interactive session takes the terminal over: the conversation scrolls in
//! a region at the top and the input line stays at the bottom, where the eye
//! expects it. The alternate screen is used, so the shell's own scrollback is
//! handed back unchanged when zagent exits, and a suspended zagent (Ctrl-Z) can
//! give the terminal back to the shell and take it again when it resumes.
//!
//! Everything written to the log is kept in `transcript`. A terminal cannot be
//! asked what is on it, and the layout changes whenever the input grows or the
//! window is resized; the bytes that produced the screen are the only way to
//! draw it again, which is what Ctrl-Z resume and the growing input rely on.
//!
//! The bottom rows are reserved all the time, not only while the prompt is
//! being edited. Answers stream above them, so the prompt never moves and no
//! answer is hidden under it.

const std = @import("std");
const builtin = @import("builtin");
const term = @import("term.zig");

const ansi = @import("../util/style.zig");
const escapes = @import("../util/terminal/ansi.zig");
const RESET = ansi.RESET;
const HIDE_CURSOR = ansi.HIDE_CURSOR;
const SHOW_CURSOR = ansi.SHOW_CURSOR;
const SAVE_CURSOR = ansi.SAVE_CURSOR;
const RESTORE_CURSOR = ansi.RESTORE_CURSOR;
/// Back to the log's end with that position kept saved.
///
/// A restore hands back what a save recorded, but not every terminal keeps
/// the record afterwards: some hold saves as a stack and pop them, so a
/// second restore with no save in between comes back at the home position
/// and the bytes meant for the log land over the top of it. Every restore
/// that returns to the log end saves it again — on the single-slot terminals
/// this normally runs on, the pair is just the restore.
const RETURN_TO_LOG = RESTORE_CURSOR ++ SAVE_CURSOR;
const SYNC_BEGIN = ansi.SYNC_BEGIN;
const SYNC_END = ansi.SYNC_END;
const ALT_ON = ansi.ALT_ON;
const ALT_OFF = ansi.ALT_OFF;
/// Everything this program put on the terminal, taken back in one write: the
/// frame state, the cursor, the bracketed-paste and keyboard-protocol modes
/// the editor turns on while it reads a line — its `defer`s never run on the
/// `_exit` a signal handler ends in — and the alternate screen with its mouse
/// modes. Without the two modes in here a shell that inherits the terminal
/// wraps whatever is pasted into it in `ESC[200~`. The title is restored
/// alongside it, one pop per push, see `term.takeTitleRestore`.
const HAND_BACK = SYNC_END ++ RESET ++ ansi.RESET_SCROLL_REGION ++ SHOW_CURSOR ++
    ansi.PASTE_OFF ++ ansi.KEYS_OFF ++ ALT_OFF;
/// Re-pushing the title after a suspend popped it: the shell's title goes on
/// the stack so the pop owed at the end matches it, and the name stands in for
/// the activity until the next update writes the full title again.
const RETAKE_TITLE = ansi.SAVE_TITLE ++ ansi.TITLE_PREFIX ++ "zagent" ++ ansi.OSC_END;
const selection = @import("selection.zig");

/// How much conversation history the screen keeps for redrawing. A terminal
/// cannot be asked what it holds, so the bytes that drew the log are what a
/// repaint works from; the oldest ones are dropped rather than kept for the
/// whole life of a long-running session.
pub const max_transcript_bytes: usize = 8 * 1024 * 1024;

/// Rows the live thinking panel takes above the prompt. One on purpose: it is
/// a window onto reasoning that is still being written, not a transcript, and
/// the row it takes is a row the conversation gives up while it is open. The
/// newest row of the thought is the one shown, so the panel reads as a single
/// line that scrolls under the model's pen.
pub const thinking_panel_rows: usize = 1;

/// How much reasoning text the panel keeps to scroll through. Only the last
/// panelful is ever visible, so a bounded tail is all a long thought costs.
const thinking_capacity_bytes: usize = 4096;

/// How long the panel stays once the answer has begun. The reasoning is what
/// led to the answer, and its last rows are worth reading before the rows go
/// back to the conversation.
pub const thinking_linger_ms: i64 = 3000;

/// The panel's left margin, so what the model is thinking lines up with the
/// conversation it is thinking about.
const thinking_indent = "  ";

/// How often a drag may repaint the viewport. Motion reports arrive per cell
/// the pointer crosses, and every repaint redraws the whole viewport, so the
/// highlight is drawn at about the rate a display can show it and no faster.
const drag_frame_ms: i64 = 16;

const sanitize = @import("../util/terminal/sanitize.zig");

pub const Screen = struct {
    pub const prompt = ansi.BOLD ++ ansi.GREEN ++ "❯" ++ RESET ++ " ";

    pub fn showWaiting(self: *Screen, line: []const u8) void {
        self.waiting += 1;
        var w = std.Io.Writer.fixed(&self.preview);
        sanitize.writeOnOneLine(&w, line) catch {};
        self.preview_len = w.buffered().len;
        while (self.preview_len > 0 and !std.unicode.utf8ValidateSlice(self.preview[0..self.preview_len])) self.preview_len -= 1;
        self.status_dirty = true;
    }

    pub fn clearWaiting(self: *Screen) void {
        self.waiting = 0;
        self.preview_len = 0;
        self.status_dirty = true;
    }

    fn writeInput(w: *std.Io.Writer, line: []const u8) !void {
        try w.writeAll(prompt);
        try sanitize.writeSanitized(w, line);
        try w.writeByte('\n');
    }

    pub fn echoInput(self: *Screen, line: []const u8) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        try writeInput(&aw.writer, line);
        try self.writeLog(aw.written());
    }

    pub fn dispatchWaiting(self: *Screen, lines: []const []u8) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        for (lines) |line| try writeInput(&aw.writer, line);
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        try self.queued.appendSlice(self.allocator, aw.written());
        self.dispatched += lines.len;
    }

    // Only the foreground writes the preview. The worker acknowledges lines
    // under queue_mutex, together with their transcript bytes.
    waiting: usize = 0,
    preview: [512]u8 = undefined,
    preview_len: usize = 0,
    dispatched: usize = 0,
    allocator: std.mem.Allocator,
    io: std.Io,
    out: std.Io.File,
    /// Use tmux's native clipboard command rather than application OSC 52,
    /// which the default `set-clipboard external` deliberately ignores.
    tmux_env: ?*const std.process.Environ.Map = null,
    /// False for a run whose output is not a terminal. Every method then does
    /// nothing, so callers do not have to ask before writing.
    active: bool,
    /// The bytes that drew the log, in the order they were written.
    transcript: std.ArrayList(u8) = .empty,
    /// Where each row of the transcript starts, laid out at the current width.
    ///
    /// A terminal cannot be asked what it holds, so a mouse report, a wheel
    /// event or a tick that follows the log needs the row starts of the whole
    /// conversation. Scanning all of it for each of them is what made the cost
    /// of the screen grow with the conversation, so the scan is kept between
    /// frames and picks up at the byte it stopped on.
    row_starts: Rows = .{},
    rows: usize = 24,
    cols: usize = 80,
    /// Rows kept clear at the bottom for the editor and its popup. Never zero
    /// while active: the prompt is always at the bottom.
    input_rows: usize = 1,
    /// Question dock above the status bar, separate from the editor below it.
    question_rows: usize = 0,
    /// The log has to be drawn again before the next write.
    dirty: bool = true,
    /// Something has been written to the screen since the last caller asked.
    /// The question dock needs to know: a repaint moves the terminal's cursor
    /// away from the caret the form put it on, and only drawing the form again
    /// puts it back.
    painted: bool = false,
    /// Transcript bytes already painted; queued output can extend the log
    /// without clearing it when following the newest output.
    rendered_len: usize = 0,
    status_dirty: bool = false,
    /// The editor already owns a synchronized frame during its layout callback.
    /// DEC synchronized updates are a boolean mode, not a nesting counter.
    editor_frame: bool = false,
    scroll_rows: usize = 0,
    /// Transcript bytes above the point Ctrl+L scrolled the view to. Clearing
    /// the screen hides the conversation; it does not delete it, and scrolling
    /// up into the history draws the rows above this point again.
    cleared_bytes: usize = 0,
    buffered: bool = false,
    queued: std.ArrayList(u8) = .empty,
    rewind_lines: usize = 0,
    queue_mutex: std.Io.Mutex = .init,
    progress: [256]u8 = undefined,
    progress_len: usize = 0,
    pending_progress: [256]u8 = undefined,
    pending_progress_len: usize = 0,
    progress_changed: bool = false,
    /// Rows reserved above the prompt for the live thinking panel, zero when
    /// nothing is being narrated. Read through `thinkingRows`, which clamps it
    /// to what the window can spare.
    thinking_rows: usize = 0,
    /// The reasoning text as it is drawn. Only the tail is kept.
    thinking: std.ArrayList(u8) = .empty,
    /// What `thinking` holds, counted by changes: the wrapped rows below are
    /// good only for the text they were wrapped from.
    thinking_version: u64 = 0,
    /// The rows `thinking` wraps to at the panel's width, kept between
    /// repaints. The panel is redrawn on every poll tick while the model
    /// thinks, and the text between arrivals of new reasoning does not change.
    /// The line slices point into `thinking.items` and are dropped by the next
    /// change to that text.
    thinking_wrapped: std.ArrayList([]const u8) = .empty,
    thinking_wrapped_version: u64 = 0,
    thinking_wrapped_width: usize = 0,
    /// Where a worker publishes reasoning as it arrives. The foreground moves
    /// it into `thinking` and draws it, the way the progress line is published:
    /// a worker never writes to the terminal itself.
    pending_thinking: std.ArrayList(u8) = .empty,
    /// Rows the worker asked for, applied by the next drain.
    pending_thinking_rows: usize = 0,
    thinking_dirty: bool = false,
    /// When a close asked for with a delay was requested, and how long it may
    /// wait. The foreground performs it: the worker that asked is still
    /// streaming the answer it began with.
    thinking_close_started: ?std.Io.Timestamp = null,
    thinking_close_delay_ms: i64 = 0,
    /// Completed thinking duration shown in the status bar, never the log.
    thinking_summary: [128]u8 = undefined,
    thinking_summary_len: usize = 0,
    thinking_summary_changed: bool = false,
    /// The finished turn's duration, shown beside the thinking summary until
    /// the next query starts. Never the log either: the transcript already
    /// has the full accounting line.
    turn_summary: [64]u8 = undefined,
    turn_summary_len: usize = 0,
    turn_summary_changed: bool = false,
    anchor: ?usize = null,
    anchor_end: usize = 0,
    selection_start: usize = 0,
    selection_end: usize = 0,
    dragging: bool = false,
    /// The last cell the pointer was reported over. A scroll while the button
    /// is still down moves rows under a pointer that has not moved, and the
    /// selection's far end follows it onto the rows that arrive.
    pointer_x: usize = 1,
    pointer_y: usize = 1,
    /// When the drag last repainted the viewport, so a flood of motion reports
    /// cannot ask for more frames than the screen can show.
    drag_drawn_at: ?std.Io.Timestamp = null,
    notice: [128]u8 = undefined,
    notice_len: usize = 0,
    notice_started: ?std.Io.Timestamp = null,

    /// The transcript bytes a cell of the log area covers: where the glyph
    /// under the pointer begins and where it ends, so a selection always takes
    /// whole glyphs.
    const Cell = struct { start: usize, end: usize };

    fn cellAt(self: *Screen, x: usize, y: usize) !Cell {
        const rows = try self.logRows();
        const end_row = self.followEnd(rows) -| @min(self.scroll_rows, self.scrollLimit(rows));
        const first = end_row -| self.logBottom();
        const row = @min(first + @min(y, self.logBottom()) - 1, @min(end_row, rows.len) -| 1);
        const begin = rows[row];
        const end = if (row + 1 < rows.len) rows[row + 1] else self.transcript.items.len;
        const line = self.transcript.items[begin..end];
        return .{
            .start = begin + selection.offset(line, x - 1, false),
            .end = begin + selection.offset(line, x - 1, true),
        };
    }

    /// Grow the selection to span the anchor and the cell, whichever side of
    /// the anchor the pointer has landed on. Says whether anything moved.
    fn grow(self: *Screen, anchor: usize, anchor_end: usize, cell: Cell) bool {
        const start = @min(anchor, cell.start);
        const stop = @max(anchor_end, cell.end);
        const moved = start != self.selection_start or stop != self.selection_end;
        self.selection_start = start;
        self.selection_end = stop;
        return moved;
    }

    pub fn mouse(self: *Screen, report: []const u8) !void {
        if (!self.active) return;
        const m = selection.parse(report) orelse return;
        // Only the left button selects — its presses, drags and releases. A
        // wheel belongs to `scroll`, and Alt/Ctrl select nothing, though a
        // drag already under way goes on whatever the pointer carries, so
        // pressing a key mid-drag cannot strand it.
        if (m.wheel or m.button != 0) return;
        const press = !m.release and !m.motion;
        if (press and (m.alt or m.ctrl)) return;
        if (m.y > self.logBottom() and !self.dragging) return;
        self.pointer_x = m.x;
        self.pointer_y = m.y;
        const cell = try self.cellAt(m.x, m.y);
        if (press) {
            // Shift+press is the standard way to grow a selection — every
            // text view keeps the end where the selection began (its anchor)
            // and moves the other end to the pointer — so text that scrolling
            // brought into view joins what is already marked: select, scroll,
            // Shift+press where the text ends. Without Shift the press begins
            // a new selection here.
            if (m.shift) {
                if (self.anchor) |anchor| {
                    _ = self.grow(anchor, self.anchor_end, cell);
                    self.dragging = true;
                    self.drag_drawn_at = null;
                    self.dirty = true;
                    return;
                }
            }
            self.anchor = cell.start;
            self.anchor_end = cell.end;
            self.selection_start = cell.start;
            self.selection_end = cell.start;
            self.dragging = true;
            self.drag_drawn_at = null;
        } else if (self.dragging) {
            const anchor = self.anchor orelse return;
            // A click without motion is not a selection.
            if (cell.start != anchor or self.selection_end != self.selection_start) {
                const moved = self.grow(anchor, self.anchor_end, cell);
                // The highlight follows the pointer rather than appearing once
                // it lets go: a drag with nothing marked is a drag the user
                // cannot aim. The viewport is repainted at most once per frame
                // it can show — each redraw repaints the whole of it, and
                // reports arrive for every cell the pointer crosses — and the
                // release always draws the whole selection before copying it.
                if (!m.release and !(moved and self.dragFrameDue())) return;
            }
            if (m.release) {
                self.dragging = false;
                if (self.selection_end > self.selection_start) try self.copySelection();
            }
        } else return;
        self.dirty = true;
    }

    /// Whether a drag may repaint now, recording the frame as drawn.
    fn dragFrameDue(self: *Screen) bool {
        const now = std.Io.Timestamp.now(self.io, .awake);
        if (self.drag_drawn_at) |drawn| {
            if (drawn.durationTo(now).toMilliseconds() < drag_frame_ms) return false;
        }
        self.drag_drawn_at = now;
        return true;
    }

    fn copySelection(self: *Screen) !void {
        const plain = try selection.plain(self.allocator, self.transcript.items[self.selection_start..self.selection_end]);
        defer self.allocator.free(plain);
        if (plain.len == 0) return;
        if (self.tmux_env) |env| {
            self.copyViaTmux(env, plain) catch {
                const message = "复制失败：tmux 剪贴板写入失败";
                @memcpy(self.notice[0..message.len], message);
                self.notice_len = message.len;
                self.notice_started = std.Io.Timestamp.now(self.io, .awake);
                return;
            };
        } else {
            try self.copyViaOsc52(plain);
        }
        const count = try std.unicode.utf8CountCodepoints(plain);
        const message = try std.fmt.bufPrint(&self.notice, "已请求复制 {d} 个字符", .{count});
        self.notice_len = message.len;
        self.notice_started = std.Io.Timestamp.now(self.io, .awake);
    }

    fn copyViaOsc52(self: *Screen, plain: []const u8) !void {
        const encoder = std.base64.standard.Encoder;
        const encoded = try self.allocator.alloc(u8, encoder.calcSize(plain.len));
        defer self.allocator.free(encoded);
        _ = encoder.encode(encoded, plain);
        // OSC 52 has no success acknowledgement; terminal permissions still apply.
        try self.out.writeStreamingAll(self.io, ansi.CLIPBOARD_PREFIX);
        try self.out.writeStreamingAll(self.io, encoded);
        try self.out.writeStreamingAll(self.io, ansi.OSC_END);
    }

    fn copyViaTmux(self: *Screen, env: *const std.process.Environ.Map, plain: []const u8) !void {
        // stdin preserves arbitrary UTF-8/newlines without shell quoting, argv
        // size limits, or temporary files. -w asks tmux itself to send OSC 52
        // to its client, even with set-clipboard=external and passthrough off.
        var child = try std.process.spawn(self.io, .{
            .argv = &.{ "tmux", "load-buffer", "-w", "-" },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(self.io);
        try child.stdin.?.writeStreamingAll(self.io, plain);
        child.stdin.?.close(self.io);
        child.stdin = null;
        const result = try child.wait(self.io);
        if (!result.success()) return error.TmuxClipboardFailed;
    }

    /// Workers publish a transient line; only the foreground draws it.
    pub fn setProgress(self: *Screen, line: []const u8) void {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        const len = @min(line.len, self.pending_progress.len);
        @memcpy(self.pending_progress[0..len], line[0..len]);
        self.pending_progress_len = len;
        self.progress_changed = true;
    }

    /// Publish the chain of thought as it is streamed, opening the panel it is
    /// shown in. Called from the request's own thread, so it only appends to a
    /// buffer; the foreground wraps and draws it.
    ///
    /// Control characters are dropped: the text is the model's, and a stray
    /// escape sequence in it would move the cursor the layout depends on.
    pub fn publishThinking(self: *Screen, delta: []const u8) void {
        if (!self.active or delta.len == 0) return;
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        // Reasoning that arrives while a close is pending belongs to a new
        // thought and takes the panel over: the delayed close is called off
        // rather than pulling the rows out from under it.
        self.thinking_close_started = null;
        self.thinking_summary_len = 0;
        self.thinking_summary_changed = true;
        for (delta) |byte| {
            if (byte < 0x20 and byte != '\n') {
                if (byte == '\t') self.pending_thinking.appendSlice(self.allocator, "    ") catch return;
                continue;
            }
            self.pending_thinking.append(self.allocator, byte) catch return;
        }
        // The panel only ever shows its last rows, so the buffer keeps a tail
        // and no more.
        trimThinking(&self.pending_thinking);
        self.pending_thinking_rows = thinking_panel_rows;
    }

    /// Clear the previous turn's durations before a new query starts.
    pub fn clearSummaries(self: *Screen) void {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        self.thinking_summary_len = 0;
        self.thinking_summary_changed = true;
        self.turn_summary_len = 0;
        self.turn_summary_changed = true;
    }

    /// Keep the finished turn's duration in the status bar. Called from the
    /// worker at the end of the turn; only the foreground draws it, the way
    /// the progress line and the thinking summary are handled.
    pub fn setTurnSummary(self: *Screen, summary: []const u8) void {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        const len = @min(summary.len, self.turn_summary.len);
        @memcpy(self.turn_summary[0..len], summary[0..len]);
        self.turn_summary_len = len;
        self.turn_summary_changed = true;
    }

    /// Close the panel now, keeping the completed duration in the status bar.
    pub fn hideThinking(self: *Screen) void {
        if (!self.active) return;
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        self.thinking_close_started = null;
        self.thinking_close_delay_ms = 0;
        self.pending_thinking_rows = 0;
        self.pending_thinking.clearRetainingCapacity();
    }

    /// Show the duration in the status bar now, then close the panel later.
    ///
    /// The close is timed by the foreground, which is the only side that is not
    /// busy: the answer is streaming on the thread that asked for this.
    pub fn scheduleThinkingClose(self: *Screen, summary: []const u8) void {
        self.scheduleThinkingCloseAfter(summary, thinking_linger_ms);
    }

    fn scheduleThinkingCloseAfter(self: *Screen, summary: []const u8, delay_ms: i64) void {
        if (!self.active) return;
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        const len = @min(summary.len, self.thinking_summary.len);
        @memcpy(self.thinking_summary[0..len], summary[0..len]);
        self.thinking_summary_len = len;
        self.thinking_summary_changed = true;
        self.thinking_close_delay_ms = delay_ms;
        self.thinking_close_started = std.Io.Timestamp.now(self.io, .awake);
    }

    /// Perform a close with the queue mutex held; the status survives it.
    fn settleThinkingLocked(self: *Screen) void {
        self.thinking_close_started = null;
        self.thinking_close_delay_ms = 0;
        self.pending_thinking_rows = 0;
        self.thinking_rows = 0;
        self.thinking.clearRetainingCapacity();
        self.thinking_version += 1;
        self.pending_thinking.clearRetainingCapacity();
        self.thinking_dirty = false;
        self.dirty = true;
    }

    /// The rows the transcript is drawn on.
    ///
    /// The screen is laid out from the transcript, so this is what a mouse
    /// report, a wheel event and every tick that follows the log read. Only
    /// the bytes appended since the last call are scanned; a width change or a
    /// trim of the oldest lines lays the whole conversation out again.
    fn logRows(self: *Screen) ![]const usize {
        _ = try self.row_starts.of(self.allocator, self.transcript.items, self.cols);
        return self.row_starts.starts.items;
    }

    /// The bottom edge of the followed view, in transcript rows.
    ///
    /// Ctrl+L scrolls the rows on the screen out of view the way a terminal's
    /// own clear hands its screen to the scrollback: they stay above the
    /// screen instead of being deleted, and what arrives after the clear lands
    /// on the blank page below them. The followed view ends at the bottom of
    /// that page — one screenful below the clear point — so a page up lands on
    /// the screen that was just cleared and further scrolling walks up the
    /// history. A clear point that holds no row back (the conversation has
    /// grown past it) leaves the view ending with the conversation as usual.
    fn followEnd(self: *const Screen, offsets: []const usize) usize {
        const cut = cutRow(offsets, self.cleared_bytes);
        return if (cut > offsets.len -| self.logBottom()) cut + self.logBottom() else offsets.len;
    }

    /// How far the view may scroll up: its bottom edge stops at the top of the
    /// conversation and never above it.
    fn scrollLimit(self: *const Screen, offsets: []const usize) usize {
        return self.followEnd(offsets) -| @min(self.logBottom(), offsets.len);
    }

    /// The first row that starts at or after the clear point. The rows above
    /// it were on the screen when it was cleared.
    fn cutRow(offsets: []const usize, cleared_bytes: usize) usize {
        return std.sort.lowerBound(usize, offsets, cleared_bytes, struct {
            fn order(context: usize, item: usize) std.math.Order {
                return std.math.order(context, item);
            }
        }.order);
    }

    /// Drop the oldest text once the transcript outgrows its bound, at a line
    /// boundary when the tail leaves one. Everything that points into the
    /// transcript moves with it; a selection or drag whose text was dropped
    /// collapses instead of pointing at bytes that are gone. The screen is
    /// repainted from what is left.
    fn trimTranscript(self: *Screen) void {
        if (self.transcript.items.len <= max_transcript_bytes) return;
        // Keep the newest part, and cut on a line boundary so a repaint never
        // shows half a line as though it had been written that way. With no
        // boundary in the tail (one very long line, a compressed JSON
        // payload), or one only at the very end, no cut on a boundary keeps
        // any text: the midpoint is the fallback, because dropping everything
        // would leave the screen no conversation to repaint from.
        const from = self.transcript.items.len - max_transcript_bytes / 2;
        const newline = std.mem.indexOfScalarPos(u8, self.transcript.items, from, '\n');
        const cut = if (newline) |at| at + 1 else from;
        const dropped = if (cut < self.transcript.items.len) cut else from;
        if (dropped == 0) return;
        const rest = self.transcript.items.len - dropped;
        std.mem.copyForwards(u8, self.transcript.items[0..rest], self.transcript.items[dropped..]);
        self.transcript.shrinkRetainingCapacity(rest);
        self.rendered_len = self.rendered_len -| dropped;
        self.cleared_bytes = self.cleared_bytes -| dropped;
        self.selection_start = self.selection_start -| dropped;
        self.selection_end = self.selection_end -| dropped;
        if (self.anchor) |anchor| self.anchor = anchor -| dropped;
        self.anchor_end = self.anchor_end -| dropped;
        // The rows were laid out against byte positions that have moved.
        self.row_starts.invalidate();
        self.dirty = true;
    }

    pub fn drain(self: *Screen) !bool {
        // Keep the viewport stable while the pointer is selecting streamed text.
        if (self.dragging) return false;
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        const old_bottom = self.logBottom();
        var changed = self.progress_changed or self.thinking_summary_changed or self.turn_summary_changed;
        if (self.dispatched != 0) {
            self.waiting -|= self.dispatched;
            self.dispatched = 0;
            if (self.waiting == 0) self.clearWaiting();
            self.status_dirty = true;
            changed = true;
        }
        if (self.thinking_summary_changed) {
            self.status_dirty = true;
            self.thinking_summary_changed = false;
        }
        if (self.turn_summary_changed) {
            self.status_dirty = true;
            self.turn_summary_changed = false;
        }
        if (self.notice_started) |started| {
            if (started.untilNow(self.io, .awake).toMilliseconds() >= 3000) {
                self.notice_len = 0;
                self.notice_started = null;
                self.status_dirty = true;
                changed = true;
            }
        }
        if (self.progress_changed) {
            self.progress_len = self.pending_progress_len;
            @memcpy(self.progress[0..self.progress_len], self.pending_progress[0..self.progress_len]);
            self.progress_changed = false;
            self.status_dirty = true;
        }
        // A close the worker asked for happens here, on the only side that is
        // not writing the answer.
        if (self.thinking_close_started) |started| {
            if (started.untilNow(self.io, .awake).toMilliseconds() >= self.thinking_close_delay_ms) {
                self.settleThinkingLocked();
                changed = true;
            }
        }
        // The published reasoning is taken before the height is compared: a
        // panel that opened or closed moves the log's bottom row, which is what
        // makes the next layout draw the whole conversation again.
        if (self.pending_thinking_rows != self.thinking_rows) {
            self.thinking_rows = self.pending_thinking_rows;
            if (self.thinking_rows == 0) {
                self.thinking.clearRetainingCapacity();
                self.thinking_version += 1;
            }
            changed = true;
        }
        if (self.pending_thinking.items.len > 0) {
            self.thinking.appendSlice(self.allocator, self.pending_thinking.items) catch {};
            self.pending_thinking.clearRetainingCapacity();
            trimThinking(&self.thinking);
            self.thinking_version += 1;
            self.thinking_dirty = true;
            changed = true;
        }
        if (old_bottom != self.logBottom()) self.dirty = true;
        if (self.queued.items.len == 0) return changed;
        if (self.rewind_lines != 0) {
            var remaining = self.rewind_lines;
            const tail = beforeLines(self.transcript.items, &remaining);
            self.rewind_lines = 0;
            if (remaining == 0) {
                self.transcript.shrinkRetainingCapacity(tail);
                self.cleared_bytes = @min(self.cleared_bytes, tail);
                self.selection_start = @min(self.selection_start, tail);
                self.selection_end = @min(self.selection_end, tail);
                self.row_starts.invalidate();
                self.rendered_len = @min(self.rendered_len, tail);
                self.dirty = true;
            }
        }
        const old_follow = if (self.scroll_rows > 0) self.followEnd(try self.logRows()) else 0;
        try self.transcript.appendSlice(self.allocator, self.queued.items);
        if (self.scroll_rows > 0) {
            // Only the bytes just appended are scanned here: the rows above
            // them were laid out when they arrived. The viewport keeps the
            // bottom edge it was scrolled to: rows appended below the followed
            // view make the page under it longer, while rows that push the
            // followed edge up take the view with them.
            const follow = self.followEnd(try self.logRows());
            self.scroll_rows += follow -| old_follow;
        }
        self.queued.clearRetainingCapacity();
        self.trimTranscript();
        // A scrolled/selected viewport must be reconstructed, not appended to.
        if (self.scroll_rows > 0 or self.selection_end > self.selection_start) {
            self.dirty = true;
        }
        return true;
    }

    /// Wheel events advance a few visual rows; keyboard paging keeps its
    /// viewport-sized step. Wrapped lines count as separate visual rows.
    ///
    /// Scrolling moves the view under the text, never the selection: what a
    /// drag marked stays marked, and a button still down goes on selecting
    /// whatever the scroll has just brought under the pointer. A copy that
    /// outgrew the screen is made in passes — select, scroll, extend — the
    /// standard Shift+click extension every text view offers.
    pub fn scroll(self: *Screen, up: bool, page: bool) !void {
        _ = try self.drain();
        const step = if (page) @max(@as(usize, 1), self.logBottom() -| 1) else 3;
        const total = try self.logRows();
        const limit = self.scrollLimit(total);
        self.scroll_rows = if (up) @min(limit, self.scroll_rows +| step) else self.scroll_rows -| step;
        if (self.dragging) {
            if (self.anchor) |anchor| {
                _ = self.grow(anchor, self.anchor_end, try self.cellAt(self.pointer_x, self.pointer_y));
            }
        }
        self.dirty = true;
    }

    /// A submitted input resumes following output, even when viewing history.
    /// Reset before draining so pending output cannot re-anchor the viewport.
    pub fn followLatest(self: *Screen) void {
        if (self.scroll_rows != 0 or self.anchor != null or self.selection_start != self.selection_end or self.dragging)
            self.dirty = true;
        self.scroll_rows = 0;
        self.anchor = null;
        self.anchor_end = 0;
        self.selection_start = 0;
        self.selection_end = 0;
        self.dragging = false;
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, active: bool) Screen {
        return .{
            .allocator = allocator,
            .io = io,
            .out = std.Io.File.stdout(),
            .active = active,
        };
    }

    pub fn deinit(self: *Screen) void {
        if (self.active) self.leave();
        self.transcript.deinit(self.allocator);
        self.row_starts.deinit(self.allocator);
        self.queued.deinit(self.allocator);
        self.thinking.deinit(self.allocator);
        self.thinking_wrapped.deinit(self.allocator);
        self.pending_thinking.deinit(self.allocator);
    }

    pub fn isActive(self: *const Screen) bool {
        return self.active;
    }

    /// Take the terminal over and start with a blank screen.
    pub fn enter(self: *Screen) !void {
        if (!self.active) return;
        _ = self.refreshSize();
        self.syncSignals();
        if (builtin.os.tag != .windows) {
            handler_termios = std.posix.tcgetattr(self.out.handle) catch null;
        }
        try self.out.writeStreamingAll(self.io, ALT_ON ++ HIDE_CURSOR ++ ansi.HOME_POSITION ++ ansi.CLEAR_SCREEN_END ++ SHOW_CURSOR);
        self.dirty = true;
        installSignals();
    }

    /// Give the terminal back exactly as it was found.
    pub fn leave(self: *Screen) void {
        if (!self.active) return;
        uninstallSignals();
        self.out.writeStreamingAll(self.io, HAND_BACK) catch {};
        // The title pop belongs to whoever gets it first: `Title.deinit` runs
        // after this on a normal exit and must not pop a second time.
        if (term.takeTitleRestore()) self.out.writeStreamingAll(self.io, ansi.RESTORE_TITLE) catch {};
        self.active = false;
    }

    /// Re-read the window size. Returns whether it changed.
    fn refreshSize(self: *Screen) bool {
        const rows = term.rows(self.out);
        const cols = term.columns(self.out);
        const changed = rows != self.rows or cols != self.cols;
        self.rows = rows;
        self.cols = cols;
        return changed;
    }

    /// Reserve `wanted` rows at the bottom for the editor. Called before a line
    /// is read and whenever the editor's own height changes.
    ///
    /// The log is drawn again only when the reserved height, the window size or
    /// the transcript changed. `prepareInput` is what saves the log cursor;
    /// doing it here too would save the editor's own cursor on every keystroke.
    pub fn reserveInput(self: *Screen, wanted: usize, repaint: bool) !void {
        if (!self.active) return;
        _ = try self.drain();
        const resized = self.refreshSize();
        if (repaint) self.dirty = true;
        const clamped = @max(@as(usize, 1), @min(wanted, self.rows -| 2));
        if (resized or clamped != self.input_rows or self.dirty or repaintPending()) {
            self.input_rows = clamped;
            try self.replay();
        } else {
            try self.appendLog();
            if (self.status_dirty) try self.repaintStatus();
            // A full replay has already drawn the panel with everything else;
            // only the reasoning written since then is left to paint.
            if (self.thinking_dirty) try self.repaintThinking();
        }
        self.syncSignals();
    }

    /// Get ready to read a line: reserve the prompt row and remember where the
    /// log ended. `endInput` restores that position once the editor is done,
    /// because the editor moves the cursor into its own rows.
    pub fn prepareInput(self: *Screen) !void {
        try self.reserveInput(1, false);
        if (self.active) self.saveCursor();
    }

    /// Reserve a question dock independently of the editor. Repeated calls
    /// also refresh the geometry and drain queued status/thinking updates.
    pub fn reserveQuestion(self: *Screen, wanted: usize) !void {
        if (self.question_rows != wanted) {
            self.question_rows = wanted;
            self.dirty = true;
        }
        try self.reserveInput(1, false);
    }

    /// Whether the screen has painted since this was last asked, clearing the
    /// answer: a caller that draws on the screen itself asks once per frame.
    pub fn takePainted(self: *Screen) bool {
        const painted = self.painted;
        self.painted = false;
        return painted;
    }

    pub fn questionTop(self: *const Screen) usize {
        return self.logBottom() + 1;
    }

    pub fn questionRows(self: *const Screen) usize {
        // Keep a log row, status, editor, and the thinking panel if present.
        const thinking = @min(self.thinking_rows, thinking_panel_rows);
        return @min(self.question_rows, self.rows -| (self.usableInputRows() + 2 + thinking));
    }

    /// Do not erase-to-end: status and thinking live below the question dock.
    pub fn endQuestion(self: *Screen) !void {
        if (!self.active) return;
        self.question_rows = 0;
        self.dirty = true;
        try self.replay();
    }

    /// Clear the editor's rows and put the cursor back where the log ended, so
    /// the answer that follows starts right above the prompt.
    ///
    /// The position to return to is the one `prepareInput` saved before the
    /// editor took the cursor away. Saving it again here would save the
    /// editor's cursor instead, and everything written next — the question,
    /// the spinner, the answer — would land in the prompt rows and be erased
    /// by the next draw.
    pub fn endInput(self: *Screen) !void {
        if (!self.active) return;
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.print(ansi.ROW_START ++ ansi.CLEAR_SCREEN_END, .{self.inputTop()});
        try w.writeAll(RETURN_TO_LOG);
        try self.out.writeStreamingAll(self.io, w.buffered());

        // A multi-line question no longer needs its rows once it is sent: the
        // next write repaints the log with the taller region.
        if (self.input_rows != 1) {
            self.input_rows = 1;
            self.dirty = true;
            self.syncSignals();
        }
    }

    /// Append to the conversation and show it.
    ///
    /// The transcript's newlines reach the terminal as CRLF: the editor turns
    /// output post-processing off, so the translation cannot be left to the
    /// terminal here the way a shell's cooked mode would do it, and a write
    /// that arrives while the editor holds the screen must not staircase.
    pub fn writeLog(self: *Screen, bytes: []const u8) !void {
        if (!self.active or bytes.len == 0) return;
        if (self.buffered) {
            self.queue_mutex.lockUncancelable(self.io);
            defer self.queue_mutex.unlock(self.io);
            try self.queued.appendSlice(self.allocator, bytes);
            return;
        }
        if (self.dirty or repaintPending()) try self.replay();
        try self.transcript.appendSlice(self.allocator, bytes);
        self.trimTranscript();
        var buf: [8192]u8 = undefined;
        var fw = self.out.writerStreaming(self.io, &buf);
        try writeCrlf(&fw.interface, bytes);
        try fw.interface.flush();
        self.painted = true;
        self.rendered_len = self.transcript.items.len;
    }

    /// Throw the visible conversation away, for `/new`.
    ///
    /// A terminal cannot be asked what it holds, so the transcript is what a
    /// redraw works from: dropping it and marking the screen dirty is what
    /// makes the next frame clear the whole screen and paint a blank log
    /// region. Output still queued was written for the session being left, and
    /// the status line, the selection and the scroll position belonged to it
    /// too, so none of them survive.
    pub fn clearLog(self: *Screen) void {
        if (!self.active) return;
        self.queue_mutex.lockUncancelable(self.io);
        self.queued.clearRetainingCapacity();
        self.rewind_lines = 0;
        self.queue_mutex.unlock(self.io);
        self.transcript.clearRetainingCapacity();
        self.rendered_len = 0;
        self.cleared_bytes = 0;
        self.scroll_rows = 0;
        self.anchor = null;
        self.anchor_end = 0;
        self.selection_start = 0;
        self.selection_end = 0;
        self.dragging = false;
        self.progress_len = 0;
        self.pending_progress_len = 0;
        self.progress_changed = false;
        // The panel belonged to the conversation being left like everything
        // else on the screen, and its rows go back to the log.
        self.thinking.clearRetainingCapacity();
        self.thinking_version += 1;
        self.pending_thinking.clearRetainingCapacity();
        self.thinking_rows = 0;
        self.pending_thinking_rows = 0;
        self.thinking_dirty = false;
        self.thinking_close_started = null;
        self.thinking_summary_len = 0;
        self.turn_summary_len = 0;
        self.notice_len = 0;
        self.notice_started = null;
        self.status_dirty = true;
        self.dirty = true;
    }

    /// Scroll the conversation out of view without deleting it, for Ctrl+L.
    ///
    /// The rows written so far are not drawn again while the view follows the
    /// newest output: what arrives after this lands on a blank screen, the way
    /// output after a terminal's clear does. The transcript keeps everything,
    /// so scrolling up into the history shows the conversation again.
    pub fn clearView(self: *Screen) void {
        if (!self.active) return;
        self.cleared_bytes = self.transcript.items.len;
        self.scroll_rows = 0;
        self.anchor = null;
        self.anchor_end = 0;
        self.selection_start = 0;
        self.selection_end = 0;
        self.dragging = false;
        self.dirty = true;
    }

    /// Only called by the foreground layout, before the editor redraws its
    /// input. Do not save the editor cursor over the saved log position.
    fn repaintStatus(self: *Screen) !void {
        if (!self.editor_frame) try self.out.writeStreamingAll(self.io, SYNC_BEGIN);
        defer if (!self.editor_frame) self.out.writeStreamingAll(self.io, SYNC_END) catch {};
        // Streamed rather than built in one small buffer: a wide terminal can
        // show a full progress line and a notice at the same time, and a frame
        // that does not fit must never take the session down with it.
        var buf: [1024]u8 = undefined;
        var fw = self.out.writerStreaming(self.io, &buf);
        const w = &fw.interface;
        try w.writeAll(HIDE_CURSOR);
        try w.print(ansi.ROW_START ++ ansi.CLEAR_LINE, .{self.statusRow()});
        try self.writeStatus(w);
        // The editor owns the visible cursor. Keep it hidden at the log
        // position until refreshBottom has redrawn and positioned the input.
        try w.writeAll(RETURN_TO_LOG);
        try w.flush();
        self.painted = true;
        self.status_dirty = false;
    }

    /// Keep the current status on the left; notices never overwrite it.
    fn writeStatus(self: *const Screen, w: *std.Io.Writer) !void {
        try w.writeAll(RESET);
        var status_buf: [1100]u8 = undefined;
        var status = std.Io.Writer.fixed(&status_buf);
        if (self.waiting > 0) {
            try status.print(ansi.YELLOW ++ "" ++ RESET ++ " ({d}): {s}  ", .{ self.waiting, self.preview[0..self.preview_len] });
        }
        try status.writeAll(self.progress[0..self.progress_len]);
        if (self.thinking_summary_len > 0) {
            try status.writeAll(RESET ++ ansi.DIM);
            try status.writeAll(if (self.progress_len > 0) " · " else "  ");
            try status.writeAll(self.thinking_summary[0..self.thinking_summary_len]);
        }
        if (self.turn_summary_len > 0) {
            try status.writeAll(RESET ++ ansi.DIM);
            const shown = self.progress_len > 0 or self.thinking_summary_len > 0;
            try status.writeAll(if (shown) " · " else "  ");
            try status.writeAll(self.turn_summary[0..self.turn_summary_len]);
        }
        const progress = status.buffered();
        const end = selection.offset(progress, self.cols, false);
        try w.writeAll(progress[0..end]);
        const progress_width = statusWidth(progress[0..end]);
        const notice = self.notice[0..self.notice_len];
        const notice_width = statusWidth(notice);
        const gap: usize = if (progress_width > 0) 1 else 0;
        if (notice.len > 0 and progress_width + gap + notice_width <= self.cols) {
            try w.writeAll(RESET);
            try w.print(ansi.CURSOR_POSITION, .{ self.statusRow(), self.cols - notice_width + 1 });
            try w.writeAll(notice);
        }
        try w.writeAll(RESET);
    }

    /// Draw the thinking panel: its rows cleared, the newest reasoning at the
    /// bottom of the window, the way a terminal scrolls.
    ///
    /// Nothing of the panel goes into the transcript. The completed duration
    /// belongs to the status bar instead.
    fn writeThinking(self: *Screen, w: *std.Io.Writer) !void {
        const rows = self.thinkingRows();
        if (rows == 0) return;
        try w.writeAll(RESET);
        const available = self.cols -| 1;
        const indent = thinking_indent[0..@min(thinking_indent.len, available)];
        const width = available - indent.len;
        // The wrapping stands until the text or the width changes: the panel
        // is redrawn on every wake-up while the model thinks, and re-wrapping
        // unchanged text on each of them is work no one sees.
        const wrapped_width = @max(width, 1);
        if (self.thinking_wrapped_version != self.thinking_version or self.thinking_wrapped_width != wrapped_width) {
            self.thinking_wrapped.deinit(self.allocator);
            self.thinking_wrapped = wrapThinking(self.allocator, self.thinking.items, wrapped_width) catch |err| {
                self.thinking_wrapped = .empty;
                return err;
            };
            self.thinking_wrapped_version = self.thinking_version;
            self.thinking_wrapped_width = wrapped_width;
        }
        const lines = self.thinking_wrapped.items;

        // The window shows the newest rows; the rest scroll off the top. Blank
        // rows were dropped by the wrapper, since in one row an empty one is a
        // row of the model's thought that is not shown.
        const shown = @min(rows, lines.len);
        const first = lines.len - shown;
        const top = self.thinkingTop();
        var row: usize = 0;
        while (row + shown < rows) : (row += 1) {
            try w.print(ansi.ROW_START ++ ansi.CLEAR_LINE, .{top + row});
        }
        for (lines[first..]) |line| {
            try w.print(ansi.ROW_START ++ ansi.CLEAR_LINE, .{top + row});
            try w.writeAll(ansi.DIM);
            try w.writeAll(indent);
            // The wrapper must make progress even for a wide codepoint in a
            // one-cell viewport; painting it must not wrap into the editor.
            const fit = term.takeFitMeasured(line, width);
            if (fit.width <= width) try w.writeAll(line[0..fit.bytes]);
            try w.writeAll(RESET);
            row += 1;
        }
    }

    /// Redraw the panel alone, leaving the conversation as it is. Reasoned text
    /// arrives in bursts, so this is what the layout runs on every wake-up
    /// while the model thinks.
    fn repaintThinking(self: *Screen) !void {
        if (!self.active or self.thinkingRows() == 0) return;
        if (!self.editor_frame) try self.out.writeStreamingAll(self.io, SYNC_BEGIN);
        defer if (!self.editor_frame) self.out.writeStreamingAll(self.io, SYNC_END) catch {};
        var buf: [8192]u8 = undefined;
        var fw = self.out.writerStreaming(self.io, &buf);
        const w = &fw.interface;
        try w.writeAll(HIDE_CURSOR);
        try self.writeThinking(w);
        // The cursor belongs at the log's end until the editor draws the input.
        try w.writeAll(RETURN_TO_LOG);
        try w.flush();
        self.painted = true;
        self.thinking_dirty = false;
    }

    /// Stream new bytes into the existing scrolling region. Full replay is
    /// still used for resize, layout changes, history browsing and selection.
    fn appendLog(self: *Screen) !void {
        if (self.rendered_len == self.transcript.items.len) return;
        if (!self.editor_frame) try self.out.writeStreamingAll(self.io, SYNC_BEGIN);
        defer if (!self.editor_frame) self.out.writeStreamingAll(self.io, SYNC_END) catch {};
        var buf: [8192]u8 = undefined;
        var fw = self.out.writerStreaming(self.io, &buf);
        const w = &fw.interface;
        try w.writeAll(HIDE_CURSOR ++ RETURN_TO_LOG);
        const bytes = self.transcript.items[self.rendered_len..];
        try writeCrlf(w, bytes);
        try w.writeAll(SAVE_CURSOR);
        try w.flush();
        self.painted = true;
        self.rendered_len = self.transcript.items.len;
    }

    /// A writer that appends to the conversation, for callers that format into
    /// a writer rather than handing over finished bytes.
    pub fn logWriter(self: *Screen, buffer: []u8) LogWriter {
        return .init(self, buffer);
    }

    /// Draw the whole conversation again.
    ///
    /// Writing the transcript from the top of the log region is enough: a short
    /// conversation ends where it ends and leaves the space below blank, and a
    /// long one scrolls the region as it is written, ending at the bottom. No
    /// line arithmetic is needed, which is what keeps this right when the text
    /// contains wide characters or colour codes.
    pub fn replay(self: *Screen) !void {
        if (!self.active) return;
        // Cleared before drawing: a suspend that arrives in the middle of the
        // replay leaves a half-drawn screen, and the flag is what makes the
        // next write draw it again.
        _ = pending.swap(false, .acquire);
        _ = self.refreshSize();
        const bottom = self.logBottom();
        const top = bottom + 1;

        // A replay may exceed the writer buffer. Keep the clear and all its
        // writes in one terminal frame, and release sync mode even on error.
        if (!self.editor_frame) try self.out.writeStreamingAll(self.io, SYNC_BEGIN);
        defer if (!self.editor_frame) self.out.writeStreamingAll(self.io, SYNC_END) catch {};

        var buf: [8192]u8 = undefined;
        var file_writer = self.out.writerStreaming(self.io, &buf);
        const w = &file_writer.interface;

        try w.writeAll(HIDE_CURSOR ++ RESET);
        try w.print(ansi.SCROLL_REGION, .{bottom});
        try w.writeAll(ansi.HOME_POSITION ++ ansi.CLEAR_SCREEN_END);
        // The editor turns off output post-processing, so a bare newline would
        // leave the column where it was. Writing CRLF keeps the replay correct
        // both while a line is being edited and between turns.
        const offsets = try self.logRows();
        self.scroll_rows = @min(self.scroll_rows, self.scrollLimit(offsets));
        const end_row = self.followEnd(offsets) -| self.scroll_rows;
        const first_row = end_row -| bottom;
        // A clear point past the last row leaves nothing to draw, and no row
        // start to walk the rendition of the hidden history from.
        const view_start = if (first_row < offsets.len) offsets[first_row] else self.transcript.items.len;
        const view_end = if (end_row < offsets.len) offsets[end_row] else self.transcript.items.len;
        const end = if (end_row < offsets.len and view_end > view_start and self.transcript.items[view_end - 1] == '\n') view_end - 1 else view_end;
        const view = self.transcript.items[view_start..end];
        // The rendition the viewport starts in is the one the layout recorded
        // at its first row, not another walk over everything above it.
        try restoreRendition(w, if (first_row < offsets.len) self.row_starts.sgrBefore(first_row) else "");
        // Runs of text are written whole; the cursor-state changes cut them —
        // an escape, a newline, or the edge of the selection. One write per
        // run rather than per codepoint is what keeps a long replay cheap.
        var index: usize = 0;
        var run_start: usize = 0;
        var inverse = false;
        while (index < view.len) {
            if (view[index] == 0x1b) {
                try w.writeAll(view[run_start..index]);
                const next = escapes.skipAnsiEscape(view, index);
                try w.writeAll(view[index..next]);
                if (inverse) try w.writeAll(ansi.INVERSE);
                index = next;
                run_start = index;
                continue;
            }
            const selected = view_start + index >= self.selection_start and view_start + index < self.selection_end;
            if (selected != inverse) {
                try w.writeAll(view[run_start..index]);
                try w.writeAll(if (selected) ansi.INVERSE else ansi.NO_INVERSE);
                inverse = selected;
                run_start = index;
            }
            const cp = term.decodeAt(view, index);
            if (view[index] == '\n') {
                try w.writeAll(view[run_start..index]);
                if (inverse) try w.writeAll(ansi.NO_INVERSE);
                inverse = false;
                try w.writeAll("\r\n");
                index += cp.len;
                run_start = index;
            } else {
                index += cp.len;
            }
        }
        try w.writeAll(view[run_start..index]);
        if (inverse) try w.writeAll(ansi.NO_INVERSE);
        try w.writeAll(SAVE_CURSOR);
        try w.print(ansi.ROW_START ++ ansi.CLEAR_SCREEN_END, .{top});
        try self.writeStatus(w);
        try self.writeThinking(w);
        try w.writeAll(RETURN_TO_LOG);
        try w.flush();

        self.dirty = false;
        self.painted = true;
        self.status_dirty = false;
        self.thinking_dirty = false;
        self.rendered_len = self.transcript.items.len;
        self.syncSignals();
    }

    /// Suspend the process the way Ctrl-Z does in a shell.
    ///
    /// The terminal is handed back first: a program stopped while holding the
    /// alternate screen hides the shell that is about to talk to the user. On
    /// resume the screen is taken again and the conversation is marked for
    /// repainting; the caller calls `reserveInput` before reading the line, and
    /// that is where the repaint happens.
    pub fn suspendProcess(self: *Screen) !void {
        if (!self.active) {
            // The inline layout has no screen to hand back, but the editor
            // still reads Ctrl-Z as a key: stop like any foreground program.
            raiseStop();
            return;
        }
        self.leave();
        raiseStop();
        self.active = true;
        try self.out.writeStreamingAll(self.io, ALT_ON ++ HIDE_CURSOR);
        // What `leave` handed back is taken again, title included.
        if (term.takeTitleSave()) self.out.writeStreamingAll(self.io, RETAKE_TITLE) catch {};
        self.dirty = true;
        self.syncSignals();
        installSignals();
    }

    fn logBottom(self: *const Screen) usize {
        const reserved = self.usableInputRows() + self.thinkingRows() + self.questionRows() + 1;
        return self.rows -| @min(reserved, self.rows -| 1);
    }

    /// Leave a row each for the log and status whenever the window permits.
    fn usableInputRows(self: *const Screen) usize {
        return @max(@as(usize, 1), @min(self.input_rows, self.rows -| 2));
    }

    /// Rows the thinking panel actually has. Never more than the window can
    /// spare: the status line and one row of conversation stay outside it.
    fn thinkingRows(self: *const Screen) usize {
        if (self.thinking_rows == 0) return 0;
        const spare = self.rows -| (self.usableInputRows() + self.questionRows() + 2);
        return @min(@min(self.thinking_rows, thinking_panel_rows), spare);
    }

    /// Progress and notices sit below the log/question dock and above thinking.
    fn statusRow(self: *const Screen) usize {
        // In a one- or two-row terminal some regions must overlap, but no
        // cursor address may fall outside the physical window.
        return @min(self.logBottom() + self.questionRows() + 1, @max(self.rows, 1));
    }

    /// The first row of the thinking panel, or 0 when there is none.
    fn thinkingTop(self: *const Screen) usize {
        return self.statusRow() + 1;
    }

    fn inputTop(self: *const Screen) usize {
        return self.rows -| self.usableInputRows() + 1;
    }

    fn saveCursor(self: *Screen) void {
        self.out.writeStreamingAll(self.io, SAVE_CURSOR) catch {};
    }

    fn syncSignals(self: *Screen) void {
        handler_fd = self.out.handle;
        handler_rows = self.rows;
        handler_input_rows = self.input_rows;
        handler_thinking_rows = self.thinkingRows();
    }
};

const statusWidth = term.width;

/// Drop the front of the reasoning once it outgrows what the panel can show,
/// cutting on a line break so the oldest row on screen is not half a line.
fn trimThinking(text: *std.ArrayList(u8)) void {
    if (text.items.len <= thinking_capacity_bytes) return;
    var dropped = text.items.len - thinking_capacity_bytes;
    if (std.mem.indexOfScalarPos(u8, text.items, dropped, '\n')) |newline| dropped = newline + 1;
    const rest = text.items.len - dropped;
    std.mem.copyForwards(u8, text.items[0..rest], text.items[dropped..]);
    text.shrinkRetainingCapacity(rest);
}

/// Break the reasoning into rows `width` columns wide, at a space where the row
/// has one: the text arrives as a stream of tokens with almost no newlines, and
/// a word cut in half reads as a broken terminal rather than as thought.
///
/// A word longer than the window is still broken, because the alternative is a
/// row that cannot be drawn at all.
fn wrapThinking(allocator: std.mem.Allocator, text: []const u8, width: usize) !std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    var start: usize = 0;
    while (start < text.len) {
        // Blank lines and the run of spaces after a break carry nothing.
        while (start < text.len and (text[start] == '\n' or text[start] == '\r' or text[start] == ' ')) start += 1;
        if (start >= text.len) break;
        var i = start;
        var used: usize = 0;
        var last_space: ?usize = null;
        while (i < text.len and text[i] != '\n') {
            const cp = term.clusterAt(text, i);
            const w = cp.width;
            if (used + w > width and i > start) break;
            if (text[i] == ' ') last_space = i;
            used += w;
            i += cp.len;
        }
        // A row that ended at the window breaks at its last space; one that
        // ended at a newline takes everything up to it.
        const end = if (i >= text.len or text[i] == '\n')
            i
        else if (last_space) |space|
            if (space > start) space else i
        else
            i;
        // One codepoint wider than the window still has to fit on a row of its
        // own, or the loop would never move past it.
        const stop = if (end == start) start + term.clusterAt(text, start).len else end;
        try lines.append(allocator, text[start..stop]);
        var next = stop;
        if (next < text.len and text[next] == '\n') next += 1;
        while (next < text.len and text[next] == ' ') next += 1;
        start = next;
    }
    return lines;
}

/// Write transcript bytes to the terminal with every `\n` as `\r\n`. The
/// transcript keeps the newlines its writers gave it — a row start is found by
/// them — but the terminal cannot be relied on to move the carriage with the
/// line feed: the editor turns that post-processing off and the screen is
/// written to in both modes.
fn writeCrlf(w: *std.Io.Writer, bytes: []const u8) !void {
    var start: usize = 0;
    for (bytes, 0..) |byte, i| {
        if (byte != '\n') continue;
        try w.writeAll(bytes[start..i]);
        try w.writeAll("\r\n");
        start = i + 1;
    }
    try w.writeAll(bytes[start..]);
}

/// A viewport can start inside a styled span (including a soft-wrapped line).
/// Reconstruct its SGR state, but never replay cursor movement or OSC commands
/// from the hidden history. Start from defaults so redraws are deterministic.
fn restoreRendition(w: *std.Io.Writer, prefix: []const u8) !void {
    try w.writeAll(RESET);
    var i: usize = 0;
    while (i < prefix.len) {
        if (prefix[i] != 0x1b) {
            i += 1;
            continue;
        }
        const next = escapes.skipAnsiEscape(prefix, i);
        if (next >= i + 3 and prefix[i + 1] == '[' and prefix[next - 1] == 'm') {
            try w.writeAll(prefix[i..next]);
        }
        i = next;
    }
}

/// Where the transcript's rows start.
///
/// The conversation is appended to far more often than it changes width, so
/// only the bytes written since the last layout are scanned; the whole log is
/// laid out again when the window is resized or the oldest lines are dropped.
/// A row start is the byte it begins at, and the first row always starts at 0.
const Rows = struct {
    starts: std.ArrayList(usize) = .empty,
    /// Bytes of the transcript these starts cover.
    scanned: usize = 0,
    /// Cells already used on the row `scanned` falls in.
    column: usize = 0,
    /// The width they were laid out at; a different one needs a fresh layout.
    cols: usize = 0,
    /// The SGR sequences the transcript holds before each row start, gathered
    /// while the layout scans: a replay begins inside whatever style the
    /// viewport starts in, and walking the whole transcript again to find that
    /// style is what made every frame cost the size of the conversation.
    /// `sgr_lens[i]` is how much of `sgr` precedes `starts[i]`.
    sgr: std.ArrayList(u8) = .empty,
    sgr_lens: std.ArrayList(usize) = .empty,
    /// Where the replay of each row may begin in `sgr`: just after the last
    /// full reset (`ESC[0m` or `ESC[m`) before the row, which cancels
    /// everything written before it. `restoreRendition` opens with a reset of
    /// its own, so the sequences after that point are all it needs — in a
    /// conversation without colours that is nothing at all.
    reset_marks: std.ArrayList(usize) = .empty,
    /// Where in `sgr` the most recent full reset landed, which is what a new
    /// row's mark is taken from. It outlives a single scan: the scans resume
    /// where the last one stopped, and a reset found in one is still the last
    /// one a later row has seen.
    sgr_reset: usize = 0,

    fn deinit(self: *Rows, a: std.mem.Allocator) void {
        self.starts.deinit(a);
        self.sgr.deinit(a);
        self.sgr_lens.deinit(a);
        self.reset_marks.deinit(a);
    }

    /// The row starts of `bytes` laid out `cols` wide.
    ///
    /// The slice is owned here and stays valid until the next call or until the
    /// transcript is written to.
    fn of(self: *Rows, a: std.mem.Allocator, bytes: []const u8, cols: usize) ![]const usize {
        if (self.cols != cols or self.scanned > bytes.len) {
            self.starts.clearRetainingCapacity();
            self.sgr.clearRetainingCapacity();
            self.sgr_lens.clearRetainingCapacity();
            self.reset_marks.clearRetainingCapacity();
            try self.starts.append(a, 0);
            try self.sgr_lens.append(a, 0);
            try self.reset_marks.append(a, 0);
            self.scanned = 0;
            self.column = 0;
            self.cols = cols;
            self.sgr_reset = 0;
        }
        try self.scan(a, bytes, cols);
        return self.starts.items;
    }

    /// The SGR sequences before row `row` that the last full reset has not
    /// cancelled, in the order the transcript wrote them: replaying them
    /// restores the rendition a viewport starting on that row lands in.
    fn sgrBefore(self: *const Rows, row: usize) []const u8 {
        return self.sgr.items[self.reset_marks.items[row]..self.sgr_lens.items[row]];
    }

    /// Forget the scan, so the next layout starts at the first byte.
    fn invalidate(self: *Rows) void {
        self.cols = 0;
    }

    /// Continue the layout at the byte it stopped on, which is where the next
    /// row begins.
    fn scan(self: *Rows, a: std.mem.Allocator, bytes: []const u8, cols: usize) !void {
        const kept = self.starts.items.len;
        const kept_sgr = self.sgr.items.len;
        const kept_reset = self.sgr_reset;
        var column = self.column;
        var i = self.scanned;
        errdefer {
            // The rows that were added cover bytes the scan did not finish;
            // dropping them leaves `scanned` and `column` describing what the
            // kept rows cover, so a later attempt resumes in the same place.
            self.starts.shrinkRetainingCapacity(kept);
            self.sgr_lens.shrinkRetainingCapacity(kept);
            self.reset_marks.shrinkRetainingCapacity(kept);
            self.sgr.shrinkRetainingCapacity(kept_sgr);
            self.sgr_reset = kept_reset;
        }
        const height = @max(cols, 1);
        while (i < bytes.len) {
            const byte = bytes[i];
            if (byte == 0x1b) {
                // A sequence the end of the transcript cuts in half belongs to
                // the bytes still to come: laying out what follows it now
                // would count the rest of the sequence as text.
                const next = escapes.sequenceEnd(bytes, i) orelse break;
                // The rendition sequences are gathered as they go by, under
                // the same rule `restoreRendition` replays them by.
                if (next >= i + 3 and bytes[i + 1] == '[' and bytes[next - 1] == 'm') {
                    try self.sgr.appendSlice(a, bytes[i..next]);
                    // A full reset cancels every sequence before it, so it is
                    // where a later row's replay can start. Only `ESC[0m` and
                    // `ESC[m` count: a partial reset like `ESC[39m` leaves
                    // state that still needs the history before it, and
                    // missing one only costs the replay a longer prefix.
                    const params = bytes[i + 2 .. next - 1];
                    if (params.len == 0 or std.mem.eql(u8, params, "0"))
                        self.sgr_reset = self.sgr.items.len;
                }
                i = next;
                continue;
            }
            if (byte == '\n') {
                i += 1;
                column = 0;
                try self.starts.append(a, i);
                try self.sgr_lens.append(a, self.sgr.items.len);
                try self.reset_marks.append(a, self.sgr_reset);
                continue;
            }
            if (byte == '\r') {
                column = 0;
                i += 1;
                continue;
            }
            const cp = term.clusterAt(bytes, i);
            const width = cp.width;
            if (width > 0 and column + width > height) {
                try self.starts.append(a, i);
                try self.sgr_lens.append(a, self.sgr.items.len);
                try self.reset_marks.append(a, self.sgr_reset);
                column = 0;
            }
            column += width;
            i += cp.len;
        }
        self.scanned = i;
        self.column = column;
    }
};

/// The rows `bytes` is drawn on, laid out from the first byte.
fn visualRows(a: std.mem.Allocator, bytes: []const u8, cols: usize) ![]usize {
    var layout: Rows = .{};
    defer layout.deinit(a);
    _ = try layout.of(a, bytes, cols);
    return layout.starts.toOwnedSlice(a);
}

/// Remove complete newline-terminated rows, continuing into the transcript
/// on the foreground thread if the queue holds only part of the table.
fn beforeLines(bytes: []const u8, remaining: *usize) usize {
    var end = bytes.len;
    while (remaining.* != 0 and end != 0) : (remaining.* -= 1) {
        end -= 1;
        while (end > 0 and bytes[end - 1] != '\n') end -= 1;
    }
    return end;
}

pub const LogWriter = struct {
    screen: *Screen,
    writer: std.Io.Writer,

    pub fn init(screen: *Screen, buffer: []u8) LogWriter {
        return .{
            .screen = screen,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    pub fn rewind(w: *std.Io.Writer, lines: usize) std.Io.Writer.Error!void {
        const self: *LogWriter = @alignCast(@fieldParentPtr("writer", w));
        const s = self.screen;
        s.queue_mutex.lockUncancelable(s.io);
        defer s.queue_mutex.unlock(s.io);
        var remaining = lines;
        s.queued.shrinkRetainingCapacity(beforeLines(s.queued.items, &remaining));
        s.rewind_lines += remaining;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LogWriter = @alignCast(@fieldParentPtr("writer", w));
        var count: usize = 0;
        if (w.end > 0) {
            self.screen.writeLog(w.buffer[0..w.end]) catch return error.WriteFailed;
            count += w.end;
            w.end = 0;
        }
        const slices = data[0 .. data.len - 1];
        for (slices) |bytes| {
            self.screen.writeLog(bytes) catch return error.WriteFailed;
            count += bytes.len;
        }
        const pattern = data[slices.len];
        for (0..splat) |_| {
            self.screen.writeLog(pattern) catch return error.WriteFailed;
            count += pattern.len;
        }
        return count;
    }
};

// ---------------------------------------------------------------------------
// Ctrl-Z
//
// In raw mode Ctrl-Z is read as a key (see the line editor), but while the
// answer is streaming the terminal is cooked and Ctrl-Z becomes SIGTSTP. The
// handler hands the terminal back before the process stops, because the shell
// must be able to show its own prompt and job-control messages, then takes it
// again on resume and asks the next layout to repaint the conversation.
// ---------------------------------------------------------------------------

var handler_fd: i32 = -1;
var handler_rows: usize = 24;
var handler_input_rows: usize = 1;
var handler_thinking_rows: usize = 0;
var handler_installed: bool = false;
/// The terminal attributes in force before the editor ever put it in raw
/// mode. An exit signal can arrive while the editor has it raw, and the shell
/// must not be left that way.
var handler_termios: ?std.posix.termios = null;
/// Set by the SIGTSTP/SIGCONT path; read by the main thread, which is allowed
/// to allocate and repaint.
var pending = std.atomic.Value(bool).init(false);

fn repaintPending() bool {
    return pending.load(.acquire);
}

fn handlerEnabled() bool {
    return builtin.os.tag != .windows and handler_fd >= 0;
}

fn writeRaw(bytes: []const u8) void {
    if (handler_fd < 0) return;
    _ = std.posix.system.write(handler_fd, bytes.ptr, bytes.len);
}

fn installSignals() void {
    if (!handlerEnabled() or handler_installed) return;
    setDisposition(.TSTP, onTstp);
    // An interrupt during a request would otherwise kill the process while it
    // owns the alternate screen, leaving the shell behind a screen it cannot
    // see. The answer is to put the terminal back first, then die.
    setDisposition(.INT, onExitSignal);
    setDisposition(.TERM, onExitSignal);
    setDisposition(.HUP, onExitSignal);
    handler_installed = true;
}

fn uninstallSignals() void {
    if (!handlerEnabled() or !handler_installed) return;
    setDisposition(.TSTP, std.posix.SIG.DFL);
    setDisposition(.INT, std.posix.SIG.DFL);
    setDisposition(.TERM, std.posix.SIG.DFL);
    setDisposition(.HUP, std.posix.SIG.DFL);
    handler_installed = false;
}

fn setDisposition(sig: std.posix.SIG, handler: ?std.posix.Sigaction.handler_fn) void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        // NODEFER matters for SIGTSTP: the handler re-raises it with the
        // default action to stop, and a signal blocked until the handler
        // returns would only be queued, never stopping the process.
        .flags = std.posix.SA.RESTART | std.posix.SA.NODEFER,
    };
    std.posix.sigaction(sig, &action, null);
}

/// The terminal handed back from a signal handler: only writes and the one
/// flag that says whether the title is ours to pop, nothing that allocates or
/// locks. The editor's own `defer`s never run here — the handler ends in
/// `_exit` — so the modes they turn off are part of this write.
fn handbackRaw() void {
    writeRaw(HAND_BACK);
    if (term.takeTitleRestore()) writeRaw(ansi.RESTORE_TITLE);
}

/// The other half of `handbackRaw`, for the resume side: the shell's title is
/// pushed again so the pop owed at the end of the session matches it, and the
/// application name goes up until the next activity update refines it.
fn retakeTitleRaw() void {
    if (term.takeTitleSave()) writeRaw(RETAKE_TITLE);
}

fn onExitSignal(sig: std.posix.SIG) callconv(.c) void {
    handbackRaw();
    if (handler_termios) |attributes| {
        std.posix.tcsetattr(handler_fd, .NOW, attributes) catch {};
    }
    const number: u8 = @intCast(@backingInt(sig));
    exitRaw(number +% 128);
}

fn exitRaw(code: u8) noreturn {
    switch (builtin.os.tag) {
        .linux => std.os.linux.exit_group(code),
        else => std.c._exit(code),
    }
}

fn onTstp(_: std.posix.SIG) callconv(.c) void {
    // The signal can arrive while the editor holds the terminal raw; the
    // shell that gets the terminal next must not inherit that. The raw
    // attributes are put back when the session resumes.
    const active_mode = std.posix.tcgetattr(handler_fd) catch null;
    if (handler_termios) |original| {
        std.posix.tcsetattr(handler_fd, .NOW, original) catch {};
    }
    handbackRaw();

    // Stop with the default action: the handler must not run again, or the
    // process would never stop. NODEFER makes the re-raise effective.
    setDisposition(.TSTP, std.posix.SIG.DFL);
    raiseStop();
    setDisposition(.TSTP, onTstp);

    writeRaw(ALT_ON);
    retakeTitleRaw();
    if (active_mode) |attributes| {
        std.posix.tcsetattr(handler_fd, .NOW, attributes) catch {};
    }
    var buf: [48]u8 = undefined;
    // The log ends above the status line and the thinking panel, both of which
    // the replay redraws once the session is running again.
    if (handler_input_rows > 0 and handler_rows > handler_input_rows + handler_thinking_rows) {
        const bottom = handler_rows - handler_input_rows - handler_thinking_rows;
        const sequence = std.fmt.bufPrint(&buf, ansi.SCROLL_REGION, .{bottom}) catch "";
        writeRaw(sequence);
    }
    pending.store(true, .release);
}

/// Stop the process until `fg`, for a caller with no full-screen layout.
pub fn stopProcess() void {
    raiseStop();
}

/// Stop the process until `fg`, using the default disposition for the signal.
/// Resumes on the same stack.
fn raiseStop() void {
    if (builtin.os.tag == .windows) return;
    std.posix.raise(.TSTP) catch {};
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "drag selects Unicode output and release copies once with character notice" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    defer {
        s.active = false;
        s.deinit();
    }
    try s.transcript.appendSlice(a, "\x1b[31m你ab\x1b[0m\nsecond");
    try s.mouse("0;1;1M");
    try s.mouse("32;3;1M");
    try std.testing.expect(s.dragging);
    // The highlight is asked for while the pointer is still down, not kept
    // back until it lets go.
    try std.testing.expect(s.dirty);
    try s.replay();
    try s.mouse("0;3;1m");
    try std.testing.expect(!s.dragging);
    try std.testing.expectEqualStrings("已请求复制 2 个字符", s.notice[0..s.notice_len]);
    const output = try readOutput(tmp.dir, a);
    defer a.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "\x1b[7m") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\x1b]52;c;5L2gYQ==\x07") != null);
    try s.mouse("0;3;1m");
    const again = try readOutput(tmp.dir, a);
    defer a.free(again);
    try std.testing.expectEqual(output.len, again.len);
    // Reverse selection covers the same glyphs, and a click alone is a no-op.
    try s.mouse("0;3;1M");
    try s.mouse("32;1;1M");
    try s.mouse("0;1;1m");
    try std.testing.expectEqualStrings("已请求复制 2 个字符", s.notice[0..s.notice_len]);
    try s.mouse("0;1;1M");
    try s.mouse("0;1;1m");
    try std.testing.expectEqual(s.selection_start, s.selection_end);
}

test "a drag repaints while the pointer moves and never holds back the release" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    defer {
        s.active = false;
        s.deinit();
    }
    try s.transcript.appendSlice(a, "abcdefgh\nsecond line");
    try s.mouse("0;1;1M");
    s.dirty = false;
    // Motion to another cell is drawn at once, so the highlight follows the
    // pointer instead of waiting for the button to come up.
    try s.mouse("32;4;1M");
    try std.testing.expect(s.dirty);
    try std.testing.expectEqual(@as(usize, 4), s.selection_end - s.selection_start);
    // A report that lands on the same cell again changes nothing, so no frame
    // is asked for; the next frame is what the screen can show, and it waits
    // its turn rather than repainting for every report.
    s.dirty = false;
    try s.mouse("32;4;1M");
    try std.testing.expect(!s.dirty);
    try s.mouse("32;6;1M");
    try std.testing.expect(!s.dirty);
    try std.testing.expectEqual(@as(usize, 6), s.selection_end - s.selection_start);
    // The release draws the whole selection — the motion a throttle skipped
    // included — and copies it.
    try s.mouse("0;6;1m");
    try std.testing.expect(s.dirty);
    try std.testing.expect(!s.dragging);
    try std.testing.expectEqualStrings("已请求复制 6 个字符", s.notice[0..s.notice_len]);
    // A second drag is not throttled by the frame the first one drew.
    try s.mouse("0;1;1M");
    s.dirty = false;
    try s.mouse("32;2;1M");
    try std.testing.expect(s.dirty);
}

test "Shift+press extends the selection from its anchor over scrolled text" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    defer {
        s.active = false;
        s.deinit();
    }
    // Six rows tall in bytes, two of them on screen at a time.
    s.rows = 4;
    s.cols = 20;
    for (0..5) |_| try s.transcript.appendSlice(a, "abcd\n");
    try s.transcript.appendSlice(a, "abcd");
    // Up to the first screenful: drag over two rows there and let go, the way
    // a copy is finished. It holds `abcd\nab`.
    try s.scroll(true, false);
    try s.scroll(true, false);
    try s.mouse("0;1;1M");
    try s.mouse("32;2;2M");
    try s.mouse("0;2;2m");
    try std.testing.expectEqualStrings("已请求复制 7 个字符", s.notice[0..s.notice_len]);
    // Scrolling moves the view under the text, not the text: what was marked
    // stays marked and the anchor stays put.
    const start = s.selection_start;
    try s.scroll(false, false);
    try std.testing.expectEqual(start, s.selection_start);
    // Shift+press is the standard way to grow a selection to a second point —
    // the anchor stays and the far end moves — so text the scroll revealed
    // joins the copy: the release takes all 22 characters.
    try s.mouse("4;2;2M");
    try s.mouse("4;2;2m");
    try std.testing.expect(!s.dragging);
    try std.testing.expectEqual(@as(usize, 0), s.selection_start);
    try std.testing.expectEqual(@as(usize, 22), s.selection_end);
    try std.testing.expectEqualStrings("已请求复制 22 个字符", s.notice[0..s.notice_len]);
    // A press without Shift begins a new selection instead.
    try s.mouse("0;3;2M");
    try s.mouse("0;3;2m");
    try std.testing.expectEqual(s.selection_start, s.selection_end);
}

test "a scroll mid-drag carries the selection over the rows it reveals" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    defer {
        s.active = false;
        s.deinit();
    }
    s.rows = 4;
    s.cols = 20;
    for (0..5) |_| try s.transcript.appendSlice(a, "abcd\n");
    try s.transcript.appendSlice(a, "abcd");
    try s.scroll(true, false);
    try s.scroll(true, false);
    try s.mouse("0;1;1M");
    // The wheel turns while the button is still down: the pointer has not
    // moved, but the rows under it have, and the selection follows them over
    // the 16 characters now between the anchor and the pointer.
    try s.scroll(false, false);
    try std.testing.expect(s.dragging);
    try s.mouse("0;1;1m");
    try std.testing.expectEqual(@as(usize, 0), s.selection_start);
    try std.testing.expectEqualStrings("已请求复制 16 个字符", s.notice[0..s.notice_len]);
}

test "a copy takes the log exactly as it was drawn" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    defer {
        s.active = false;
        s.deinit();
    }
    // A code line as the renderer draws it: blank gutter, code.
    try s.transcript.appendSlice(a, "    code\n");
    s.selection_end = s.transcript.items.len;
    try s.copySelection();
    // Everything the line drew is copied — the count the notice reports is
    // the count that reaches the clipboard.
    try std.testing.expectEqualStrings("已请求复制 9 个字符", s.notice[0..s.notice_len]);
}

test "tmux command failure reports failure without emitting a false success" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("TMUX", "/nonexistent-zagent-clipboard-test/socket,0,0");
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();
    s.tmux_env = &env;
    try s.transcript.appendSlice(a, "你好\nclipboard");
    s.selection_end = s.transcript.items.len;
    // The failure must be a notice, not an error that terminates the REPL.
    try s.copySelection();
    try std.testing.expectEqualStrings("复制失败：tmux 剪贴板写入失败", s.notice[0..s.notice_len]);
    try std.testing.expect(s.notice_started != null);
}

test "visual history rows count wrapping, CJK and ANSI without splitting UTF-8" {
    const a = std.testing.allocator;
    const rows = try visualRows(a, "\x1b[31m你好ab\x1b[0m\nlast\n", 4);
    defer a.free(rows);
    try std.testing.expectEqualSlices(usize, &.{ 0, 11, 18, 23 }, rows);
    const emoji_rows = try visualRows(a, "⚠️👩🏽‍💻🇨🇳", 4);
    defer a.free(emoji_rows);
    try std.testing.expectEqualSlices(usize, &.{ 0, "⚠️👩🏽‍💻".len }, emoji_rows);
}

test "the rows of the log are scanned once as it grows, and again after a resize" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();
    s.cols = 4;
    // The pieces are chosen so that a row boundary falls inside them: a
    // layout that started over at each append, or one that only scanned the
    // new bytes without the column they begin at, would disagree here.
    for ([_][]const u8{ "你", "好ab\n", "las", "t\n", "\x1b[31", "mred\x1b[0m\n" }) |piece| {
        try s.transcript.appendSlice(a, piece);
        const rows = try s.logRows();
        const whole = try visualRows(a, s.transcript.items, s.cols);
        defer a.free(whole);
        try std.testing.expectEqualSlices(usize, whole, rows);
    }
    // A narrower window is a different layout, not an extension of this one.
    s.cols = 3;
    {
        const rows = try s.logRows();
        const whole = try visualRows(a, s.transcript.items, s.cols);
        defer a.free(whole);
        try std.testing.expectEqualSlices(usize, whole, rows);
        try std.testing.expect(rows.len > 1);
    }
    // Dropping the oldest lines moves every row start, so they are laid out
    // again against what is left rather than reused as they stand.
    s.cols = 4;
    _ = try s.logRows();
    try s.transcript.appendNTimes(a, 'x', max_transcript_bytes + 1);
    s.trimTranscript();
    {
        const rows = try s.logRows();
        const whole = try visualRows(a, s.transcript.items, s.cols);
        defer a.free(whole);
        try std.testing.expectEqualSlices(usize, whole, rows);
    }
}

test "status row stays reserved with or without worker progress" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var s = Screen.init(a, io, false);
    defer s.deinit();
    s.rows = 16;
    s.input_rows = 3;
    try std.testing.expectEqual(@as(usize, 12), s.logBottom());
    s.setProgress("thinking… 1s · in 10 · out 0");
    try std.testing.expectEqual(@as(usize, 0), s.progress_len);
    try std.testing.expect(try s.drain());
    try std.testing.expectEqualStrings("thinking… 1s · in 10 · out 0", s.progress[0..s.progress_len]);
    try std.testing.expectEqual(@as(usize, 12), s.logBottom());
    try std.testing.expectEqual(@as(usize, 14), s.inputTop());
    try std.testing.expectEqual(@as(usize, 0), s.transcript.items.len);
    try std.testing.expect(!try s.drain());
    s.setProgress("");
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.progress_len);
    try std.testing.expectEqual(@as(usize, 12), s.logBottom());
    try std.testing.expectEqual(@as(usize, 14), s.inputTop());
}

test "pending inputs stay out of the log until dispatch and cancellation drops the preview" {
    var s = Screen.init(std.testing.allocator, std.testing.io, false);
    defer s.deinit();
    var first = "first".*;
    s.showWaiting(&first);
    s.showWaiting("⚠️\n\x1b[2Jnext");
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&w);
    try std.testing.expectEqualStrings(RESET ++ ansi.YELLOW ++ "" ++ RESET ++ " (2): ⚠️ next  " ++ RESET, w.buffered());
    try std.testing.expectEqual(0, s.transcript.items.len);
    try std.testing.expectEqual(0, s.queued.items.len);
    try s.dispatchWaiting(&.{&first});
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(1, s.waiting);
    try std.testing.expectEqualStrings(Screen.prompt ++ "first\n", s.transcript.items);
    s.clearWaiting();
    w = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&w);
    try std.testing.expectEqualStrings(RESET ++ RESET, w.buffered());
    try std.testing.expectEqualStrings(Screen.prompt ++ "first\n", s.transcript.items);
}

test "copy notice is right aligned beside status and yields in narrow windows" {
    var s = Screen.init(std.testing.allocator, std.testing.io, false);
    defer s.deinit();
    const progress = "thinking…";
    @memcpy(s.progress[0..progress.len], progress);
    s.progress_len = progress.len;
    const notice = "已请求复制 2 个字符";
    @memcpy(s.notice[0..notice.len], notice);
    s.notice_len = notice.len;
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&w);
    try std.testing.expectEqualStrings(RESET ++ "thinking…" ++ RESET ++ "\x1b[23;62H已请求复制 2 个字符" ++ RESET, w.buffered());

    s.cols = 20;
    w = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&w);
    try std.testing.expectEqualStrings(RESET ++ "thinking…" ++ RESET, w.buffered());

    // Long UTF-8 status text is clipped on cell boundaries, never wrapped.
    s.cols = 3;
    const wide = "你好";
    @memcpy(s.progress[0..wide.len], wide);
    s.progress_len = wide.len;
    w = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&w);
    try std.testing.expectEqualStrings(RESET ++ "你" ++ RESET, w.buffered());

    // The same positioning is used by a full repaint and a status-only update.
    s.cols = 80;
    s.progress_len = 0;
    w = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&w);
    try std.testing.expectEqualStrings(RESET ++ RESET ++ "\x1b[23;62H已请求复制 2 个字符" ++ RESET, w.buffered());
}

test "table redraw replaces both painted and queued rows without storing cursor escapes" {
    var s = Screen.init(std.testing.allocator, std.testing.io, true);
    defer {
        s.active = false;
        s.deinit();
    }
    s.buffered = true;
    var buf: [64]u8 = undefined;
    var log = s.logWriter(&buf);
    try s.writeLog("prior\nheader\nrule\n");
    try std.testing.expect(try s.drain());
    try s.writeLog("row\n");
    try LogWriter.rewind(&log.writer, 3);
    try s.writeLog("intermediate\n");
    try LogWriter.rewind(&log.writer, 1);
    try s.writeLog("updated\nrule\nrow\n");
    try std.testing.expect(try s.drain());
    try std.testing.expectEqualStrings("prior\nupdated\nrule\nrow\n", s.transcript.items);
}

test "animation frames repaint only status and keep the saved log cursor" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;
    s.buffered = true;
    try s.writeLog("conversation\n");
    s.setProgress("first frame");
    try s.reserveInput(1, false);
    const before = try readOutput(tmp.dir, a);
    defer a.free(before);

    s.setProgress("next frame");
    try std.testing.expect(try s.drain());
    try std.testing.expect(!s.dirty);
    try s.reserveInput(1, false);
    const after = try readOutput(tmp.dir, a);
    defer a.free(after);
    const frame = after[before.len..];
    try std.testing.expect(std.mem.indexOf(u8, frame, "next frame") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[2K") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[0J") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "conversation") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, SHOW_CURSOR) == null);
    // The restore back to the log end re-saves it: a terminal that pops what
    // it restores must still find the position saved for the next return.
    try std.testing.expect(std.mem.endsWith(u8, frame, RETURN_TO_LOG ++ SYNC_END));

    // Clearing status keeps the layout stable and only repaints the row.
    s.setProgress("");
    try std.testing.expect(try s.drain());
    try std.testing.expect(!s.dirty);
    try s.reserveInput(1, false);
    try std.testing.expect(!s.dirty);
}

test "streamed output appends without clearing and history still replays" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;
    s.buffered = true;
    try s.writeLog("initial\n");
    try s.reserveInput(1, false);
    const before = try readOutput(tmp.dir, a);
    defer a.free(before);
    try s.writeLog("new\ntext");
    try s.reserveInput(1, false);
    const after = try readOutput(tmp.dir, a);
    defer a.free(after);
    const appended = after[before.len..];
    try std.testing.expect(std.mem.indexOf(u8, appended, "new\r\ntext") != null);
    try std.testing.expect(std.mem.indexOf(u8, appended, "initial") == null);
    try std.testing.expect(std.mem.indexOf(u8, appended, "\x1b[0J") == null);
    try std.testing.expect(std.mem.startsWith(u8, appended, SYNC_BEGIN));
    try std.testing.expect(std.mem.endsWith(u8, appended, SYNC_END));
    try std.testing.expectEqual(s.transcript.items.len, s.rendered_len);

    // Explicit redraws still reconstruct the complete visible transcript.
    try s.reserveInput(1, true);
    const replayed = try readOutput(tmp.dir, a);
    defer a.free(replayed);
    try std.testing.expect(std.mem.indexOf(u8, replayed, SHOW_CURSOR) == null);
    const redraw = replayed[after.len..];
    try std.testing.expect(std.mem.startsWith(u8, redraw, SYNC_BEGIN));
    try std.testing.expect(std.mem.endsWith(u8, redraw, SYNC_END));
    try std.testing.expect(std.mem.indexOf(u8, redraw, "initial\r\nnew\r\ntext") != null);
}

test "layout paints never end the editor synchronized frame" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;
    s.buffered = true;
    s.editor_frame = true;

    // Initial replay, status-only tick, streaming append, and forced replay.
    try s.writeLog("initial\n");
    try s.reserveInput(1, false);
    s.setProgress("thinking");
    try s.reserveInput(1, false);
    try s.writeLog("streamed\n");
    try s.reserveInput(1, false);
    try s.reserveInput(1, true);
    const written = try readOutput(tmp.dir, a);
    defer a.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "thinking") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "streamed") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, SYNC_BEGIN) == null);
    try std.testing.expect(std.mem.indexOf(u8, written, SYNC_END) == null);
    try std.testing.expect(std.mem.indexOf(u8, written, SHOW_CURSOR) == null);

    // Standalone repaints must still release their own synchronized frame.
    s.editor_frame = false;
    try s.reserveInput(1, true);
    const standalone = try readOutput(tmp.dir, a);
    defer a.free(standalone);
    try std.testing.expect(std.mem.startsWith(u8, standalone[written.len..], SYNC_BEGIN));
    try std.testing.expect(std.mem.endsWith(u8, standalone, SYNC_END));
}

test "viewport restores hidden SGR state without replaying terminal commands" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try restoreRendition(&w, "\x1b[31mred\x1b[1mbold\x1b[2J\x1b]52;c;ignored\x07");
    try std.testing.expectEqualStrings(RESET ++ "\x1b[31m\x1b[1m", w.buffered());
    w.end = 0;
    try restoreRendition(&w, "plain history");
    try std.testing.expectEqualStrings(RESET, w.buffered());
}

test "a row's SGR prefix restarts at the last full reset" {
    const a = std.testing.allocator;
    {
        // Row 1 opens under a bold its own bytes carry; what precedes the row
        // is a red that a full reset has cancelled, so the replayed prefix is
        // just the bold.
        var layout: Rows = .{};
        defer layout.deinit(a);
        _ = try layout.of(a, "\x1b[31mred\x1b[0m\x1b[1m\nbold\n", 80);
        try std.testing.expectEqualStrings("\x1b[1m", layout.sgrBefore(1));
    }
    {
        // Without a reset nothing is cancelled and the whole history stands.
        var layout: Rows = .{};
        defer layout.deinit(a);
        _ = try layout.of(a, "\x1b[31mred\x1b[1m\nbold\n", 80);
        try std.testing.expectEqualStrings("\x1b[31m\x1b[1m", layout.sgrBefore(1));
    }
    {
        // `ESC[m` is a full reset too, and the mark it sets carries into the
        // rows a later scan adds.
        var layout: Rows = .{};
        defer layout.deinit(a);
        _ = try layout.of(a, "\x1b[31mred\x1b[0m\n", 80);
        _ = try layout.of(a, "\x1b[31mred\x1b[0m\nbold\x1b[m\n\x1b[2mitalic\n", 80);
        try std.testing.expectEqualStrings("", layout.sgrBefore(1));
        try std.testing.expectEqualStrings("", layout.sgrBefore(2));
        try std.testing.expectEqualStrings("\x1b[2m", layout.sgrBefore(3));
    }
}

test "replay restores color when viewport begins inside a wrapped span" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;
    s.input_rows = 21; // Leave two log rows plus the permanent status row.
    try s.transcript.appendSlice(a, "\x1b[31m");
    try s.transcript.appendNTimes(a, 'x', 80);
    try s.transcript.appendNTimes(a, 'y', 80);
    try s.transcript.appendNTimes(a, 'z', 80);
    try s.transcript.appendSlice(a, RESET);
    try s.replay();
    const output = try readOutput(tmp.dir, a);
    defer a.free(output);
    // Only the last two wrapped rows fit; their opening red code is hidden.
    try std.testing.expect(std.mem.indexOf(u8, output, RESET ++ "\x1b[31myyyy") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "xxxx") == null);
}

test "wheel scrolls three visual rows while keyboard scrolls a page" {
    var s = Screen.init(std.testing.allocator, std.testing.io, false);
    defer s.deinit();
    s.rows = 12;
    for (0..40) |_| try s.transcript.appendSlice(s.allocator, "line\n");

    try s.scroll(true, false);
    try std.testing.expectEqual(@as(usize, 3), s.scroll_rows);
    try s.scroll(true, false);
    try std.testing.expectEqual(@as(usize, 6), s.scroll_rows);
    try s.scroll(false, false);
    try std.testing.expectEqual(@as(usize, 3), s.scroll_rows);
    try s.scroll(true, true);
    try std.testing.expectEqual(@as(usize, 12), s.scroll_rows);
    try s.scroll(false, true);
    try std.testing.expectEqual(@as(usize, 3), s.scroll_rows);
    try s.scroll(false, true);
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);

    for (0..20) |_| try s.scroll(true, false);
    const offsets = try visualRows(s.allocator, s.transcript.items, s.cols);
    defer s.allocator.free(offsets);
    try std.testing.expectEqual(offsets.len - s.logBottom(), s.scroll_rows);
    for (0..20) |_| try s.scroll(false, false);
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);
}

test "buffered output is drained by the UI and keeps a scrolled viewport anchored" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.rows = 5;
    s.cols = 20;
    s.buffered = true;
    try s.writeLog("one\ntwo\nthree\nfour\nfive\nsix");
    try std.testing.expectEqual(@as(usize, 0), s.transcript.items.len);
    try std.testing.expect(try s.drain());
    try s.scroll(true, false);
    try std.testing.expectEqual(@as(usize, 3), s.scroll_rows);
    try s.writeLog("\nseven\neight");
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 5), s.scroll_rows);
    try s.scroll(false, false);
    try s.scroll(false, false);
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);
    try std.testing.expect(!try s.drain());
}

test "submitted input follows latest buffered output and clears history selection" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.rows = 5;
    s.cols = 20;
    s.buffered = true;
    try s.writeLog("one\ntwo\nthree\nfour\nfive\nsix");
    try s.scroll(true, false);
    try std.testing.expect(s.scroll_rows > 0);
    s.anchor = 0;
    s.anchor_end = 3;
    s.selection_start = 0;
    s.selection_end = 3;
    s.dragging = true;
    s.dirty = false;
    try s.writeLog("\nseven\neight");

    s.followLatest();
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);
    try std.testing.expect(s.anchor == null);
    try std.testing.expectEqual(@as(usize, 0), s.anchor_end);
    try std.testing.expectEqual(@as(usize, 0), s.selection_start);
    try std.testing.expectEqual(@as(usize, 0), s.selection_end);
    try std.testing.expect(!s.dragging);
    try std.testing.expect(s.dirty);
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);
    try s.writeLog("\nnine");
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);

    // Following output does not prevent browsing history again.
    try s.scroll(true, false);
    try std.testing.expect(s.scroll_rows > 0);
}

test "the log region keeps at least one row above the input" {
    var s: Screen = .{ .allocator = std.testing.allocator, .io = std.testing.io, .out = undefined, .active = false };
    s.rows = 24;
    s.input_rows = 1;
    try expectEqual(22, s.logBottom());
    try expectEqual(24, s.inputTop());
    s.input_rows = 23;
    try expectEqual(1, s.logBottom());
    s.input_rows = 40;
    try expectEqual(1, s.logBottom());
}

/// Read what a screen wrote to its temporary output file.
fn readOutput(dir: std.Io.Dir, allocator: std.mem.Allocator) ![]u8 {
    return dir.readFileAlloc(std.testing.io, "out", allocator, .limited(1 << 20));
}

test "the status line repaints at its longest without failing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    defer {
        s.active = false;
        s.deinit();
    }
    // A wide terminal with the longest progress line, the longest summaries
    // and the longest notice on it at once: the frame is longer than a small
    // buffer holds, and a repaint that cannot fit must not take the session
    // down with it.
    s.rows = 40;
    s.cols = 800;
    @memset(&s.progress, 'p');
    s.progress_len = s.progress.len;
    @memset(&s.thinking_summary, 't');
    s.thinking_summary_len = s.thinking_summary.len;
    @memset(&s.turn_summary, 'u');
    s.turn_summary_len = s.turn_summary.len;
    @memset(&s.notice, 'n');
    s.notice_len = s.notice.len;
    s.status_dirty = true;
    try s.repaintStatus();
    const output = try readOutput(tmp.dir, a);
    defer a.free(output);
    // The frame really is longer than the buffer the fixed-size writer had.
    try std.testing.expect(output.len > 512);
    try std.testing.expect(std.mem.indexOf(u8, output, "pppp") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "nnnn") != null);
}

test "Ctrl+L scrolls the conversation out of view and scrolling up brings it back" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;

    // More conversation than the log region has rows.
    var buf: [32]u8 = undefined;
    for (1..41) |n| try s.writeLog(try std.fmt.bufPrint(&buf, "old line {d}\n", .{n}));
    try s.reserveInput(1, false);
    const painted = try readOutput(tmp.dir, a);
    defer a.free(painted);
    try std.testing.expect(std.mem.indexOf(u8, painted, "old line 40") != null);

    // Ctrl+L hides the conversation on a blank screen, and deletes nothing.
    s.clearView();
    try s.reserveInput(1, true);
    const cleared = try readOutput(tmp.dir, a);
    defer a.free(cleared);
    const frame = cleared[painted.len..];
    try std.testing.expect(std.mem.indexOf(u8, frame, "old line") == null);
    try std.testing.expectEqual(s.transcript.items.len, s.cleared_bytes);

    // What arrives after the clear lands on the blank screen, and the rows
    // above the clear point stay out of view while the view follows it.
    try s.writeLog("fresh line\n");
    try s.reserveInput(1, true);
    const after = try readOutput(tmp.dir, a);
    defer a.free(after);
    const fresh = after[cleared.len..];
    try std.testing.expect(std.mem.indexOf(u8, fresh, "fresh line") != null);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "old line") == null);

    // Scrolling up brings the scrolled-away conversation back: one page up is
    // the screen that was just cleared.
    try s.scroll(true, true);
    try s.reserveInput(1, true);
    const back = try readOutput(tmp.dir, a);
    defer a.free(back);
    const history = back[after.len..];
    try std.testing.expect(std.mem.indexOf(u8, history, "old line 40\r\n") != null);

    // The page above it holds the oldest history, where nothing that arrived
    // after the clear is drawn.
    try s.scroll(true, true);
    try s.reserveInput(1, true);
    const older = try readOutput(tmp.dir, a);
    defer a.free(older);
    const page = older[back.len..];
    try std.testing.expect(std.mem.indexOf(u8, page, "old line 1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "fresh line") == null);
}

test "a cleared screen scrolls back even when the conversation fits the region" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;

    // Far fewer rows than the log region has: the whole conversation was on
    // the screen, and Ctrl+L must not lose it.
    try s.writeLog("old line 1\nold line 2\n");
    try s.reserveInput(1, false);
    const painted = try readOutput(tmp.dir, a);
    defer a.free(painted);
    try std.testing.expect(std.mem.indexOf(u8, painted, "old line 1") != null);

    // Ctrl+L hides it on a blank screen.
    s.clearView();
    try s.reserveInput(1, true);
    const cleared = try readOutput(tmp.dir, a);
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared[painted.len..], "old line") == null);

    // Scrolling up brings the whole of it back; it fits in one window.
    try s.scroll(true, true);
    try s.reserveInput(1, true);
    const back = try readOutput(tmp.dir, a);
    defer a.free(back);
    const history = back[cleared.len..];
    try std.testing.expect(std.mem.indexOf(u8, history, "old line 1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, history, "old line 2\r\n") != null);

    // Scrolling down returns to the blank screen.
    try s.scroll(false, true);
    try s.reserveInput(1, true);
    const down = try readOutput(tmp.dir, a);
    defer a.free(down);
    try std.testing.expect(std.mem.indexOf(u8, down[back.len..], "old line") == null);
}

test "clearing the log for a new session empties the screen and the queue" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    defer s.row_starts.deinit(a);
    defer s.transcript.deinit(a);
    defer s.queued.deinit(a);
    s.out = file;
    s.buffered = true;
    s.cols = 40;
    try s.writeLog("old conversation\n");
    try s.reserveInput(1, false);
    const before = try readOutput(tmp.dir, a);
    defer a.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "old conversation") != null);

    // Progress, a queued answer and a selection all belong to the session that
    // is about to be left.
    s.setProgress("thinking…");
    try s.writeLog("streaming answer");
    s.selection_start = 0;
    s.selection_end = 4;
    s.scroll_rows = 1;
    s.clearLog();
    try std.testing.expectEqual(@as(usize, 0), s.transcript.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.queued.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.rendered_len);
    try std.testing.expectEqual(@as(usize, 0), s.scroll_rows);
    try std.testing.expectEqual(@as(usize, 0), s.progress_len);
    try std.testing.expectEqual(s.selection_start, s.selection_end);
    try std.testing.expect(s.dirty);

    // The next frame clears the whole screen and paints nothing above the
    // prompt: the new session starts on the screen a new process starts on.
    try s.reserveInput(1, false);
    const after = try readOutput(tmp.dir, a);
    defer a.free(after);
    const frame = after[before.len..];
    try std.testing.expect(std.mem.indexOf(u8, frame, ansi.HOME_POSITION ++ ansi.CLEAR_SCREEN_END) != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "old conversation") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "streaming answer") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "thinking") == null);
    try std.testing.expectEqual(@as(usize, 0), s.transcript.items.len);
}

test "the conversation is drawn in a region above the reserved input row" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);

    var s = Screen.init(allocator, std.testing.io, true);
    defer s.row_starts.deinit(allocator);
    defer s.transcript.deinit(allocator);
    s.out = file;
    s.cols = 40;

    try s.writeLog("hello\n");
    try s.writeLog("world\n");
    try std.testing.expectEqualStrings("hello\nworld\n", s.transcript.items);

    const written = try readOutput(tmp.dir, allocator);
    defer allocator.free(written);
    // Rows 1..22 are the log, row 23 is status, row 24 is the prompt.
    try expect(std.mem.indexOf(u8, written, "\x1b[1;22r") != null);
    // Every newline reaches the terminal as CRLF, written and repainted
    // alike: the editor turns off output post-processing, so a bare newline
    // would not return to column 1.
    try expect(std.mem.indexOf(u8, written, "hello\r\nworld\r\n") != null);
    try expect(std.mem.indexOf(u8, written, "\x1b[23;1H\x1b[0J") != null);

    // A repaint writes the same bytes the direct write did.
    try s.reserveInput(3, false);
    const repainted = try readOutput(tmp.dir, allocator);
    defer allocator.free(repainted);
    try expect(std.mem.indexOf(u8, repainted, "hello\r\nworld\r\n") != null);

    // Finishing the read clears the prompt rows and leaves the log cursor.
    // `prepareInput` saves that cursor; `endInput` must restore it rather than
    // save the editor's own position over it.
    try s.prepareInput();
    const saved = try readOutput(tmp.dir, allocator);
    defer allocator.free(saved);
    try expect(std.mem.endsWith(u8, saved, SAVE_CURSOR));
    const mark = saved.len;

    try s.endInput();
    const after = try readOutput(tmp.dir, allocator);
    defer allocator.free(after);
    const cleared = after[mark..];
    // The rows of the input block are handed back. The save after the restore
    // records the log position just returned to — saving before the restore
    // would strand the next write in the prompt rows, where the following
    // draw erases it — and keeps it saved for terminals that pop what they
    // restore.
    try expect(std.mem.endsWith(u8, cleared, "\x1b[24;1H\x1b[0J\x1b8\x1b7"));

    // The question is written straight after the restore, so it appears in the
    // conversation immediately instead of waiting for a full repaint.
    try s.writeLog("hello\n");
    const echoed = try readOutput(tmp.dir, allocator);
    defer allocator.free(echoed);
    try expect(std.mem.endsWith(u8, echoed, "\x1b[24;1H\x1b[0J\x1b8\x1b7hello\r\n"));
}

test "a multi-row input is handed back and the next write repaints the log" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);

    var s = Screen.init(allocator, std.testing.io, true);
    defer s.row_starts.deinit(allocator);
    defer s.transcript.deinit(allocator);
    s.out = file;
    s.cols = 40;

    try s.writeLog("question\n");
    try s.reserveInput(3, false);
    try s.endInput();

    const cleared = try readOutput(tmp.dir, allocator);
    defer allocator.free(cleared);
    // The rows of the three-row input block are cleared.
    try expect(std.mem.endsWith(u8, cleared, "\x1b[22;1H\x1b[0J\x1b8\x1b7"));
    try expect(s.dirty);

    // The next write gives the rows back with a one-row prompt at the bottom.
    try s.writeLog("answer\n");
    const repainted = try readOutput(tmp.dir, allocator);
    defer allocator.free(repainted);
    try expect(std.mem.indexOf(u8, repainted, "\x1b[1;22r") != null);
    try expect(std.mem.indexOf(u8, repainted, "question\r\n") != null);
    try expect(std.mem.endsWith(u8, repainted, "answer\r\n"));
}

test "a taller input repaints the log in a shorter region" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);

    var s = Screen.init(allocator, std.testing.io, true);
    defer s.row_starts.deinit(allocator);
    defer s.transcript.deinit(allocator);
    s.out = file;
    s.cols = 40;

    try s.writeLog("answer\n");
    try s.reserveInput(3, false);

    const written = try readOutput(tmp.dir, allocator);
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "\x1b[1;20r") != null);
    // The transcript is written again so the newest line stays above the
    // input: the direct write and the repaint alike end the line with CRLF.
    try expectEqual(2, std.mem.count(u8, written, "answer\r\n"));
    try expect(std.mem.indexOf(u8, written, "\x1b[21;1H\x1b[0J") != null);
}

test "a transcript past its bound drops the oldest whole lines and moves its offsets" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();

    // Identical lines make a line boundary easy to check on both sides.
    const line = "0123456789abcdef\n";
    while (s.transcript.items.len <= max_transcript_bytes) try s.transcript.appendSlice(a, line);
    const before = s.transcript.items.len;

    // A selection that starts in the part about to go and ends in the part
    // that stays, with a drag anchored near the front, and a screen cleared at
    // the very end, which must stay cleared at the very end afterwards.
    s.rendered_len = before;
    s.cleared_bytes = before;
    s.selection_start = line.len;
    s.selection_end = before - line.len;
    s.anchor = line.len;
    s.anchor_end = 2 * line.len;

    s.trimTranscript();

    const after = s.transcript.items.len;
    const dropped = before - after;
    try std.testing.expect(after <= max_transcript_bytes);
    try std.testing.expectEqual(@as(usize, 0), after % line.len);
    try std.testing.expectEqualStrings(line, s.transcript.items[0..line.len]);
    try std.testing.expectEqualStrings(line, s.transcript.items[after - line.len ..]);

    // Offsets into the transcript move with it, and the dropped selection
    // collapses instead of pointing at bytes that are gone.
    try std.testing.expectEqual(after, s.rendered_len);
    try std.testing.expectEqual(after, s.cleared_bytes);
    try std.testing.expectEqual(@as(usize, 0), s.selection_start);
    try std.testing.expectEqual(before - line.len - dropped, s.selection_end);
    try std.testing.expectEqual(@as(usize, 0), s.anchor.?);
    try std.testing.expectEqual(@as(usize, 0), s.anchor_end);
    try std.testing.expect(s.dirty);

    // Nothing is cut while it fits.
    const kept = s.transcript.items.len;
    s.dirty = false;
    s.trimTranscript();
    try std.testing.expectEqual(kept, s.transcript.items.len);
    try std.testing.expect(!s.dirty);
}

test "a tail with no line boundary keeps the newest half instead of emptying the transcript" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();

    // The bound is outgrown with no newline in the newer half: one long line
    // with no terminator of its own.
    const line = "0123456789abcdef\n";
    while (s.transcript.items.len + line.len <= max_transcript_bytes) try s.transcript.appendSlice(a, line);
    const head = s.transcript.items.len;
    try s.transcript.appendNTimes(a, 'x', max_transcript_bytes / 2 + 1);
    const before = s.transcript.items.len;

    s.rendered_len = before;
    s.selection_start = line.len;
    s.selection_end = before - line.len;
    s.anchor = line.len;
    s.anchor_end = 2 * line.len;

    s.trimTranscript();

    // What is left is the tail itself: with no boundary to cut on, the
    // midpoint is the fallback and the conversation survives the trim.
    const after = s.transcript.items.len;
    const dropped = before - after;
    try std.testing.expect(after > 0);
    try std.testing.expectEqual(max_transcript_bytes / 2, after);
    try std.testing.expectEqual(head + 1, dropped);
    for (s.transcript.items) |byte| try std.testing.expect(byte == 'x');

    // Offsets into the transcript move with it as they do on a line cut.
    try std.testing.expectEqual(after, s.rendered_len);
    try std.testing.expectEqual(@as(usize, 0), s.selection_start);
    try std.testing.expectEqual(after - line.len, s.selection_end);
    try std.testing.expectEqual(@as(usize, 0), s.anchor.?);
    try std.testing.expectEqual(@as(usize, 0), s.anchor_end);
    try std.testing.expect(s.dirty);
}

test "a tail whose only newline is its last byte keeps the newest half" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();

    // The one boundary in the newer half sits at the very end: cutting there
    // would drop the tail whole, the same as having none to cut on.
    const line = "0123456789abcdef\n";
    while (s.transcript.items.len + line.len <= max_transcript_bytes) try s.transcript.appendSlice(a, line);
    const head = s.transcript.items.len;
    try s.transcript.appendNTimes(a, 'x', max_transcript_bytes / 2 + 1);
    try s.transcript.append(a, '\n');
    const before = s.transcript.items.len;

    s.trimTranscript();

    const after = s.transcript.items.len;
    const dropped = before - after;
    try std.testing.expect(after > 0);
    try std.testing.expectEqual(max_transcript_bytes / 2, after);
    try std.testing.expectEqual(head + 2, dropped);
    try std.testing.expectEqual(@as(u8, '\n'), s.transcript.items[after - 1]);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, s.transcript.items[0 .. after - 1], '\n'));
}

test "question geometry keeps log status thinking and editor disjoint" {
    var s = Screen.init(std.testing.allocator, std.testing.io, false);
    defer s.deinit();
    for (3..25) |rows| {
        s.rows = rows;
        for (1..30) |input| {
            s.input_rows = input;
            for ([_]usize{ 0, 1, 8 }) |questions| {
                s.question_rows = questions;
                for (0..2) |thinking| {
                    s.thinking_rows = thinking;
                    try expect(s.logBottom() >= 1);
                    try expectEqual(s.logBottom() + 1, s.questionTop());
                    try expectEqual(s.questionTop() + s.questionRows(), s.statusRow());
                    try expectEqual(s.statusRow() + 1, s.thinkingTop());
                    try expectEqual(s.thinkingTop() + s.thinkingRows(), s.inputTop());
                    try expectEqual(rows + 1, s.inputTop() + s.usableInputRows());
                    try expect(s.questionRows() <= questions);
                    try expect(s.thinkingRows() <= thinking);
                }
            }
        }
    }
    // Less than three rows cannot fit all mandatory regions. Suppress the
    // optional panels and at least keep emitted status/editor addresses valid.
    for (1..3) |rows| {
        s.rows = rows;
        s.question_rows = 8;
        s.thinking_rows = 1;
        try expectEqual(@as(usize, 0), s.questionRows());
        try expectEqual(@as(usize, 0), s.thinkingRows());
        try expect(s.statusRow() >= 1 and s.statusRow() <= rows);
        try expect(s.inputTop() >= 1 and s.inputTop() <= rows);
    }
}

test "question dock gives thinking its row and returns space when panels close" {
    var s = Screen.init(std.testing.allocator, std.testing.io, false);
    defer s.deinit();
    s.rows = 8;
    s.question_rows = 8;
    try expectEqual(@as(usize, 5), s.questionRows());
    s.thinking_rows = 1;
    try expectEqual(@as(usize, 4), s.questionRows());
    try expectEqual(@as(usize, 6), s.statusRow());
    try expectEqual(@as(usize, 7), s.thinkingTop());
    try expectEqual(@as(usize, 8), s.inputTop());
    s.question_rows = 0;
    try expectEqual(@as(usize, 5), s.logBottom());
    s.thinking_rows = 0;
    try expectEqual(@as(usize, 6), s.logBottom());
}

test "thinking paint does not wrap into editor on narrow question viewports" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();
    s.rows = 8;
    s.question_rows = 3;
    s.thinking_rows = 1;
    try s.thinking.appendSlice(a, "longword中文");
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    for (1..25) |columns| {
        s.cols = columns;
        aw.clearRetainingCapacity();
        try s.writeThinking(&aw.writer);
        try expect(std.mem.indexOfAny(u8, aw.written(), "\r\n") == null);
        // Cursor addressing and styling have zero width; only painted cells count.
        try expect(term.width(aw.written()) <= columns -| 1);
    }
}

test "the thinking panel keeps only the rows the window can spare" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();
    s.rows = 24;
    s.input_rows = 1;
    try expectEqual(@as(usize, 0), s.thinkingRows());
    try expectEqual(@as(usize, 22), s.logBottom());
    try expectEqual(@as(usize, 23), s.statusRow());
    try expectEqual(@as(usize, 24), s.inputTop());

    s.thinking_rows = thinking_panel_rows;
    try expectEqual(@as(usize, 1), s.thinkingRows());
    try expectEqual(@as(usize, 21), s.logBottom());
    try expectEqual(@as(usize, 22), s.statusRow());
    try expectEqual(@as(usize, 23), s.thinkingTop());
    try expectEqual(@as(usize, 24), s.inputTop());

    // A short window gives the panel what is left over, down to nothing: the
    // status line and one row of conversation always stay.
    s.rows = 8;
    try expectEqual(@as(usize, 1), s.thinkingRows());
    try expectEqual(@as(usize, 5), s.logBottom());
    s.rows = 5;
    try expectEqual(@as(usize, 1), s.thinkingRows());
    try expectEqual(@as(usize, 2), s.logBottom());
    s.rows = 3;
    try expectEqual(@as(usize, 0), s.thinkingRows());
    try expectEqual(@as(usize, 1), s.logBottom());
    s.rows = 24;

    // A taller editor pushes the panel up with it rather than under the prompt.
    s.input_rows = 6;
    try expectEqual(@as(usize, 1), s.thinkingRows());
    try expectEqual(@as(usize, 19), s.inputTop());
    try expectEqual(@as(usize, 16), s.logBottom());
}

test "reasoning is drawn in the panel and never in the conversation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    s.buffered = true;
    defer {
        s.active = false;
        s.deinit();
    }
    try s.writeLog("conversation\n");
    try s.reserveInput(1, false);

    s.publishThinking("first ");
    s.publishThinking("thought");
    try std.testing.expect(try s.drain());
    try s.reserveInput(1, false);
    const drawn = try readOutput(tmp.dir, a);
    defer a.free(drawn);
    // The newest row of the panel is its bottom one, directly above the prompt.
    var expected: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&expected, "{s}{d};1H{s}{s}{s}  first thought{s}", .{
        "\x1b[", s.thinkingTop() + s.thinkingRows() - 1, "\x1b[2K", ansi.DIM, "", RESET,
    });
    try std.testing.expect(std.mem.indexOf(u8, drawn, line) != null);
    // Nothing of it joins the transcript, so a redraw cannot bring it back.
    try std.testing.expect(std.mem.indexOf(u8, s.transcript.items, "first thought") == null);

    // The whole reasoning is not kept once the panel closes: only the line the
    // turn writes for it joins the conversation.
    s.hideThinking();
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.thinkingRows());
    try std.testing.expectEqual(@as(usize, 22), s.logBottom());
    try s.writeLog("folded\n");
    try s.reserveInput(1, false);
    const after = try readOutput(tmp.dir, a);
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after[drawn.len..], "first thought") == null);
    try std.testing.expect(std.mem.indexOf(u8, after[drawn.len..], "folded") != null);
}

test "the panel scrolls to the newest reasoning and skips blank rows" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    s.buffered = true;
    defer {
        s.active = false;
        s.deinit();
    }

    const thinking = [_][]const u8{ "one\n", "\n", "two\n", "\n", "three\n", "\n", "four\n", "five\n", "six\n", "seven\n" };
    for (thinking) |delta| s.publishThinking(delta);
    try std.testing.expect(try s.drain());
    try s.reserveInput(1, false);
    const drawn = try readOutput(tmp.dir, a);
    defer a.free(drawn);
    // One row: the newest piece of thought, with the blanks dropped before it.
    try std.testing.expect(std.mem.indexOf(u8, drawn, "seven") != null);
    try std.testing.expect(std.mem.indexOf(u8, drawn, "six") == null);
    try std.testing.expect(std.mem.indexOf(u8, drawn, "two") == null);
    try std.testing.expect(std.mem.indexOf(u8, drawn, "one") == null);

    // Only a tail of the reasoning is kept, so a long thought cannot grow the
    // process: what the panel can scroll to is bounded.
    var filler: [thinking_capacity_bytes * 2]u8 = undefined;
    for (&filler, 0..) |*byte, index| byte.* = if (index % 32 == 31) '\n' else 'x';
    s.publishThinking(&filler);
    try std.testing.expect(try s.drain());
    try std.testing.expect(s.thinking.items.len <= thinking_capacity_bytes);
}

test "a screen with no terminal takes no reasoning at all" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();
    s.publishThinking("ignored");
    try std.testing.expectEqual(@as(usize, 0), s.pending_thinking.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.thinking_rows);
}

test "reasoning wraps at a space, breaks a long word, and drops blank lines" {
    const a = std.testing.allocator;
    var lines = try wrapThinking(a, "the host knows where the prize is", 16);
    defer lines.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqualStrings("the host knows", lines.items[0]);
    try std.testing.expectEqualStrings("where the prize", lines.items[1]);
    try std.testing.expectEqualStrings("is", lines.items[2]);

    // A word wider than the window is still broken, or its row could not be
    // drawn at all; a newline ends a line wherever it falls.
    var wide = try wrapThinking(a, "abcdefghijkl\n\nsecond thought", 8);
    defer wide.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), wide.items.len);
    try std.testing.expectEqualStrings("abcdefgh", wide.items[0]);
    try std.testing.expectEqualStrings("ijkl", wide.items[1]);
    try std.testing.expectEqualStrings("second", wide.items[2]);
    try std.testing.expectEqualStrings("thought", wide.items[3]);
}

test "completed thinking stays in status through delayed and immediate panel closes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var s = Screen.init(a, std.testing.io, true);
    s.out = file;
    s.buffered = true;
    defer {
        s.active = false;
        s.deinit();
    }

    s.publishThinking("the reasoning that led here");
    try std.testing.expect(try s.drain());
    try s.reserveInput(1, false);
    try std.testing.expectEqual(@as(usize, 1), s.thinkingRows());

    // The answer has begun, and the panel is to stay for a while longer.
    const summary = "✻ Thought for 1.2s";
    s.scheduleThinkingCloseAfter(summary, 60_000);
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 1), s.thinkingRows());
    var buf: [512]u8 = undefined;
    var status = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&status);
    try std.testing.expect(std.mem.indexOf(u8, status.buffered(), summary) != null);
    try std.testing.expect(std.mem.indexOf(u8, s.transcript.items, "Thought for") == null);

    // Immediate closure keeps the duration out of the error's transcript.
    try s.writeLog("  an error line\n");
    s.hideThinking();
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.thinkingRows());
    try std.testing.expectEqualStrings("  an error line\n", s.transcript.items);
    try std.testing.expectEqualStrings(summary, s.thinking_summary[0..s.thinking_summary_len]);

    // New thinking clears the old duration; a timed close preserves the new one.
    s.publishThinking("a second thought");
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.thinking_summary_len);
    s.scheduleThinkingCloseAfter("✻ Thought for 2.0s", 0);
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.thinkingRows());
    try std.testing.expectEqualStrings("✻ Thought for 2.0s", s.thinking_summary[0..s.thinking_summary_len]);
    try std.testing.expect(std.mem.indexOf(u8, s.transcript.items, "Thought for") == null);

    // A new turn without thinking must not inherit the previous duration.
    s.clearSummaries();
    try std.testing.expect(try s.drain());
    status = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&status);
    try std.testing.expect(std.mem.indexOf(u8, status.buffered(), "Thought for") == null);
    // A fast response may finish before the panel has ever been drained.
    s.publishThinking("fast thought");
    s.scheduleThinkingCloseAfter(summary, 60_000);
    s.hideThinking();
    try std.testing.expect(try s.drain());
    try std.testing.expectEqual(@as(usize, 0), s.thinkingRows());
    try std.testing.expectEqualStrings(summary, s.thinking_summary[0..s.thinking_summary_len]);
}

test "the turn's duration sits beside the thinking summary and leaves with the next turn" {
    const a = std.testing.allocator;
    var s = Screen.init(a, std.testing.io, false);
    defer s.deinit();
    s.turn_summary_len = 0;

    s.setTurnSummary("✻ Turn took 12.3s");
    try std.testing.expect(try s.drain());
    var buf: [512]u8 = undefined;
    var status = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&status);
    try std.testing.expectEqualStrings(
        RESET ++ RESET ++ ansi.DIM ++ "  ✻ Turn took 12.3s" ++ RESET,
        status.buffered(),
    );

    // With a thinking duration on the left, the two read as one line.
    @memcpy(s.thinking_summary[0.."✻ Thought for 4.2s".len], "✻ Thought for 4.2s");
    s.thinking_summary_len = "✻ Thought for 4.2s".len;
    status = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&status);
    try std.testing.expectEqualStrings(
        RESET ++ RESET ++ ansi.DIM ++ "  ✻ Thought for 4.2s" ++
            RESET ++ ansi.DIM ++ " · ✻ Turn took 12.3s" ++ RESET,
        status.buffered(),
    );

    // Neither survives into the next turn.
    s.clearSummaries();
    try std.testing.expect(try s.drain());
    status = std.Io.Writer.fixed(&buf);
    try s.writeStatus(&status);
    try std.testing.expectEqualStrings(RESET ++ RESET, status.buffered());
}
