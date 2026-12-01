const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("terminal.zig");
const fff = @import("fff.zig");
const theme = @import("theme.zig");

pub const MinibufferKind = enum {
    inactive,
    find_file, // C-x C-f / Space f (backed by fff)
    live_grep, // C-x g   / Space g (backed by fff_live_grep)
    command_palette, // M-x
    switch_buffer, // C-x b   / Space b
    grapple, // Space M / Space e / M-e
    quickfix, // Space q / :copen / C-q from fff/grep
    git_status, // Space Gs / :Gstatus
    git_branches, // Space Gb / :Gbranch
    git_log, // Space Gl / :Glog
    git_commit, // Space Gc / :Gcommit
    git_conflict, // Space Gx / Space cc / :Gconflict
    mt_notes, // Space nn / :MtNotes
    mt_backlinks, // Space nb / :MtBacklinks
    mt_links, // Space nl / :MtLinks
    mt_tags, // Space nt / :MtTags
    mt_new, // Space nN / :MtNew
    theme_picker, // M-x theme
    ex_command, // :
    search_forward, // /
    search_backward, // ?
};

pub const Candidate = struct {
    label: []u8,
    detail: []u8,
    badge: [2]u8 = .{ ' ', ' ' },
    line: ?u32 = null,
    col: ?u32 = null,
    payload_idx: usize = 0,
};

pub const CommandDef = struct {
    name: []const u8,
    desc: []const u8,
};

pub const palette_commands = [_]CommandDef{
    .{ .name = "find-file", .desc = "Open file via fff fuzzy picker (C-x C-f)" },
    .{ .name = "oil", .desc = "Open editable directory browser like oil.nvim (-)" },
    .{ .name = "live-grep", .desc = "Search workspace contents via fff (C-x g)" },
    .{ .name = "switch-buffer", .desc = "Switch to an open buffer (C-x b)" },
    .{ .name = "grapple-toggle", .desc = "Toggle grapple tag on current file (Space m / M-m)" },
    .{ .name = "grapple-list", .desc = "View & manage grappled files in minibuffer (Space M / M-e)" },
    .{ .name = "grapple-next", .desc = "Hop to next grappled file (]t / M-n)" },
    .{ .name = "grapple-prev", .desc = "Hop to previous grappled file ([t / M-p)" },
    .{ .name = "grapple-clear", .desc = "Clear all grappled files in this project" },
    .{ .name = "git-status", .desc = "Git status & stage/unstage in minibuffer (Space Gs / :Git)" },
    .{ .name = "git-commit", .desc = "Commit staged git changes (Space Gc / :Gcommit)" },
    .{ .name = "git-branch", .desc = "Switch git branch in minibuffer (Space Gb / :Gbranch)" },
    .{ .name = "git-log", .desc = "Browse git commit log in minibuffer (Space Gl / :Glog)" },
    .{ .name = "git-blame", .desc = "Show git blame for current line (Space GB / :Gblame)" },
    .{ .name = "git-stage-file", .desc = "Stage current file with git add (Space Ga / :Gadd)" },
    .{ .name = "git-unstage-file", .desc = "Unstage current file (Space Gu / :Gunstage)" },
    .{ .name = "git-reset-hunk", .desc = "Revert git hunk under cursor (Space Gr / :Greset)" },
    .{ .name = "git-conflict", .desc = "Interactive merge conflict resolver (Space cc / :Gconflict)" },
    .{ .name = "preview-image", .desc = "Preview image under cursor via Kitty Graphics Protocol (:img / K)" },
    .{ .name = "mt-notes", .desc = "Fuzzy switch .mt notes (Space nn / :MtNotes)" },
    .{ .name = "mt-backlinks", .desc = "Show backlinks to current .mt note (Space nb / :MtBacklinks)" },
    .{ .name = "mt-links", .desc = "Show outgoing links in current .mt note (Space nl / :MtLinks)" },
    .{ .name = "mt-tags", .desc = "Browse all #tags & frontmatter tags in .mt notes (Space nt / :MtTags)" },
    .{ .name = "mt-today", .desc = "Open or create today's daily .mt note (Space nd / :MtToday)" },
    .{ .name = "mt-yesterday", .desc = "Open or create yesterday's daily .mt note (:MtYesterday)" },
    .{ .name = "mt-tomorrow", .desc = "Open or create tomorrow's daily .mt note (:MtTomorrow)" },
    .{ .name = "mt-new", .desc = "Create a new .mt note with YAML frontmatter (Space nN / :MtNew)" },
    .{ .name = "mt-follow-link", .desc = "Follow [[link]] / ![[image]] / #tag under cursor (Enter / gf)" },
    .{ .name = "mt-frontmatter", .desc = "Insert YAML frontmatter into current .mt note (:MtFrontmatter)" },
    .{ .name = "theme", .desc = "Switch color theme with live preview" },
    .{ .name = "quickfix-open", .desc = "Open quickfix list in minibuffer (Space q / :copen)" },
    .{ .name = "quickfix-clear", .desc = "Clear quickfix list (:cclose)" },
    .{ .name = "quickfix-next", .desc = "Jump to next quickfix entry (]q)" },
    .{ .name = "quickfix-prev", .desc = "Jump to previous quickfix entry ([q)" },
    .{ .name = "quickfix-lsp-diagnostics", .desc = "Populate quickfix list from LSP diagnostics (:qflsp)" },
    .{ .name = "lsp-definition", .desc = "Go to symbol definition via LSP (gd)" },
    .{ .name = "lsp-references", .desc = "Find references via LSP into quickfix (gr)" },
    .{ .name = "lsp-hover", .desc = "Show LSP hover documentation (K)" },
    .{ .name = "lsp-restart", .desc = "Restart language server for current buffer" },
    .{ .name = "format-buffer", .desc = "Format current buffer via LSP / gofmt / zig fmt (:fmt)" },
    .{ .name = "organize-imports", .desc = "Auto-organize imports via gopls / goimports (:imports)" },
    .{ .name = "toggle-format-on-save", .desc = "Toggle automatic formatting & import organizing on save" },
    .{ .name = "toggle-relative-numbers", .desc = "Toggle hybrid relative line numbers (:set rnu / :set nornu)" },
    .{ .name = "go-test", .desc = "Run `go test ./...` and load failures into Quickfix (:gotest)" },
    .{ .name = "go-vet", .desc = "Run `go vet ./...` and load warnings into Quickfix (:govet)" },
    .{ .name = "go-build", .desc = "Run `go build ./...` and load errors into Quickfix (:gobuild)" },
    .{ .name = "make", .desc = "Run project build (`go build` / `zig build`) into Quickfix" },
    .{ .name = "save-buffer", .desc = "Format, organize imports, and write buffer (:w)" },
    .{ .name = "quit", .desc = "Quit cim (:q)" },
};

pub const MinibufferAction = union(enum) {
    none,
    input_changed,
    selection_changed,
    cancelled,
    submit_file: struct { path: []const u8, line: ?u32, col: ?u32 },
    submit_grep: struct { path: []const u8, line: u32, col: u32 },
    send_to_quickfix,
    submit_command: []const u8,
    submit_buffer: usize,
    submit_grapple: usize,
    grapple_remove: usize,
    grapple_move_up: usize,
    grapple_move_down: usize,
    submit_quickfix: usize,
    quickfix_remove: usize,
    submit_git_status: usize,
    git_stage_toggle: usize,
    git_discard: usize,
    git_open_commit,
    submit_git_branch: usize,
    submit_git_log: usize,
    submit_git_commit: []const u8,
    submit_git_conflict: usize,
    submit_mt_note: usize,
    submit_mt_backlink: usize,
    submit_mt_link: usize,
    submit_mt_tag: usize,
    submit_mt_new: []const u8,
    submit_theme: []const u8,
    submit_ex: []const u8,
    submit_search: struct { query: []const u8, backward: bool },
};

/// Emacs-style Minibuffer with Vertico-like vertical candidate completion,
/// full Emacs line-editing bindings, and `fff`-backed file/grep search.
pub const Minibuffer = struct {
    allocator: Allocator,
    kind: MinibufferKind = .inactive,
    input: std.ArrayList(u8) = .empty,
    cursor: usize = 0,

    candidates: std.ArrayList(Candidate) = .empty,
    selected: usize = 0,
    scroll: usize = 0,
    total_matched: u32 = 0,
    total_indexed: u32 = 0,
    jump_line: ?u32 = null,
    jump_col: ?u32 = null,

    ex_history: std.ArrayList([]u8) = .empty,
    history_idx: ?usize = null,

    // Theme preview rollback
    saved_theme: ?*const theme.Theme = null,

    pub fn init(allocator: Allocator) Minibuffer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Minibuffer) void {
        self.clearCandidates();
        self.candidates.deinit(self.allocator);
        self.input.deinit(self.allocator);
        for (self.ex_history.items) |h| self.allocator.free(h);
        self.ex_history.deinit(self.allocator);
    }

    pub fn isActive(self: *const Minibuffer) bool {
        return self.kind != .inactive;
    }

    pub fn clearCandidates(self: *Minibuffer) void {
        for (self.candidates.items) |c| {
            self.allocator.free(c.label);
            self.allocator.free(c.detail);
        }
        self.candidates.clearRetainingCapacity();
        self.selected = 0;
        self.scroll = 0;
        self.total_matched = 0;
        self.total_indexed = 0;
        self.jump_line = null;
        self.jump_col = null;
    }

    pub fn open(self: *Minibuffer, kind: MinibufferKind) void {
        self.kind = kind;
        self.input.clearRetainingCapacity();
        self.cursor = 0;
        self.history_idx = null;
        self.clearCandidates();
    }

    pub fn close(self: *Minibuffer) void {
        self.kind = .inactive;
        self.input.clearRetainingCapacity();
        self.cursor = 0;
        self.clearCandidates();
    }

    pub fn promptPrefix(self: *const Minibuffer, using_fff: bool) []const u8 {
        return switch (self.kind) {
            .inactive => "",
            .find_file => if (using_fff) "Find file [fff]: " else "Find file [zig]: ",
            .live_grep => if (using_fff) "Grep [fff]: " else "Grep [zig]: ",
            .command_palette => "M-x ",
            .switch_buffer => "Switch buffer: ",
            .grapple => "Grapple: ",
            .quickfix => "Quickfix: ",
            .git_status => "Git status: ",
            .git_branches => "Git branch: ",
            .git_log => "Git log: ",
            .git_commit => "Git commit: ",
            .git_conflict => "Conflict: ",
            .mt_notes => "Notes (.mt): ",
            .mt_backlinks => "Backlinks: ",
            .mt_links => "Links: ",
            .mt_tags => "Tags: ",
            .mt_new => "New .mt note: ",
            .theme_picker => "Theme: ",
            .ex_command => ":",
            .search_forward => "/",
            .search_backward => "?",
        };
    }

    pub fn visibleHeight(self: *const Minibuffer, max_rows: u16) u16 {
        if (self.kind == .inactive) return 0;
        const has_list = switch (self.kind) {
            .find_file,
            .live_grep,
            .command_palette,
            .switch_buffer,
            .grapple,
            .quickfix,
            .git_status,
            .git_branches,
            .git_log,
            .git_conflict,
            .mt_notes,
            .mt_backlinks,
            .mt_links,
            .mt_tags,
            .theme_picker,
            => true,
            else => false,
        };
        if (!has_list) return 1;
        const list_cap: u16 = @min(@as(u16, 12), if (max_rows > 6) max_rows / 2 else 4);
        const list_rows: u16 = @min(@as(u16, @intCast(self.candidates.items.len)), list_cap);
        return 1 + list_rows;
    }

    pub fn refreshPalette(self: *Minibuffer) !void {
        self.clearCandidates();
        const q = self.input.items;
        const Scored = struct { idx: usize, score: i32 };
        var scored: std.ArrayList(Scored) = .empty;
        defer scored.deinit(self.allocator);

        for (palette_commands, 0..) |cmd, i| {
            if (fff.fuzzyScore(q, cmd.name)) |sc| {
                try scored.append(self.allocator, .{ .idx = i, .score = sc });
            }
        }
        std.mem.sort(Scored, scored.items, {}, struct {
            fn lt(_: void, a: Scored, b: Scored) bool {
                return a.score > b.score;
            }
        }.lt);

        for (scored.items) |s| {
            const cmd = palette_commands[s.idx];
            try self.candidates.append(self.allocator, .{
                .label = try self.allocator.dupe(u8, cmd.name),
                .detail = try self.allocator.dupe(u8, cmd.desc),
                .payload_idx = s.idx,
            });
        }
        self.total_matched = @intCast(self.candidates.items.len);
        self.total_indexed = palette_commands.len;
    }

    pub fn refreshThemes(self: *Minibuffer) !void {
        self.clearCandidates();
        const q = self.input.items;
        for (theme.all_themes, 0..) |t, i| {
            if (fff.fuzzyScore(q, t.name) != null) {
                try self.candidates.append(self.allocator, .{
                    .label = try self.allocator.dupe(u8, t.name),
                    .detail = try self.allocator.dupe(u8, "24-bit truecolor theme"),
                    .payload_idx = i,
                });
            }
        }
        self.total_matched = @intCast(self.candidates.items.len);
        self.total_indexed = theme.all_themes.len;
    }

    pub fn setFromFffSearch(self: *Minibuffer, resp: *const fff.SearchResponse) !void {
        self.clearCandidates();
        self.total_matched = resp.total_matched;
        self.total_indexed = resp.total_files;
        self.jump_line = resp.jump_line;
        self.jump_col = resp.jump_col;
        for (resp.items.items) |it| {
            var detail_buf: [48]u8 = undefined;
            const detail = if (it.frecency > 0)
                std.fmt.bufPrint(&detail_buf, "score:{d} frec:{d}", .{ it.score, it.frecency }) catch ""
            else
                std.fmt.bufPrint(&detail_buf, "score:{d}", .{it.score}) catch "";
            try self.candidates.append(self.allocator, .{
                .label = try self.allocator.dupe(u8, it.relative_path),
                .detail = try self.allocator.dupe(u8, detail),
                .badge = it.git_status,
                .line = resp.jump_line,
                .col = resp.jump_col,
            });
        }
    }

    pub fn setFromFffGrep(self: *Minibuffer, resp: *const fff.GrepResponse) !void {
        self.clearCandidates();
        self.total_matched = resp.total_matched;
        for (resp.items.items) |hit| {
            var loc_buf: [512]u8 = undefined;
            const loc = std.fmt.bufPrint(&loc_buf, "{s}:{d}:{d}", .{ hit.relative_path, hit.line_number, hit.col }) catch hit.relative_path;
            try self.candidates.append(self.allocator, .{
                .label = try self.allocator.dupe(u8, loc),
                .detail = try self.allocator.dupe(u8, std.mem.trimStart(u8, hit.line_content, " \t")),
                .line = hit.line_number,
                .col = hit.col,
            });
        }
    }

    /// Handle an Emacs-style key event while the minibuffer is active.
    pub fn handleKey(self: *Minibuffer, key: terminal.KeyEvent) !MinibufferAction {
        // Abort: Esc or Ctrl-g
        if (key.code == .escape or key.isCtrl('g')) {
            return .cancelled;
        }

        // Send results to quickfix: Ctrl-q (in live_grep, find_file, git_status, .mt backlinks/tags)
        if (key.isCtrl('q') and (self.kind == .live_grep or self.kind == .find_file or self.kind == .git_status or self.kind == .mt_backlinks or self.kind == .mt_tags)) {
            return .send_to_quickfix;
        }

        // Git status minibuffer actions: M-s / C-s toggle stage, M-r discard, M-c commit
        if (self.kind == .git_status) {
            if (key.isAlt('c')) return .git_open_commit;
            if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                const target_idx = self.candidates.items[self.selected].payload_idx;
                if (key.isAlt('s') or key.isCtrl('s')) {
                    return .{ .git_stage_toggle = target_idx };
                }
                if (key.isAlt('r')) {
                    return .{ .git_discard = target_idx };
                }
            }
        }

        // Grapple minibuffer actions: M-d (or C-d on empty input) untag; M-j / M-k reorder
        if (self.kind == .grapple and self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
            const target_idx = self.candidates.items[self.selected].payload_idx;
            if (key.isAlt('d') or (key.isCtrl('d') and self.input.items.len == 0)) {
                return .{ .grapple_remove = target_idx };
            }
            if (key.isAlt('j')) {
                return .{ .grapple_move_down = target_idx };
            }
            if (key.isAlt('k')) {
                return .{ .grapple_move_up = target_idx };
            }
        }

        // Quickfix minibuffer action: M-d (or C-d on empty input) removes entry
        if (self.kind == .quickfix and self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
            if (key.isAlt('d') or (key.isCtrl('d') and self.input.items.len == 0)) {
                return .{ .quickfix_remove = self.candidates.items[self.selected].payload_idx };
            }
        }

        // Confirm: Enter
        if (key.code == .enter) {
            return self.submit();
        }

        // Candidate navigation: Ctrl-n / Down, Ctrl-p / Up, Tab
        if (key.isCtrl('n') or key.code == .down) {
            if (self.kind == .ex_command) {
                return self.historyNext();
            }
            if (self.candidates.items.len > 0) {
                self.selected = (self.selected + 1) % self.candidates.items.len;
                return .selection_changed;
            }
            return .none;
        }
        if (key.isCtrl('p') or key.code == .up) {
            if (self.kind == .ex_command) {
                return self.historyPrev();
            }
            if (self.candidates.items.len > 0) {
                self.selected = if (self.selected == 0) self.candidates.items.len - 1 else self.selected - 1;
                return .selection_changed;
            }
            return .none;
        }
        if (key.code == .tab) {
            if (self.candidates.items.len > 0) {
                if (key.mods.shift) {
                    self.selected = if (self.selected == 0) self.candidates.items.len - 1 else self.selected - 1;
                } else {
                    self.selected = (self.selected + 1) % self.candidates.items.len;
                }
                return .selection_changed;
            }
            return .none;
        }

        // Emacs cursor movement inside minibuffer prompt
        if (key.isCtrl('a') or key.code == .home) {
            self.cursor = 0;
            return .none;
        }
        if (key.isCtrl('e') or key.code == .end) {
            self.cursor = self.input.items.len;
            return .none;
        }
        if (key.isCtrl('f') or key.code == .right) {
            if (self.cursor < self.input.items.len) self.cursor += 1;
            return .none;
        }
        if (key.isCtrl('b') or key.code == .left) {
            if (self.cursor > 0) self.cursor -= 1;
            return .none;
        }
        if (key.isAlt('f')) {
            while (self.cursor < self.input.items.len and !std.ascii.isAlphanumeric(self.input.items[self.cursor])) self.cursor += 1;
            while (self.cursor < self.input.items.len and std.ascii.isAlphanumeric(self.input.items[self.cursor])) self.cursor += 1;
            return .none;
        }
        if (key.isAlt('b')) {
            while (self.cursor > 0 and !std.ascii.isAlphanumeric(self.input.items[self.cursor - 1])) self.cursor -= 1;
            while (self.cursor > 0 and std.ascii.isAlphanumeric(self.input.items[self.cursor - 1])) self.cursor -= 1;
            return .none;
        }

        // Emacs editing operations
        if (key.isCtrl('k')) {
            // Kill to end of line
            self.input.items.len = self.cursor;
            return .input_changed;
        }
        if (key.isCtrl('u')) {
            // Kill to beginning of line
            const rem = self.input.items.len - self.cursor;
            if (rem > 0) {
                std.mem.copyForwards(u8, self.input.items[0..rem], self.input.items[self.cursor..]);
            }
            self.input.items.len = rem;
            self.cursor = 0;
            return .input_changed;
        }
        if (key.isCtrl('w') or (key.code == .backspace and key.mods.alt)) {
            // Backward kill word
            const orig = self.cursor;
            while (self.cursor > 0 and self.input.items[self.cursor - 1] == ' ') self.cursor -= 1;
            while (self.cursor > 0 and self.input.items[self.cursor - 1] != ' ' and self.input.items[self.cursor - 1] != '/') self.cursor -= 1;
            if (self.cursor == orig and self.cursor > 0) self.cursor -= 1;
            const del = orig - self.cursor;
            if (del > 0) {
                const tail = self.input.items.len - orig;
                if (tail > 0) {
                    std.mem.copyForwards(u8, self.input.items[self.cursor .. self.cursor + tail], self.input.items[orig..]);
                }
                self.input.items.len -= del;
                return .input_changed;
            }
            return .none;
        }
        if (key.isCtrl('d') or key.code == .delete) {
            if (self.cursor < self.input.items.len) {
                _ = self.input.orderedRemove(self.cursor);
                return .input_changed;
            }
            return .none;
        }
        if (key.code == .backspace or key.isCtrl('h')) {
            if (self.cursor > 0) {
                self.cursor -= 1;
                _ = self.input.orderedRemove(self.cursor);
                return .input_changed;
            }
            return .none;
        }

        // Printable UTF-8 character insertion
        if (!key.mods.ctrl and !key.mods.alt and !key.mods.super) {
            switch (key.code) {
                .char => |cp| {
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch return .none;
                    try self.input.insertSlice(self.allocator, self.cursor, ubuf[0..ulen]);
                    self.cursor += ulen;
                    return .input_changed;
                },
                else => {},
            }
        }
        return .none;
    }

    fn historyPrev(self: *Minibuffer) !MinibufferAction {
        if (self.ex_history.items.len == 0) return .none;
        const idx = if (self.history_idx) |hi| (if (hi > 0) hi - 1 else 0) else self.ex_history.items.len - 1;
        self.history_idx = idx;
        self.input.clearRetainingCapacity();
        try self.input.appendSlice(self.allocator, self.ex_history.items[idx]);
        self.cursor = self.input.items.len;
        return .input_changed;
    }

    fn historyNext(self: *Minibuffer) !MinibufferAction {
        if (self.history_idx) |hi| {
            if (hi + 1 < self.ex_history.items.len) {
                self.history_idx = hi + 1;
                self.input.clearRetainingCapacity();
                try self.input.appendSlice(self.allocator, self.ex_history.items[hi + 1]);
                self.cursor = self.input.items.len;
            } else {
                self.history_idx = null;
                self.input.clearRetainingCapacity();
                self.cursor = 0;
            }
            return .input_changed;
        }
        return .none;
    }

    fn submit(self: *Minibuffer) !MinibufferAction {
        return switch (self.kind) {
            .inactive => .none,
            .find_file => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    const c = self.candidates.items[self.selected];
                    break :blk .{ .submit_file = .{ .path = c.label, .line = c.line, .col = c.col } };
                }
                if (self.input.items.len > 0) {
                    break :blk .{ .submit_file = .{ .path = self.input.items, .line = null, .col = null } };
                }
                break :blk .cancelled;
            },
            .live_grep => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    const c = self.candidates.items[self.selected];
                    // label is "path:line:col" -> extract path before first ':'
                    const colon = std.mem.indexOfScalar(u8, c.label, ':') orelse c.label.len;
                    break :blk .{ .submit_grep = .{
                        .path = c.label[0..colon],
                        .line = c.line orelse 1,
                        .col = c.col orelse 1,
                    } };
                }
                break :blk .cancelled;
            },
            .command_palette => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_command = self.candidates.items[self.selected].label };
                }
                break :blk .{ .submit_command = self.input.items };
            },
            .switch_buffer => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_buffer = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .grapple => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_grapple = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .quickfix => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_quickfix = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .git_status => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_git_status = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .git_branches => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_git_branch = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .git_log => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_git_log = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .git_commit => .{ .submit_git_commit = self.input.items },
            .git_conflict => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_git_conflict = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .mt_notes => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_mt_note = self.candidates.items[self.selected].payload_idx };
                }
                if (self.input.items.len > 0) {
                    break :blk .{ .submit_mt_new = self.input.items };
                }
                break :blk .cancelled;
            },
            .mt_backlinks => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_mt_backlink = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .mt_links => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_mt_link = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .mt_tags => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_mt_tag = self.candidates.items[self.selected].payload_idx };
                }
                break :blk .cancelled;
            },
            .mt_new => .{ .submit_mt_new = self.input.items },
            .theme_picker => blk: {
                if (self.candidates.items.len > 0 and self.selected < self.candidates.items.len) {
                    break :blk .{ .submit_theme = self.candidates.items[self.selected].label };
                }
                break :blk .cancelled;
            },
            .ex_command => blk: {
                if (self.input.items.len > 0) {
                    const copy = try self.allocator.dupe(u8, self.input.items);
                    try self.ex_history.append(self.allocator, copy);
                }
                break :blk .{ .submit_ex = self.input.items };
            },
            .search_forward => .{ .submit_search = .{ .query = self.input.items, .backward = false } },
            .search_backward => .{ .submit_search = .{ .query = self.input.items, .backward = true } },
        };
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "Minibuffer Emacs line editing bindings" {
    const alloc = std.testing.allocator;
    var mb = Minibuffer.init(alloc);
    defer mb.deinit();

    mb.open(.find_file);
    for ("src/main.zig") |ch| {
        _ = try mb.handleKey(.{ .code = .{ .char = ch } });
    }
    try std.testing.expectEqualStrings("src/main.zig", mb.input.items);

    // Ctrl-a -> beginning, Ctrl-f -> right, Ctrl-k -> kill to EOL
    _ = try mb.handleKey(.{ .code = .{ .char = 'a' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), mb.cursor);
    _ = try mb.handleKey(.{ .code = .{ .char = 'e' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 12), mb.cursor);

    // Ctrl-w -> backward kill word ("zig" or "main.zig")
    _ = try mb.handleKey(.{ .code = .{ .char = 'w' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("src/", mb.input.items);

    // Ctrl-g -> cancel
    const act = try mb.handleKey(.{ .code = .{ .char = 'g' }, .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(MinibufferAction.cancelled, act);
}
