const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const kitty_gfx = @import("kitty_gfx.zig");

/// Native file extension for `.mt` plain-text notes (YAML frontmatter, `[[backlinks]]`, `![[image]]` links, `#tags`).
pub const NOTE_EXT = ".mt";

pub fn isNotePath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, NOTE_EXT);
}

pub const LinkKind = enum {
    wikilink, // [[target]], [[target|alias]], [[target#section]]
    image_embed, // ![[image.png]], ![[image.png|300]]
    tag, // #tag, #nested/tag
};

pub const ParsedLink = struct {
    kind: LinkKind,
    target: []const u8, // note name / asset path (without #section or |alias)
    section: ?[]const u8 = null, // optional #section anchor
    alias: ?[]const u8 = null, // optional |alias or width suffix
    start_col: usize,
    end_col: usize,
};

pub const NoteMeta = struct {
    abs_path: []u8,
    rel_path: []u8,
    stem: []u8, // filename without `.mt`
    id: []u8, // frontmatter `id:` or stem
    title: []u8, // frontmatter `title:` or stem
    aliases: std.ArrayList([]u8) = .empty,
    tags: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *NoteMeta, allocator: Allocator) void {
        allocator.free(self.abs_path);
        allocator.free(self.rel_path);
        allocator.free(self.stem);
        allocator.free(self.id);
        allocator.free(self.title);
        for (self.aliases.items) |a| allocator.free(a);
        self.aliases.deinit(allocator);
        for (self.tags.items) |t| allocator.free(t);
        self.tags.deinit(allocator);
    }

    pub fn matchesTarget(self: *const NoteMeta, raw_target: []const u8) bool {
        const cleaned = stripNoteExt(std.mem.trim(u8, raw_target, " \t/"));
        if (cleaned.len == 0) return false;
        const rel_no_ext = stripNoteExt(self.rel_path);
        if (std.ascii.eqlIgnoreCase(rel_no_ext, cleaned)) return true;
        if (std.ascii.eqlIgnoreCase(self.stem, cleaned)) return true;
        if (std.ascii.eqlIgnoreCase(self.id, cleaned)) return true;
        if (std.ascii.eqlIgnoreCase(self.title, cleaned)) return true;
        for (self.aliases.items) |al| {
            if (std.ascii.eqlIgnoreCase(al, cleaned)) return true;
        }
        return false;
    }
};

pub const BacklinkHit = struct {
    source_abs: []u8,
    source_rel: []u8,
    source_title: []u8,
    line_1: u32,
    col_1: u32,
    snippet: []u8,

    pub fn deinit(self: *BacklinkHit, allocator: Allocator) void {
        allocator.free(self.source_abs);
        allocator.free(self.source_rel);
        allocator.free(self.source_title);
        allocator.free(self.snippet);
    }
};

pub const OutgoingLinkHit = struct {
    kind: LinkKind,
    target: []u8,
    section: ?[]u8,
    alias: ?[]u8,
    line_1: u32,
    col_1: u32,

    pub fn deinit(self: *OutgoingLinkHit, allocator: Allocator) void {
        allocator.free(self.target);
        if (self.section) |s| allocator.free(s);
        if (self.alias) |a| allocator.free(a);
    }
};

pub const TagHit = struct {
    tag: []u8,
    abs_path: []u8,
    rel_path: []u8,
    line_1: u32,
    snippet: []u8,

    pub fn deinit(self: *TagHit, allocator: Allocator) void {
        allocator.free(self.tag);
        allocator.free(self.abs_path);
        allocator.free(self.rel_path);
        allocator.free(self.snippet);
    }
};

pub const FrontmatterInfo = struct {
    has_frontmatter: bool = false,
    end_line: usize = 0, // line index of closing `---`
    id: ?[]u8 = null,
    title: ?[]u8 = null,
    aliases: std.ArrayList([]u8) = .empty,
    tags: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *FrontmatterInfo, allocator: Allocator) void {
        if (self.id) |v| allocator.free(v);
        if (self.title) |v| allocator.free(v);
        for (self.aliases.items) |a| allocator.free(a);
        self.aliases.deinit(allocator);
        for (self.tags.items) |t| allocator.free(t);
        self.tags.deinit(allocator);
    }
};

pub const NoteStore = struct {
    allocator: Allocator,
    io: std.Io,
    root: []u8,
    notes: std.ArrayList(NoteMeta) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, start_dir: []const u8) !NoteStore {
        const root = try findNotesRoot(allocator, io, start_dir);
        return .{
            .allocator = allocator,
            .io = io,
            .root = root,
        };
    }

    pub fn deinit(self: *NoteStore) void {
        self.clearNotes();
        self.notes.deinit(self.allocator);
        self.allocator.free(self.root);
    }

    fn clearNotes(self: *NoteStore) void {
        for (self.notes.items) |*n| n.deinit(self.allocator);
        self.notes.clearRetainingCapacity();
    }

    pub fn setRoot(self: *NoteStore, new_root: []const u8) !void {
        const dup = try self.allocator.dupe(u8, new_root);
        self.allocator.free(self.root);
        self.root = dup;
    }

    /// Recursively index all `.mt` notes under `root` (frontmatter id, title, aliases, tags).
    pub fn refresh(self: *NoteStore) !void {
        self.clearNotes();
        try self.scanDir(self.root, "");
        std.mem.sort(NoteMeta, self.notes.items, {}, struct {
            fn lt(_: void, a: NoteMeta, b: NoteMeta) bool {
                return std.mem.lessThan(u8, a.rel_path, b.rel_path);
            }
        }.lt);
    }

    fn scanDir(self: *NoteStore, abs_dir: []const u8, rel_prefix: []const u8) Allocator.Error!void {
        var dir = std.Io.Dir.openDirAbsolute(self.io, abs_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            if (std.mem.eql(u8, entry.name, "node_modules") or
                std.mem.eql(u8, entry.name, "zig-out") or
                std.mem.eql(u8, entry.name, "target") or
                std.mem.eql(u8, entry.name, "vendor"))
            {
                continue;
            }
            const child_abs = try std.fs.path.join(self.allocator, &.{ abs_dir, entry.name });
            defer self.allocator.free(child_abs);
            const child_rel = if (rel_prefix.len == 0)
                try self.allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ rel_prefix, entry.name });
            defer self.allocator.free(child_rel);

            if (entry.kind == .directory) {
                try self.scanDir(child_abs, child_rel);
            } else if (entry.kind == .file and isNotePath(entry.name)) {
                try self.indexNoteFile(child_abs, child_rel);
            }
        }
    }

    fn indexNoteFile(self: *NoteStore, abs_path: []const u8, rel_path: []const u8) Allocator.Error!void {
        const content = std.Io.Dir.cwd().readFileAlloc(self.io, abs_path, self.allocator, .limited(2 * 1024 * 1024)) catch return;
        defer self.allocator.free(content);

        const base = std.fs.path.basename(rel_path);
        const stem_slice = stripNoteExt(base);

        var fm = try parseFrontmatter(self.allocator, content);
        defer fm.deinit(self.allocator);

        const id_slice = fm.id orelse stem_slice;
        const title_slice = fm.title orelse stem_slice;

        var meta = NoteMeta{
            .abs_path = try self.allocator.dupe(u8, abs_path),
            .rel_path = try self.allocator.dupe(u8, rel_path),
            .stem = try self.allocator.dupe(u8, stem_slice),
            .id = try self.allocator.dupe(u8, id_slice),
            .title = try self.allocator.dupe(u8, title_slice),
        };
        errdefer meta.deinit(self.allocator);

        for (fm.aliases.items) |al| {
            try meta.aliases.append(self.allocator, try self.allocator.dupe(u8, al));
        }
        for (fm.tags.items) |tg| {
            try meta.tags.append(self.allocator, try self.allocator.dupe(u8, tg));
        }
        try collectInlineTags(self.allocator, content, &meta.tags);

        try self.notes.append(self.allocator, meta);
    }

    /// Resolve a `[[target]]` reference to an indexed `.mt` note.
    pub fn resolveNote(self: *const NoteStore, target: []const u8) ?*const NoteMeta {
        for (self.notes.items) |*n| {
            if (n.matchesTarget(target)) return n;
        }
        return null;
    }

    /// Resolve an embedded image path (`![[image.png]]`) across current dir, root,
    /// common attachment dirs (`attachments/`, `assets/`, `images/`, `img/`, `media/`), or recursively.
    pub fn resolveAsset(self: *const NoteStore, target: []const u8, current_file_dir: ?[]const u8) !?[]u8 {
        const clean = std.mem.trim(u8, target, " \t");
        if (clean.len == 0) return null;
        if (std.fs.path.isAbsolute(clean)) {
            if (std.Io.Dir.cwd().access(self.io, clean, .{})) |_| {
                return try self.allocator.dupe(u8, clean);
            } else |_| return null;
        }

        if (current_file_dir) |cdir| {
            const p = try std.fs.path.resolve(self.allocator, &.{ cdir, clean });
            if (std.Io.Dir.cwd().access(self.io, p, .{})) |_| return p else |_| self.allocator.free(p);
        }

        const prefixes = [_][]const u8{ "", "attachments", "assets", "images", "img", "media" };
        for (prefixes) |sub| {
            const p = if (sub.len == 0)
                try std.fs.path.resolve(self.allocator, &.{ self.root, clean })
            else
                try std.fs.path.resolve(self.allocator, &.{ self.root, sub, clean });
            if (std.Io.Dir.cwd().access(self.io, p, .{})) |_| return p else |_| self.allocator.free(p);
        }

        const want_base = std.fs.path.basename(clean);
        return try self.findFileRecursive(self.root, want_base);
    }

    fn findFileRecursive(self: *const NoteStore, abs_dir: []const u8, want_name: []const u8) Allocator.Error!?[]u8 {
        var dir = std.Io.Dir.openDirAbsolute(self.io, abs_dir, .{ .iterate = true }) catch return null;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const child = try std.fs.path.join(self.allocator, &.{ abs_dir, entry.name });
            if (entry.kind == .file and std.ascii.eqlIgnoreCase(entry.name, want_name)) {
                return child;
            }
            if (entry.kind == .directory) {
                if (try self.findFileRecursive(child, want_name)) |found| {
                    self.allocator.free(child);
                    return found;
                }
            }
            self.allocator.free(child);
        }
        return null;
    }

    /// Find all backlinks across `.mt` files referencing `target_abs_path` (matching stem, rel_path, id, title, or aliases).
    pub fn findBacklinks(self: *NoteStore, target_abs_path: []const u8, out: *std.ArrayList(BacklinkHit)) !void {
        for (out.items) |*h| h.deinit(self.allocator);
        out.clearRetainingCapacity();

        try self.refresh();
        const target_note: ?*const NoteMeta = blk: {
            for (self.notes.items) |*n| {
                if (std.mem.eql(u8, n.abs_path, target_abs_path)) break :blk n;
            }
            break :blk null;
        };
        const fallback_stem = stripNoteExt(std.fs.path.basename(target_abs_path));

        for (self.notes.items) |*src| {
            if (std.mem.eql(u8, src.abs_path, target_abs_path)) continue;
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, src.abs_path, self.allocator, .limited(2 * 1024 * 1024)) catch continue;
            defer self.allocator.free(content);

            var line_idx: u32 = 0;
            var lines = std.mem.splitScalar(u8, content, '\n');
            while (lines.next()) |raw_line| {
                line_idx += 1;
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                var links: std.ArrayList(ParsedLink) = .empty;
                defer links.deinit(self.allocator);
                try parseLinksInLine(self.allocator, line, &links);
                for (links.items) |lnk| {
                    if (lnk.kind != .wikilink) continue;
                    const matches = if (target_note) |tn|
                        tn.matchesTarget(lnk.target)
                    else
                        std.ascii.eqlIgnoreCase(stripNoteExt(std.fs.path.basename(lnk.target)), fallback_stem);
                    if (matches) {
                        try out.append(self.allocator, .{
                            .source_abs = try self.allocator.dupe(u8, src.abs_path),
                            .source_rel = try self.allocator.dupe(u8, src.rel_path),
                            .source_title = try self.allocator.dupe(u8, src.title),
                            .line_1 = line_idx,
                            .col_1 = @intCast(lnk.start_col + 1),
                            .snippet = try self.allocator.dupe(u8, std.mem.trim(u8, line, " \t")),
                        });
                    }
                }
            }
        }
    }

    /// Collect all tag occurrences across all `.mt` notes (frontmatter + inline `#tags`).
    pub fn findAllTagHits(self: *NoteStore, out: *std.ArrayList(TagHit)) !void {
        for (out.items) |*h| h.deinit(self.allocator);
        out.clearRetainingCapacity();

        try self.refresh();
        for (self.notes.items) |*note| {
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, note.abs_path, self.allocator, .limited(2 * 1024 * 1024)) catch continue;
            defer self.allocator.free(content);

            var fm = try parseFrontmatter(self.allocator, content);
            defer fm.deinit(self.allocator);
            for (fm.tags.items) |tg| {
                try out.append(self.allocator, .{
                    .tag = try self.allocator.dupe(u8, tg),
                    .abs_path = try self.allocator.dupe(u8, note.abs_path),
                    .rel_path = try self.allocator.dupe(u8, note.rel_path),
                    .line_1 = 1,
                    .snippet = try std.fmt.allocPrint(self.allocator, "frontmatter: #{s}", .{tg}),
                });
            }

            const body_start_line: usize = if (fm.has_frontmatter) fm.end_line + 1 else 0;
            var line_idx: usize = 0;
            var lines = std.mem.splitScalar(u8, content, '\n');
            while (lines.next()) |raw_line| {
                defer line_idx += 1;
                if (line_idx < body_start_line) continue;
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                var i: usize = 0;
                while (i < line.len) : (i += 1) {
                    if (line[i] == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t' or line[i - 1] == ',' or line[i - 1] == '(')) {
                        var j = i + 1;
                        while (j < line.len and isTagChar(line[j])) : (j += 1) {}
                        if (j > i + 1 and !std.ascii.isDigit(line[i + 1])) {
                            const tag = line[i + 1 .. j];
                            try out.append(self.allocator, .{
                                .tag = try self.allocator.dupe(u8, tag),
                                .abs_path = try self.allocator.dupe(u8, note.abs_path),
                                .rel_path = try self.allocator.dupe(u8, note.rel_path),
                                .line_1 = @intCast(line_idx + 1),
                                .snippet = try self.allocator.dupe(u8, std.mem.trim(u8, line, " \t")),
                            });
                            i = j;
                        }
                    }
                }
            }
        }
    }

    /// Create a new plain-text `.mt` note with YAML frontmatter and return its absolute path.
    pub fn createNote(self: *NoteStore, title_raw: []const u8, subdir: ?[]const u8, body: ?[]const u8) ![]u8 {
        const title = std.mem.trim(u8, title_raw, " \t\r\n");
        const slug = try slugify(self.allocator, if (title.len > 0) title else "untitled");
        defer self.allocator.free(slug);

        const fname = try std.fmt.allocPrint(self.allocator, "{s}" ++ NOTE_EXT, .{slug});
        defer self.allocator.free(fname);

        const abs_path = if (subdir) |sub| blk: {
            const dir_path = try std.fs.path.join(self.allocator, &.{ self.root, sub });
            defer self.allocator.free(dir_path);
            std.Io.Dir.cwd().createDirPath(self.io, dir_path) catch {};
            break :blk try std.fs.path.join(self.allocator, &.{ dir_path, fname });
        } else try std.fs.path.join(self.allocator, &.{ self.root, fname });
        errdefer self.allocator.free(abs_path);

        if (std.Io.Dir.cwd().access(self.io, abs_path, .{})) |_| {
            return abs_path;
        } else |_| {}

        if (std.fs.path.dirname(abs_path)) |parent| {
            std.Io.Dir.cwd().createDirPath(self.io, parent) catch {};
        }

        const display_title = if (title.len > 0) title else slug;
        const text = try formatNewNote(self.allocator, slug, display_title, body);
        defer self.allocator.free(text);

        var f = try std.Io.Dir.createFileAbsolute(self.io, abs_path, .{ .truncate = true });
        defer f.close(self.io);
        try f.writeStreamingAll(self.io, text);
        try self.refresh();
        return abs_path;
    }

    /// Rename `old_abs_path` to `<new_name>.mt` and rewrite all `[[old]]` backlinks across all `.mt` notes.
    pub fn renameNoteAndUpdateLinks(
        self: *NoteStore,
        old_abs_path: []const u8,
        new_name_raw: []const u8,
    ) !struct { new_abs: []u8, updated_files: usize } {
        const new_stem = stripNoteExt(std.mem.trim(u8, new_name_raw, " \t\r\n"));
        if (new_stem.len == 0) return error.InvalidNoteName;

        const dir_path = std.fs.path.dirname(old_abs_path) orelse self.root;
        const old_stem = stripNoteExt(std.fs.path.basename(old_abs_path));
        const new_fname = try std.fmt.allocPrint(self.allocator, "{s}" ++ NOTE_EXT, .{new_stem});
        defer self.allocator.free(new_fname);
        const new_abs = try std.fs.path.join(self.allocator, &.{ dir_path, new_fname });
        errdefer self.allocator.free(new_abs);

        try std.Io.Dir.cwd().rename(old_abs_path, std.Io.Dir.cwd(), new_abs, self.io);
        try self.refresh();

        var updated: usize = 0;
        for (self.notes.items) |*note| {
            const content = std.Io.Dir.cwd().readFileAlloc(self.io, note.abs_path, self.allocator, .limited(2 * 1024 * 1024)) catch continue;
            defer self.allocator.free(content);

            const rewritten = try rewriteWikilinkTarget(self.allocator, content, old_stem, new_stem);
            defer if (rewritten) |r| self.allocator.free(r);
            if (rewritten) |new_content| {
                var f = std.Io.Dir.createFileAbsolute(self.io, note.abs_path, .{ .truncate = true }) catch continue;
                defer f.close(self.io);
                f.writeStreamingAll(self.io, new_content) catch continue;
                updated += 1;
            }
        }
        return .{ .new_abs = new_abs, .updated_files = updated };
    }
};

// =============================================================================
// Frontmatter, Links, Section Jump, Daily Dates & Helpers
// =============================================================================

pub fn stripNoteExt(name: []const u8) []const u8 {
    if (name.len > NOTE_EXT.len and std.ascii.eqlIgnoreCase(name[name.len - NOTE_EXT.len ..], NOTE_EXT)) {
        return name[0 .. name.len - NOTE_EXT.len];
    }
    return name;
}

pub fn formatNewNote(allocator: Allocator, id: []const u8, title: []const u8, body: ?[]const u8) ![]u8 {
    if (body) |b| {
        return std.fmt.allocPrint(
            allocator,
            "---\nid: {s}\ntitle: {s}\naliases: []\ntags: []\n---\n\n{s}\n",
            .{ id, title, b },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "---\nid: {s}\ntitle: {s}\naliases: []\ntags: []\n---\n\n",
        .{ id, title },
    );
}

pub fn slugify(allocator: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_dash = true;
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '/') {
            try out.append(allocator, std.ascii.toLower(c));
            prev_dash = false;
        } else if ((c == ' ' or c == '-' or c == '.') and !prev_dash) {
            try out.append(allocator, '-');
            prev_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        out.items.len -= 1;
    }
    if (out.items.len == 0) {
        try out.appendSlice(allocator, "untitled");
    }
    return out.toOwnedSlice(allocator);
}

/// Format today's (or `day_offset`: -1 yesterday, +1 tomorrow) date as `YYYY-MM-DD`.
pub fn formatDateOffset(io: std.Io, day_offset: i64, out_buf: *[16]u8) []const u8 {
    const ts = std.Io.Clock.real.now(io);
    const secs: i64 = @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_s));
    const adjusted: i64 = secs + day_offset * 86400;
    const epoch_secs: u64 = if (adjusted > 0) @intCast(adjusted) else 0;
    const epoch_day = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const yd = epoch_day.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(out_buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
    }) catch "2026-01-01";
}

pub fn parseFrontmatter(allocator: Allocator, content: []const u8) !FrontmatterInfo {
    var info = FrontmatterInfo{};
    errdefer info.deinit(allocator);

    var lines = std.mem.splitScalar(u8, content, '\n');
    const first_raw = lines.next() orelse return info;
    const first = std.mem.trimEnd(u8, first_raw, "\r");
    if (!std.mem.eql(u8, first, "---")) return info;

    const ListKind = enum { none, aliases, tags };
    var active_list: ListKind = .none;
    var line_idx: usize = 0;

    while (lines.next()) |raw| {
        line_idx += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) {
            info.has_frontmatter = true;
            info.end_line = line_idx;
            return info;
        }
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        if (std.mem.startsWith(u8, trimmed, "- ")) {
            const val = std.mem.trim(u8, trimmed[2..], " \t\"'");
            if (val.len > 0) {
                if (active_list == .aliases) {
                    try info.aliases.append(allocator, try allocator.dupe(u8, val));
                } else if (active_list == .tags) {
                    const clean_t = std.mem.trimStart(u8, val, "#");
                    if (clean_t.len > 0) try info.tags.append(allocator, try allocator.dupe(u8, clean_t));
                }
            }
            continue;
        }

        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const key = std.mem.trim(u8, line[0..colon], " \t");
            const val_raw = std.mem.trim(u8, line[colon + 1 ..], " \t");
            active_list = .none;

            if (std.mem.eql(u8, key, "id")) {
                const v = std.mem.trim(u8, val_raw, "\"'");
                if (v.len > 0) {
                    if (info.id) |old| allocator.free(old);
                    info.id = try allocator.dupe(u8, v);
                }
            } else if (std.mem.eql(u8, key, "title")) {
                const v = std.mem.trim(u8, val_raw, "\"'");
                if (v.len > 0) {
                    if (info.title) |old| allocator.free(old);
                    info.title = try allocator.dupe(u8, v);
                }
            } else if (std.mem.eql(u8, key, "aliases") or std.mem.eql(u8, key, "alias")) {
                if (val_raw.len == 0) {
                    active_list = .aliases;
                } else {
                    try parseInlineYamlList(allocator, val_raw, false, &info.aliases);
                }
            } else if (std.mem.eql(u8, key, "tags") or std.mem.eql(u8, key, "tag")) {
                if (val_raw.len == 0) {
                    active_list = .tags;
                } else {
                    try parseInlineYamlList(allocator, val_raw, true, &info.tags);
                }
            }
        }
    }

    info.deinit(allocator);
    return FrontmatterInfo{};
}

fn parseInlineYamlList(allocator: Allocator, raw: []const u8, strip_hash: bool, out: *std.ArrayList([]u8)) !void {
    const inner = if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']')
        raw[1 .. raw.len - 1]
    else
        raw;
    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |item| {
        var v = std.mem.trim(u8, item, " \t\"'");
        if (strip_hash) v = std.mem.trimStart(u8, v, "#");
        if (v.len > 0) try out.append(allocator, try allocator.dupe(u8, v));
    }
}

pub fn isTagChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '/';
}

fn collectInlineTags(allocator: Allocator, content: []const u8, out: *std.ArrayList([]u8)) !void {
    var in_fm = false;
    var idx: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (idx == 0 and std.mem.eql(u8, line, "---")) {
            in_fm = true;
            idx += 1;
            continue;
        }
        idx += 1;
        if (in_fm) {
            if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) in_fm = false;
            continue;
        }
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            if (line[i] == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t' or line[i - 1] == ',')) {
                var j = i + 1;
                while (j < line.len and isTagChar(line[j])) : (j += 1) {}
                if (j > i + 1 and !std.ascii.isDigit(line[i + 1])) {
                    const tag = line[i + 1 .. j];
                    var dup = false;
                    for (out.items) |ex| {
                        if (std.ascii.eqlIgnoreCase(ex, tag)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try out.append(allocator, try allocator.dupe(u8, tag));
                    i = j;
                }
            }
        }
    }
}

/// Parse all `.mt` wikilinks (`[[...]]`) and image embeds (`![[...]]`) in `line`.
pub fn parseLinksInLine(allocator: Allocator, line: []const u8, out: *std.ArrayList(ParsedLink)) !void {
    var i: usize = 0;
    while (i < line.len) {
        const is_embed = (line[i] == '!' and i + 2 < line.len and line[i + 1] == '[' and line[i + 2] == '[');
        const is_wiki = (!is_embed and i + 1 < line.len and line[i] == '[' and line[i + 1] == '[');
        if (is_embed or is_wiki) {
            const inner_start = if (is_embed) i + 3 else i + 2;
            if (std.mem.indexOfPos(u8, line, inner_start, "]]")) |close| {
                const inner = line[inner_start..close];
                const split = splitWikiInner(inner);
                if (split.target.len > 0 or split.section != null) {
                    const kind: LinkKind = if (is_embed)
                        (if (kitty_gfx.detectFormatFromPath(split.target) != null) .image_embed else .wikilink)
                    else
                        .wikilink;
                    try out.append(allocator, .{
                        .kind = kind,
                        .target = split.target,
                        .section = split.section,
                        .alias = split.alias,
                        .start_col = i,
                        .end_col = close + 2,
                    });
                }
                i = close + 2;
                continue;
            }
        }
        i += 1;
    }
}

fn splitWikiInner(inner: []const u8) struct { target: []const u8, section: ?[]const u8, alias: ?[]const u8 } {
    var main_part = inner;
    var alias: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, inner, '|')) |bar| {
        main_part = inner[0..bar];
        const a = std.mem.trim(u8, inner[bar + 1 ..], " \t");
        if (a.len > 0) alias = a;
    }
    const th = splitTargetSection(std.mem.trim(u8, main_part, " \t"));
    return .{ .target = th.target, .section = th.section, .alias = alias };
}

fn splitTargetSection(raw: []const u8) struct { target: []const u8, section: ?[]const u8 } {
    if (std.mem.indexOfScalar(u8, raw, '#')) |hash| {
        const t = std.mem.trim(u8, raw[0..hash], " \t");
        const s = std.mem.trim(u8, raw[hash + 1 ..], " \t");
        return .{ .target = t, .section = if (s.len > 0) s else null };
    }
    return .{ .target = raw, .section = null };
}

/// Extract the `[[wikilink]]`, `![[image]]`, or `#tag` under `byte_col` in `line`.
pub fn extractLinkAtCol(allocator: Allocator, line: []const u8, byte_col: usize) !?ParsedLink {
    var links: std.ArrayList(ParsedLink) = .empty;
    defer links.deinit(allocator);
    try parseLinksInLine(allocator, line, &links);
    for (links.items) |lnk| {
        if (byte_col >= lnk.start_col and byte_col < lnk.end_col) return lnk;
    }
    // Check for `#tag` under cursor
    if (line.len > 0) {
        const col = @min(byte_col, line.len - 1);
        var s = col;
        while (s > 0 and isTagChar(line[s])) : (s -= 1) {}
        if (line[s] == '#' and (s == 0 or line[s - 1] == ' ' or line[s - 1] == '\t' or line[s - 1] == ',')) {
            var e = s + 1;
            while (e < line.len and isTagChar(line[e])) : (e += 1) {}
            if (e > s + 1 and !std.ascii.isDigit(line[s + 1]) and col < e) {
                return .{
                    .kind = .tag,
                    .target = line[s + 1 .. e],
                    .start_col = s,
                    .end_col = e,
                };
            }
        }
    }
    if (links.items.len == 1) return links.items[0];
    return null;
}

/// Collect all outgoing `[[wikilinks]]` & `![[image]]` embeds in a `Buffer`.
pub fn collectOutgoingLinks(allocator: Allocator, buf: *const Buffer, out: *std.ArrayList(OutgoingLinkHit)) !void {
    for (out.items) |*h| h.deinit(allocator);
    out.clearRetainingCapacity();

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    var links: std.ArrayList(ParsedLink) = .empty;
    defer links.deinit(allocator);

    for (0..buf.lineCount()) |row| {
        const line = try buf.lineSlice(row, &scratch);
        links.clearRetainingCapacity();
        try parseLinksInLine(allocator, line, &links);
        for (links.items) |lnk| {
            try out.append(allocator, .{
                .kind = lnk.kind,
                .target = try allocator.dupe(u8, lnk.target),
                .section = if (lnk.section) |s| try allocator.dupe(u8, s) else null,
                .alias = if (lnk.alias) |a| try allocator.dupe(u8, a) else null,
                .line_1 = @intCast(row + 1),
                .col_1 = @intCast(lnk.start_col + 1),
            });
        }
    }
}

/// Find the 1-based line number matching a `#section` anchor inside a plain-text `.mt` buffer.
pub fn findSectionLine(allocator: Allocator, buf: *const Buffer, section_query: []const u8) !?u32 {
    const want = std.mem.trim(u8, section_query, " \t#");
    if (want.len == 0) return null;

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    var in_fm = false;

    for (0..buf.lineCount()) |row| {
        const line = try buf.lineSlice(row, &scratch);
        if (row == 0 and std.mem.eql(u8, line, "---")) {
            in_fm = true;
            continue;
        }
        if (in_fm) {
            if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) in_fm = false;
            continue;
        }
        const stripped = std.mem.trim(u8, std.mem.trimStart(u8, line, "# \t"), " \t\r:");
        if (std.ascii.eqlIgnoreCase(stripped, want)) {
            return @intCast(row + 1);
        }
    }
    return null;
}

/// Rewrite all `[[old_stem]]`, `[[old_stem|alias]]`, `[[old_stem#section]]` occurrences in `content`.
/// Returns newly allocated string if any replacements occurred, or `null` if unchanged.
pub fn rewriteWikilinkTarget(allocator: Allocator, content: []const u8, old_stem: []const u8, new_stem: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var changed = false;

    var i: usize = 0;
    while (i < content.len) {
        if (i + 1 < content.len and content[i] == '[' and content[i + 1] == '[' and (i == 0 or content[i - 1] != '!')) {
            if (std.mem.indexOfPos(u8, content, i + 2, "]]")) |close| {
                const inner = content[i + 2 .. close];
                const split = splitWikiInner(inner);
                if (std.ascii.eqlIgnoreCase(stripNoteExt(split.target), old_stem)) {
                    try out.appendSlice(allocator, "[[");
                    try out.appendSlice(allocator, new_stem);
                    if (split.section) |s| {
                        try out.append(allocator, '#');
                        try out.appendSlice(allocator, s);
                    }
                    if (split.alias) |a| {
                        try out.append(allocator, '|');
                        try out.appendSlice(allocator, a);
                    }
                    try out.appendSlice(allocator, "]]");
                    changed = true;
                    i = close + 2;
                    continue;
                }
            }
        }
        try out.append(allocator, content[i]);
        i += 1;
    }

    if (!changed) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

fn findNotesRoot(allocator: Allocator, io: std.Io, start_dir: []const u8) ![]u8 {
    var cur: []const u8 = start_dir;
    while (true) {
        for ([_][]const u8{ ".mtroot", ".git" }) |marker| {
            const p = try std.fs.path.join(allocator, &.{ cur, marker });
            defer allocator.free(p);
            if (std.Io.Dir.cwd().access(io, p, .{})) |_| {
                return allocator.dupe(u8, cur);
            } else |_| {}
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return allocator.dupe(u8, start_dir);
}

// =============================================================================
// Unit Tests
// =============================================================================

test "MT frontmatter, wikilinks, image embeds, and section lookup" {
    const alloc = std.testing.allocator;
    const sample =
        \\---
        \\id: design-doc
        \\title: Architecture Notes
        \\aliases:
        \\  - Arch
        \\  - System Design
        \\tags: [zig, editor]
        \\---
        \\
        \\Overview
        \\See [[project-plan#Milestones|the plan]] and ![[diagram.png|400]].
        \\Follow up #todo
        \\
    ;

    var fm = try parseFrontmatter(alloc, sample);
    defer fm.deinit(alloc);
    try std.testing.expect(fm.has_frontmatter);
    try std.testing.expectEqualStrings("design-doc", fm.id.?);
    try std.testing.expectEqualStrings("Architecture Notes", fm.title.?);
    try std.testing.expectEqual(@as(usize, 2), fm.aliases.items.len);
    try std.testing.expectEqualStrings("Arch", fm.aliases.items[0]);
    try std.testing.expectEqual(@as(usize, 2), fm.tags.items.len);
    try std.testing.expectEqualStrings("zig", fm.tags.items[0]);

    var buf = try Buffer.initFromSlice(alloc, sample);
    defer buf.deinit();

    var links: std.ArrayList(OutgoingLinkHit) = .empty;
    defer {
        for (links.items) |*l| l.deinit(alloc);
        links.deinit(alloc);
    }
    try collectOutgoingLinks(alloc, &buf, &links);
    try std.testing.expectEqual(@as(usize, 2), links.items.len);
    try std.testing.expectEqual(LinkKind.wikilink, links.items[0].kind);
    try std.testing.expectEqualStrings("project-plan", links.items[0].target);
    try std.testing.expectEqualStrings("Milestones", links.items[0].section.?);
    try std.testing.expectEqualStrings("the plan", links.items[0].alias.?);
    try std.testing.expectEqual(LinkKind.image_embed, links.items[1].kind);
    try std.testing.expectEqualStrings("diagram.png", links.items[1].target);

    try std.testing.expectEqual(@as(?u32, 10), try findSectionLine(alloc, &buf, "Overview"));
}

test "MT NoteStore indexing, backlinks, image resolution, and rename backlink rewrite" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const tmp_dir = "/tmp/cim_mt_store_unit_test";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir ++ "/assets");
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    {
        var f = try std.Io.Dir.createFileAbsolute(io, tmp_dir ++ "/alpha.mt", .{});
        try f.writeStreamingAll(io, "---\nid: alpha\ntitle: Alpha\naliases: [First Note]\ntags: [core]\n---\nBody #inline\n");
        f.close(io);
    }
    {
        var f = try std.Io.Dir.createFileAbsolute(io, tmp_dir ++ "/beta.mt", .{});
        try f.writeStreamingAll(io, "Links to [[First Note]] and [[alpha#Body|ref]].\n![[logo.png]]\n");
        f.close(io);
    }
    {
        var f = try std.Io.Dir.createFileAbsolute(io, tmp_dir ++ "/assets/logo.png", .{});
        try f.writeStreamingAll(io, "\x89PNG\r\n\x1a\n");
        f.close(io);
    }

    var store = try NoteStore.init(alloc, io, tmp_dir);
    defer store.deinit();
    try store.refresh();
    try std.testing.expectEqual(@as(usize, 2), store.notes.items.len);

    const resolved = store.resolveNote("First Note").?;
    try std.testing.expectEqualStrings("alpha", resolved.stem);

    const img_abs = (try store.resolveAsset("logo.png", tmp_dir)).?;
    defer alloc.free(img_abs);
    try std.testing.expect(std.mem.endsWith(u8, img_abs, "/assets/logo.png"));

    var backlinks: std.ArrayList(BacklinkHit) = .empty;
    defer {
        for (backlinks.items) |*b| b.deinit(alloc);
        backlinks.deinit(alloc);
    }
    try store.findBacklinks(tmp_dir ++ "/alpha.mt", &backlinks);
    try std.testing.expectEqual(@as(usize, 2), backlinks.items.len);

    const rres = try store.renameNoteAndUpdateLinks(tmp_dir ++ "/alpha.mt", "omega");
    defer alloc.free(rres.new_abs);
    try std.testing.expectEqual(@as(usize, 1), rres.updated_files);

    const beta_after = try std.Io.Dir.cwd().readFileAlloc(io, tmp_dir ++ "/beta.mt", alloc, .limited(64 * 1024));
    defer alloc.free(beta_after);
    try std.testing.expect(std.mem.indexOf(u8, beta_after, "[[omega#Body|ref]]") != null);
}
