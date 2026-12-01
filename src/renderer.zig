const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("terminal.zig");

pub const Rgb = packed struct(u24) {
    r: u8,
    g: u8,
    b: u8,

    pub fn hex(comptime val: u24) Rgb {
        return .{
            .r = @intCast((val >> 16) & 0xFF),
            .g = @intCast((val >> 8) & 0xFF),
            .b = @intCast(val & 0xFF),
        };
    }

    pub inline fn eql(a: Rgb, b: Rgb) bool {
        return @as(u24, @bitCast(a)) == @as(u24, @bitCast(b));
    }
};

pub const UnderlineStyle = enum(u3) {
    none = 0,
    single = 1,
    double = 2,
    curly = 3, // libghostty SGR 4:3 (ideal for LSP diagnostics!)
    dotted = 4, // libghostty SGR 4:4
    dashed = 5, // libghostty SGR 4:5
};

pub const Attrs = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    strikethrough: bool = false,
    reverse: bool = false,
    underline: UnderlineStyle = .none,

    pub const none: Attrs = .{};

    pub inline fn eql(a: Attrs, b: Attrs) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }
};

pub const Style = struct {
    fg: Rgb,
    bg: Rgb,
    ul: ?Rgb = null,
    attrs: Attrs = .none,
};

/// Compact screen cell (16 bytes) for cache-friendly full-screen diffing.
pub const Cell = struct {
    cp: u21 = ' ',
    has_ul_color: bool = false,
    fg: Rgb = Rgb.hex(0xD8DEE9),
    bg: Rgb = Rgb.hex(0x2E3440),
    ul: Rgb = Rgb.hex(0xBF616A),
    attrs: Attrs = .none,

    pub inline fn eql(a: Cell, b: Cell) bool {
        return a.cp == b.cp and
            a.has_ul_color == b.has_ul_color and
            a.fg.eql(b.fg) and
            a.bg.eql(b.bg) and
            (!a.has_ul_color or a.ul.eql(b.ul)) and
            a.attrs.eql(b.attrs);
    }
};

/// Zero-allocation steady-state double-buffered cell renderer tailored for
/// libghostty's Synchronized Output (`DEC 2026`), 24-bit Truecolor, styled
/// undercurls (`4:3`), and underline RGB colors (`58;2;r;g;b`).
pub const Renderer = struct {
    allocator: Allocator,
    rows: u16,
    cols: u16,
    front: []Cell,
    back: []Cell,
    out_buf: std.ArrayList(u8),
    force_full: bool = true,
    last_frame_bytes: usize = 0,

    pub fn init(allocator: Allocator, rows: u16, cols: u16) !Renderer {
        const count = @as(usize, rows) * @as(usize, cols);
        const front = try allocator.alloc(Cell, count);
        const back = try allocator.alloc(Cell, count);
        @memset(front, Cell{});
        @memset(back, Cell{});

        var out_buf: std.ArrayList(u8) = .empty;
        try out_buf.ensureTotalCapacity(allocator, 65536);

        return .{
            .allocator = allocator,
            .rows = rows,
            .cols = cols,
            .front = front,
            .back = back,
            .out_buf = out_buf,
            .force_full = true,
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.allocator.free(self.front);
        self.allocator.free(self.back);
        self.out_buf.deinit(self.allocator);
    }

    pub fn resize(self: *Renderer, rows: u16, cols: u16) !void {
        if (rows == self.rows and cols == self.cols) return;
        const count = @as(usize, rows) * @as(usize, cols);
        self.allocator.free(self.front);
        self.allocator.free(self.back);
        self.front = try self.allocator.alloc(Cell, count);
        self.back = try self.allocator.alloc(Cell, count);
        @memset(self.front, Cell{});
        @memset(self.back, Cell{});
        self.rows = rows;
        self.cols = cols;
        self.force_full = true;
    }

    pub fn clear(self: *Renderer, fg: Rgb, bg: Rgb) void {
        @memset(self.back, Cell{
            .cp = ' ',
            .fg = fg,
            .bg = bg,
        });
    }

    pub inline fn setCell(self: *Renderer, row: u16, col: u16, cp: u21, style: Style) void {
        if (row >= self.rows or col >= self.cols) return;
        const idx = @as(usize, row) * @as(usize, self.cols) + @as(usize, col);
        self.back[idx] = .{
            .cp = cp,
            .has_ul_color = style.ul != null,
            .fg = style.fg,
            .bg = style.bg,
            .ul = style.ul orelse Rgb.hex(0x000000),
            .attrs = style.attrs,
        };
    }

    pub fn fillRect(self: *Renderer, row: u16, col: u16, height: u16, width: u16, style: Style) void {
        const end_r = @min(@as(usize, row) + height, self.rows);
        const end_c = @min(@as(usize, col) + width, self.cols);
        const cell = Cell{
            .cp = ' ',
            .has_ul_color = style.ul != null,
            .fg = style.fg,
            .bg = style.bg,
            .ul = style.ul orelse Rgb.hex(0x000000),
            .attrs = style.attrs,
        };
        var r: usize = row;
        while (r < end_r) : (r += 1) {
            const base = r * self.cols;
            @memset(self.back[base + col .. base + end_c], cell);
        }
    }

    /// Draw a UTF-8 string clipped to `[col .. max_col)` on `row`. Returns ending column.
    pub fn drawText(self: *Renderer, row: u16, start_col: u16, max_col: u16, text: []const u8, style: Style) u16 {
        if (row >= self.rows) return start_col;
        const limit = @min(max_col, self.cols);
        var col = start_col;
        var i: usize = 0;
        while (i < text.len and col < limit) {
            const b = text[i];
            if (b < 0x80) {
                const cp: u21 = if (b < 0x20 or b == 0x7f) ' ' else b;
                self.setCell(row, col, cp, style);
                col += 1;
                i += 1;
            } else {
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
                if (i + seq_len > text.len) break;
                const cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch '?';
                self.setCell(row, col, cp, style);
                col += 1;
                i += seq_len;
            }
        }
        return col;
    }

    /// Diff `back` against `front` into `out_buf` wrapped in Synchronized Output
    /// (`\x1b[?2026h` ... `\x1b[?2026l`). Does NOT flush to fd yet (useful for tests/benches).
    pub fn buildFrame(
        self: *Renderer,
        cursor_row: u16,
        cursor_col: u16,
        cursor_shape: terminal.CursorShape,
        cursor_visible: bool,
    ) ![]const u8 {
        self.out_buf.clearRetainingCapacity();
        const alloc = self.allocator;

        // Begin Synchronized Output + hide cursor during diff emission
        try self.out_buf.appendSlice(alloc, "\x1b[?2026h\x1b[?25l");

        var cur_r: i32 = -1;
        var cur_c: i32 = -1;
        var active_fg: ?Rgb = null;
        var active_bg: ?Rgb = null;
        var active_ul: ?Rgb = null;
        var active_attrs: ?Attrs = null;

        const rows = self.rows;
        const cols = self.cols;

        var r: u16 = 0;
        while (r < rows) : (r += 1) {
            const row_base = @as(usize, r) * @as(usize, cols);
            var c: u16 = 0;
            while (c < cols) : (c += 1) {
                const idx = row_base + c;
                const cell = self.back[idx];
                if (!self.force_full and cell.eql(self.front[idx])) {
                    continue;
                }
                self.front[idx] = cell;

                // Emit CUP only when cursor is not already at (r, c)
                if (cur_r != r or cur_c != c) {
                    try self.appendMoveCursor(r + 1, c + 1);
                    cur_r = r;
                    cur_c = c;
                }

                // Emit minimal SGR deltas
                const attrs_changed = active_attrs == null or !active_attrs.?.eql(cell.attrs);
                const fg_changed = active_fg == null or !active_fg.?.eql(cell.fg);
                const bg_changed = active_bg == null or !active_bg.?.eql(cell.bg);
                const ul_changed = (cell.has_ul_color and (active_ul == null or !active_ul.?.eql(cell.ul))) or
                    (!cell.has_ul_color and active_ul != null);

                if (attrs_changed or fg_changed or bg_changed or ul_changed) {
                    if (attrs_changed) {
                        // Reset attributes cleanly and re-apply; forces fg/bg re-emission
                        try self.out_buf.appendSlice(alloc, "\x1b[0");
                        if (cell.attrs.bold) try self.out_buf.appendSlice(alloc, ";1");
                        if (cell.attrs.dim) try self.out_buf.appendSlice(alloc, ";2");
                        if (cell.attrs.italic) try self.out_buf.appendSlice(alloc, ";3");
                        if (cell.attrs.reverse) try self.out_buf.appendSlice(alloc, ";7");
                        if (cell.attrs.strikethrough) try self.out_buf.appendSlice(alloc, ";9");
                        switch (cell.attrs.underline) {
                            .none => {},
                            .single => try self.out_buf.appendSlice(alloc, ";4:1"),
                            .double => try self.out_buf.appendSlice(alloc, ";4:2"),
                            .curly => try self.out_buf.appendSlice(alloc, ";4:3"),
                            .dotted => try self.out_buf.appendSlice(alloc, ";4:4"),
                            .dashed => try self.out_buf.appendSlice(alloc, ";4:5"),
                        }
                        try self.appendFgSuffix(cell.fg);
                        try self.appendBgSuffix(cell.bg);
                        if (cell.has_ul_color) {
                            try self.appendUlSuffix(cell.ul);
                            active_ul = cell.ul;
                        } else {
                            active_ul = null;
                        }
                        try self.out_buf.append(alloc, 'm');
                        active_attrs = cell.attrs;
                        active_fg = cell.fg;
                        active_bg = cell.bg;
                    } else {
                        try self.out_buf.appendSlice(alloc, "\x1b[");
                        var need_semi = false;
                        if (fg_changed) {
                            try self.appendFgRaw(cell.fg);
                            active_fg = cell.fg;
                            need_semi = true;
                        }
                        if (bg_changed) {
                            if (need_semi) try self.out_buf.append(alloc, ';');
                            try self.appendBgRaw(cell.bg);
                            active_bg = cell.bg;
                            need_semi = true;
                        }
                        if (ul_changed) {
                            if (need_semi) try self.out_buf.append(alloc, ';');
                            if (cell.has_ul_color) {
                                try self.appendUlRaw(cell.ul);
                                active_ul = cell.ul;
                            } else {
                                try self.out_buf.appendSlice(alloc, "59");
                                active_ul = null;
                            }
                        }
                        try self.out_buf.append(alloc, 'm');
                    }
                }

                // Emit UTF-8 codepoint
                if (cell.cp < 0x80) {
                    try self.out_buf.append(alloc, @intCast(cell.cp));
                } else {
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cell.cp, &ubuf) catch 1;
                    try self.out_buf.appendSlice(alloc, ubuf[0..ulen]);
                }
                cur_c += 1;
            }
        }

        self.force_full = false;

        // Position cursor, set DECSCUSR shape, show cursor, end Synchronized Output
        try self.out_buf.appendSlice(alloc, "\x1b[0m");
        if (cursor_visible) {
            try self.appendMoveCursor(cursor_row + 1, cursor_col + 1);
            try self.out_buf.appendSlice(alloc, "\x1b[");
            try self.out_buf.append(alloc, '0' + @intFromEnum(cursor_shape));
            try self.out_buf.appendSlice(alloc, " q\x1b[?25h");
        }
        try self.out_buf.appendSlice(alloc, "\x1b[?2026l");

        self.last_frame_bytes = self.out_buf.items.len;
        return self.out_buf.items;
    }

    pub fn present(
        self: *Renderer,
        fd: std.posix.fd_t,
        cursor_row: u16,
        cursor_col: u16,
        cursor_shape: terminal.CursorShape,
        cursor_visible: bool,
    ) !void {
        const frame = try self.buildFrame(cursor_row, cursor_col, cursor_shape, cursor_visible);
        try terminal.writeAllFd(fd, frame);
    }

    inline fn appendUint(self: *Renderer, val: u16) !void {
        var tmp: [5]u8 = undefined;
        var v = val;
        var i: usize = 5;
        if (v == 0) {
            try self.out_buf.append(self.allocator, '0');
            return;
        }
        while (v > 0) {
            i -= 1;
            tmp[i] = @intCast('0' + (v % 10));
            v /= 10;
        }
        try self.out_buf.appendSlice(self.allocator, tmp[i..]);
    }

    inline fn appendU8(self: *Renderer, val: u8) !void {
        if (val >= 100) {
            try self.out_buf.appendSlice(self.allocator, &.{
                '0' + (val / 100),
                '0' + ((val / 10) % 10),
                '0' + (val % 10),
            });
        } else if (val >= 10) {
            try self.out_buf.appendSlice(self.allocator, &.{
                '0' + (val / 10),
                '0' + (val % 10),
            });
        } else {
            try self.out_buf.append(self.allocator, '0' + val);
        }
    }

    inline fn appendMoveCursor(self: *Renderer, row1: u16, col1: u16) !void {
        try self.out_buf.appendSlice(self.allocator, "\x1b[");
        try self.appendUint(row1);
        try self.out_buf.append(self.allocator, ';');
        try self.appendUint(col1);
        try self.out_buf.append(self.allocator, 'H');
    }

    inline fn appendFgRaw(self: *Renderer, c: Rgb) !void {
        try self.out_buf.appendSlice(self.allocator, "38;2;");
        try self.appendU8(c.r);
        try self.out_buf.append(self.allocator, ';');
        try self.appendU8(c.g);
        try self.out_buf.append(self.allocator, ';');
        try self.appendU8(c.b);
    }

    inline fn appendFgSuffix(self: *Renderer, c: Rgb) !void {
        try self.out_buf.append(self.allocator, ';');
        try self.appendFgRaw(c);
    }

    inline fn appendBgRaw(self: *Renderer, c: Rgb) !void {
        try self.out_buf.appendSlice(self.allocator, "48;2;");
        try self.appendU8(c.r);
        try self.out_buf.append(self.allocator, ';');
        try self.appendU8(c.g);
        try self.out_buf.append(self.allocator, ';');
        try self.appendU8(c.b);
    }

    inline fn appendBgSuffix(self: *Renderer, c: Rgb) !void {
        try self.out_buf.append(self.allocator, ';');
        try self.appendBgRaw(c);
    }

    inline fn appendUlRaw(self: *Renderer, c: Rgb) !void {
        try self.out_buf.appendSlice(self.allocator, "58;2;");
        try self.appendU8(c.r);
        try self.out_buf.append(self.allocator, ';');
        try self.appendU8(c.g);
        try self.out_buf.append(self.allocator, ';');
        try self.appendU8(c.b);
    }

    inline fn appendUlSuffix(self: *Renderer, c: Rgb) !void {
        try self.out_buf.append(self.allocator, ';');
        try self.appendUlRaw(c);
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "Renderer double-buffered diffing minimizes frame output" {
    const alloc = std.testing.allocator;
    var r = try Renderer.init(alloc, 24, 80);
    defer r.deinit();

    const fg = Rgb.hex(0xD8DEE9);
    const bg = Rgb.hex(0x2E3440);
    r.clear(fg, bg);
    _ = r.drawText(0, 0, 80, "const x = 42;", .{ .fg = fg, .bg = bg });

    const frame1 = try r.buildFrame(0, 0, .block, true);
    try std.testing.expect(std.mem.startsWith(u8, frame1, "\x1b[?2026h"));
    try std.testing.expect(std.mem.endsWith(u8, frame1, "\x1b[?2026l"));
    const first_len = frame1.len;

    // Identical second frame should emit almost nothing (just sync + cursor)
    const frame2 = try r.buildFrame(0, 0, .block, true);
    try std.testing.expect(frame2.len < 64);
    try std.testing.expect(frame2.len < first_len / 10);

    // Changing a single cell emits only that cell
    r.setCell(0, 10, '9', .{
        .fg = Rgb.hex(0xBF616A),
        .bg = bg,
        .ul = Rgb.hex(0xBF616A),
        .attrs = .{ .underline = .curly },
    });
    const frame3 = try r.buildFrame(0, 10, .bar, true);
    try std.testing.expect(std.mem.indexOf(u8, frame3, "4:3") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame3, "58;2;191;97;106") != null);
}
