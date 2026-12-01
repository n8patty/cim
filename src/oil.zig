const std = @import("std");
const Allocator = std.mem.Allocator;

pub const OilSummary = struct {
    created: usize = 0,
    renamed: usize = 0,
    deleted: usize = 0,
};

pub const OilListing = struct {
    text: []u8,
    lines: std.ArrayList([]u8),

    pub fn deinit(self: *OilListing, allocator: Allocator) void {
        allocator.free(self.text);
        for (self.lines.items) |l| allocator.free(l);
        self.lines.deinit(allocator);
    }
};

/// `oil.nvim`-style editable directory buffer state.
///
/// Directories open as normal Vim buffers listing `../`, subdirectories (with
/// trailing `/`), and files. Users can edit the listing with standard Vim
/// motions/operators/substitutions (`o`, `dd`, `cw`, `:%s/.../.../`), press
/// `Enter` to open the entry under the cursor, `-` to navigate to the parent
/// directory, `g.` to toggle dotfiles, and `:w` to apply creates, renames, and
/// deletes directly to the filesystem.
pub const OilState = struct {
    dir_path: []u8,
    show_hidden: bool = false,
    orig_lines: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: Allocator, dir_path: []const u8, show_hidden: bool) !OilState {
        return .{
            .dir_path = try allocator.dupe(u8, dir_path),
            .show_hidden = show_hidden,
            .orig_lines = .empty,
        };
    }

    pub fn deinit(self: *OilState, allocator: Allocator) void {
        allocator.free(self.dir_path);
        self.clearOrigLines(allocator);
        self.orig_lines.deinit(allocator);
    }

    pub fn clearOrigLines(self: *OilState, allocator: Allocator) void {
        for (self.orig_lines.items) |l| allocator.free(l);
        self.orig_lines.clearRetainingCapacity();
    }

    pub fn replaceOrigLines(self: *OilState, allocator: Allocator, lines: *std.ArrayList([]u8)) void {
        self.clearOrigLines(allocator);
        self.orig_lines.deinit(allocator);
        self.orig_lines = lines.*;
        lines.* = .empty;
    }
};

const EntryItem = struct {
    name: []u8,
    is_dir: bool,
};

/// Read `dir_path` into a sorted listing (`../`, then directories with trailing `/`,
/// then regular files).
pub fn readListing(allocator: Allocator, io: std.Io, dir_path: []const u8, show_hidden: bool) !OilListing {
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var items: std.ArrayList(EntryItem) = .empty;
    defer {
        for (items.items) |it| allocator.free(it.name);
        items.deinit(allocator);
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (!show_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
        try items.append(allocator, .{
            .name = try allocator.dupe(u8, entry.name),
            .is_dir = (entry.kind == .directory),
        });
    }

    std.mem.sort(EntryItem, items.items, {}, struct {
        fn lessThan(_: void, a: EntryItem, b: EntryItem) bool {
            if (a.is_dir != b.is_dir) return a.is_dir; // directories first
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| allocator.free(l);
        lines.deinit(allocator);
    }

    // Always include `../` entry at top (unless at filesystem root `/`)
    if (!std.mem.eql(u8, dir_path, "/")) {
        try text.appendSlice(allocator, "../\n");
        try lines.append(allocator, try allocator.dupe(u8, "../"));
    }

    for (items.items) |it| {
        if (it.is_dir) {
            const formatted = try std.fmt.allocPrint(allocator, "{s}/", .{it.name});
            try text.appendSlice(allocator, formatted);
            try text.append(allocator, '\n');
            try lines.append(allocator, formatted);
        } else {
            const formatted = try allocator.dupe(u8, it.name);
            try text.appendSlice(allocator, formatted);
            try text.append(allocator, '\n');
            try lines.append(allocator, formatted);
        }
    }

    return .{
        .text = try text.toOwnedSlice(allocator),
        .lines = lines,
    };
}

fn trimEntry(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw, " \t\r");
}

fn stripTrailingSlash(s: []const u8) []const u8 {
    if (s.len > 1 and s[s.len - 1] == '/') return s[0 .. s.len - 1];
    return s;
}

/// Apply edits made in an `oil` directory buffer to the filesystem on `:w`:
/// - Same-index replacements (`cw`, `:%s/.../.../`) -> rename preserving contents
/// - Removed lines (`dd`) -> delete file or directory tree
/// - Added lines (`o` + name / `dir/`) -> create empty file or directory (including parent dirs)
pub fn applyEdits(
    allocator: Allocator,
    io: std.Io,
    oil: *const OilState,
    new_text: []const u8,
) !OilSummary {
    var summary = OilSummary{};

    // Collect edited lines (skipping `../` and blank lines while tracking 1-to-1 indices)
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, new_text, '\n');
    while (it.next()) |raw| {
        const trimmed = trimEntry(raw);
        if (trimmed.len == 0) continue;
        try new_lines.append(allocator, trimmed);
    }

    // Build sets of normalized names (`../` ignored)
    var orig_set = std.StringHashMap(void).init(allocator);
    defer orig_set.deinit();
    for (oil.orig_lines.items) |ol| {
        if (std.mem.eql(u8, ol, "../")) continue;
        try orig_set.put(ol, {});
    }

    var new_set = std.StringHashMap(void).init(allocator);
    defer new_set.deinit();
    for (new_lines.items) |nl| {
        if (std.mem.eql(u8, nl, "../")) continue;
        try new_set.put(nl, {});
    }

    const IndexedName = struct { idx: usize, name: []const u8, matched: bool = false };
    var removed: std.ArrayList(IndexedName) = .empty;
    defer removed.deinit(allocator);
    for (oil.orig_lines.items, 0..) |ol, idx| {
        if (std.mem.eql(u8, ol, "../")) continue;
        if (!new_set.contains(ol)) {
            try removed.append(allocator, .{ .idx = idx, .name = ol });
        }
    }

    var added: std.ArrayList(IndexedName) = .empty;
    defer added.deinit(allocator);
    for (new_lines.items, 0..) |nl, idx| {
        if (std.mem.eql(u8, nl, "../")) continue;
        if (!orig_set.contains(nl)) {
            try added.append(allocator, .{ .idx = idx, .name = nl });
        }
    }

    var dir = try std.Io.Dir.openDirAbsolute(io, oil.dir_path, .{ .iterate = true });
    defer dir.close(io);

    // 1. Pair same-index removed + added entries of the same kind (file<->file or dir<->dir) as RENAMES
    for (removed.items) |*rem| {
        const rem_is_dir = rem.name.len > 0 and rem.name[rem.name.len - 1] == '/';
        for (added.items) |*add| {
            if (add.matched) continue;
            const add_is_dir = add.name.len > 0 and add.name[add.name.len - 1] == '/';
            if (rem.idx == add.idx and rem_is_dir == add_is_dir) {
                const old_rel = stripTrailingSlash(rem.name);
                const new_rel = stripTrailingSlash(add.name);
                if (std.fs.path.dirname(new_rel)) |parent| {
                    dir.createDirPath(io, parent) catch {};
                }
                dir.rename(old_rel, dir, new_rel, io) catch continue;
                rem.matched = true;
                add.matched = true;
                summary.renamed += 1;
                break;
            }
        }
    }

    // 2. Delete remaining removed entries
    for (removed.items) |rem| {
        if (rem.matched) continue;
        const rel = stripTrailingSlash(rem.name);
        if (rem.name.len > 0 and rem.name[rem.name.len - 1] == '/') {
            dir.deleteTree(io, rel) catch continue;
        } else {
            dir.deleteFile(io, rel) catch {
                dir.deleteTree(io, rel) catch continue;
            };
        }
        summary.deleted += 1;
    }

    // 3. Create remaining added entries
    for (added.items) |add| {
        if (add.matched) continue;
        if (add.name.len > 0 and add.name[add.name.len - 1] == '/') {
            const rel = stripTrailingSlash(add.name);
            dir.createDirPath(io, rel) catch continue;
            summary.created += 1;
        } else {
            if (std.fs.path.dirname(add.name)) |parent| {
                dir.createDirPath(io, parent) catch {};
            }
            var f = dir.createFile(io, add.name, .{ .exclusive = true }) catch continue;
            f.close(io);
            summary.created += 1;
        }
    }

    return summary;
}

// =============================================================================
// Unit Tests
// =============================================================================

test "Oil directory listing, create, rename, and delete round-trip" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const tmp_path = "/tmp/cim_oil_unit_test";
    std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_path ++ "/subdir");
    defer std.Io.Dir.cwd().deleteTree(io, tmp_path) catch {};

    {
        var f = try std.Io.Dir.createFileAbsolute(io, tmp_path ++ "/alpha.txt", .{});
        try f.writeStreamingAll(io, "keep me");
        f.close(io);
    }
    {
        var f = try std.Io.Dir.createFileAbsolute(io, tmp_path ++ "/delete_me.txt", .{});
        f.close(io);
    }

    var oil = try OilState.init(alloc, tmp_path, false);
    defer oil.deinit(alloc);

    var listing = try readListing(alloc, io, tmp_path, false);
    defer listing.deinit(alloc);
    oil.replaceOrigLines(alloc, &listing.lines);

    // Expect: "../\nsubdir/\nalpha.txt\ndelete_me.txt\n"
    try std.testing.expectEqualStrings("../\nsubdir/\nalpha.txt\ndelete_me.txt\n", listing.text);

    // Edit: keep "../", keep "subdir/", rename "alpha.txt" -> "renamed.txt", delete "delete_me.txt", create "newdir/" and "fresh.go"
    const edited = "../\nsubdir/\nrenamed.txt\nnewdir/\nfresh.go\n";
    const summary = try applyEdits(alloc, io, &oil, edited);
    try std.testing.expectEqual(@as(usize, 1), summary.renamed);
    try std.testing.expectEqual(@as(usize, 1), summary.deleted);
    try std.testing.expectEqual(@as(usize, 2), summary.created);

    // Verify renamed file preserved its original content!
    const content = try std.Io.Dir.cwd().readFileAlloc(io, tmp_path ++ "/renamed.txt", alloc, .limited(1024));
    defer alloc.free(content);
    try std.testing.expectEqualStrings("keep me", content);

    // Verify newdir/ and fresh.go exist, and delete_me.txt is gone
    try std.Io.Dir.accessAbsolute(io, tmp_path ++ "/newdir", .{});
    try std.Io.Dir.accessAbsolute(io, tmp_path ++ "/fresh.go", .{});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, tmp_path ++ "/delete_me.txt", .{}));
}
