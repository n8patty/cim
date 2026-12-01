const std = @import("std");
const Allocator = std.mem.Allocator;
const fff = @import("fff.zig");

pub const QuickfixKind = enum {
    err,
    warn,
    info,
    note,
    plain,

    pub fn tagChar(self: QuickfixKind) u8 {
        return switch (self) {
            .err => 'E',
            .warn => 'W',
            .info => 'I',
            .note => 'N',
            .plain => ' ',
        };
    }
};

pub const QuickfixEntry = struct {
    filename: []u8,
    lnum: u32, // 1-based
    col: u32, // 1-based
    text: []u8,
    kind: QuickfixKind = .plain,
};

/// Quickfix list data model (browsed & fuzzy-filtered via the minibuffer),
/// with compiler errorformat parsing (`file:line:col: error|warning: msg`),
/// LSP diagnostics/references ingestion, and `fff` grep ingestion.
pub const QuickfixList = struct {
    allocator: Allocator,
    entries: std.ArrayList(QuickfixEntry) = .empty,
    current: usize = 0,
    title: []u8,

    pub fn init(allocator: Allocator) !QuickfixList {
        return .{
            .allocator = allocator,
            .title = try allocator.dupe(u8, "Quickfix"),
        };
    }

    pub fn deinit(self: *QuickfixList) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.allocator.free(self.title);
    }

    pub fn clear(self: *QuickfixList) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.filename);
            self.allocator.free(e.text);
        }
        self.entries.clearRetainingCapacity();
        self.current = 0;
    }

    pub fn removeAt(self: *QuickfixList, idx: usize) void {
        if (idx >= self.entries.items.len) return;
        const removed = self.entries.orderedRemove(idx);
        self.allocator.free(removed.filename);
        self.allocator.free(removed.text);
        if (self.entries.items.len == 0) {
            self.current = 0;
        } else if (self.current >= self.entries.items.len) {
            self.current = self.entries.items.len - 1;
        }
    }

    pub fn setTitle(self: *QuickfixList, new_title: []const u8) !void {
        self.allocator.free(self.title);
        self.title = try self.allocator.dupe(u8, new_title);
    }

    pub fn addEntry(
        self: *QuickfixList,
        filename: []const u8,
        lnum: u32,
        col: u32,
        text: []const u8,
        kind: QuickfixKind,
    ) !void {
        try self.entries.append(self.allocator, .{
            .filename = try self.allocator.dupe(u8, filename),
            .lnum = if (lnum == 0) 1 else lnum,
            .col = if (col == 0) 1 else col,
            .text = try self.allocator.dupe(u8, text),
            .kind = kind,
        });
    }

    pub fn currentEntry(self: *const QuickfixList) ?*const QuickfixEntry {
        if (self.entries.items.len == 0) return null;
        const idx = @min(self.current, self.entries.items.len - 1);
        return &self.entries.items[idx];
    }

    pub fn next(self: *QuickfixList) ?*const QuickfixEntry {
        if (self.entries.items.len == 0) return null;
        if (self.current + 1 < self.entries.items.len) {
            self.current += 1;
        }
        return &self.entries.items[self.current];
    }

    pub fn prev(self: *QuickfixList) ?*const QuickfixEntry {
        if (self.entries.items.len == 0) return null;
        if (self.current > 0) {
            self.current -= 1;
        }
        return &self.entries.items[self.current];
    }

    pub fn first(self: *QuickfixList) ?*const QuickfixEntry {
        if (self.entries.items.len == 0) return null;
        self.current = 0;
        return &self.entries.items[0];
    }

    pub fn last(self: *QuickfixList) ?*const QuickfixEntry {
        if (self.entries.items.len == 0) return null;
        self.current = self.entries.items.len - 1;
        return &self.entries.items[self.current];
    }

    pub fn select(self: *QuickfixList, one_based: usize) ?*const QuickfixEntry {
        if (self.entries.items.len == 0) return null;
        const idx = if (one_based == 0) 0 else @min(one_based - 1, self.entries.items.len - 1);
        self.current = idx;
        return &self.entries.items[idx];
    }

    pub fn populateFromGrep(self: *QuickfixList, query: []const u8, resp: *const fff.GrepResponse) !void {
        self.clear();
        var tbuf: [128]u8 = undefined;
        const t = std.fmt.bufPrint(&tbuf, ":grep {s}", .{query}) catch ":grep";
        try self.setTitle(t);
        for (resp.items.items) |hit| {
            try self.addEntry(hit.relative_path, hit.line_number, hit.col, hit.line_content, .plain);
        }
    }

    /// Parse standard compiler / grep output (`file:line:col: severity: message` or `file:line: message`).
    /// Works directly with `zig build`, `gcc`, `clang`, `rustc`, `cargo`, `rg`, `grep -n`.
    pub fn parseCompilerOutput(self: *QuickfixList, title: []const u8, output: []const u8) !usize {
        self.clear();
        try self.setTitle(title);

        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, "\r");
            if (line.len == 0) continue;

            if (parseErrorLine(line)) |parsed| {
                try self.addEntry(parsed.file, parsed.lnum, parsed.col, parsed.msg, parsed.kind);
            }
        }
        return self.entries.items.len;
    }

    pub fn visibleHeight(self: *const QuickfixList, total_rows: u16) u16 {
        if (!self.open) return 0;
        const cap: u16 = @min(@as(u16, 10), if (total_rows > 10) total_rows / 3 else 4);
        const wanted: u16 = @intCast(@max(@as(usize, 3), @min(self.entries.items.len + 1, cap)));
        return @min(wanted, cap);
    }
};

const ParsedErrorLine = struct {
    file: []const u8,
    lnum: u32,
    col: u32,
    msg: []const u8,
    kind: QuickfixKind,
};

fn parseErrorLine(line: []const u8) ?ParsedErrorLine {
    // Expect `<file>:<lnum>[:<col>]: <rest>`
    // Skip leading whitespace (e.g., rustc ` --> file:line:col`, go test `    foo_test.go:27: ...`)
    var s = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, s, "--> ")) {
        s = s[4..];
    }
    if (std.mem.startsWith(u8, s, "./")) {
        s = s[2..];
    }

    const c1 = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    if (c1 == 0 or c1 > 260) return null;
    const file = s[0..c1];
    // Reject URLs or lines with spaces in filename unless plausible
    if (std.mem.indexOfScalar(u8, file, ' ') != null) return null;

    const after1 = s[c1 + 1 ..];
    var idx: usize = 0;
    while (idx < after1.len and std.ascii.isDigit(after1[idx])) : (idx += 1) {}
    if (idx == 0) return null;
    const lnum = std.fmt.parseInt(u32, after1[0..idx], 10) catch return null;
    if (lnum == 0) return null;

    var col: u32 = 1;
    var rest = after1[idx..];
    if (rest.len > 0 and rest[0] == ':') {
        rest = rest[1..];
        var cidx: usize = 0;
        while (cidx < rest.len and std.ascii.isDigit(rest[cidx])) : (cidx += 1) {}
        if (cidx > 0 and cidx < rest.len and rest[cidx] == ':') {
            col = std.fmt.parseInt(u32, rest[0..cidx], 10) catch 1;
            rest = rest[cidx + 1 ..];
        } else if (cidx > 0 and cidx == rest.len) {
            col = std.fmt.parseInt(u32, rest[0..cidx], 10) catch 1;
            rest = "";
        }
    } else if (rest.len > 0) {
        return null;
    }

    const msg = std.mem.trimStart(u8, rest, " \t");
    const kind: QuickfixKind = if (std.mem.startsWith(u8, msg, "error:") or
        std.mem.startsWith(u8, msg, "error[") or
        std.mem.startsWith(u8, msg, "undefined:") or
        std.mem.startsWith(u8, msg, "syntax error:") or
        std.mem.startsWith(u8, msg, "cannot "))
        .err
    else if (std.mem.startsWith(u8, msg, "warning:") or std.mem.startsWith(u8, msg, "warning["))
        .warn
    else if (std.mem.startsWith(u8, msg, "note:"))
        .note
    else if (std.mem.startsWith(u8, msg, "info:"))
        .info
    else
        .plain;

    return .{
        .file = file,
        .lnum = lnum,
        .col = if (col == 0) 1 else col,
        .msg = msg,
        .kind = kind,
    };
}

// =============================================================================
// Unit Tests
// =============================================================================

test "QuickfixList parses zig build and compiler errors" {
    const alloc = std.testing.allocator;
    var qf = try QuickfixList.init(alloc);
    defer qf.deinit();

    const sample =
        \\src/main.zig:42:13: error: expected type 'u32', found 'usize'
        \\src/buffer.zig:108:5: note: declared here
        \\src/vim.zig:19:1: warning: unused local constant
        \\some unrelated build output line
    ;
    const n = try qf.parseCompilerOutput(":make zig build", sample);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("src/main.zig", qf.entries.items[0].filename);
    try std.testing.expectEqual(@as(u32, 42), qf.entries.items[0].lnum);
    try std.testing.expectEqual(@as(u32, 13), qf.entries.items[0].col);
    try std.testing.expectEqual(QuickfixKind.err, qf.entries.items[0].kind);
    try std.testing.expectEqual(QuickfixKind.note, qf.entries.items[1].kind);
    try std.testing.expectEqual(QuickfixKind.warn, qf.entries.items[2].kind);

    try std.testing.expectEqual(@as(u32, 108), qf.next().?.lnum);
    try std.testing.expectEqual(@as(u32, 19), qf.next().?.lnum);
    try std.testing.expectEqual(@as(u32, 108), qf.prev().?.lnum);
}

test "QuickfixList parses Go compiler and go test failures" {
    const alloc = std.testing.allocator;
    var qf = try QuickfixList.init(alloc);
    defer qf.deinit();

    const go_out =
        \\# example.com/app
        \\./main.go:14:2: undefined: fmt
        \\--- FAIL: TestAdd (0.00s)
        \\    add_test.go:27: expected 4, got 5
    ;
    const n = try qf.parseCompilerOutput(":gotest", go_out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("main.go", qf.entries.items[0].filename);
    try std.testing.expectEqual(@as(u32, 14), qf.entries.items[0].lnum);
    try std.testing.expectEqual(@as(u32, 2), qf.entries.items[0].col);
    try std.testing.expectEqual(QuickfixKind.err, qf.entries.items[0].kind);
    try std.testing.expectEqualStrings("add_test.go", qf.entries.items[1].filename);
    try std.testing.expectEqual(@as(u32, 27), qf.entries.items[1].lnum);
}
