const std = @import("std");
const Allocator = std.mem.Allocator;

/// Non-numeric home-row + upper-row slot keys for direct hopping between grappled files.
/// Slots 1..4 use Vim home row (`h`, `j`, `k`, `l`); slots 5..8 use `y`, `u`, `i`, `o`.
pub const slot_keys = "hjklyuio";

pub fn slotChar(idx: usize) ?u8 {
    if (idx < slot_keys.len) return slot_keys[idx];
    return null;
}

pub fn slotIndex(ch: u21) ?usize {
    if (ch > 0x7f) return null;
    const b: u8 = @intCast(ch);
    return std.mem.indexOfScalar(u8, slot_keys, b);
}

pub const GrappleEntry = struct {
    path: []u8, // canonical absolute path
    line: u32 = 1, // 1-based saved line
    col: u32 = 1, // 1-based saved column
};

pub const ToggleResult = struct {
    added: bool,
    idx: ?usize,
};

/// Project-scoped persistent file tagging & hopping engine (inspired by grapple.nvim).
/// Tags are scoped per git root (falling back to cwd) and persisted as compact TSV
/// under `$HOME/.local/share/cim/grapple/<scope-hash>.tsv`.
pub const GrappleList = struct {
    allocator: Allocator,
    io: std.Io,
    scope_root: []u8,
    storage_path: ?[]u8,
    entries: std.ArrayList(GrappleEntry) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, cwd_path: []const u8, home_dir: ?[]const u8) !GrappleList {
        const root = try findScopeRoot(allocator, io, cwd_path);
        errdefer allocator.free(root);

        const spath: ?[]u8 = if (home_dir) |home| blk: {
            const hash = std.hash.Wyhash.hash(0, root);
            break :blk try std.fmt.allocPrint(allocator, "{s}/.local/share/cim/grapple/{x:0>16}.tsv", .{ home, hash });
        } else null;
        errdefer if (spath) |p| allocator.free(p);

        var list = GrappleList{
            .allocator = allocator,
            .io = io,
            .scope_root = root,
            .storage_path = spath,
        };
        list.load();
        return list;
    }

    pub fn initWithStoragePath(allocator: Allocator, io: std.Io, scope_root: []const u8, storage_path: ?[]const u8) !GrappleList {
        const root = try allocator.dupe(u8, scope_root);
        errdefer allocator.free(root);
        const spath: ?[]u8 = if (storage_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (spath) |p| allocator.free(p);

        var list = GrappleList{
            .allocator = allocator,
            .io = io,
            .scope_root = root,
            .storage_path = spath,
        };
        list.load();
        return list;
    }

    pub fn deinit(self: *GrappleList) void {
        for (self.entries.items) |e| self.allocator.free(e.path);
        self.entries.deinit(self.allocator);
        self.allocator.free(self.scope_root);
        if (self.storage_path) |p| self.allocator.free(p);
    }

    pub fn findByPath(self: *const GrappleList, abs_path: []const u8) ?usize {
        for (self.entries.items, 0..) |e, idx| {
            if (std.mem.eql(u8, e.path, abs_path)) return idx;
        }
        return null;
    }

    /// Toggle a file in the grapple list. Adds with `(line, col)` if absent, removes if present.
    pub fn toggle(self: *GrappleList, abs_path: []const u8, line: u32, col: u32) !ToggleResult {
        if (self.findByPath(abs_path)) |idx| {
            self.removeAt(idx);
            return .{ .added = false, .idx = null };
        }
        const dup = try self.allocator.dupe(u8, abs_path);
        try self.entries.append(self.allocator, .{
            .path = dup,
            .line = @max(line, 1),
            .col = @max(col, 1),
        });
        const new_idx = self.entries.items.len - 1;
        self.save();
        return .{ .added = true, .idx = new_idx };
    }

    /// Update saved cursor position if `abs_path` is currently grappled.
    pub fn updateCursor(self: *GrappleList, abs_path: []const u8, line: u32, col: u32) void {
        const idx = self.findByPath(abs_path) orelse return;
        const nl = @max(line, 1);
        const nc = @max(col, 1);
        if (self.entries.items[idx].line != nl or self.entries.items[idx].col != nc) {
            self.entries.items[idx].line = nl;
            self.entries.items[idx].col = nc;
            self.save();
        }
    }

    pub fn removeAt(self: *GrappleList, idx: usize) void {
        if (idx >= self.entries.items.len) return;
        const removed = self.entries.orderedRemove(idx);
        self.allocator.free(removed.path);
        self.save();
    }

    pub fn moveUp(self: *GrappleList, idx: usize) usize {
        if (idx == 0 or idx >= self.entries.items.len) return idx;
        std.mem.swap(GrappleEntry, &self.entries.items[idx], &self.entries.items[idx - 1]);
        self.save();
        return idx - 1;
    }

    pub fn moveDown(self: *GrappleList, idx: usize) usize {
        if (idx + 1 >= self.entries.items.len) return idx;
        std.mem.swap(GrappleEntry, &self.entries.items[idx], &self.entries.items[idx + 1]);
        self.save();
        return idx + 1;
    }

    pub fn clear(self: *GrappleList) void {
        for (self.entries.items) |e| self.allocator.free(e.path);
        self.entries.clearRetainingCapacity();
        self.save();
    }

    pub fn nextIndex(self: *const GrappleList, current_abs_path: ?[]const u8) ?usize {
        if (self.entries.items.len == 0) return null;
        if (current_abs_path) |cur| {
            if (self.findByPath(cur)) |idx| {
                return (idx + 1) % self.entries.items.len;
            }
        }
        return 0;
    }

    pub fn prevIndex(self: *const GrappleList, current_abs_path: ?[]const u8) ?usize {
        if (self.entries.items.len == 0) return null;
        if (current_abs_path) |cur| {
            if (self.findByPath(cur)) |idx| {
                return if (idx == 0) self.entries.items.len - 1 else idx - 1;
            }
        }
        return self.entries.items.len - 1;
    }

    /// Return a clean display path relative to `scope_root` when possible.
    pub fn displayPath(self: *const GrappleList, abs_path: []const u8) []const u8 {
        if (self.scope_root.len > 0 and std.mem.startsWith(u8, abs_path, self.scope_root)) {
            if (abs_path.len > self.scope_root.len and abs_path[self.scope_root.len] == '/') {
                return abs_path[self.scope_root.len + 1 ..];
            }
        }
        return abs_path;
    }

    pub fn save(self: *const GrappleList) void {
        const spath = self.storage_path orelse return;
        if (std.fs.path.dirname(spath)) |dir| {
            std.Io.Dir.cwd().createDirPath(self.io, dir) catch return;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        for (self.entries.items) |e| {
            var line_buf: [64]u8 = undefined;
            const suffix = std.fmt.bufPrint(&line_buf, "\t{d}\t{d}\n", .{ e.line, e.col }) catch continue;
            out.appendSlice(self.allocator, e.path) catch return;
            out.appendSlice(self.allocator, suffix) catch return;
        }
        var f = std.Io.Dir.createFileAbsolute(self.io, spath, .{ .truncate = true }) catch return;
        defer f.close(self.io);
        f.writeStreamingAll(self.io, out.items) catch {};
    }

    pub fn load(self: *GrappleList) void {
        const spath = self.storage_path orelse return;
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, spath, self.allocator, .limited(1024 * 1024)) catch return;
        defer self.allocator.free(data);

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;

            var parts = std.mem.splitScalar(u8, line, '\t');
            const path = parts.next() orelse continue;
            if (path.len == 0) continue;
            if (self.findByPath(path) != null) continue;

            const lnum: u32 = if (parts.next()) |s| (std.fmt.parseInt(u32, s, 10) catch 1) else 1;
            const col: u32 = if (parts.next()) |s| (std.fmt.parseInt(u32, s, 10) catch 1) else 1;

            const dup = self.allocator.dupe(u8, path) catch continue;
            self.entries.append(self.allocator, .{
                .path = dup,
                .line = @max(lnum, 1),
                .col = @max(col, 1),
            }) catch {
                self.allocator.free(dup);
                return;
            };
        }
    }
};

fn findScopeRoot(allocator: Allocator, io: std.Io, start_dir: []const u8) ![]u8 {
    var cur: []const u8 = start_dir;
    while (true) {
        const git_path = try std.fs.path.join(allocator, &.{ cur, ".git" });
        defer allocator.free(git_path);
        if (std.Io.Dir.cwd().access(io, git_path, .{})) |_| {
            return allocator.dupe(u8, cur);
        } else |_| {}

        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return allocator.dupe(u8, start_dir);
}

// =============================================================================
// Unit Tests
// =============================================================================

test "Grapple slot keys are non-numeric and bijective" {
    for (slot_keys, 0..) |ch, idx| {
        try std.testing.expect(!std.ascii.isDigit(ch));
        try std.testing.expectEqual(@as(?u8, ch), slotChar(idx));
        try std.testing.expectEqual(@as(?usize, idx), slotIndex(ch));
    }
    try std.testing.expectEqual(@as(?u8, null), slotChar(slot_keys.len));
    try std.testing.expectEqual(@as(?usize, null), slotIndex('1'));
    try std.testing.expectEqual(@as(?usize, null), slotIndex('2'));
}

test "Grapple toggle, reorder, cycle, cursor update, and persistence" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const tmp_dir = "/tmp/cim_grapple_unit_test";
    const store = tmp_dir ++ "/tags.tsv";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    {
        var g = try GrappleList.initWithStoragePath(alloc, io, "/proj", store);
        defer g.deinit();

        const r1 = try g.toggle("/proj/src/main.zig", 10, 4);
        try std.testing.expect(r1.added);
        try std.testing.expectEqual(@as(?usize, 0), r1.idx);

        const r2 = try g.toggle("/proj/src/vim.zig", 42, 8);
        try std.testing.expect(r2.added);
        try std.testing.expectEqual(@as(?usize, 1), r2.idx);

        const r3 = try g.toggle("/proj/src/editor.zig", 99, 1);
        try std.testing.expect(r3.added);
        try std.testing.expectEqual(@as(?usize, 2), r3.idx);

        // Relative display path
        try std.testing.expectEqualStrings("src/vim.zig", g.displayPath("/proj/src/vim.zig"));

        // Cycling wraps cleanly
        try std.testing.expectEqual(@as(?usize, 1), g.nextIndex("/proj/src/main.zig"));
        try std.testing.expectEqual(@as(?usize, 0), g.nextIndex("/proj/src/editor.zig"));
        try std.testing.expectEqual(@as(?usize, 2), g.prevIndex("/proj/src/main.zig"));
        try std.testing.expectEqual(@as(?usize, 0), g.nextIndex("/proj/untagged.zig"));

        // Reorder: move editor.zig up to slot 1 ('j')
        try std.testing.expectEqual(@as(usize, 1), g.moveUp(2));
        try std.testing.expectEqualStrings("/proj/src/editor.zig", g.entries.items[1].path);

        // Update cursor position
        g.updateCursor("/proj/src/main.zig", 77, 12);
    }

    // Reload from disk and verify persistence!
    {
        var g2 = try GrappleList.initWithStoragePath(alloc, io, "/proj", store);
        defer g2.deinit();

        try std.testing.expectEqual(@as(usize, 3), g2.entries.items.len);
        try std.testing.expectEqualStrings("/proj/src/main.zig", g2.entries.items[0].path);
        try std.testing.expectEqual(@as(u32, 77), g2.entries.items[0].line);
        try std.testing.expectEqual(@as(u32, 12), g2.entries.items[0].col);
        try std.testing.expectEqualStrings("/proj/src/editor.zig", g2.entries.items[1].path);
        try std.testing.expectEqualStrings("/proj/src/vim.zig", g2.entries.items[2].path);

        // Untoggle removes entry
        const untagged = try g2.toggle("/proj/src/editor.zig", 1, 1);
        try std.testing.expect(!untagged.added);
        try std.testing.expectEqual(@as(usize, 2), g2.entries.items.len);
    }
}
