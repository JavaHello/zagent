//! One edit in progress: buffer, cursor, rows and popup.

const std = @import("std");
const ansi = @import("../util/style.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const File = std.Io.File;

const Linenoise = @import("linenoise.zig").Linenoise;
const History = @import("history.zig").History;
const unicode = @import("unicode.zig");
const width = unicode.width;
const term = @import("term.zig");
const getColumns = term.getColumns;

const key_tab = 9;
const key_esc = 27;

const StartOrEnd = enum {
    start,
    end,
};

/// The part of a line that fits in the space left for it.
///
/// `start`: the offset of the first character from which everything after it
/// fits, so the caret stays visible in a line longer than the window.
///
/// `end`: the offset just past the part that fits from the beginning.
///
/// Both cut on a character boundary and count cells the way `width` does.
fn calculateStartOrEnd(comptime mode: StartOrEnd, buf: []const u8, avail_space: usize, total_width: usize) !usize {
    return switch (mode) {
        .end => unicode.fitEnd(buf, avail_space),
        .start => unicode.fitStart(buf, avail_space, total_width),
    };
}

/// What drawing runs on, reused across frames instead of being made anew for
/// each — one key or tick drew up to four fresh `Allocating` buffers before
/// this, every one of them freed again before the next key. Nothing kept here
/// outlives the call that fills it: all of it is written out to the terminal
/// before a buffer is cleared again, so `clearRetainingCapacity` between
/// frames is free once a frame has settled at its size.
pub const Scratch = struct {
    /// The allocator the buffers were taken from, null until the first draw.
    taken: ?Allocator = null,
    /// The frame published to the terminal in one write: erasures, popup,
    /// input rows and the cursor position.
    frame: std.Io.Writer.Allocating = undefined,
    /// The input rows one draw lays out, joined by line breaks.
    rows: std.Io.Writer.Allocating = undefined,
    ready: bool = false,

    /// Take the buffers from `allocator`, unless they are already taken:
    /// every draw of one session runs on one allocator, so this is a no-op
    /// from the second call on.
    pub fn use(self: *Scratch, allocator: Allocator) void {
        if (self.ready) {
            const taken = self.taken.?;
            if (taken.ptr == allocator.ptr and taken.vtable == allocator.vtable) return;
            self.deinit();
        }
        self.* = .{
            .taken = allocator,
            .frame = .init(allocator),
            .rows = .init(allocator),
            .ready = true,
        };
    }

    pub fn deinit(self: *Scratch) void {
        if (!self.ready) return;
        self.frame.deinit();
        self.rows.deinit();
        self.* = .{};
    }
};

pub const LinenoiseState = struct {
    allocator: Allocator,
    ln: *Linenoise,

    stdin: File,
    stdout: File,
    buf: ArrayList(u8) = .empty,
    prompt: []const u8,
    pos: usize = 0,
    cursor_row: usize = 0,
    cols: usize,
    max_rows: usize = 0,
    viewport_start: usize = 0,
    popup_items: []@import("linenoise.zig").PopupItem = &.{},
    popup_selected: usize = 0,
    popup_rows: usize = 0,
    /// The query the popup was closed for with Esc. Drawing the line again
    /// offers candidates for what is typed, and doing that right after Esc
    /// opened the list the user had just closed; the list stays closed until
    /// the query it was closed for changes.
    popup_closed: ?u64 = null,
    /// The query the drawn candidates were computed for. The popup answers
    /// the text before the caret, and a redraw that leaves it unchanged asks
    /// the question the shown list already answers — a repaint between two
    /// edits, a scroll that only moved the log — so the callback is not run
    /// again for it. A caret key that moves the caret changes this text, and
    /// with it the candidates.
    popup_query: ?u64 = null,
    /// Recalled commands must not divert subsequent arrows into completion.
    history_navigation: bool = false,
    /// Ctrl-L asked the host to clear its screen and draw the log again.
    force_repaint: bool = false,

    const Self = @This();

    pub fn init(ln: *Linenoise, in: File, out: File, prompt: []const u8) Self {
        return Self{
            .allocator = ln.allocator,
            .ln = ln,

            .stdin = in,
            .stdout = out,
            .prompt = prompt,
            .cols = @max(getColumns(ln.io, in, out) catch 80, 4),
        };
    }

    pub fn deinitPopup(self: *Self) void {
        self.clearPopup() catch {};
        self.freePopup();
    }

    fn freePopup(self: *Self) void {
        for (self.popup_items) |item| item.deinit(self.allocator);
        if (self.popup_items.len > 0) self.allocator.free(self.popup_items);
        self.popup_items = &.{};
        // The candidates this query answered with are gone: the next draw
        // computes them again.
        self.popup_query = null;
    }

    fn clearPopup(self: *Self) !void {
        // At the bottom of the screen the whole input block is drawn again on
        // every refresh, so there is nothing to erase here.
        if (self.ln.bottom_anchor) {
            self.popup_rows = 0;
            return;
        }
        if (self.popup_rows == 0) return;
        self.ln.scratch.use(self.allocator);
        const frame = &self.ln.scratch.frame;
        frame.clearRetainingCapacity();
        try frame.writer.writeAll(ansi.SAVE_CURSOR);
        for (0..self.popup_rows) |_| try frame.writer.writeAll("\r\n" ++ ansi.CLEAR_LINE);
        try frame.writer.writeAll(ansi.RESTORE_CURSOR);
        try self.stdout.writeStreamingAll(self.ln.io, frame.written());
        self.popup_rows = 0;
    }

    fn popupText(writer: *std.Io.Writer, text: []const u8, remaining: *usize) !void {
        var offset: usize = 0;
        while (offset < text.len) {
            const length = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
            if (offset + length > text.len) break;
            const slice = text[offset..][0..length];
            offset += length;
            if (!std.unicode.utf8ValidateSlice(slice)) continue;
            if (length == 1 and (slice[0] < 32 or slice[0] == 127)) continue;
            const columns = width(slice);
            if (columns > remaining.*) break;
            try writer.writeAll(slice);
            remaining.* -= columns;
        }
    }

    fn drawPopup(self: *Self) !void {
        // Drawn by refreshBottom, above the input: there is no room below it.
        if (self.ln.bottom_anchor) return;
        if (self.popup_items.len == 0) return;
        const visible = @min(self.popup_items.len, 6);
        const first = @min(self.popup_selected -| (visible / 2), self.popup_items.len - visible);
        self.ln.scratch.use(self.allocator);
        const frame = &self.ln.scratch.frame;
        frame.clearRetainingCapacity();
        for (first..first + visible) |index| {
            try frame.writer.writeAll("\r\n" ++ ansi.CLEAR_LINE);
            const selected = index == self.popup_selected;
            if (selected) try frame.writer.writeAll(ansi.BOLD_CYAN);
            var remaining = self.cols -| 1;
            try popupText(&frame.writer, if (selected) " > " else "   ", &remaining);
            try popupText(&frame.writer, self.popup_items[index].label, &remaining);
            try popupText(&frame.writer, "  ", &remaining);
            try popupText(&frame.writer, self.popup_items[index].description, &remaining);
            try frame.writer.writeAll(ansi.RESET);
        }
        try frame.writer.writeAll("\r\n" ++ ansi.CLEAR_LINE);
        var remaining = self.cols -| 1;
        try popupText(&frame.writer, " ↑/↓ select · Tab/Enter insert · Esc close", &remaining);
        try frame.writer.print(ansi.CURSOR_UP ++ "\r", .{visible + 1});
        try self.stdout.writeStreamingAll(self.ln.io, frame.written());
        self.popup_rows = visible + 1;
        // Redraw the input after relative movement, including when the popup
        // scrolled at the bottom of the terminal.
        try self.refreshSingleLine();
    }

    pub fn movePopup(self: *Self, forward: bool) !void {
        const count = self.popup_items.len;
        if (count == 0) return;
        self.popup_selected = if (forward) (self.popup_selected + 1) % count else (self.popup_selected + count - 1) % count;
        if (self.ln.bottom_anchor) {
            // Keep the items: only the highlighted row moved.
            self.popup_rows = 0;
            return self.refreshBottom(false);
        }
        try self.clearPopup();
        try self.drawPopup();
    }

    pub fn dismissPopup(self: *Self) !void {
        // Whatever is drawn next — the input line on its own, or the block at
        // the bottom of the screen — must not offer the candidates again.
        self.popup_closed = self.queryHash();
        if (self.ln.bottom_anchor) {
            self.freePopup();
            self.popup_rows = 0;
            return self.refreshBottom(false);
        }
        try self.clearPopup();
        self.freePopup();
    }

    /// What the popup answers to: the text before the caret.
    fn queryHash(self: *const Self) u64 {
        return std.hash.Wyhash.hash(0, self.buf.items[0..self.pos]);
    }

    /// Whether the completion list was closed for exactly this query.
    fn popupClosed(self: *const Self) bool {
        const closed = self.popup_closed orelse return false;
        return closed == self.queryHash();
    }

    pub fn acceptPopup(self: *Self) !void {
        const value = self.popup_items[self.popup_selected].value orelse {
            try self.dismissPopup();
            return;
        };
        var replacement: ArrayList(u8) = .empty;
        errdefer replacement.deinit(self.allocator);
        try replacement.appendSlice(self.allocator, value);
        try replacement.appendSlice(self.allocator, self.buf.items[self.pos..]);
        const new_pos = value.len;
        if (self.ln.bottom_anchor) {
            self.freePopup();
            self.popup_rows = 0;
            self.buf.deinit(self.allocator);
            self.buf = replacement;
            replacement = .empty;
            self.pos = new_pos;
            return self.refreshBottom(false);
        }
        try self.clearPopup();
        self.freePopup();
        self.buf.deinit(self.allocator);
        self.buf = replacement;
        replacement = .empty;
        self.pos = new_pos;
        try self.refreshSingleLine();
    }

    pub fn browseCompletions(self: *Self) !?u8 {
        var input_buf: [1]u8 = undefined;
        var c: ?u8 = null;

        const fun = self.ln.completions_callback orelse return null;
        const completions = try fun(self.allocator, self.buf.items);
        defer {
            for (completions) |x| self.allocator.free(x);
            self.allocator.free(completions);
        }

        if (completions.len == 0) {
            try term.beep(self.ln.io);
        } else {
            var finished = false;
            var i: usize = 0;

            while (!finished) {
                if (i < completions.len) {
                    // Change to completion nr. i
                    // First, save buffer so we can restore it later
                    const old_buf = try self.buf.toOwnedSlice(self.allocator);
                    errdefer self.allocator.free(old_buf);
                    const old_pos = self.pos;

                    // Show suggested completion
                    self.buf = .empty;
                    try self.buf.appendSlice(self.allocator, completions[i]);
                    self.pos = self.buf.items.len;

                    try self.refreshLine();

                    // Restore original buffer into state
                    self.buf.deinit(self.allocator);
                    self.buf = .fromOwnedSlice(old_buf);
                    self.pos = old_pos;
                } else {
                    // Return to original line
                    try self.refreshLine();
                }

                // Read next key
                const nread = try term.read(self.ln.io, self.stdin, &input_buf);
                c = if (nread == 1) input_buf[0] else return error.NothingRead;

                switch (c.?) {
                    key_tab => {
                        // Next completion
                        i = (i + 1) % (completions.len + 1);
                        if (i == completions.len) try term.beep(self.ln.io);
                    },
                    key_esc => {
                        // Stop browsing completions, return to buffer displayed
                        // prior to browsing completions
                        if (i < completions.len) try self.refreshLine();
                        finished = true;
                    },
                    else => {
                        // Stop browsing completions, potentially use suggested
                        // completion
                        if (i < completions.len) {
                            // Replace buffer with text in the selected
                            // completion
                            self.buf.deinit(self.allocator);
                            self.buf = .empty;
                            try self.buf.appendSlice(self.allocator, completions[i]);

                            self.pos = self.buf.items.len;
                        }
                        finished = true;
                    },
                }
            }
        }

        return c;
    }

    fn getHint(self: *Self) !?[]const u8 {
        if (self.ln.hints_callback) |fun| {
            return try fun(self.allocator, self.buf.items);
        }

        return null;
    }

    fn refreshSingleLine(self: *Self) !void {
        // File.writer() needs an explicit buffer and hands back a File.Writer;
        // the Io.Writer API lives on its `interface` field.
        var write_buf: [4096]u8 = undefined;
        var file_writer = self.stdout.writer(self.ln.io, &write_buf);
        const writer = &file_writer.interface;

        const hint = try self.getHint();
        defer if (hint) |str| self.allocator.free(str);

        // Calculate widths
        const pos = width(self.buf.items[0..self.pos]);
        const prompt_width = width(self.prompt);
        const hint_width = if (hint) |str| width(str) else 0;
        const buf_width = width(self.buf.items);

        // Don't show hint/prompt when there is no space
        const show_prompt = prompt_width < self.cols;
        const display_prompt_width = if (show_prompt) prompt_width else 0;
        const show_hint = display_prompt_width + hint_width < self.cols;
        const display_hint_width = if (show_hint) hint_width else 0;

        // buffer -> display_buf mapping
        const avail_space = self.cols - display_prompt_width - display_hint_width - 1;
        const whole_buffer_fits = buf_width <= avail_space;
        var start: usize = undefined;
        var end: usize = undefined;
        if (whole_buffer_fits) {
            start = 0;
            end = self.buf.items.len;
        } else {
            if (pos < avail_space) {
                start = 0;
                end = try calculateStartOrEnd(.end, self.buf.items, avail_space, buf_width);
            } else {
                end = self.pos;
                start = try calculateStartOrEnd(.start, self.buf.items[0..end], avail_space, pos);
            }
        }
        const display_buf = self.buf.items[start..end];

        // Move cursor to left edge
        try writer.writeAll("\r");

        // Write prompt
        if (show_prompt) try writer.writeAll(self.prompt);

        // Write current buffer content
        if (self.ln.mask_mode) {
            for (display_buf) |_| {
                try writer.writeAll("*");
            }
        } else {
            try writer.writeAll(display_buf);
        }

        // Show hints
        if (show_hint) {
            if (hint) |str| {
                try writer.writeAll(str);
            }
        }

        // Erase to the right
        try writer.writeAll(ansi.CLEAR_LINE_END);

        // Move cursor to original position
        const cursor_pos = if (pos > avail_space) self.cols - display_hint_width - 1 else display_prompt_width + pos;
        try writer.print("\r" ++ ansi.CURSOR_RIGHT, .{cursor_pos});

        // Write buffer
        try writer.flush();
    }

    fn usesMultiLine(self: *Self) bool {
        return self.ln.multiline_mode and (self.max_rows > 0 or
            std.mem.indexOfScalar(u8, self.buf.items, '\n') != null or
            width(self.prompt) + width(self.buf.items) >= self.cols -| 1);
    }

    const Position = struct {
        row: usize = 0,
        col: usize = 0,

        fn advance(self: *Position, cells: usize, columns: usize) bool {
            if (self.col + cells > columns) {
                self.row += 1;
                self.col = 0;
                self.col += cells;
                return true;
            }
            self.col += cells;
            return false;
        }
    };

    /// The rows of the input a frame shows, and whether one has begun yet.
    ///
    /// A row the terminal cannot display is laid out but not written: where a
    /// row ends depends on the widths of everything before it, so none may be
    /// skipped, but copying a large pasted file's hidden rows into a buffer and
    /// then splitting that buffer to find the few shown is the part that made
    /// every key expensive.
    const View = struct {
        /// The first row shown, and how many rows from there.
        start: usize,
        height: usize,
        /// Set once a shown row has begun, so the rows after it are joined to it
        /// by the line break between them — the first one has none.
        begun: bool = false,

        fn shows(self: View, row: usize) bool {
            return row >= self.start and row < self.start + self.height;
        }

        /// Begin `row`, writing the line break that separates it from the row
        /// above when both are shown.
        fn begin(self: *View, writer: *std.Io.Writer, row: usize) !void {
            if (!self.shows(row)) return;
            if (self.begun) try writer.writeAll("\r\n");
            self.begun = true;
        }

        /// How many rows are shown of `total` rows.
        fn shownRows(self: View, total: usize) usize {
            return @min(total, self.start + self.height) -| self.start;
        }
    };

    /// Explicit CRLF and wrapping share the same layout used for the cursor.
    /// With a `view`, only the rows it shows are written; the walk itself is
    /// over every codepoint either way.
    ///
    /// The buffer can hold bytes that are not UTF-8 at all — a terminal
    /// sending Latin-1 puts them there — and one of those must not stop the
    /// line being drawn: `unicode.pieces` hands them over one byte at a time
    /// and `width` counts each for one cell, so the layout and the drawing
    /// never disagree about where the cursor is.
    fn writeInput(writer: *std.Io.Writer, bytes: []const u8, position: *Position, columns: usize, masked: bool, view: ?*View) !void {
        var iter = unicode.pieces(bytes);
        while (iter.next()) |cp| {
            if (cp.bytes.len == 1 and cp.bytes[0] == '\n') {
                position.row += 1;
                position.col = 0;
                if (view) |shown| try shown.begin(writer, position.row) else try writer.writeAll("\r\n");
            } else {
                const cells = if (masked) 1 else width(cp.bytes);
                if (position.advance(cells, columns)) {
                    if (view) |shown| try shown.begin(writer, position.row) else try writer.writeAll("\r\n");
                }
                if (view == null or view.?.shows(position.row)) try writer.writeAll(if (masked) "*" else cp.bytes);
            }
        }
    }

    pub fn finishEdit(self: *Self) !void {
        if (self.ln.bottom_anchor) {
            // The host clears the input rows and owns the cursor; moving down
            // here would overwrite the reserved area or scroll the layout.
            self.freePopup();
            self.popup_rows = 0;
            return;
        }
        try self.clearPopup();
        if (self.max_rows > self.cursor_row + 1) {
            var buf: [64]u8 = undefined;
            const move = try std.fmt.bufPrint(&buf, ansi.CURSOR_DOWN, .{self.max_rows - self.cursor_row - 1});
            try self.stdout.writeStreamingAll(self.ln.io, move);
        }
    }

    fn refreshMultiLine(self: *Self) !void {
        self.ln.scratch.use(self.allocator);
        const aw = &self.ln.scratch.frame;
        aw.clearRetainingCapacity();
        const writer = &aw.writer;
        if (self.cursor_row > 0) try writer.print(ansi.CURSOR_UP, .{self.cursor_row});
        try writer.writeAll("\r");
        for (0..self.max_rows) |row| {
            try writer.writeAll(ansi.CLEAR_LINE);
            if (row + 1 < self.max_rows) try writer.writeAll(ansi.DOWN_ONE);
        }
        if (self.max_rows > 1) try writer.print(ansi.CURSOR_UP, .{self.max_rows - 1});

        // Show only a screenful around the cursor, so a large pasted file does
        // not move above the terminal screen.
        const columns = @max(self.cols -| 1, 2);
        const height = @max(term.getRows(self.stdout) -| 2, 1);
        const rows = &self.ln.scratch.rows;
        rows.clearRetainingCapacity();
        var start = self.viewport_start;
        var drawn = try self.drawRows(&rows.writer, columns, height, start);
        // Which rows are shown is decided by the cursor, and the cursor is what
        // the layout decides: a cursor that landed outside the rows this pass
        // wrote is what makes a second one. There is never a third — the second
        // runs with the viewport the first pass asked for.
        const wanted = blk: {
            var wanted = start;
            if (drawn.cursor.row < wanted) wanted = drawn.cursor.row;
            if (drawn.cursor.row >= wanted + height) wanted = drawn.cursor.row - height + 1;
            break :blk @min(wanted, drawn.total_rows -| height);
        };
        if (wanted != start) {
            start = wanted;
            rows.clearRetainingCapacity();
            drawn = try self.drawRows(&rows.writer, columns, height, start);
        }
        self.viewport_start = start;

        try writer.writeAll(rows.written());
        const cursor_row = drawn.cursor.row - start;
        if (drawn.visible > cursor_row + 1) try writer.print(ansi.CURSOR_UP, .{drawn.visible - cursor_row - 1});
        try writer.writeAll("\r");
        if (drawn.cursor.col > 0) try writer.print(ansi.CURSOR_RIGHT, .{drawn.cursor.col});
        self.cursor_row = cursor_row;
        self.max_rows = drawn.visible;
        try self.stdout.writeStreamingAll(self.ln.io, aw.written());
    }

    /// What one layout pass wrote and where it put the cursor.
    const Drawn = struct {
        cursor: Position,
        /// Rows the input occupies, shown or not.
        total_rows: usize,
        /// Rows written: what the screen holds of this input.
        visible: usize,
    };

    /// Lay the input out, writing only the rows `view` shows.
    fn drawRows(self: *Self, writer: *std.Io.Writer, columns: usize, height: usize, start: usize) !Drawn {
        var view: View = .{ .start = start, .height = height };
        var position: Position = .{ .col = width(self.prompt) };
        try view.begin(writer, 0);
        if (view.shows(0)) try writer.writeAll(self.prompt);
        try writeInput(writer, self.buf.items[0..self.pos], &position, columns, self.ln.mask_mode, &view);
        const cursor = position;
        try writeInput(writer, self.buf.items[self.pos..], &position, columns, self.ln.mask_mode, &view);
        return .{
            .cursor = cursor,
            .total_rows = position.row + 1,
            .visible = view.shownRows(position.row + 1),
        };
    }

    /// Where the cursor lands and how many rows the input needs, without
    /// writing the rows themselves: which of them a frame shows is decided by
    /// this. The walk cannot be skipped — where a row ends depends on the
    /// widths of everything before it — but a view that shows nothing keeps
    /// what nobody sees out of every buffer.
    fn measure(self: *Self, columns: usize) !Drawn {
        var discarding: std.Io.Writer.Discarding = .init(&.{});
        return self.drawRows(&discarding.writer, columns, 0, 0);
    }

    /// Draw the editor anchored to the bottom of the screen.
    ///
    /// Absolute cursor addressing is used throughout: the block may grow or
    /// shrink, and relative movement would depend on where the previous draw
    /// left the cursor, which the conversation scrolling above it can change.
    /// `recompute_popup` is false when only the highlight moved or the popup
    /// was just dismissed.
    pub fn refreshBottom(self: *Self, recompute_popup: bool) !void {
        const rows = @max(term.getRows(self.stdout), 2);
        // The window can change while a line is being edited; the host repaints
        // when it does, and the editor must wrap for the new width.
        self.cols = @max(getColumns(self.ln.io, self.stdin, self.stdout) catch self.cols, 4);
        if (recompute_popup) self.popup_rows = 0;

        // The layout decides where the cursor lands and how many rows the
        // input needs, and only those decide the viewport: measure first,
        // then draw just the rows the viewport shows.
        const columns = @max(self.cols -| 1, 2);
        const measurement = try self.measure(columns);
        const cursor = measurement.cursor;
        const total_rows = measurement.total_rows;

        // The popup only appears above a single, unwrapped line, as inline.
        if (recompute_popup) {
            const wanted = !self.history_navigation and !self.ln.mask_mode and total_rows == 1 and !self.popupClosed();
            const callback = if (wanted) self.ln.popup_callback else null;
            // A redraw that left the text before the caret unchanged asks
            // the question the drawn list already answers, and the callback
            // is not run again for it.
            const query = self.queryHash();
            const fresh = self.popup_query != null and self.popup_query.? == query;
            if (callback == null or !fresh) {
                self.freePopup();
                if (callback) |compute| {
                    self.popup_items = try compute(self.ln.popup_context, self.allocator, self.ln.io, self.buf.items[0..self.pos]);
                    self.popup_selected = 0;
                    self.popup_query = query;
                }
            }
        }
        const popup_wanted: usize = if (self.popup_items.len > 0) @min(self.popup_items.len, 6) + 1 else 0;
        // A short terminal may not have room for the whole popup; drop it
        // rather than let the input block start above the screen.
        const popup_visible = @min(popup_wanted, rows -| 2);

        // Keep at least one row of conversation above the input.
        const max_input = @max(rows -| 1 - popup_visible, 1);
        const visible = @min(total_rows, max_input);
        if (cursor.row < self.viewport_start) self.viewport_start = cursor.row;
        if (cursor.row >= self.viewport_start + visible) self.viewport_start = cursor.row - visible + 1;
        self.viewport_start = @min(self.viewport_start, total_rows -| visible);
        const cursor_row = cursor.row - self.viewport_start;

        // Only the rows the viewport shows are drawn: the walk lays out every
        // row — where a shown row ends depends on the widths of all before it
        // — but none of the hidden ones is copied into a buffer.
        self.ln.scratch.use(self.allocator);
        const rendered = &self.ln.scratch.rows;
        rendered.clearRetainingCapacity();
        _ = try self.drawRows(&rendered.writer, columns, visible, self.viewport_start);

        const reserved = visible + popup_visible;
        // Hide before the layout callback can move into the log/status area,
        // and only show again once the input cursor is in its final position.
        // Publish the host repaint and input together, never a hidden cursor
        // between them. The host must not end this synchronized frame early.
        try self.stdout.writeStreamingAll(self.ln.io, ansi.SYNC_BEGIN ++ ansi.HIDE_CURSOR);
        errdefer self.stdout.writeStreamingAll(self.ln.io, ansi.SHOW_CURSOR ++ ansi.SYNC_END) catch {};
        if (self.ln.layout_callback) |callback| {
            try callback(self.ln.layout_context, reserved, self.force_repaint);
        }
        self.force_repaint = false;
        const input_top = rows - reserved + 1;

        const aw = &self.ln.scratch.frame;
        aw.clearRetainingCapacity();
        const writer = &aw.writer;

        if (popup_visible > 0) {
            const item_rows = popup_visible - 1;
            if (item_rows > 0) {
                const first = @min(self.popup_selected -| (item_rows / 2), self.popup_items.len - item_rows);
                for (first..first + item_rows) |index| {
                    try writer.print(ansi.ROW_START ++ ansi.CLEAR_LINE, .{input_top + index - first});
                    const selected = index == self.popup_selected;
                    if (selected) try writer.writeAll(ansi.BOLD_CYAN);
                    var remaining = self.cols -| 1;
                    try popupText(writer, if (selected) " > " else "   ", &remaining);
                    try popupText(writer, self.popup_items[index].label, &remaining);
                    try popupText(writer, "  ", &remaining);
                    try popupText(writer, self.popup_items[index].description, &remaining);
                    try writer.writeAll(ansi.RESET);
                }
            }
            try writer.print(ansi.ROW_START ++ ansi.CLEAR_LINE, .{input_top + item_rows});
            var remaining = self.cols -| 1;
            try popupText(writer, " ↑/↓ select · Tab/Enter insert · Esc close", &remaining);
            self.popup_rows = popup_visible;
        }

        // Every line the draw wrote is one row the viewport shows, in order.
        var lines = std.mem.splitSequence(u8, rendered.written(), "\r\n");
        var row: usize = 0;
        while (lines.next()) |line| : (row += 1) {
            try writer.print(ansi.ROW_START, .{input_top + popup_visible + row});
            try writer.writeAll(line);
            try writer.writeAll(ansi.CLEAR_LINE_END);
        }
        try writer.print(ansi.CURSOR_POSITION, .{
            input_top + popup_visible + cursor_row,
            @min(cursor.col + 1, self.cols),
        });
        try writer.writeAll(ansi.SHOW_CURSOR ++ ansi.SYNC_END);
        try self.stdout.writeStreamingAll(self.ln.io, aw.written());

        self.max_rows = visible;
        self.cursor_row = cursor_row;
    }

    pub fn refreshLine(self: *Self) !void {
        if (self.ln.bottom_anchor) return self.refreshBottom(true);
        try self.clearPopup();
        const wanted = !self.history_navigation and !self.usesMultiLine() and !self.ln.mask_mode and !self.popupClosed();
        const callback = if (wanted) self.ln.popup_callback else null;
        // A redraw that left the text before the caret unchanged asks the
        // question the drawn list already answers, and the callback is not
        // run again for it.
        const query = self.queryHash();
        const fresh = self.popup_query != null and self.popup_query.? == query;
        if (callback == null or !fresh) self.freePopup();
        if (self.usesMultiLine()) {
            try self.refreshMultiLine();
        } else {
            try self.refreshSingleLine();
        }
        // The popup occupies rows below a horizontally scrolling input.
        if (callback) |compute| {
            if (!fresh) {
                self.popup_items = try compute(self.ln.popup_context, self.allocator, self.ln.io, self.buf.items[0..self.pos]);
                self.popup_selected = 0;
                self.popup_query = query;
            }
            try self.drawPopup();
        }
    }

    pub fn editInsert(self: *Self, c: []const u8) !void {
        self.history_navigation = false;
        try self.buf.resize(self.allocator, self.buf.items.len + c.len);
        if (self.buf.items.len > 0 and self.pos < self.buf.items.len - c.len) {
            std.mem.copyBackwards(
                u8,
                self.buf.items[self.pos + c.len .. self.buf.items.len],
                self.buf.items[self.pos .. self.buf.items.len - c.len],
            );
        }

        @memcpy(self.buf.items[self.pos..][0..c.len], c);
        self.pos += c.len;
        try self.refreshLine();
    }

    fn prevCodepointLen(self: *Self, pos: usize) usize {
        if (pos >= 1 and @clz(~self.buf.items[pos - 1]) == 0) {
            return 1;
        } else if (pos >= 2 and @clz(~self.buf.items[pos - 2]) == 2) {
            return 2;
        } else if (pos >= 3 and @clz(~self.buf.items[pos - 3]) == 3) {
            return 3;
        } else if (pos >= 4 and @clz(~self.buf.items[pos - 4]) == 4) {
            return 4;
        } else {
            return 0;
        }
    }

    pub fn editMoveLeft(self: *Self) !void {
        if (self.pos == 0) return;
        self.pos -= self.prevCodepointLen(self.pos);
        try self.refreshLine();
    }

    pub fn editMoveRight(self: *Self) !void {
        if (self.pos < self.buf.items.len) {
            const utf8_len = std.unicode.utf8ByteSequenceLength(self.buf.items[self.pos]) catch 1;
            self.pos += utf8_len;
            try self.refreshLine();
        }
    }

    pub fn editMoveWordEnd(self: *Self) !void {
        if (self.pos < self.buf.items.len) {
            while (self.pos < self.buf.items.len and self.buf.items[self.pos] == ' ')
                self.pos += 1;
            while (self.pos < self.buf.items.len and self.buf.items[self.pos] != ' ')
                self.pos += 1;
            try self.refreshLine();
        }
    }

    pub fn editMoveWordStart(self: *Self) !void {
        if (self.buf.items.len > 0 and self.pos > 0) {
            while (self.pos > 0 and self.buf.items[self.pos - 1] == ' ')
                self.pos -= 1;
            while (self.pos > 0 and self.buf.items[self.pos - 1] != ' ')
                self.pos -= 1;
            try self.refreshLine();
        }
    }

    pub fn editMoveVertical(self: *Self, forward: bool) !void {
        const bytes = self.buf.items;
        if (std.mem.indexOfScalar(u8, bytes, '\n') == null)
            return self.editHistoryNext(if (forward) .next else .prev);
        const start = if (std.mem.lastIndexOfScalar(u8, bytes[0..self.pos], '\n')) |index| index + 1 else 0;
        const column = width(bytes[start..self.pos]);
        var target_start: usize = undefined;
        var target_end: usize = undefined;
        // At the entry's own first or last line the walk carries on into the
        // history, the way an entry of one line goes to the prompt before it.
        // Nothing on that side leaves the line where it is.
        if (forward) {
            const end = std.mem.indexOfScalarPos(u8, bytes, self.pos, '\n') orelse {
                if (self.ln.history.current + 1 >= self.ln.history.hist.items.len) return;
                return self.editHistoryNext(.next);
            };
            target_start = end + 1;
            target_end = std.mem.indexOfScalarPos(u8, bytes, target_start, '\n') orelse bytes.len;
        } else {
            if (start == 0) {
                if (self.ln.history.current == 0) return;
                return self.editHistoryNext(.prev);
            }
            target_end = start - 1;
            target_start = if (std.mem.lastIndexOfScalar(u8, bytes[0..target_end], '\n')) |index| index + 1 else 0;
        }
        var pos = target_start;
        var cells: usize = 0;
        while (pos < target_end) {
            const length = try std.unicode.utf8ByteSequenceLength(bytes[pos]);
            const next = width(bytes[pos..][0..length]);
            if (cells + next > column) break;
            cells += next;
            pos += length;
        }
        self.pos = pos;
        try self.refreshLine();
    }

    pub fn editMoveHome(self: *Self) !void {
        if (self.pos > 0) {
            self.pos = 0;
            try self.refreshLine();
        }
    }

    pub fn editMoveEnd(self: *Self) !void {
        if (self.pos < self.buf.items.len) {
            self.pos = self.buf.items.len;
            try self.refreshLine();
        }
    }

    pub const HistoryDirection = enum {
        next,
        prev,
    };

    pub fn editHistoryNext(self: *Self, dir: HistoryDirection) !void {
        self.history_navigation = true;
        if (self.ln.history.hist.items.len > 0) {
            // Update the current history with the current line
            const old_index = self.ln.history.current;
            const current_entry = self.ln.history.hist.items[old_index];
            const replacement = try self.ln.history.allocator.dupe(u8, self.buf.items);
            self.ln.history.allocator.free(current_entry);
            self.ln.history.hist.items[old_index] = replacement;

            // Update history index
            const new_index = switch (dir) {
                .next => if (old_index < self.ln.history.hist.items.len - 1) old_index + 1 else self.ln.history.hist.items.len - 1,
                .prev => if (old_index > 0) old_index - 1 else 0,
            };
            self.ln.history.current = new_index;

            // Copy history entry to the current line buffer
            self.buf.deinit(self.allocator);
            self.buf = .empty;
            try self.buf.appendSlice(self.allocator, self.ln.history.hist.items[new_index]);
            self.pos = self.buf.items.len;

            try self.refreshLine();
        }
    }

    pub fn editDelete(self: *Self) !void {
        self.history_navigation = false;
        if (self.buf.items.len == 0 or self.pos >= self.buf.items.len) return;

        const utf8_len = std.unicode.utf8ByteSequenceLength(self.buf.items[self.pos]) catch 1;
        std.mem.copyForwards(
            u8,
            self.buf.items[self.pos .. self.buf.items.len - utf8_len],
            self.buf.items[self.pos + utf8_len .. self.buf.items.len],
        );
        try self.buf.resize(self.allocator, self.buf.items.len - utf8_len);
        try self.refreshLine();
    }

    pub fn editBackspace(self: *Self) !void {
        self.history_navigation = false;
        if (self.buf.items.len == 0 or self.pos == 0) return;

        const utf8_len = self.prevCodepointLen(self.pos);
        std.mem.copyForwards(
            u8,
            self.buf.items[self.pos - utf8_len .. self.buf.items.len - utf8_len],
            self.buf.items[self.pos..self.buf.items.len],
        );
        self.pos -= utf8_len;
        try self.buf.resize(self.allocator, self.buf.items.len - utf8_len);
        try self.refreshLine();
    }

    pub fn editSwapPrev(self: *Self) !void {
        self.history_navigation = false;
        //    aaa bb            =>   bb aaa
        //   ^   ^  ^- pos_end      ^  ^   ^- pos_end
        //   |   |                  |  |
        //   |   pos_1              |  pos_2
        // pos_begin            pos_begin

        const pos_end = self.pos;
        const b_len = self.prevCodepointLen(pos_end);
        const pos_1 = pos_end - b_len;
        const a_len = self.prevCodepointLen(pos_1);
        const pos_begin = pos_1 - a_len;
        const pos_2 = pos_begin + b_len;

        if (a_len == 0 or b_len == 0) return;

        // save both codepoints
        var tmp: [8]u8 = undefined;
        @memcpy(
            tmp[0 .. a_len + b_len],
            self.buf.items[pos_begin..pos_end],
        );
        // write b from tmp
        @memcpy(
            self.buf.items[pos_begin..pos_2],
            tmp[a_len .. a_len + b_len],
        );
        // write a from tmp
        @memcpy(
            self.buf.items[pos_2..pos_end],
            tmp[0..a_len],
        );

        try self.refreshLine();
    }

    pub fn editDeletePrevWord(self: *Self) !void {
        self.history_navigation = false;
        if (self.buf.items.len == 0 or self.pos == 0) return;

        const old_pos = self.pos;
        while (self.pos > 0 and self.buf.items[self.pos - 1] == ' ')
            self.pos -= 1;
        while (self.pos > 0 and self.buf.items[self.pos - 1] != ' ')
            self.pos -= 1;

        const diff = old_pos - self.pos;
        const new_len = self.buf.items.len - diff;
        std.mem.copyForwards(
            u8,
            self.buf.items[self.pos..new_len],
            self.buf.items[old_pos..self.buf.items.len],
        );
        try self.buf.resize(self.allocator, new_len);
        try self.refreshLine();
    }

    pub fn editKillLineForward(self: *Self) !void {
        self.history_navigation = false;
        try self.buf.resize(self.allocator, self.pos);
        try self.refreshLine();
    }

    pub fn editKillLineBackward(self: *Self) !void {
        self.history_navigation = false;
        const new_len = self.buf.items.len - self.pos;
        std.mem.copyForwards(
            u8,
            self.buf.items[0..new_len],
            self.buf.items[self.pos..self.buf.items.len],
        );
        self.pos = 0;
        try self.buf.resize(self.allocator, new_len);
        try self.refreshLine();
    }
};

test "accept popup keeps transferred buffer alive on redraw allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "popup-output", .{});
    defer out.close(std.testing.io);
    for ([_]bool{ false, true }) |bottom| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
            fn run(allocator: Allocator, output: File, bottom_anchor: bool) !void {
                var ln: Linenoise = .{
                    .allocator = allocator,
                    .io = std.testing.io,
                    .env = undefined,
                    .history = History.empty(allocator),
                    .bottom_anchor = bottom_anchor,
                };
                defer ln.deinit();
                var state: LinenoiseState = .{
                    .allocator = allocator,
                    .ln = &ln,
                    .stdin = output,
                    .stdout = output,
                    .prompt = "> ",
                    .cols = 80,
                };
                defer state.buf.deinit(allocator);
                defer state.freePopup();
                try state.buf.appendSlice(allocator, "before suffix");
                state.pos = 6;
                const Item = @import("linenoise.zig").PopupItem;
                {
                    const value = try allocator.dupe(u8, "replacement");
                    errdefer allocator.free(value);
                    const label = try allocator.dupe(u8, "label");
                    errdefer allocator.free(label);
                    const description = try allocator.dupe(u8, "description");
                    errdefer allocator.free(description);
                    state.popup_items = try allocator.alloc(Item, 1);
                    state.popup_items[0] = .{ .value = value, .label = label, .description = description };
                }
                state.acceptPopup() catch |err| switch (err) {
                    // Allocating writers expose allocation failure as WriteFailed.
                    error.WriteFailed => return error.OutOfMemory,
                    else => return err,
                };
                try std.testing.expectEqualStrings("replacement suffix", state.buf.items);
            }
        }.run, .{ out, bottom });
    }
}

test "history navigation preserves the entry when duplication fails" {
    const allocator = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var ln: Linenoise = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(allocator),
    };
    defer ln.deinit();
    try ln.history.add("original");
    ln.history.allocator = failing.allocator();
    var state: LinenoiseState = .{
        .allocator = allocator,
        .ln = &ln,
        .stdin = undefined,
        .stdout = undefined,
        .prompt = "> ",
        .cols = 80,
    };
    defer state.buf.deinit(allocator);
    try state.buf.appendSlice(allocator, "edited");
    try std.testing.expectError(error.OutOfMemory, state.editHistoryNext(.prev));
    try std.testing.expectEqualStrings("original", ln.history.hist.items[0]);
    try std.testing.expectEqualStrings("edited", state.buf.items);
}

test "multiline layout tracks CJK wrapping, blank lines and cursor splits" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var position: LinenoiseState.Position = .{ .col = 2 };
    try LinenoiseState.writeInput(&output.writer, "你好ab", &position, 7, false, null);
    try std.testing.expectEqual(1, position.row);
    try std.testing.expectEqual(1, position.col);
    try LinenoiseState.writeInput(&output.writer, "\n\n中", &position, 7, false, null);
    try std.testing.expectEqual(3, position.row);
    try std.testing.expectEqual(2, position.col);
    try std.testing.expectEqualStrings("你好a\r\nb\r\n\r\n中", output.written());
}

test "a buffer holding bytes that make no character is still drawn" {
    // The terminal sent a Latin-1 `é` where a UTF-8 character was expected:
    // three bytes that decode to nothing together. They are drawn as they
    // arrived, one cell each, and the cursor lands where the drawing put it —
    // once, not in a session that ends over one bad byte.
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var position: LinenoiseState.Position = .{};
    try LinenoiseState.writeInput(&output.writer, "\xe9xy", &position, 10, false, null);
    try std.testing.expectEqualStrings("\xe9xy", output.written());
    try std.testing.expectEqual(3, position.col);
}

test "large multiline input stays inside viewport and supports Unicode editing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);
    var ln: Linenoise = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(allocator),
        .multiline_mode = true,
    };
    defer ln.deinit();
    var state: LinenoiseState = .{
        .allocator = allocator,
        .ln = &ln,
        .stdin = out,
        .stdout = out,
        .prompt = "> ",
        .cols = 20,
    };
    defer state.buf.deinit(allocator);
    for (0..60) |_| try state.buf.appendSlice(allocator, "你好\n");
    state.pos = state.buf.items.len;
    try state.refreshLine();
    try std.testing.expectEqual(22, state.max_rows);
    try std.testing.expectEqual(21, state.cursor_row);
    try std.testing.expect(state.viewport_start > 0);
    try state.editMoveVertical(false);
    try std.testing.expectEqual(state.buf.items.len - 7, state.pos);
    try state.editMoveRight();
    try state.editBackspace();
    try std.testing.expectEqualStrings("好\n", state.buf.items[state.pos..]);
    try state.editMoveHome();
    try std.testing.expectEqual(0, state.cursor_row);
    try std.testing.expectEqual(0, state.viewport_start);
}

test "arrows walk out of a multi-line entry into the history around it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);
    var ln: Linenoise = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(allocator),
        .multiline_mode = true,
    };
    defer ln.deinit();
    // The line being edited is the placeholder `add` leaves for it, as the
    // editor does, so the walk starts from the empty entry at the newest end.
    try ln.history.add("older");
    try ln.history.add("first line\nsecond line");
    try ln.history.add("");
    ln.history.current = ln.history.hist.items.len - 1;

    var state: LinenoiseState = .{
        .allocator = allocator,
        .ln = &ln,
        .stdin = out,
        .stdout = out,
        .prompt = "> ",
        .cols = 40,
    };
    defer state.buf.deinit(allocator);

    try state.editMoveVertical(false); // the entry of two lines, from its end
    try std.testing.expectEqualStrings("first line\nsecond line", state.buf.items);
    try state.editMoveVertical(false); // up to its own first line
    try std.testing.expectEqual("first line".len, state.pos);
    try state.editMoveVertical(false); // and out of it, to the entry before
    try std.testing.expectEqualStrings("older", state.buf.items);
    try state.editMoveVertical(false); // nothing older: the line stays
    try std.testing.expectEqualStrings("older", state.buf.items);
    try state.editMoveVertical(true); // back down into the two lines
    try std.testing.expectEqualStrings("first line\nsecond line", state.buf.items);
    try state.editMoveVertical(true); // and out of it, to the empty line after
    try std.testing.expectEqualStrings("", state.buf.items);
    try state.editMoveVertical(true); // nothing newer: the line stays
    try std.testing.expectEqualStrings("", state.buf.items);
}

const LayoutRecord = struct {
    rows: usize = 0,
    repaint: bool = false,
    calls: usize = 0,
};

fn recordLayout(context: ?*anyopaque, rows: usize, repaint: bool) anyerror!void {
    const record: *LayoutRecord = @ptrCast(@alignCast(context));
    record.rows = rows;
    record.repaint = repaint;
    record.calls += 1;
}

fn testPopup(_: ?*anyopaque, allocator: Allocator, io: std.Io, input: []const u8) ![]@import("linenoise.zig").PopupItem {
    _ = io;
    _ = input;
    const items = try allocator.alloc(@import("linenoise.zig").PopupItem, 2);
    items[0] = .{
        .value = try allocator.dupe(u8, "@a"),
        .label = try allocator.dupe(u8, "alpha.zig"),
        .description = try allocator.dupe(u8, "File"),
    };
    items[1] = .{
        .value = try allocator.dupe(u8, "@b"),
        .label = try allocator.dupe(u8, "beta.zig"),
        .description = try allocator.dupe(u8, "File"),
    };
    return items;
}

/// `testPopup`, counting how often it was run.
fn countingPopup(context: ?*anyopaque, allocator: Allocator, io: std.Io, input: []const u8) ![]@import("linenoise.zig").PopupItem {
    const calls: *usize = @ptrCast(@alignCast(context.?));
    calls.* += 1;
    return testPopup(null, allocator, io, input);
}

test "a bottom anchored input is drawn on the last rows and asks for its height" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);

    var ln: Linenoise = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(allocator),
        .multiline_mode = true,
        .bottom_anchor = true,
    };
    defer ln.deinit();
    var record = LayoutRecord{};
    ln.layout_callback = recordLayout;
    ln.layout_context = &record;

    var state: LinenoiseState = .{
        .allocator = allocator,
        .ln = &ln,
        .stdin = out,
        .stdout = out,
        .prompt = "> ",
        .cols = 20,
    };
    defer state.buf.deinit(allocator);
    try state.buf.appendSlice(allocator, "abc\ndef");
    state.pos = state.buf.items.len;
    try state.refreshLine();

    // Two display rows, so the editor asks the host for two of them.
    try std.testing.expectEqual(@as(usize, 2), record.rows);
    try std.testing.expectEqual(@as(usize, 1), record.calls);
    try std.testing.expectEqual(@as(usize, 2), state.max_rows);
    try std.testing.expectEqual(@as(usize, 1), state.cursor_row);

    const written = try tmp.dir.readFileAlloc(std.testing.io, "output", allocator, .limited(1 << 16));
    defer allocator.free(written);
    // getRows has no ioctl to read on a file and falls back to 24 rows.
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[23;1H") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "> abc\x1b[0K") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[24;1Hdef\x1b[0K") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[24;4H") != null);
    const hidden = std.mem.indexOf(u8, written, "\x1b[?25l") orelse return error.TestUnexpectedResult;
    const draw = std.mem.indexOf(u8, written, "\x1b[23;1H") orelse return error.TestUnexpectedResult;
    try std.testing.expect(hidden < draw);
    try std.testing.expect(std.mem.indexOf(u8, written, "\x1b[?2026h\x1b[?25l") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\x1b[24;4H\x1b[?25h\x1b[?2026l"));
}

test "a bottom anchored popup sits above the input and keeps its items while moving" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);

    var ln: Linenoise = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(allocator),
        .bottom_anchor = true,
        .popup_callback = testPopup,
    };
    defer ln.deinit();
    var record = LayoutRecord{};
    ln.layout_callback = recordLayout;
    ln.layout_context = &record;

    var state: LinenoiseState = .{
        .allocator = allocator,
        .ln = &ln,
        .stdin = out,
        .stdout = out,
        .prompt = "> ",
        .cols = 20,
    };
    defer state.buf.deinit(allocator);
    defer state.deinitPopup();
    try state.buf.appendSlice(allocator, "@");
    state.pos = 1;
    try state.refreshLine();

    // Two items plus the key hint, above one input row.
    try std.testing.expectEqual(@as(usize, 4), record.rows);
    try std.testing.expectEqual(@as(usize, 3), state.popup_rows);
    try std.testing.expectEqual(@as(usize, 2), state.popup_items.len);

    try state.movePopup(true);
    try std.testing.expectEqual(@as(usize, 2), record.calls);
    try std.testing.expectEqual(@as(usize, 1), state.popup_selected);
    try std.testing.expectEqual(@as(usize, 4), record.rows);

    try state.dismissPopup();
    try std.testing.expectEqual(@as(usize, 1), record.rows);
    try std.testing.expectEqual(@as(usize, 0), state.popup_items.len);

    // The line is drawn again — by the next key, by a resize — and the list
    // stays closed: it was closed for this text, and the text has not changed.
    try state.refreshLine();
    try std.testing.expectEqual(@as(usize, 0), state.popup_items.len);
    try std.testing.expectEqual(@as(usize, 1), record.rows);

    // One more character is a different query, and the list is offered again.
    try state.editInsert("a");
    try std.testing.expectEqual(@as(usize, 2), state.popup_items.len);
    try std.testing.expect(state.popup_rows > 0);
}

test "an unchanged query keeps its candidates instead of computing them again" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);

    for ([_]bool{ false, true }) |bottom| {
        var ln: Linenoise = .{
            .allocator = allocator,
            .io = std.testing.io,
            .env = undefined,
            .history = History.empty(allocator),
            .bottom_anchor = bottom,
            .popup_callback = countingPopup,
        };
        defer ln.deinit();
        var calls: usize = 0;
        ln.popup_context = &calls;
        var state: LinenoiseState = .{
            .allocator = allocator,
            .ln = &ln,
            .stdin = out,
            .stdout = out,
            .prompt = "> ",
            .cols = 20,
        };
        defer state.buf.deinit(allocator);
        defer state.deinitPopup();
        try state.buf.appendSlice(allocator, "@");
        state.pos = 1;
        try state.refreshLine();
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqual(@as(usize, 2), state.popup_items.len);

        // A caret key that stays where it is, and a repaint between two
        // edits, ask the question the drawn list already answers: the
        // candidates are computed no second time and keep the highlight.
        try state.movePopup(true);
        try state.editMoveEnd();
        try state.refreshLine();
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqual(@as(usize, 2), state.popup_items.len);
        try std.testing.expectEqual(@as(usize, 1), state.popup_selected);

        // The caret moved to the start: the text before it is empty now, a
        // different question with a different answer.
        try state.editMoveHome();
        try std.testing.expectEqual(@as(usize, 2), calls);
        try std.testing.expectEqual(@as(usize, 2), state.popup_items.len);

        // And typing at the caret asks again — the last time.
        try state.editInsert("a");
        try std.testing.expectEqual(@as(usize, 3), calls);
        try std.testing.expectEqual(@as(usize, 2), state.popup_items.len);
    }
}

test "a frame after the first is drawn without taking new memory" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);
    // The buffers a draw needs are taken once and cleared between frames, so
    // making every further allocation fail is how the next frames prove they
    // take none — the per-key copy of the whole input was one of the things
    // taken before.
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    const heap = failing.allocator();
    var ln: Linenoise = .{
        .allocator = heap,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(heap),
        .multiline_mode = true,
        .bottom_anchor = true,
    };
    defer ln.deinit();
    var state: LinenoiseState = .{
        .allocator = heap,
        .ln = &ln,
        .stdin = out,
        .stdout = out,
        .prompt = "> ",
        .cols = 20,
    };
    defer state.buf.deinit(heap);
    // More rows than the viewport holds, so what is drawn is a screenful of a
    // large input rather than all of it.
    var marker: [16]u8 = undefined;
    for (0..30) |i| {
        const line = try std.fmt.bufPrint(&marker, "row-{d:0>2}\n", .{i});
        try state.buf.appendSlice(heap, line);
    }
    state.pos = state.buf.items.len;

    try state.refreshLine();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try state.refreshLine();
    try state.editMoveVertical(false);

    // Only the rows the viewport shows are written: the first rows of the
    // input never reach the terminal.
    const written = try tmp.dir.readFileAlloc(std.testing.io, "output", allocator, .limited(1 << 20));
    defer allocator.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "row-29") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "row-00") == null);
}

test "only the rows the viewport shows are written, and they are the rows a full layout holds" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "output", .{});
    defer out.close(std.testing.io);
    var ln: Linenoise = .{
        .allocator = allocator,
        .io = std.testing.io,
        .env = undefined,
        .history = History.empty(allocator),
        .multiline_mode = true,
    };
    defer ln.deinit();
    var state: LinenoiseState = .{
        .allocator = allocator,
        .ln = &ln,
        .stdin = out,
        .stdout = out,
        .prompt = "> ",
        .cols = 12,
    };
    defer state.buf.deinit(allocator);
    // Wrapping, blank lines and CJK, so a row boundary is not just a newline.
    for (0..8) |i| {
        try state.buf.appendSlice(allocator, if (i % 3 == 0) "aaaa bbbb cccc\n\n" else "你好世界\n");
    }
    state.pos = state.buf.items.len;

    // What the whole input lays out to: the rows, as the old draw split them.
    var full: std.Io.Writer.Allocating = .init(allocator);
    defer full.deinit();
    var position: LinenoiseState.Position = .{ .col = width(state.prompt) };
    try full.writer.writeAll(state.prompt);
    try LinenoiseState.writeInput(&full.writer, state.buf.items, &position, 11, false, null);
    const total_rows = position.row + 1;

    const height = 4;
    for ([_]usize{ 0, 1, 5, total_rows -| height }) |start| {
        var lines = std.mem.splitSequence(u8, full.written(), "\r\n");
        var expected: std.Io.Writer.Allocating = .init(allocator);
        defer expected.deinit();
        var row: usize = 0;
        var shown: usize = 0;
        while (lines.next()) |line| : (row += 1) {
            if (row < start) continue;
            if (shown == height) break;
            if (shown > 0) try expected.writer.writeAll("\r\n");
            try expected.writer.writeAll(line);
            shown += 1;
        }

        var drawn: std.Io.Writer.Allocating = .init(allocator);
        defer drawn.deinit();
        const result = try state.drawRows(&drawn.writer, 11, height, start);
        try std.testing.expectEqualStrings(expected.written(), drawn.written());
        try std.testing.expectEqual(total_rows, result.total_rows);
        try std.testing.expectEqual(shown, result.visible);
    }
}
